"""Client keys (clients.json, hashes only) and the workspace a request gets."""

import hashlib
import hmac
import json
import logging
import os
import re
import threading
from dataclasses import dataclass

from .errors import MemoraError

log = logging.getLogger("osr-memora.auth")
NAME_RE = re.compile(r"[a-z][a-z0-9-]{0,47}")
USER_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._@:+-]{0,127}")
WEBUI = "openwebui"
USER_PREFIX = WEBUI + "-u-"


@dataclass(frozen=True)
class Client:
    name: str                       # also its workspace, unless per_user
    per_user: bool = False


def user_workspace(user_id):
    """The opaque, stable workspace of one Open WebUI user."""
    if not USER_RE.fullmatch(user_id or ""):
        raise MemoraError(400, "invalid_user", "X-User-Id is missing or invalid")
    return USER_PREFIX + hashlib.sha256(f"osr-memora\0{user_id}".encode()).hexdigest()[:32]


def workspace(client, user_id):
    """Whose memory this is. An agent has one; Open WebUI has one per user."""
    if client.per_user:
        return user_workspace(user_id) if user_id is not None else None
    if user_id is not None:
        raise MemoraError(400, "invalid_user", "This client does not accept X-User-Id")
    return client.name


def unauthorized():
    return MemoraError(401, "unauthorized", "Invalid API key")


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
            digest, per_user = entry.get("key_sha256"), entry.get("per_user", False)
            if not (NAME_RE.fullmatch(name) and not name.startswith(USER_PREFIX) and isinstance(digest, str)
                    and re.fullmatch("[0-9a-f]{64}", digest) and per_user is (name == WEBUI)):
                log.warning("ignoring the invalid client entry %r", name)
                continue
            entries.append((digest, Client(name, per_user)))
        self.entries, self.stamp = entries, stamp

    def authenticate(self, token):
        with self.lock:
            try:
                self._load()
            except (OSError, ValueError, KeyError, TypeError, AttributeError) as exc:
                # Fail closed: an older list could still hold a revoked key.
                self.stamp, self.entries = None, []
                log.error("cannot read the client list: %s", type(exc).__name__)
                raise MemoraError(503, "unavailable", "The client list is unreadable") from exc
            entries = self.entries
        digest = hashlib.sha256(token.encode("utf-8", "replace")).hexdigest()
        found = None
        for expected, client in entries:
            # Every entry is compared, so the time taken tells nothing.
            if hmac.compare_digest(digest, expected):
                found = client
        if not token or found is None:
            raise unauthorized()
        return found
