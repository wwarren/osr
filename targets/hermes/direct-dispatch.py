#!/usr/bin/env python3
"""Local OpenAI chat endpoint for Hermes; inventory comes from the router.

The router chooses candidates, but model tokens go from this CT to a model
server. No inference request is sent to the router. Bind to loopback only.
"""

import hashlib
import http.client
import json
import logging
import os
import re
import sys
import threading
import time
import uuid
from concurrent.futures import ThreadPoolExecutor, wait
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.error import HTTPError, URLError
from urllib.parse import urlsplit
from urllib.request import HTTPHandler, HTTPSHandler, Request, build_opener, urlopen


LOG = logging.getLogger("hermes-direct")
KEY_NAMES = {
    "lmstudio": "LMSTUDIO_API_TOKEN",
    "strata": "STRATA_API_KEY",
    "basalt": "BASALT_API_KEY",
    "maya": "MAYA_API_KEY",
    "xolotl": "XOLOTL_API_KEY",
    "avalon": "AVALON_API_KEY",
    "kindi": "KINDI_API_KEY",
    "colibri": "COLIBRI_API_KEY",
    "polystrata": "POLYSTRATA_API_KEY",
    "magnitude": "MAGNITUDE_API_KEY",
    "trashcanai": "TRASHCANAI_API_KEY",
}
PREFIXES = {kind: kind + "+" for kind in KEY_NAMES}
MAX_BODY = 64 * 1024 * 1024
# "fast" is what the small tier was called before; the router still takes it.
TIER_ALIASES = frozenset(("small", "medium", "large", "xlarge", "fast"))
# The router's alias for an agent's sub-tasks: each goes to the least busy
# capable server. Listed only when the router offers it (inventory "subagents").
SUBAGENT_ALIAS = "subagent"
# This CT calls the model servers itself, so the router learns of its load from
# reports: the requests in flight, sent after every change and repeated this
# often while there are any (the router forgets a silent CT after 90 s).
REPORT_SECONDS = 30
REPORT_TIMEOUT = 2
# How long a server chosen for a request counts as taken before the request is
# sent there. It normally follows at once.
RESERVE_SECONDS = 15
TOOL_REJECTION = re.compile(rb"(does not support tools|tool calling.{0,30}not supported|tools? not supported)", re.I)
# A model server that cannot be reached is skipped for SKIP_SECONDS. A short
# connect timeout finds it quickly: a firewall that drops the connection would
# otherwise hold every request for the kernel's SYN retries (about 2 minutes).
CONNECT_TIMEOUT = 5
READ_TIMEOUT = 300
KINDI_READ_TIMEOUT = max(READ_TIMEOUT, int(os.getenv("KINDI_READ_TIMEOUT_SECONDS", "3600")))
SKIP_SECONDS = 60
# After a Kindi request got no reply, this dispatcher hung up and Kindi stops
# it at its next prompt batch or token. Until Kindi's /health confirms it is
# idle, no new request is sent to it, so nothing queues behind the abandoned
# one; callers get a retryable 503. A newer busy request does not prove the
# unanswered one has finished: it could still be waiting in Kindi's queue.
KINDI_HEALTH_CACHE_SECONDS = 5


# A direct target: one model server, picked in Hermes as provider custom:<name>
# and served under /t/<name>/v1. Names come from the router's inventory.
TARGET_NAME = re.compile(r"^[a-z0-9][a-z0-9-]{0,62}$")
# A context setting of auto (HERMES_CONTEXT_LENGTH, OPENCLAW_CONTEXT_LENGTH,
# OPENCODE_CONTEXT_LENGTH): the agent sizes each model's window from this
# dispatcher's /v1/models. A model must serve at least the agent's minimum
# (DIRECT_AUTO_MIN_CONTEXT, Hermes's 64000 when unset), and a server that does
# not report what it serves is taken to serve the window every OSR model
# target defaults to, never more than the model's own reported limit.
AUTO_MIN_CONTEXT = 64000
AUTO_ASSUMED_CONTEXT = 65536
# How old an inventory a direct target's model list may still take served
# contexts from when the server itself could not be read (Hermes keeps an
# endpoint's context for as long).
CACHED_INVENTORY_SECONDS = 300
# The longest a direct target's model list waits for its server's context
# details (Ollama's /api/show per model, LM Studio's native list).
CONTEXT_SECONDS = 5


def read_env(path):
    try:
        with open(path, encoding="utf-8") as source:
            return dict(line.rstrip("\n").split("=", 1) for line in source
                        if "=" in line and not line.lstrip().startswith("#"))
    except FileNotFoundError:
        return {}


def server_parts(server):
    kind = "ollama"
    for candidate, prefix in PREFIXES.items():
        if server.startswith(prefix):
            kind, server = candidate, server[len(prefix):]
            break
    parsed = urlsplit(server)
    # No port: the scheme's default (80 or 443), as for any URL. .port also
    # rejects an out-of-range port with ValueError.
    if parsed.scheme not in ("http", "https") or not parsed.hostname \
            or parsed.port == 0 or parsed.username or parsed.password or parsed.query or parsed.fragment \
            or "/../" in parsed.path or parsed.path.endswith("/.."):
        raise ValueError("invalid model server URL")
    return kind, server.rstrip("/")


def load_targets(path):
    """{name: server entry} from the targets file the provisioner writes.
    An invalid line is logged and left out."""
    targets = {}
    for name, server in read_env(path).items():
        try:
            if not TARGET_NAME.match(name):
                raise ValueError("invalid target name")
            server_parts(server)
        except ValueError as exc:
            LOG.warning("ignoring direct target %r (%s)", name, exc)
            continue
        targets[name] = server
    return targets


class _ConnectTimeout:
    """Connect (and TLS handshake) within CONNECT_TIMEOUT; then wait up to the
    request's own timeout for data, which a slow model load may need."""

    def connect(self):
        read_timeout, self.timeout = self.timeout, CONNECT_TIMEOUT
        try:
            super().connect()
        except TimeoutError as exc:
            # A failed connect cannot have queued a prompt. Keep it
            # distinct from a timeout after the request was sent.
            raise BackendConnectTimeout(str(exc)) from exc
        finally:
            self.timeout = read_timeout
        self.sock.settimeout(read_timeout)


class BackendConnectTimeout(TimeoutError):
    """The backend did not accept a connection before CONNECT_TIMEOUT."""


class _HTTPConnection(_ConnectTimeout, http.client.HTTPConnection):
    pass


class _HTTPSConnection(_ConnectTimeout, http.client.HTTPSConnection):
    pass


