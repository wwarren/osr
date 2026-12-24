"""The REST API on port 8090."""

import logging
import re
import threading
import time
from urllib.parse import parse_qsl, unquote, urlsplit

from .auth import Clients, load_principal
from .config import Settings
from .core import Core
from .errors import bad_request, not_found
from .httpd import Handler, Server

MAX_JSON = 1024 * 1024
ID = r"([A-Za-z0-9._%-]{1,120})"
ROUTES = [(method, pattern, re.compile(pattern.replace("{id}", ID)), name) for method, pattern, name in (
    ("GET", "/v1/collections", "list_collections"), ("POST", "/v1/collections", "create_collection"),
    ("GET", "/v1/collections/{id}", "get_collection"), ("PATCH", "/v1/collections/{id}", "update_collection"),
    ("DELETE", "/v1/collections/{id}", "delete_collection"),
    ("GET", "/v1/documents", "list_documents"), ("POST", "/v1/documents", "upload"),
    ("GET", "/v1/documents/{id}", "get_document"), ("DELETE", "/v1/documents/{id}", "delete_document"),
    ("POST", "/v1/search", "search"),
    ("POST", "/v1/jobs", "create_job"), ("GET", "/v1/jobs/{id}", "get_job"),
    ("GET", "/v1/sources", "list_sources"), ("POST", "/v1/sources", "create_source"),
    ("DELETE", "/v1/sources/{id}", "delete_source"), ("POST", "/v1/sources/{id}/sync", "sync_source"))]


