"""The MCP gateway on port 8091: client keys, Origin, request size, sessions,
and a signed-in user's own file uploads.

It runs as an account of its own, without database access. It passes a request
on with the identity its key stands for; nothing a client sends about its
identity gets through.
"""

import http.client
import json
import logging
import re
import secrets
import threading
import time

from .auth import Clients, bearer, user_principal
from .config import Settings
from .errors import RagError, bad_request
from .httpd import Handler, Server
from .mcp_server import JOB_PATH, PROTOCOLS, UPLOAD_PATH, UPLOADS_AT_ONCE


class Sessions:
    """Session IDs and the client each belongs to. Kept in memory: after a
    restart a client gets 404 and starts a new session, as MCP specifies."""

    def __init__(self, idle, per_client):
        self.idle, self.per_client = idle, per_client
        self.owners, self.lock = {}, threading.Lock()       # id -> [owner, last use]

    def create(self, owner):
        with self.lock:
            limit = time.monotonic() - self.idle
            self.owners = {k: v for k, v in self.owners.items() if v[1] > limit}
            mine = sorted((v[1], k) for k, v in self.owners.items() if v[0] == owner)
            for _, old in mine[:max(0, len(mine) - self.per_client + 1)]:
                del self.owners[old]
            session = secrets.token_urlsafe(32)
            self.owners[session] = [owner, time.monotonic()]
            return session

    def check(self, session, owner):
        with self.lock:
            entry = self.owners.get(session)
            # The same answer for an unknown session and another client's.
            if entry is None or entry[0] != owner or entry[1] <= time.monotonic() - self.idle:
                raise RagError(404, "no_session", "No such session; initialize again")
            entry[1] = time.monotonic()

    def drop(self, session):
        with self.lock:
            self.owners.pop(session, None)


class GatewayHandler(Handler):
    def respond(self):
        settings = self.server.settings
        origin = self.headers.get("origin")
        if origin is not None and origin not in settings.allowed_origins:
            # A web page in someone's browser, not an MCP client.
            raise RagError(403, "forbidden_origin", "This origin is not allowed")
        if self.path == "/health" and self.command in ("GET", "HEAD"):
            self.route = "/health"
            status, _ = self.upstream("GET", "/health", None, {})
            return self.reply(200 if status == 200 else 503, {"status": "ok" if status == 200 else "unavailable"})
        client = self.server.clients.authenticate(bearer(self.headers), "mcp")
        user_id = self.headers.get("x-user-id")
        if client.per_user:
            principal_id = user_principal(client.name, user_id) if user_id is not None else None
        else:
            if user_id is not None:
                raise RagError(400, "invalid_user", "This client does not accept X-User-Id")
            principal_id = client.name
        self.who = f"{client.tenant}/{principal_id or client.name}"
        if self.path == "/osr/v1/whoami" and self.command == "GET":
            self.route = "/osr/v1/whoami"
            return self.reply(200, {"client": client.name, "tenant": client.tenant, "tools": list(client.tools),
                                    "per_user": client.per_user, **({"principal": principal_id, "private_collection": principal_id,
                                                                    "max_document_bytes": settings.max_document}
                                                                    if client.per_user and principal_id else {})})
        path, _, query = self.path.partition("?")
        job = JOB_PATH.fullmatch(path) if self.command == "GET" else None
        if job or (path == UPLOAD_PATH and self.command == "POST"):
            return self.own_files(client, principal_id, job, query)
        if path != "/mcp":
            raise RagError(404, "not_found", "No such route")
        self.route = "/mcp"
        if principal_id is None:
            raise RagError(400, "invalid_user", "X-User-Id is required")
        session, owner = self.headers.get("mcp-session-id"), (client.tenant, principal_id)
        if self.command == "DELETE":
            self.server.sessions.check(session, owner)
            self.server.sessions.drop(session)
            return self.reply(200)
        if self.command != "POST":              # no server-initiated stream
            return self.reply(405, None, [("Allow", "POST, DELETE")])
        body = self.body(settings.max_mcp_body)
        try:
            message = json.loads(body)
        except (ValueError, RecursionError):
            raise bad_request("The body is not valid JSON") from None
        version = self.headers.get("mcp-protocol-version")
        starts = isinstance(message, dict) and message.get("method") == "initialize"
        if not starts:
            if version is not None and version not in PROTOCOLS:
                raise bad_request("Unsupported MCP-Protocol-Version")
            if session is None:
                raise bad_request("Mcp-Session-Id is required")
            self.server.sessions.check(session, owner)
        status, data = self.upstream("POST", "/mcp", body, self.identity(client, principal_id, "application/json"))
        headers = []
        if starts and status == 200 and b'"result"' in data:
            headers = [("Mcp-Session-Id", self.server.sessions.create(owner))]
        if status == 401 and b"Only the gateway" in data:
            raise RagError(503, "unavailable", "The gateway and MCP server keys differ")
        self.reply(status, data or None, headers)

    def identity(self, client, principal_id, content_type):
        """The headers for the MCP server: who the key says this is."""
        return {"Content-Type": content_type, "X-OSR-RAG-Internal": self.server.settings.internal_key,
                "X-OSR-RAG-Tenant": client.tenant, "X-OSR-RAG-Principal": principal_id,
                "X-OSR-RAG-Tools": ",".join(client.tools), "X-OSR-RAG-Per-User": "1" if client.per_user else "0",
                "X-OSR-RAG-Request": self.request_id}

    def own_files(self, client, principal_id, job, query):
        """A signed-in user's file, into their own collection, and its job."""
        self.route = "/osr/v1/jobs/{id}" if job else UPLOAD_PATH
        if not client.per_user or "knowledge_add_document" not in client.tools:
            raise RagError(403, "forbidden", "This client cannot add documents")
        if principal_id is None:
            raise RagError(400, "invalid_user", "X-User-Id is required")
        headers = self.identity(client, principal_id, "application/octet-stream")
        if job:
            status, data = self.upstream("GET", job[0], None, headers)
        else:
            if not self.server.uploads.acquire(timeout=30):
                raise RagError(503, "busy", "Other files are being received; try again")
            try:
                status, data = self.upstream("POST", UPLOAD_PATH + "?" + query,
                                             self.body(self.server.settings.max_document), headers)
            finally:
                self.server.uploads.release()
        self.reply(status, data or None)

    def upstream(self, method, path, body, headers):
        settings = self.server.settings
        connection = http.client.HTTPConnection(settings.mcp_host, settings.mcp_port, timeout=settings.query_timeout + 45)
        try:
            connection.request(method, path, body, headers)
            response = connection.getresponse()
            return response.status, response.read()
        except (OSError, http.client.HTTPException) as exc:
            if path == "/health":
                return 503, b""
            raise RagError(502, "unavailable", "The MCP server is unavailable") from exc
        finally:
            connection.close()


class GatewayServer(Server):
    def __init__(self, settings, clients=None):
        self.settings = settings
        self.clients = clients or Clients(settings.clients_file)
        self.sessions = Sessions(settings.session_idle, settings.sessions_per_client)
        self.uploads = threading.BoundedSemaphore(UPLOADS_AT_ONCE)
        super().__init__((settings.gateway_host, settings.gateway_port), GatewayHandler, settings.max_connections)


def main():
    logging.basicConfig(level="INFO", format="%(levelname)s %(name)s: %(message)s")
    settings = Settings()
    if not re.fullmatch(r"\S{32,}", settings.internal_key):
        raise SystemExit("RAG_INTERNAL_KEY is missing (/etc/osr-rag/secrets.env)")
    GatewayServer(settings).serve_forever()


if __name__ == "__main__":
    main()