class _HTTPHandler(HTTPHandler):
    def http_open(self, req):
        return self.do_open(_HTTPConnection, req)


class _HTTPSHandler(HTTPSHandler):
    def https_open(self, req):
        return self.do_open(_HTTPSConnection, req, context=self._context)


BACKEND = build_opener(_HTTPHandler, _HTTPSHandler)


def request_json(url, key, body=None, timeout=10):
    headers = {"Accept": "application/json"}
    if key:
        headers["Authorization"] = "Bearer " + key
    if body is not None:
        headers["Content-Type"] = "application/json"
    data = None if body is None else json.dumps(body).encode()
    with urlopen(Request(url, data=data, headers=headers), timeout=timeout) as response:
        return json.load(response)


def positive_int(value):
    """value if it is a positive int (not a bool), else None."""
    return value if isinstance(value, int) and not isinstance(value, bool) and value > 0 else None


# What a model server says it serves, read as the router's discovery does
# (services/osr-router/router.py): context_length is the most a model can get,
# served_context_length the window in use now, None when not reported.

def openai_context(model):
    """One /v1/models entry: these servers list the window they run with."""
    meta = model.get("meta") if isinstance(model.get("meta"), dict) else {}
    context = next(filter(None, (
        *(positive_int(model.get(k)) for k in ("context_length", "max_model_len", "context_window")),
        positive_int(meta.get("n_ctx")))), None)
    return {"context_length": context, "served_context_length": context}


def ollama_context(show):
    """One /api/show answer: a num_ctx parameter is the window in use; without
    one only the model's own limit is known."""
    info = show.get("model_info")
    limits = [positive_int(v) for k, v in info.items() if k.endswith(".context_length")] \
        if isinstance(info, dict) else []
    parameters = show.get("parameters")
    lines = [line.split() for line in parameters.splitlines()] if isinstance(parameters, str) else []
    windows = [int(parts[1]) for parts in lines
               if len(parts) == 2 and parts[0] == "num_ctx" and parts[1].isdigit()]
    context = min(filter(None, limits + windows), default=None)
    return {"context_length": context, "served_context_length": context if windows else None}


def uncertain_kindi_timeout(exc):
    """A timeout after connecting may mean Kindi is still running the POST."""
    reason = exc.reason if isinstance(exc, URLError) else exc
    return isinstance(reason, TimeoutError) and not isinstance(reason, BackendConnectTimeout)


class Candidates(list):
    """Entries to try, in order. pinned: only the replicas of the model a
    task is pinned to; when they all fail, the caller asks again unpinned.
    reservation: the id under which the first one counts as taken. stopgap:
    (server, model) pairs that only stand in for a busy better model, so the
    task is not pinned to them."""
    pinned = False
    reservation = None
    stopgap = frozenset()


LOADED_ORDER = {True: 0, None: 1, False: 2}


class Slot:
    """One client request, counted against the server it is on: move() when it
    is sent (again on failover), release() when it is over."""

    def __init__(self, dispatcher, alias=""):
        self.dispatcher, self.alias, self.id = dispatcher, alias, None

    def move(self, entry, reservation=None):
        if self.id and reservation:
            self.dispatcher.drop_reservation(reservation)   # already counted under its own id
        self.id = self.dispatcher.count_request(self.id or reservation or uuid.uuid4().hex, entry, self.alias)

    def release(self):
        if self.id is not None:
            self.dispatcher.uncount_request(self.id)
            self.id = None


class _SSEDone:
    """Recognize a complete SSE [DONE] line across backend read boundaries."""
    def __init__(self):
        self.pending = b""
        self.overlong = False
        self.seen = False

    def feed(self, chunk):
        # A [DONE] line is short. Cap an unfinished line so a large data event
        # cannot make completion tracking grow with the response.
        parts = chunk.split(b"\n")
        for part in parts[:-1]:
            if not self.overlong and len(self.pending) + len(part) <= 128:
                line = (self.pending + part).rstrip(b"\r")
                if line.startswith(b"data:") and line[5:].strip() == b"[DONE]":
                    self.seen = True
            self.pending = b""
            self.overlong = False
        tail = parts[-1]
        if not self.overlong:
            if len(self.pending) + len(tail) <= 128:
                self.pending += tail
            else:
                self.pending = b""
                self.overlong = True

    def finish(self):
        """At EOF: a last "data: [DONE]" without a line end still counts."""
        if not self.overlong:
            self.feed(b"\n")
        return self.seen


