"""Client keys (clients.json, hashes only) and principals (the database)."""

import hashlib
import hmac
import json
import logging
import os
import re
import threading
from dataclasses import dataclass

from .config import MCP_TOOLS, USER_TOOLS
from .errors import RagError

log = logging.getLogger("osr-rag.auth")
NAME_RE = re.compile(r"[a-z][a-z0-9-]{0,47}")
GROUP_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,63}")
USER_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._@:+-]{0,127}")
USER_PREFIX = "openwebui-u-"
USER_GROUP = "openwebui-users"
SURFACES = ("api", "mcp", "metrics")


@dataclass(frozen=True)
class Client:
    name: str                       # also its principal's ID
    tenant: str
    surface: str
    tools: tuple = ()
    per_user: bool = False


def user_principal(client, user_id):
    """A stable, opaque database ID for one authenticated Open WebUI user."""
    if not USER_RE.fullmatch(user_id or ""):
        raise RagError(400, "invalid_user", "X-User-Id is missing or invalid")
    digest = hashlib.sha256(f"osr-rag\0{client}\0{user_id}".encode()).hexdigest()[:32]
    return USER_PREFIX + digest


@dataclass(frozen=True)
class Principal:
    tenant: str
    id: str
    is_admin: bool = False
    groups: tuple = ()
    request_id: str = ""


def unauthorized():
    return RagError(401, "unauthorized", "Invalid API key")


def bearer(headers):
    scheme, _, token = (headers.get("authorization") or "").partition(" ")
    return token.strip() if scheme.lower() == "bearer" else ""


class Clients:
    """clients.json, read again whenever it changes, so a revoked key stops at once."""

    def __init__(self, path):
        self.path = path
        self.stamp = None
        self.entries = []
        self.lock = threading.Lock()

    def _load(self):
        st = os.stat(self.path)
        stamp = (st.st_mtime_ns, st.st_size, st.st_ino)
        if stamp == self.stamp:
            return
        with open(self.path, encoding="utf-8") as f:
            data = json.load(f)
        entries = []
        for name, entry in data["clients"].items():
            digest, surface, tenant = entry.get("key_sha256"), entry.get("surface"), entry.get("tenant")
            if not (NAME_RE.fullmatch(name) and isinstance(digest, str) and re.fullmatch("[0-9a-f]{64}", digest)
                    and surface in SURFACES and isinstance(tenant, str) and tenant):
                log.warning("ignoring the invalid client entry %r", name)
                continue
            per_user = entry.get("per_user", False)
            if type(per_user) is not bool or (per_user and (name != "openwebui" or surface != "mcp")):
                log.warning("ignoring the invalid per-user client entry %r", name)
                continue
            allowed = MCP_TOOLS + USER_TOOLS if per_user else MCP_TOOLS
            tools = tuple(t for t in entry.get("tools", allowed) if t in allowed)
            entries.append((digest, Client(name, tenant, surface, tools, per_user)))
        self.entries, self.stamp = entries, stamp

    def authenticate(self, token, *surfaces):
        with self.lock:
            try:
                self._load()
            except (OSError, ValueError, KeyError, TypeError, AttributeError) as exc:
                # Fail closed: an older list could still hold a revoked key.
                self.stamp, self.entries = None, []
                log.error("cannot read the client list: %s", type(exc).__name__)
                raise RagError(503, "unavailable", "The client list is unreadable") from exc
            entries = self.entries
        digest = hashlib.sha256(token.encode("utf-8", "replace")).hexdigest()
        found = None
        for expected, client in entries:
            # Every entry is compared, so the time taken tells nothing.
            if hmac.compare_digest(digest, expected):
                found = client
        if not token or found is None or found.surface not in surfaces:
            raise unauthorized()
        return found


def load_principal(db, tenant, name, request_id=""):
    with db.tx() as conn:
        row = conn.execute(
            """SELECT p.is_admin, p.disabled, coalesce(array_agg(g.group_name) FILTER (WHERE g.group_name IS NOT NULL), '{}') AS groups
               FROM principals p LEFT JOIN principal_groups g USING (tenant_id, principal_id)
               WHERE p.tenant_id = %s AND p.principal_id = %s GROUP BY p.is_admin, p.disabled""", (tenant, name)).fetchone()
    if row is None or row["disabled"]:
        raise unauthorized()
    return Principal(tenant, name, row["is_admin"], tuple(row["groups"]), request_id)