class ApiHandler(Handler):
    def respond(self):
        parts = urlsplit(self.path)
        if self.command in ("GET", "HEAD") and parts.path in ("/healthz", "/readyz", "/metrics"):
            self.route = parts.path
            return getattr(self, parts.path[1:])()
        # The key first: an unknown caller learns nothing about routes or bodies.
        client = self.server.clients.authenticate(self.token(), "api")
        principal = load_principal(self.server.core.db, client.tenant, client.name, self.request_id)
        self.who = f"{client.tenant}/{client.name}"
        for method, pattern, regex, name in ROUTES:
            match = regex.fullmatch(parts.path)
            if match and method == self.command:
                self.route = pattern
                query = dict(parse_qsl(parts.query, keep_blank_values=True))
                return getattr(self, "do_" + name)(self.server.core, principal, query, *map(unquote, match.groups()))
        raise not_found("route")

    def token(self):
        scheme, _, token = (self.headers.get("authorization") or "").partition(" ")
        return token.strip() if scheme.lower() == "bearer" else ""

    @staticmethod
    def params(query, *names):
        extra = sorted(set(query) - set(names))
        if extra:
            raise bad_request("Unknown query parameter")

    @staticmethod
    def number(query, name, default):
        value = query.get(name, str(default))
        if not re.fullmatch(r"[0-9]{1,10}", value):
            raise bad_request(f"{name} must be a whole number")
        return int(value)

    def key(self):
        return self.headers.get("idempotency-key")

    # -- probes -----------------------------------------------------------------
    def healthz(self):
        self.reply(200, {"status": "ok", "service": "osr-rag"})

    def readyz(self):
        checks = self.server.readiness()
        self.reply(200 if all(checks.values()) else 503, {"status": "ready" if all(checks.values()) else "not_ready", "checks": checks})

    def metrics(self):
        client = self.server.clients.authenticate(self.token(), "metrics", "api")
        principal = load_principal(self.server.core.db, client.tenant, client.name)
        if client.surface == "api":
            self.server.core._admin(principal)
        row, jobs = self.server.core.gauges()
        out = ["# TYPE osr_rag_documents gauge", f"osr_rag_documents {row['documents']}",
               "# TYPE osr_rag_chunks gauge", f"osr_rag_chunks {row['chunks']}",
               "# TYPE osr_rag_queue_wait_seconds gauge", f"osr_rag_queue_wait_seconds {max(0, row['wait'])}",
               "# TYPE osr_rag_jobs gauge"]
        out += [f'osr_rag_jobs{{state="{s}"}} {jobs.get(s, 0)}' for s in ("queued", "running", "succeeded", "failed")]
        with self.server.metrics_lock:
            out.append("# TYPE osr_rag_requests_total counter")
            out += [f'osr_rag_requests_total{{route="{r}",status="{s}"}} {n}' for (r, s), n in sorted(self.server.requests.items())]
            out.append("# TYPE osr_rag_request_seconds summary")
            for route, (total, number) in sorted(self.server.seconds.items()):
                out += [f'osr_rag_request_seconds_sum{{route="{route}"}} {total:.6f}', f'osr_rag_request_seconds_count{{route="{route}"}} {number}']
        self.reply(200, ("\n".join(out) + "\n").encode(), content_type="text/plain; version=0.0.4")

    # -- /v1 ----------------------------------------------------------------------
    def do_list_collections(self, core, principal, query):
        self.params(query)
        self.reply(200, {"collections": core.list_collections(principal)})

    def do_create_collection(self, core, principal, query):
        self.reply(201, core.create_collection(principal, self.json_body(MAX_JSON)))

    def do_get_collection(self, core, principal, query, collection_id):
        self.reply(200, core.get_collection(principal, collection_id))

    def do_update_collection(self, core, principal, query, collection_id):
        self.reply(200, core.update_collection(principal, collection_id, self.json_body(MAX_JSON)))

    def do_delete_collection(self, core, principal, query, collection_id):
        self.reply(200, core.delete_collection(principal, collection_id))

    def do_list_documents(self, core, principal, query):
        self.params(query, "collection_id", "limit", "cursor")
        self.reply(200, core.list_documents(principal, query.get("collection_id"), self.number(query, "limit", 50), query.get("cursor")))

    def do_upload(self, core, principal, query):
        # The file is the body; what it is goes in the query string.
        self.params(query, "collection_id", "filename", "title", "source_uri", "access_groups")
        meta = {k: v for k, v in query.items() if v}
        if "access_groups" in query:
            meta["access_groups"] = [g for g in query["access_groups"].split(",") if g]
        with self.server.uploads:               # each holds a whole file in memory
            self.reply(202, core.upload(principal, meta, self.body(core.settings.max_document), self.key()))

    def do_get_document(self, core, principal, query, document_id):
        self.params(query, "section", "offset")
        self.reply(200, core.get_document(principal, document_id, query.get("section"), self.number(query, "offset", 0)))

    def do_delete_document(self, core, principal, query, document_id):
        self.reply(200, core.delete_document(principal, document_id))

    def do_search(self, core, principal, query):
        self.reply(200, core.search(principal, self.json_body(MAX_JSON)))

    def do_create_job(self, core, principal, query):
        self.reply(202, core.create_job(principal, self.json_body(MAX_JSON), self.key()))

    def do_get_job(self, core, principal, query, job_id):
        self.reply(200, core.get_job(principal, job_id))

    def do_list_sources(self, core, principal, query):
        self.params(query, "collection_id")
        self.reply(200, {"sources": core.list_sources(principal, query.get("collection_id"))})

    def do_create_source(self, core, principal, query):
        self.reply(201, core.create_source(principal, self.json_body(MAX_JSON)))

    def do_delete_source(self, core, principal, query, source_id):
        self.reply(200, core.delete_source(principal, source_id))

    def do_sync_source(self, core, principal, query, source_id):
        self.reply(202, core.sync_source(principal, source_id, self.key()))


class ApiServer(Server):
    def __init__(self, core, clients=None):
        settings = core.settings
        self.core = core
        self.clients = clients or Clients(settings.clients_file)
        self.uploads = threading.BoundedSemaphore(2)
        self.ready_lock, self.ready_at, self.ready = threading.Lock(), 0, {}
        super().__init__((settings.api_host, settings.api_port), ApiHandler, settings.max_connections)

    def readiness(self):
        """Checked at most every 10 seconds: anyone who reaches the port may ask."""
        with self.ready_lock:
            if time.monotonic() - self.ready_at > 10 or not self.ready:
                self.ready, self.ready_at = self.core.ready(), time.monotonic()
            return self.ready


def main():
    logging.basicConfig(level="INFO", format="%(levelname)s %(name)s: %(message)s")
    core = Core(Settings())
    core.db.open()
    ApiServer(core).serve_forever()


if __name__ == "__main__":
    main()