class Dispatcher:
    requires_tools = True

    def __init__(self, router_url, router_key, backend_keys=None, min_context=0, targets=None,
                 assumed_context=None):
        self.router_url = router_url.rstrip("/")
        # Direct targets bypass the router: listing and chat go to the one
        # server, with no ranking or failover, and work while it is down.
        self.targets = targets or {}
        # HERMES_CONTEXT_LENGTH: a model reported to serve less is never used.
        self.min_context = min_context
        # The window counted for a server that does not report what it serves:
        # the pinned setting itself, or AUTO_ASSUMED_CONTEXT under auto.
        self.assumed_context = min_context if assumed_context is None else assumed_context
        self.router_key = router_key
        self.backend_keys = backend_keys or {}
        self._inventory = None
        self._inventory_time = 0
        self._kindi_drift_logged = None
        self._kindi_budget_tried = -60.0
        self._sessions = {}
        self._failed = {}
        self._kindi_draining = {}
        self._rotation = {}
        # Requests in flight from this CT: id -> {server, model, alias}, and
        # servers chosen for requests about to be sent: id -> (server, time).
        self._active = {}
        self._reserved = {}
        self._confirmed = []   # router reservations whose request is now in _active or over
        self._reporter = None
        self._report = threading.Event()
        self.client_id = uuid.uuid4().hex
        self._lock = threading.Lock()

    def count_request(self, request_id, entry, alias=""):
        with self._lock:
            if self._reserved.pop(request_id, None):
                self._confirmed.append(request_id)
            self._active[request_id] = {"server": entry["server"], "model": entry["name"], "alias": alias}
            if self._reporter is None:
                self._reporter = threading.Thread(target=self._report_loop, daemon=True)
                self._reporter.start()
        self._report.set()
        return request_id

    def drop_reservation(self, reservation):
        with self._lock:
            if self._reserved.pop(reservation, None):
                self._confirmed.append(reservation)

    def uncount_request(self, request_id):
        with self._lock:
            self._active.pop(request_id, None)
        self._report.set()

    def _router_places(self):
        """Whether the router takes load reports and places requests (an older
        one does neither; it is then used as before)."""
        with self._lock:
            return isinstance(self._inventory, dict) and self._inventory.get("leases") is True

    def _report_loop(self):
        """Tell the router what this CT has in flight. Every report is the whole
        list, so a lost one or a restarted router is put right by the next.
        In the background: no request ever waits for it."""
        while True:
            changed = self._report.wait(REPORT_SECONDS)
            self._report.clear()
            with self._lock:
                active, confirmed = dict(self._active), self._confirmed
                self._confirmed = []
            if not (changed or active) or not self._router_places():
                continue
            try:
                request_json(self.router_url + "/routing/leases", self.router_key,
                             {"client": self.client_id, "leases": active, "confirmed": confirmed},
                             timeout=REPORT_TIMEOUT)
            except (http.client.HTTPException, OSError, ValueError) as exc:
                LOG.debug("load report not taken by the router (%s)", exc)
                if isinstance(exc, HTTPError):
                    exc.close()
                with self._lock:
                    self._confirmed = (confirmed + self._confirmed)[-1000:]
                time.sleep(REPORT_TIMEOUT)
                self._report.set()

    def server_share(self, server):
        """How much of a server is taken: requests in flight for each one it
        runs at once. The router's count is up to 5 s old and covers everyone;
        this CT's own is exact. Call with the lock held."""
        now = time.monotonic()
        own = (sum(a["server"] == server for a in self._active.values())
               + sum(s == server and now - at < RESERVE_SECONDS for s, at in self._reserved.values()))
        data = self._inventory if isinstance(self._inventory, dict) else {}
        load, slots = data.get("load"), data.get("slots")
        seen = positive_int(load.get(server)) if isinstance(load, dict) else None
        size = positive_int(slots.get(server)) if isinstance(slots, dict) else None
        return max(own, seen or 0) / (size or 1)

    def _reserve(self, server, reservation=None):
        """Count a server as taken until its request is sent. Lock held."""
        now = time.monotonic()
        for key in [k for k, (_, at) in self._reserved.items() if now - at >= RESERVE_SECONDS]:
            del self._reserved[key]
        reservation = reservation or uuid.uuid4().hex
        self._reserved[reservation] = (server, now)
        return reservation

    def _full(self, server):
        """Whether to ask the router if a task should leave its server: only
        when that seems to have no free slot, and the router can move it."""
        with self._lock:
            return (isinstance(self._inventory, dict) and self._inventory.get("spill") is True
                    and self.server_share(server) >= 1)

    def _place(self, body, prefer_loaded=True, home=None):
        """The router's ranking for a new task, with its first entry reserved
        there in the same step, so tasks that start together do not all see the
        same idle server. home: the (server, model) of a task under way, which
        it leaves only when that is full. None when the router does not offer
        this or fails."""
        if not self._router_places():
            return None
        now = time.monotonic()
        with self._lock:
            skip = [s for s, at in self._failed.items() if now - at < SKIP_SECONDS]
            question = {"client": self.client_id, "id": uuid.uuid4().hex, "request": body,
                        "min_context": self.min_context, "skip_servers": skip, "prefer_loaded": prefer_loaded}
            if home:
                # What is in flight now: the last report may still hold the
                # task's own previous request.
                question.update(home={"server": home[0], "model": home[1]}, leases=dict(self._active),
                                confirmed=list(self._confirmed))
        try:
            placed = request_json(self.router_url + "/routing/place", self.router_key, question)
            if isinstance(placed, dict) and isinstance(placed.get("candidates"), list):
                return placed
        except (http.client.HTTPException, OSError, ValueError) as exc:
            LOG.warning("the router did not place the request (%s); asking for its ranking only", exc)
            if isinstance(exc, HTTPError):
                exc.close()
        return None

    def _replicas(self, name, matches):
        """The servers of one named model: the least busy first, counting one
        that must load the model as one request busier; equals in turn."""
        placed = self._place({"model": name}) if len(self._live(matches)) > 1 else None
        with self._lock:
            turn = self._rotation[name] = self._rotation.get(name, -1) + 1
            matches = matches[turn % len(matches):] + matches[:turn % len(matches)]
            rank = {c.get("server"): i for i, c in enumerate((placed or {}).get("candidates") or [])}
            matches.sort(key=lambda m: (
                rank.get(m["server"], len(rank)),
                self.server_share(m["server"]) + (m.get("loaded") is False),
                LOADED_ORDER[m.get("loaded")]))
        return matches, placed

    def inventory(self, timeout=10):
        with self._lock:
            if self._inventory is not None and time.monotonic() - self._inventory_time < 5:
                return self._inventory
        data = request_json(self.router_url + "/routing/inventory", self.router_key, timeout=timeout)
        if not data.get("enabled") or not isinstance(data.get("models"), list):
            raise ValueError("router model discovery is disabled")
        registered = set(data.get("servers") or [])
        # Only entries for registered, live servers may become destinations.
        data["models"] = [m for m in data["models"] if isinstance(m, dict)
                          and m.get("server") in registered
                          and data.get("server_status", {}).get(m["server"], {}).get("up")]
        with self._lock:
            self._inventory, self._inventory_time = data, time.monotonic()
        return data

    @staticmethod
    def session_key(body):
        metadata = body.get("metadata") or {}
        if isinstance(metadata, dict):
            for field in ("session_id", "conversation_id"):
                if isinstance(metadata.get(field), str) and metadata[field]:
                    return field + ":" + metadata[field]
        for message in body.get("messages") or []:
            if isinstance(message, dict) and message.get("role") == "user":
                value = json.dumps(message.get("content"), sort_keys=True, ensure_ascii=False)
                return "first-user:" + hashlib.sha256(value.encode()).hexdigest()
        return None

    def pin_key(self, body):
        """session_key with the model asked for: a sub-task that starts from
        its parent's first message but asks for another model is not pinned to
        the parent's server."""
        session = self.session_key(body)
        return session and str(body.get("model") or "auto").lower() + "|" + session

    def mark_failed(self, server):
        with self._lock:
            self._failed[server] = time.monotonic()

    def mark_ok(self, server):
        with self._lock:
            self._failed.pop(server, None)

    def mark_kindi_draining(self, server):
        """A request to this Kindi server got no reply: it may still be busy."""
        self.mark_failed(server)
        with self._lock:
            self._kindi_draining[server] = (float("-inf"), True)

    def kindi_busy(self, server):
        """True while a Kindi server that left a request unanswered still
        reports work in progress on /health (checked at most every 5 s)."""
        now = time.monotonic()
        with self._lock:
            state = self._kindi_draining.get(server)
            if state is None:
                return False
            checked, busy = state
            if now - checked < KINDI_HEALTH_CACHE_SECONDS:
                return busy
        try:
            health = request_json(server_parts(server)[1] + "/health", "", timeout=2)
            if not isinstance(health, dict) or "busy" not in health:
                raise ValueError("Kindi health response has no busy field")
            busy = health["busy"] is not None and health["busy"] is not False
        except (http.client.HTTPException, OSError, ValueError, TypeError, AttributeError) as exc:
            LOG.warning("cannot confirm Kindi %s is idle (%s)", server, exc)
            busy = True
        with self._lock:
            # A newer unanswered POST may have been recorded while the probe
            # was in flight; do not clear its drain state.
            current = self._kindi_draining.get(server)
            if current is not state:
                return current[1] if current is not None else False
            if busy:
                self._kindi_draining[server] = (now, True)
            else:
                self._kindi_draining.pop(server, None)
        return busy

    def _live(self, entries):
        """The entries whose server has not failed in the last SKIP_SECONDS."""
        now = time.monotonic()
        with self._lock:
            return [m for m in entries
                    if now - self._failed.get(m["server"], -SKIP_SECONDS) >= SKIP_SECONDS]

    def candidates(self, body, unpinned=False):
        """Ranked entries, without the servers that failed in the last
        SKIP_SECONDS. If every candidate is on such a server, all are kept:
        trying again beats refusing outright. unpinned: ignore the task's
        pinned model and rank afresh (its replicas have just failed)."""
        ranked = self._ranked(body, unpinned)
        result = Candidates(self._live(ranked) or ranked)
        result.pinned, result.stopgap = ranked.pinned, ranked.stopgap
        if result:
            with self._lock:
                result.reservation = self._reserve(result[0]["server"], ranked.reservation)
        return result

    def usable(self, entry):
        """Whether Hermes may use this entry at all. Hermes is a tool agent,
        so a model known to lack tools is never used, not even for a request
        without tools (context compression, summaries); and a model reported
        to serve less context than HERMES_CONTEXT_LENGTH would silently lose
        the start of the conversation, whether that is the model's own limit
        or the smaller window its server runs it with. Unknown (None) passes.
        This keeps AirLLM (no tools, a 2048-token window) away from Hermes."""
        context = entry.get("context_length")
        served = positive_int(entry.get("served_context_length"))
        return (entry.get("tools") is not False
                and not (isinstance(context, int) and context < self.min_context)
                and not (served is not None and served < self.min_context))

    def served_context(self, entries):
        """The context a client can count on from these entries (all the
        replicas a request may land on): the smallest served context. An
        entry that reports none counts as assumed_context, or as its model's
        reported limit (context_length) when that is smaller. None when
        nothing is known. The agents read this from /v1/models, so they follow
        what the servers serve (an LM Studio model loaded with 262144 tokens,
        Strata started with 131072)."""
        values = []
        for entry in entries:
            value = positive_int(entry.get("served_context_length"))
            if value is None:
                value, limit = positive_int(self.assumed_context), positive_int(entry.get("context_length"))
                if value and limit:
                    value = min(value, limit)
            values.append(value)
        return min(values) if values and all(values) else None

    def _moved(self, body, pinned, entries):
        """The router's order for a task whose server looks full: that server
        first if it is to stay. None when the router did not answer."""
        placed = self._place(body, home=pinned)
        if not placed or not placed.get("candidates"):
            return None
        rank = {(c.get("server"), c.get("model")): i for i, c in enumerate(placed["candidates"])}
        result = Candidates(sorted(entries, key=lambda m: rank.get((m["server"], m["name"]), len(rank))))
        result.reservation = placed.get("id")
        return result

    def _ranked(self, body, unpinned=False):
        inventory = self.inventory()
        chat = [m for m in inventory["models"] if m.get("name") and not m.get("is_embedding")]
        models = [m for m in chat if self.usable(m)]
        requested = str(body.get("model") or "auto")
        routed = requested in TIER_ALIASES or requested in ("auto", SUBAGENT_ALIAS)
        # A real model name stays a request for that model even when it is not
        # usable (it then gets no candidates); only other names are router aliases.
        if not routed and not any(m["name"].lower() == requested.lower() for m in chat):
            routed = requested in self.router_models()
        session = self.pin_key(body)
        pinned = None
        if session and not unpinned:
            with self._lock:
                saved = self._sessions.get(session)
                if saved and time.monotonic() - saved[2] < 3600:
                    pinned = saved[:2]
        if not routed:
            matches = [m for m in models if m["name"].lower() == requested.lower()]
            if len(matches) < 2:
                return Candidates(matches)
            if pinned and any(m["server"] == pinned[0] for m in self._live(matches)):
                # The conversation's prompt cache is on this replica. It leaves
                # only for a free one when this one is full.
                moved = self._moved(body, pinned, matches) if self._full(pinned[0]) else None
                if moved:
                    return moved
                return Candidates(sorted(matches, key=lambda m: (m["server"] != pinned[0],
                                                                 LOADED_ORDER[m.get("loaded")])))
            matches, placed = self._replicas(requested.lower(), matches)
            result = Candidates(matches)
            result.reservation = (placed or {}).get("id")
            return result
        if pinned:
            # Keep the task on its model while a replica of it is not known
            # to have failed. Otherwise the pin is dropped and the router
            # ranks afresh, as it would for a new task.
            matches = [m for m in models if m["name"].lower() == pinned[1].lower()]
            if self._live(matches):
                if requested != SUBAGENT_ALIAS and self._full(pinned[0]):
                    moved = self._moved(body, pinned, models)
                    if moved:
                        return moved
                matches.sort(key=lambda m: (m["server"] != pinned[0], LOADED_ORDER[m.get("loaded")]))
                result = Candidates(matches)
                result.pinned = True
                return result
        fallback = bool(unpinned or pinned)
        placed = self._place(body, prefer_loaded=not fallback)
        decision = placed or request_json(self.router_url + "/routing/explain", self.router_key, body)
        rank = {(c.get("server"), c.get("model")): i
                for i, c in enumerate(decision.get("candidates") or [])}
        # The router supplies the first ten ranked pairs. Inventory can be
        # larger; remaining registered servers are still eligible.
        if placed:
            # Already in the order to try, its first entry reserved.
            models.sort(key=lambda m: rank.get((m["server"], m["name"]), len(rank)))
            result = Candidates(models)
            result.reservation = placed.get("id")
            result.stopgap = frozenset((c.get("server"), c.get("model"))
                                       for c in decision.get("candidates") or [] if c.get("stopgap"))
            return result
        if fallback:
            # This is a failed task's fallback. Respect the router's order even
            # when a lower-ranked model happens to be loaded already.
            models.sort(key=lambda m: (rank.get((m["server"], m["name"]), len(rank)),
                                       LOADED_ORDER[m.get("loaded")]))
            return Candidates(models)
        # A resident model wins over a
        # cold/unknown one so an agent need not wait for a model load.
        models.sort(key=lambda m: (LOADED_ORDER[m.get("loaded")],
                                   rank.get((m["server"], m["name"]), len(rank))))
        if models:
            primary = models[0]["name"]
            models = ([m for m in models if m["name"] == primary]
                      + [m for m in models if m["name"] != primary])
        return Candidates(models)

    def model_list(self):
        """What Hermes may ask for: auto, the router's aliases and models, and
        inventory models, minus models that are never usable (usable() false
        on every server that serves them)."""
        chat = [m for m in self.inventory()["models"] if m.get("name") and not m.get("is_embedding")]
        usable = [m for m in chat if self.usable(m)]
        names = {m["name"] for m in usable}
        unusable = {m["name"] for m in chat} - names
        names.update(self.router_models() - unusable)
        names.discard("auto")
        # A real model: its own replicas. auto and the tier aliases may land on
        # any usable model. Other router names (cloud models) are not known.
        anywhere = self.served_context(usable)
        data = []
        offered = self.inventory().get("subagents")
        children = [m for m in usable if isinstance(offered, dict) and m["name"] in (offered.get("models") or [])]
        names.discard(SUBAGENT_ALIAS)
        for name in ["auto", *([SUBAGENT_ALIAS] if children else []), *sorted(names)]:
            item = {"id": name, "object": "model"}
            replicas = [m for m in usable if m["name"] == name]
            context = (self.served_context(children) if name == SUBAGENT_ALIAS
                       else self.served_context(replicas) if replicas
                       else anywhere if name == "auto" or name in TIER_ALIASES else None)
            if context:
                item["context_length"] = context
            if name == SUBAGENT_ALIAS:
                # How many sub-tasks run at once; the installers size the
                # agent's own limit with it.
                slots = self.inventory().get("slots") or {}
                item["slots"] = sum(positive_int(slots.get(s)) or 1 for s in {m["server"] for m in children})
            data.append(item)
        return {"object": "list", "data": data}

    def backend_key(self, server):
        kind, _ = server_parts(server)
        return self.backend_keys.get(KEY_NAMES.get(kind, ""), "")

    def target_models(self, name):
        """The models one direct target serves and the context it serves each
        with, both asked of the server itself. Only a model whose context
        could not be read takes it from a recent inventory."""
        server = self.targets[name]
        kind, base = server_parts(server)
        if kind == "ollama":
            # Ollama and the Ollama-compatible targets list models at /api/tags.
            data = request_json(base + "/api/tags", "")
            names = [m.get("name") or m.get("model") for m in data.get("models") or []
                     if isinstance(m, dict)]
        else:
            data = request_json(base + "/v1/models", self.backend_key(server))
            names = [m.get("id") for m in data.get("data") or [] if isinstance(m, dict)]
        names = [n for n in names if isinstance(n, str) and n]
        if kind == "ollama":
            reported = self._ollama_contexts(base, names)
        elif kind == "lmstudio":
            reported = self._lmstudio_contexts(server)
        else:
            reported = {m["id"]: openai_context(m) for m in data.get("data") or []
                        if isinstance(m, dict) and isinstance(m.get("id"), str)}
        listed = self._cached_models()
        result = []
        for n in names:
            item = {"id": n, "object": "model", "owned_by": name}
            entries = ([reported[n]] if n in reported else
                       [m for m in listed if m.get("server") == server and m.get("name") == n])
            context = self.served_context(entries or [{}])
            if context:
                item["context_length"] = context
            result.append(item)
        return {"object": "list", "data": result}

    @staticmethod
    def _ollama_contexts(base, names):
        """{model: its context} from /api/show, asked for all models at once.
        Models without an answer within CONTEXT_SECONDS are left out."""
        def show(model):
            return ollama_context(request_json(base + "/api/show", "", {"model": model},
                                               timeout=CONTEXT_SECONDS))
        found = {}
        if not names:
            return found
        pool = ThreadPoolExecutor(max_workers=8)
        try:
            asked = {pool.submit(show, n): n for n in names}
            for future in wait(asked, timeout=CONTEXT_SECONDS).done:
                try:
                    found[asked[future]] = future.result()
                except (http.client.HTTPException, OSError, ValueError, TypeError, AttributeError) as exc:
                    LOG.debug("no context for %s at %s (%s)", asked[future], base, exc)
                    if isinstance(exc, HTTPError):
                        exc.close()
        finally:
            pool.shutdown(wait=False, cancel_futures=True)
        return found

    def _lmstudio_contexts(self, server):
        """{model: its context} from LM Studio's native list (0.4's, else
        0.3's); its /v1/models gives names only. {} when neither answers."""
        base, key = server_parts(server)[1], self.backend_key(server)
        for path in ("/api/v1/models", "/api/v0/models"):
            try:
                data = request_json(base + path, key, timeout=CONTEXT_SECONDS)
                if path == "/api/v0/models":
                    # 0.3 gives the model's limit, not the loaded window.
                    return {m["id"]: {"context_length": m.get("max_context_length")}
                            for m in data.get("data") or [] if isinstance(m, dict) and m.get("id")}
                found = {}
                for m in data.get("models") or []:
                    if not isinstance(m, dict) or not m.get("key"):
                        continue
                    limit, windows = positive_int(m.get("max_context_length")), []
                    for instance in m.get("loaded_instances") or []:
                        window = self._lmstudio_window(server, m["key"], instance.get("config") or {})
                        if window:
                            windows.append(window)
                            # A second or renamed instance is listed under its own id.
                            if instance.get("id") and instance["id"] != m["key"]:
                                found[instance["id"]] = {"served_context_length": window}
                    served = min(windows, default=None)
                    found[m["key"]] = {"context_length": served or limit, "served_context_length": served}
                return found
            except HTTPError as exc:
                exc.close()
                if exc.code not in (404, 405):
                    LOG.debug("no contexts from %s%s (%s)", base, path, exc)
                    return {}
            except (http.client.HTTPException, OSError, ValueError, TypeError, AttributeError) as exc:
                LOG.debug("no contexts from %s%s (%s)", base, path, exc)
                return {}
        return {}

    def _lmstudio_window(self, server, model, config):
        """The tokens one request may use on a loaded LM Studio instance. With
        parallel > 1 that is one slot's share, or the whole context with the
        Unified KV Cache on. LM Studio does not report which; the router's
        lmstudio_unified_kv setting says, so its inventory listing the whole
        context means unified. This is the one case that asks the router,
        briefly; without an answer the share counts, which always fits."""
        context, parallel = positive_int(config.get("context_length")), positive_int(config.get("parallel"))
        if not context or not parallel or parallel == 1:
            return context
        if not self._cached_models():
            try:
                self.inventory(timeout=2)
            except (http.client.HTTPException, OSError, ValueError, TypeError, AttributeError) as exc:
                LOG.debug("no router inventory for LM Studio's cache setting (%s)", exc)
        if any(m.get("server") == server and m.get("name") == model
               and m.get("served_context_length") == context for m in self._cached_models()):
            return context
        return context // parallel or None

    def _cached_models(self):
        """The models of an inventory fetched in the last
        CACHED_INVENTORY_SECONDS, or none."""
        with self._lock:
            data, age = self._inventory, time.monotonic() - self._inventory_time
        models = data.get("models") if isinstance(data, dict) and age < CACHED_INVENTORY_SECONDS else None
        return [m for m in models or [] if isinstance(m, dict)]

    def router_models(self):
        data = request_json(self.router_url + "/v1/models", self.router_key)
        return {m["id"] for m in data.get("data", [])
                if isinstance(m, dict) and isinstance(m.get("id"), str)}

    def record_success(self, body, entry):
        session = self.pin_key(body)
        if session:
            with self._lock:
                self._sessions[session] = (entry["server"], entry["name"], time.monotonic())
                if len(self._sessions) > 2048:
                    oldest = min(self._sessions, key=lambda k: self._sessions[k][2])
                    del self._sessions[oldest]

    def open_backend(self, entry, body):
        kind, base = server_parts(entry["server"])
        headers = {"Content-Type": "application/json", "Accept": "text/event-stream, application/json",
                   "Accept-Encoding": "identity"}
        key = self.backend_key(entry["server"])
        if key:
            headers["Authorization"] = "Bearer " + key
        payload = dict(body, model=entry["name"])
        return BACKEND.open(Request(base + "/v1/chat/completions",
                                    data=json.dumps(payload).encode(), headers=headers),
                            timeout=self.kindi_timeout() if kind == "kindi" else READ_TIMEOUT)

    def kindi_timeout(self):
        """The read timeout for Kindi: KINDI_READ_TIMEOUT, the router's budget
        when this CT was last reconfigured, or the router's current budget when
        that is lower. A higher one is not used, because this CT's callers
        (Hermes, OpenClaw, Honcho) were given limits that outlast
        KINDI_READ_TIMEOUT, and the dispatcher must give up first; it is
        logged once, with the fix. A direct target never waits for the router:
        it uses the last inventory while a background refresh runs at most
        once a minute."""
        with self._lock:
            now = time.monotonic()
            data = self._inventory
            fetch = now - self._kindi_budget_tried >= 60
            if fetch:
                self._kindi_budget_tried = now
        if fetch:
            threading.Thread(target=self._refresh_kindi_budget, daemon=True).start()
        live = data.get("kindi_read_timeout_seconds") if isinstance(data, dict) else None
        if isinstance(live, bool) or not isinstance(live, (int, float)) or live <= 0:
            return KINDI_READ_TIMEOUT
        if live > KINDI_READ_TIMEOUT and live != self._kindi_drift_logged:
            self._kindi_drift_logged = live
            LOG.warning("the router now allows Kindi %ss of silence, but this CT was configured for %ss; "
                        "run its provision-lxc.sh --reconfigure to raise its limits",
                        int(live), int(KINDI_READ_TIMEOUT))
        return max(READ_TIMEOUT, min(KINDI_READ_TIMEOUT, live))

    def _refresh_kindi_budget(self):
        """Refresh router state without holding up a direct model request."""
        try:
            self.inventory(timeout=2)
        except (OSError, ValueError, TypeError, AttributeError):
            pass


class Handler(BaseHTTPRequestHandler):
    # HTTP/1.1, so a relayed model response can be sent chunked: its final
    # zero-length chunk is written only when the backend finished cleanly. A
    # backend that breaks off leaves the client with an incomplete chunked
    # body, which its HTTP library reports as an error, never as a short but
    # complete answer.
    protocol_version = "HTTP/1.1"
    dispatcher = None

    def log_message(self, fmt, *args):
        LOG.info("%s %s", self.client_address[0], fmt % args)

    def json_response(self, status, payload, close=False, headers=None):
        data = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        for key, value in (headers or {}).items():
            self.send_header(key, value)
        if close:
            self.send_header("Connection", "close")
            self.close_connection = True
        self.end_headers()
        self.wfile.write(data)

    def error(self, status, message, *, kind="server_error", headers=None):
        # The request body may be unread, so the connection is not reused.
        self.json_response(status, {"error": {"message": message, "type": kind}},
                           close=True, headers=headers)

    def no_answer(self, prefix):
        """The response when no candidate answered. A Kindi request that got
        no reply may still be running there, so it is reported as 424 with
        x-should-retry: false: a retry would queue behind it, and an SDK
        retries a 5xx. The message avoids the words clients match as a
        timeout. While such a Kindi is still busy, its 503 is retryable,
        since nothing was sent to it. A failed connection stays a 502."""
        if self.uncertain_kindi_timeout:
            self.error(424, prefix + " No complete reply arrived within the read budget; the request "
                       "was not sent again, because Kindi may still be working on it.",
                       kind="upstream_no_reply", headers={"x-should-retry": "false"})
        elif self.kindi_busy_seen:
            self.error(503, prefix + " " + self.last_error, kind="kindi_busy",
                       headers={"Retry-After": "15"})
        else:
            self.error(502, prefix + " " + self.last_error)

    def direct_target(self):
        """(name, server, rest of the path) for /t/<name>/..., else None."""
        path = self.path.split("?", 1)[0]
        if not path.startswith("/t/"):
            return None
        name, _, rest = path[3:].partition("/")
        return name, self.dispatcher.targets.get(name), "/" + rest

    def do_GET(self):
        target = self.direct_target()
        if target:
            name, server, rest = target
            if server is None:
                self.error(404, f"Unknown direct target {name!r}; run provision-lxc.sh --reconfigure after adding a model server")
            elif rest != "/v1/models":
                self.error(404, "Unknown endpoint")
            else:
                try:
                    self.json_response(200, self.dispatcher.target_models(name))
                except (OSError, ValueError, TypeError, AttributeError) as exc:
                    self.error(502, f"Direct target {name} ({server}) did not list its models: {exc}")
            return
        if self.path == "/healthz":
            self.json_response(200, {"status": "ok"})
        elif self.path == "/v1/models":
            try:
                self.json_response(200, self.dispatcher.model_list())
            except (URLError, ValueError) as exc:
                self.error(503, "Router inventory unavailable: " + str(exc))
        else:
            self.error(404, "Unknown endpoint")

    def read_chat_body(self):
        """The chat request body, or None after an error response was sent."""
        try:
            length = int(self.headers.get("Content-Length", "0"))
            if length < 1 or length > MAX_BODY:
                self.error(413, "Invalid request size")
                return None
            body = json.loads(self.rfile.read(length))
        except ValueError:
            self.error(400, "Expected a chat completion request")
            return None
        if not isinstance(body, dict) or not isinstance(body.get("messages"), list):
            self.error(400, "Expected a chat completion request")
            return None
        return body

    def direct_chat(self, name, server):
        """A chat request for one direct target: that server only, no router."""
        if server is None:
            self.error(404, f"Unknown direct target {name!r}; run provision-lxc.sh --reconfigure after adding a model server")
            return
        body = self.read_chat_body()
        if body is None:
            return
        model = body.get("model")
        if not isinstance(model, str) or not model:
            self.error(400, f"Name one of {name}'s models (GET /t/{name}/v1/models)")
            return
        self.last_error = ""
        if not self.relay(body, Candidates([{"server": server, "name": model}]), set(), final=True):
            self.no_answer(f"Direct target {name} did not answer.")

    def do_POST(self):
        self.slot = Slot(self.dispatcher)
        try:
            self.answer_post()
        finally:
            self.slot.release()

    def answer_post(self):
        self.uncertain_kindi_timeout = False
        self.kindi_busy_seen = False
        target = self.direct_target()
        if target:
            name, server, rest = target
            if rest == "/v1/chat/completions":
                self.direct_chat(name, server)
            else:
                self.error(404, "Unknown endpoint")
            return
        if self.path != "/v1/chat/completions":
            self.error(404, "Unknown endpoint")
            return
        body = self.read_chat_body()
        if body is None:
            return
        self.slot.alias = str(body.get("model") or "auto")
        try:
            candidates = self.dispatcher.candidates(body)
        except (ValueError, TypeError, URLError) as exc:
            self.error(503, "Could not choose a model: " + str(exc))
            return
        if not candidates:
            tools = "tool support and " if self.dispatcher.requires_tools else ""
            self.error(503, f"No available chat model with {tools}at least "
                       f"{self.dispatcher.min_context} tokens of context")
            return
        self.last_error = ""
        tried = set()
        # A pinned task tries its model's replicas first. If none answers,
        # the router ranks afresh and the task moves to the best healthy model.
        if self.relay(body, candidates, tried, final=not candidates.pinned):
            return
        if candidates.pinned:
            try:
                fresh = self.dispatcher.candidates(body, unpinned=True)
                rest = Candidates(m for m in fresh if (m["server"], m["name"]) not in tried)
                rest.reservation, rest.stopgap = fresh.reservation, fresh.stopgap
            except (ValueError, TypeError, URLError) as exc:
                rest = []
                self.last_error += f"; could not rank a fallback: {exc}"
            if rest and self.relay(body, rest, tried, final=True):
                return
        self.no_answer("No model server answered directly.")

    def relay(self, body, candidates, tried, final):
        """Try candidates in order; True once a response was sent. With final
        false, a retryable HTTP error from the last candidate is not passed
        on, because the caller has more to try."""
        for index, entry in enumerate(candidates):
            last = final and index == len(candidates) - 1
            tried.add((entry["server"], entry["name"]))
            is_kindi = server_parts(entry["server"])[0] == "kindi"
            if is_kindi and self.dispatcher.kindi_busy(entry["server"]):
                self.last_error = (f"{entry['name']} at {entry['server']} is still busy after an earlier "
                                   "request got no reply; nothing was sent to it")
                self.kindi_busy_seen = True
                continue
            self.slot.move(entry, getattr(candidates, "reservation", None))
            try:
                upstream = self.dispatcher.open_backend(entry, body)
            except HTTPError as exc:
                self.last_error = f"{entry['name']} at {entry['server']}: HTTP {exc.code}"
                data = exc.read()
                exc.close()
                if exc.code == 400 and body.get("tools") and TOOL_REJECTION.search(data):
                    entry["tools"] = False
                    if not last:
                        continue
                if exc.code in (404, 429, 500, 502, 503, 504) and not last:
                    continue
                if self.uncertain_kindi_timeout and (exc.code in (408, 409, 429) or
                                                     500 <= exc.code < 600):
                    # A retryable last-candidate error must not hide an
                    # earlier Kindi POST that may still be running.
                    continue
                self.send_response(exc.code)
                self.send_header("Content-Type", exc.headers.get("Content-Type", "application/json"))
                if exc.headers.get("Content-Encoding"):
                    self.send_header("Content-Encoding", exc.headers["Content-Encoding"])
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)
                return True
            except ValueError as exc:
                self.last_error = f"{entry['name']} at {entry['server']}: {exc}"
                continue
            except OSError as exc:
                # Refused, timed out, reset, DNS failure: the server is
                # unreachable from this CT (URLError and TimeoutError are
                # OSErrors; HTTPError, an answer, was handled above).
                self.last_error = f"{entry['name']} at {entry['server']}: {exc}"
                if is_kindi and uncertain_kindi_timeout(exc):
                    self.uncertain_kindi_timeout = True
                    LOG.warning("Kindi %s sent no reply (%s); not sending it again", entry["server"], exc)
                    self.dispatcher.mark_kindi_draining(entry["server"])
                    continue
                LOG.warning("model server %s is unreachable (%s); skipping it for %ss",
                            entry["server"], exc, SKIP_SECONDS)
                self.dispatcher.mark_failed(entry["server"])
                continue
            LOG.info("direct dispatch %s -> %s", entry["name"], entry["server"])
            with upstream:
                first_chunk = None
                if is_kindi:
                    # Kindi may send HTTP headers before it has produced a
                    # token. Buffer a non-streaming reply completely before
                    # committing our status; for an SSE reply wait for its
                    # first chunk. A silent backend can then be reported as
                    # unanswered, and a dropped one can fail over.
                    try:
                        first_chunk = (upstream.read1(65536) if body.get("stream") is True
                                       else upstream.read())
                    except TimeoutError as exc:
                        self.last_error = f"{entry['name']} at {entry['server']}: {exc}"
                        self.uncertain_kindi_timeout = True
                        LOG.warning("Kindi %s sent headers but no reply (%s); not sending it again",
                                    entry["server"], exc)
                        self.dispatcher.mark_kindi_draining(entry["server"])
                        continue
                    except (http.client.HTTPException, OSError) as exc:
                        self.last_error = f"{entry['name']} at {entry['server']}: {exc!r}"
                        LOG.warning("model server %s dropped its response (%r); skipping it for %ss",
                                    entry["server"], exc, SKIP_SECONDS)
                        self.dispatcher.mark_failed(entry["server"])
                        continue
                self.dispatcher.mark_ok(entry["server"])
                if self.stream(upstream, entry, body, first_chunk=first_chunk) and \
                        (entry["server"], entry["name"]) not in getattr(candidates, "stopgap", ()):
                    self.dispatcher.record_success(body, entry)
            return True
        return False

    def stream(self, upstream, entry, body, first_chunk=None):
        """Relay a backend response as chunked HTTP/1.1. True if the backend
        finished cleanly and the client received the whole response."""
        streaming = body.get("stream") is True
        # A body with Content-Length or chunked encoding has an HTTP-level end,
        # checked below. A body that ends only when the backend closes the
        # connection (HTTP/1.0 style) has none, so its content must show that
        # it is complete: an SSE stream needs its [DONE] event, a chat
        # completion must be a whole JSON object.
        unframed = upstream.length is None and not upstream.chunked
        done = _SSEDone() if streaming and unframed else None
        json_body = bytearray() if unframed and not streaming else None
        self.send_response(upstream.status)
        self.send_header("Content-Type", upstream.headers.get("Content-Type", "application/json"))
        if upstream.headers.get("Content-Encoding"):
            self.send_header("Content-Encoding", upstream.headers["Content-Encoding"])
        self.send_header("X-Hermes-Direct-Model", entry["name"])
        self.send_header("X-Hermes-Direct-Server", entry["server"])
        self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()
        while True:
            if first_chunk is not None:
                chunk, first_chunk = first_chunk, None
            else:
                try:
                    chunk = upstream.read1(65536)
                except (http.client.HTTPException, OSError) as exc:
                    LOG.warning("model server %s dropped its response (%s); skipping it for %ss",
                                entry["server"], exc, SKIP_SECONDS)
                    if (server_parts(entry["server"])[0] == "kindi" and
                            isinstance(exc, TimeoutError)):
                        self.dispatcher.mark_kindi_draining(entry["server"])
                    break
            if not chunk:
                # read1() returns EOF quietly for a body shorter than its
                # Content-Length; the length left says so.
                if upstream.length:
                    LOG.warning("model server %s ended its response early; skipping it for %ss",
                                entry["server"], SKIP_SECONDS)
                    break
                if done is not None and not done.finish():
                    LOG.warning("model server %s ended its stream without [DONE]; skipping it for %ss",
                                entry["server"], SKIP_SECONDS)
                    break
                if json_body is not None:
                    try:
                        complete = json.loads(json_body)
                        if not isinstance(complete, dict):
                            raise ValueError("chat response is not a JSON object")
                    except (ValueError, UnicodeDecodeError) as exc:
                        LOG.warning("model server %s ended with incomplete JSON (%s); skipping it for %ss",
                                    entry["server"], exc, SKIP_SECONDS)
                        break
                # Over for the server before the client hears of it, so its
                # next request does not count this one.
                self.slot.release()
                try:
                    self.wfile.write(b"0\r\n\r\n")
                    self.wfile.flush()
                except OSError:
                    self.close_connection = True
                    return False
                return True
            if done is not None:
                done.feed(chunk)
            if json_body is not None:
                json_body.extend(chunk)
            try:
                self.wfile.write(b"%x\r\n%s\r\n" % (len(chunk), chunk))
                self.wfile.flush()
            except OSError:
                # The client went away; the backend is not at fault.
                self.close_connection = True
                return False
        # The backend broke off: skip it, and close without the final chunk.
        self.dispatcher.mark_failed(entry["server"])
        self.close_connection = True
        return False


# A client closing an idle keep-alive connection is routine: Hermes's HTTP
# pool does it with a reset while the server waits for the next request line.
CLIENT_GONE = (ConnectionResetError, BrokenPipeError, ConnectionAbortedError)


class DispatchServer(ThreadingHTTPServer):
    def handle_error(self, request, client_address):
        """Log a dropped client connection in one line; other errors keep the
        standard traceback."""
        exc = sys.exc_info()[1]
        if isinstance(exc, CLIENT_GONE):
            LOG.debug("client %s closed the connection (%s)", client_address[0], type(exc).__name__)
            return
        super().handle_error(request, client_address)


def main():
    home = os.environ.get("HERMES_HOME", "/home/hermes/.hermes")
    # The OpenClaw target (targets/openclaw) runs this same dispatcher with its
    # own files: DIRECT_ETC (settings, backend-keys, targets), DIRECT_SECRETS_FILE
    # (holds ROUTER_API_KEY) and DIRECT_CONTEXT_SETTING (the settings key with
    # the context floor). Unset, they are Hermes's.
    etc = os.environ.get("DIRECT_ETC") or os.environ.get("HERMES_ETC", "/etc/hermes-target")
    secrets_file = os.environ.get("DIRECT_SECRETS_FILE") or home + "/.env"
    context_setting = os.environ.get("DIRECT_CONTEXT_SETTING") or "HERMES_CONTEXT_LENGTH"
    settings = read_env(etc + "/settings")
    secrets = read_env(secrets_file)
    keys = read_env(etc + "/backend-keys")
    router_url = settings.get("ROUTER_URL", "")
    if not router_url:
        raise SystemExit(f"ROUTER_URL missing from {etc}/settings")
    value = settings.get(context_setting) or "0"
    assumed = None
    try:
        if value == "auto":
            min_context = int(os.environ.get("DIRECT_AUTO_MIN_CONTEXT") or AUTO_MIN_CONTEXT)
            assumed = AUTO_ASSUMED_CONTEXT
        else:
            min_context = int(value)
    except ValueError:
        raise SystemExit(f"{context_setting} in {etc}/settings is not a number or auto") from None
    Handler.dispatcher = Dispatcher(router_url, secrets.get("ROUTER_API_KEY", ""), keys, min_context,
                                    load_targets(etc + "/targets"), assumed)
    port = int(os.environ.get("HERMES_DIRECT_PORT", "8765"))
    logging.basicConfig(level=logging.INFO)
    DispatchServer(("127.0.0.1", port), Handler).serve_forever()


if __name__ == "__main__":
    main()
