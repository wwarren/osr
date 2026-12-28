#!/usr/bin/env python3
"""An OpenAI-compatible chat endpoint in front of Pithagoras's own HTTP API.

Pithagoras has no /v1/chat/completions; its portal speaks sessions, prompts and
one event stream per session, behind a password login. This proxy lets Open
WebUI use Pithagoras like Hermes and OpenClaw: it lists one model
(PITHAGORAS_API_MODEL, "pithagoras") and turns each chat request into one prompt
in a Pithagoras session.

Conversations. Open WebUI sends the whole history with every request and no
chat ID. The proxy keys each Pithagoras session by a hash of the conversation
so far (user and assistant turns, normalised). A request whose history is the
last state the proxy left a session in continues that session with its new
user message; any other request (a new chat, a regenerated or edited reply,
a chat that was started elsewhere) gets a new session, given the earlier
turns as context. Sessions work in the agent's home, keep Pithagoras's own
history, tools and memory files, and appear in its web UI too.

A turn: open the session's event stream after its last stored event, wait until
it has caught up, POST the prompt, and stream assistant text deltas as content
(message_end fills anything missed), reasoning and tool activity as
reasoning_content, until the portal reports the session idle or failed. pi's
agent_end is not the end: a retry, a compaction or a queued message follows it.
Confirmations (the portal's prompt-injection guard asks for one before a risky
step) are answered by PITHAGORAS_API_PERMISSIONS: reject or allow; questions are
cancelled, since a chat client cannot answer them and the portal waits for ever.
A client that goes away stops the turn.

Login. The portal takes its password for a cookie and refuses an address after
ten failed logins in 15 minutes, so the cookie is kept, and after a refused
login none is tried for two minutes.

Configuration (environment): PITHAGORAS_PASSWORD (the portal's),
PITHAGORAS_API_KEY (the bearer key clients must send), PITHAGORAS_PORT=4100,
PITHAGORAS_API_PORT=4101, PITHAGORAS_API_BIND=0.0.0.0,
PITHAGORAS_API_MODEL=pithagoras, PITHAGORAS_API_PERMISSIONS=reject,
PITHAGORAS_API_TURN_TIMEOUT=3600, PITHAGORAS_API_ACTIVITY=true,
PITHAGORAS_API_STATE=/var/lib/pithagoras-api/sessions.json,
PITHAGORAS_API_MAX_TURNS=4. Standard library only.
"""
import hashlib
import hmac
import http.client
import http.server
import json
import logging
import os
import queue
import re
import socket
import sys
import tempfile
import threading
import time
import urllib.parse
import uuid

LOG = logging.getLogger("pithagoras-api")

KEEPALIVE_SECONDS = 2
EVENT_READ_TIMEOUT_SECONDS = 60   # the portal pings every 25 seconds
CATCH_UP_SECONDS = 30
PROMPT_TIMEOUT_SECONDS = 180   # the first prompt of a session starts pi and its MCP servers
SETTLE_SECONDS = 10
LOGIN_RETRY_SECONDS = 120
NEWEST = 2 ** 53 - 1
DIALOGS = ("confirm", "select", "input", "editor", "questions")
STATE_LIMIT = 5000


class Config:
    def __init__(self, env=None):
        env = os.environ if env is None else env
        self.password = env.get("PITHAGORAS_PASSWORD", "")
        self.api_key = env.get("PITHAGORAS_API_KEY", "")
        self.upstream_host = env.get("PITHAGORAS_HOST", "127.0.0.1")
        self.upstream_port = int(env.get("PITHAGORAS_PORT", "4100"))
        self.bind = env.get("PITHAGORAS_API_BIND", "0.0.0.0")
        self.port = int(env.get("PITHAGORAS_API_PORT", "4101"))
        self.model = env.get("PITHAGORAS_API_MODEL", "pithagoras")
        self.permissions = env.get("PITHAGORAS_API_PERMISSIONS", "reject")
        self.turn_timeout = float(env.get("PITHAGORAS_API_TURN_TIMEOUT", "3600"))
        self.activity = env.get("PITHAGORAS_API_ACTIVITY", "true") == "true"
        self.state = env.get("PITHAGORAS_API_STATE", "/var/lib/pithagoras-api/sessions.json")
        self.max_turns = int(env.get("PITHAGORAS_API_MAX_TURNS", "4"))
        if not self.password or not self.api_key:
            raise SystemExit("PITHAGORAS_PASSWORD and PITHAGORAS_API_KEY must be set")
        if self.permissions not in ("allow", "reject"):
            raise SystemExit("PITHAGORAS_API_PERMISSIONS must be allow or reject")


class UpstreamError(Exception):
    def __init__(self, status, message):
        super().__init__(message)
        self.status = status


class TurnError(Exception):
    """The session's run failed or was stopped."""


class ClientGone(Exception):
    """The chat client closed its connection."""


# --- conversations -----------------------------------------------------------------

_DETAILS = re.compile(r"<details\b[^>]*>.*?</details>", re.S | re.I)
_THINK = re.compile(r"<think>.*?</think>", re.S | re.I)


def content_text(content):
    """The text of an OpenAI message content: a string, or a list of parts
    (only text parts count; images are not passed on)."""
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return "\n".join(p.get("text", "") for p in content
                         if isinstance(p, dict) and p.get("type") in ("text", "input_text")
                         and isinstance(p.get("text"), str))
    return ""


def normalise(text):
    """What Open WebUI sends back of a reply: without reasoning blocks it adds,
    and with white space collapsed, so a round trip keeps the same key."""
    text = _THINK.sub("", _DETAILS.sub("", text or ""))
    return " ".join(text.split())


def conversation_key(turns):
    """A stable key for a list of (role, text) user/assistant turns."""
    digest = hashlib.sha256()
    for role, text in turns:
        digest.update(role.encode() + b"\0" + normalise(text).encode() + b"\0\0")
    return digest.hexdigest()


def split_messages(messages):
    """(system text, earlier user/assistant turns, the last user message)."""
    if not isinstance(messages, list) or not messages:
        raise ValueError("messages must be a non-empty list")
    last = None
    for index in range(len(messages) - 1, -1, -1):
        item = messages[index]
        if isinstance(item, dict) and item.get("role") == "user":
            last = index
            break
    if last is None:
        raise ValueError("the conversation has no user message")
    if any(isinstance(m, dict) and m.get("role") in ("user", "assistant") for m in messages[last + 1:]):
        raise ValueError("the last turn must be a user message")
    system, prior = [], []
    for item in messages[:last]:
        if not isinstance(item, dict):
            continue
        role, text = item.get("role"), content_text(item.get("content"))
        if role in ("system", "developer"):
            if text.strip():
                system.append(text.strip())
        elif role in ("user", "assistant") and text.strip():
            prior.append((role, text))
    for item in messages[last + 1:]:
        if isinstance(item, dict) and item.get("role") in ("system", "developer"):
            system.append(content_text(item.get("content")).strip())
    user = content_text(messages[last].get("content")).strip()
    if not user:
        raise ValueError("the last user message has no text")
    return "\n\n".join(s for s in system if s), prior, user


def first_prompt(system, prior, user):
    """The prompt that opens a new session: the client's instructions and the
    earlier turns as context, then the message itself."""
    if not system and not prior:
        return user
    parts = []
    if system:
        parts.append("Instructions from the chat client:\n" + system)
    if prior:
        lines = [f"{'User' if role == 'user' else 'Assistant'}: {text.strip()}" for role, text in prior]
        parts.append("Earlier in this conversation (continued from the chat client):\n\n" + "\n\n".join(lines))
    parts.append("Current message:\n" + user)
    return "\n\n".join(parts)


class Store:
    """Which Pithagoras session a conversation state belongs to, kept on disk.
    keys: conversation key -> session; heads: session -> its latest key."""

    def __init__(self, path):
        self.path = path
        self.lock = threading.Lock()
        self.keys, self.heads = {}, {}
        try:
            with open(path, encoding="utf-8") as f:
                data = json.load(f)
            self.keys = {k: v for k, v in (data.get("keys") or {}).items() if isinstance(v, dict)}
            self.heads = {k: v for k, v in (data.get("heads") or {}).items() if isinstance(v, str)}
        except (OSError, ValueError, AttributeError):
            pass

    def lookup(self, key):
        """The session whose latest state is KEY, or None (unknown, or the
        session has moved on since: a regenerated or edited reply)."""
        with self.lock:
            entry = self.keys.get(key)
            session = entry.get("session") if entry else None
            if session and self.heads.get(session) == key:
                return session
            return None

    def advance(self, session, key):
        with self.lock:
            self.keys[key] = {"session": session, "at": time.time()}
            self.heads[session] = key
            if len(self.keys) > STATE_LIMIT:
                for old, _ in sorted(self.keys.items(), key=lambda kv: kv[1].get("at", 0))[:len(self.keys) - STATE_LIMIT]:
                    self.keys.pop(old, None)
                live = {v["session"] for v in self.keys.values()}
                self.heads = {s: k for s, k in self.heads.items() if s in live}
            self._save()

    def forget(self, session):
        with self.lock:
            self.heads.pop(session, None)
            self.keys = {k: v for k, v in self.keys.items() if v.get("session") != session}
            self._save()

    def _save(self):
        directory = os.path.dirname(self.path) or "."
        try:
            fd, temporary = tempfile.mkstemp(prefix=".sessions-", dir=directory)
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                json.dump({"keys": self.keys, "heads": self.heads}, f)
            os.replace(temporary, self.path)
        except OSError as exc:
            LOG.warning("could not save %s: %s", self.path, exc)


# --- Pithagoras's portal ---------------------------------------------------------------

def session_path(session, rest=""):
    return f"/api/sessions/{urllib.parse.quote(session, safe='')}{rest}"


class Upstream:
    def __init__(self, config):
        self.config = config
        self.lock = threading.Lock()
        self.cookie = None
        self.refused = None   # (when, message) of the last refused login

    def connect(self, timeout):
        return http.client.HTTPConnection(self.config.upstream_host, self.config.upstream_port, timeout=timeout)

    def send(self, method, path, body, timeout, cookie):
        """(status, parsed body, headers) of one request."""
        conn = self.connect(timeout)
        try:
            data = json.dumps(body).encode() if body is not None else b""
            headers = {"Accept": "application/json", "Content-Length": str(len(data))}
            if body is not None:
                headers["Content-Type"] = "application/json"
            if cookie:
                headers["Cookie"] = cookie
            conn.request(method, path, body=data, headers=headers)
            response = conn.getresponse()
            raw = response.read()
            try:
                value = json.loads(raw) if raw else None
            except ValueError:
                value = None
            return response.status, value, response.headers
        except (OSError, http.client.HTTPException) as exc:
            raise UpstreamError(502, f"Pithagoras is unreachable: {exc}") from exc
        finally:
            conn.close()

    def login(self, stale=None):
        """The login cookie; a new one when there is none, or it is STALE."""
        with self.lock:
            if self.cookie and self.cookie != stale:
                return self.cookie
            if self.refused and time.monotonic() - self.refused[0] < LOGIN_RETRY_SECONDS:
                raise UpstreamError(502, self.refused[1])
            self.cookie = None
            status, value, headers = self.send("POST", "/api/auth/login", {"password": self.config.password}, 30, None)
            cookies = [c.split(";", 1)[0] for c in headers.get_all("Set-Cookie") or []]
            if status != 200 or not cookies:
                detail = value.get("error") if isinstance(value, dict) else None
                message = f"Pithagoras refused the login (HTTP {status}{': ' + str(detail) if detail else ''})"
                if status in (401, 403):
                    message += "; was its password changed? Rerun the target's --reconfigure with the new one"
                if status < 500:
                    self.refused = (time.monotonic(), message)
                raise UpstreamError(502, message)
            self.refused = None
            self.cookie = "; ".join(cookies)
            return self.cookie

    def request(self, method, path, body=None, timeout=30):
        cookie = self.login()
        status, value, _ = self.send(method, path, body, timeout, cookie)
        if status == 401:   # an expired login, or the portal's secret changed
            status, value, _ = self.send(method, path, body, timeout, self.login(stale=cookie))
        if status >= 400:
            message = value.get("error") if isinstance(value, dict) else None
            raise UpstreamError(status, str(message or f"{method} {path}: HTTP {status}"))
        return value

    def last_seq(self, session):
        """The session's newest stored event (0: none)."""
        value = self.request("GET", session_path(session, f"/events/before?before={NEWEST}&limit=1")) or {}
        return max([e.get("seq") or 0 for e in value.get("events") or [] if isinstance(e, dict)], default=0)

    def events(self, session, since):
        """An open event stream of SESSION after SINCE: (connection, response)."""
        cookie = self.login()
        for attempt in (1, 2):
            conn = self.connect(EVENT_READ_TIMEOUT_SECONDS)
            try:
                conn.request("GET", session_path(session, f"/events?since={since}"),
                             headers={"Cookie": cookie, "Accept": "text/event-stream"})
                response = conn.getresponse()
            except (OSError, http.client.HTTPException) as exc:
                conn.close()
                raise UpstreamError(502, f"Pithagoras is unreachable: {exc}") from exc
            if response.status == 200:
                return conn, response
            conn.close()
            if response.status != 401 or attempt == 2:
                raise UpstreamError(502, f"Pithagoras's event stream answered HTTP {response.status}")
            cookie = self.login(stale=cookie)

    def abort(self, session):
        try:
            self.request("POST", session_path(session, "/abort"), {}, timeout=15)
        except UpstreamError as exc:
            LOG.warning("could not stop %s: %s", session, exc)


def read_events(response, sink, stop):
    """Parse the SSE stream onto SINK until it ends or STOP is set: (type,
    payload) of the session's events, and ("caught-up", {}) once everything
    stored before has been sent. Other named events are the web page's. A
    failure is put on SINK as an exception."""
    name, data = "", []
    try:
        while not stop.is_set():
            line = response.readline()
            if not line:
                raise UpstreamError(502, "Pithagoras's event stream ended")
            line = line.decode("utf-8", "replace").rstrip("\r\n")
            if line.startswith("event:"):
                name = line[6:].strip()
            elif line.startswith("data:"):
                data.append(line[5:].lstrip(" "))
            elif not line:
                if name == "caught-up":
                    sink.put(("caught-up", {}))
                elif data and not name:
                    try:
                        event = json.loads("\n".join(data))
                    except ValueError:
                        event = None
                    if isinstance(event, dict):
                        payload = event.get("payload")
                        sink.put((event.get("type"), payload if isinstance(payload, dict) else {}))
                name, data = "", []
    except Exception as exc:  # noqa: BLE001 - every failure ends the turn
        if not stop.is_set():
            sink.put(exc if isinstance(exc, UpstreamError) else UpstreamError(502, f"event stream: {exc}"))


class Turn:
    """One prompt in one session, from sending it to the session being idle."""

    def __init__(self, config, upstream, session, emit, tick, streaming=True):
        self.config, self.upstream, self.session = config, upstream, session
        self.emit, self.tick, self.streaming = emit, tick, streaming
        self.message = 0   # counts assistant messages; a tool call starts a new one
        self.parts = {}
        self.final = {}   # each text part's whole text, in order (message_end wins)
        self.last_part = None
        self.content = []
        self.answered = set()
        self.started = False
        self.failure = None   # the last model error; a retry that works clears it
        self.settled_at = None

    def answer(self, dialog, body, what):
        if not dialog or dialog in self.answered:
            return
        self.answered.add(dialog)
        LOG.info("%s in %s", what, self.session)
        if self.config.activity:
            self.note(f"[{what}]")
        try:
            self.upstream.request("POST", session_path(self.session, "/ui-response"), {"id": dialog, **body})
        except UpstreamError as exc:
            LOG.warning("dialog answer failed: %s", exc)

    def answer_dialog(self, request):
        method = request.get("method")
        if method not in DIALOGS:
            return   # a notification, a status line or a widget
        title = " ".join(str(request.get("title") or "").split())[:200]
        if method == "confirm":
            allow = self.config.permissions == "allow"
            self.answer(request.get("id"), {"value": True} if allow else {"cancelled": True},
                        f"confirmation {'allowed' if allow else 'rejected'}: {title}")
        else:
            self.answer(request.get("id"), {"cancelled": True}, f"question cancelled: {title or method}")

    def note(self, text):
        self.emit("reasoning", "\n" + text + "\n")

    def text(self, key, value, full=False):
        previous = self.parts.get(key, "")
        self.final[key] = value if full else self.final.get(key, "") + value
        if full:
            if not value.startswith(previous) or value == previous:
                return
            delta = value[len(previous):]
        else:
            delta = value
        if not delta:
            return
        if key != self.last_part and self.content:
            self.emit("content", "\n\n")
            self.content.append("\n\n")
        self.last_part = key
        self.parts[key] = previous + delta
        self.content.append(delta)
        self.emit("content", delta)

    def reply(self):
        """The reply: what was streamed (the client keeps exactly that), or
        for a whole response each text part as pi stored it."""
        if self.streaming:
            return "".join(self.content)
        return "\n\n".join(t for t in self.final.values() if t)

    def send(self, text, sink):
        """POST the prompt; the answer goes on SINK, so that the stream is read
        and the client kept alive while pi starts."""
        try:
            sink.put(("sent", self.upstream.request("POST", session_path(self.session, "/prompt"),
                                                    {"message": text}, timeout=PROMPT_TIMEOUT_SECONDS) or {}))
        except Exception as exc:  # noqa: BLE001 - told to the turn
            sink.put(exc if isinstance(exc, UpstreamError) else UpstreamError(502, f"prompt: {exc}"))

    def run(self, text):
        """Send TEXT and stream the reply; returns the reply."""
        conn, response = self.upstream.events(self.session, self.upstream.last_seq(self.session))
        sink, stop = queue.Queue(), threading.Event()
        threading.Thread(target=read_events, args=(response, sink, stop), daemon=True).start()
        prompted = done = False
        now = time.monotonic()
        deadline, last_out = now + self.config.turn_timeout, now
        catch_up = now + CATCH_UP_SECONDS
        try:
            while True:
                now = time.monotonic()
                if now > deadline:
                    raise TurnError(f"the turn took longer than {int(self.config.turn_timeout)} seconds")
                if not prompted and now > catch_up:
                    raise UpstreamError(502, "Pithagoras's event stream did not catch up")
                if self.settled_at and now - self.settled_at > SETTLE_SECONDS:
                    done = True
                    return self.finish()
                try:
                    event = sink.get(timeout=0.5)
                except queue.Empty:
                    if now - last_out >= KEEPALIVE_SECONDS:
                        self.tick()
                        last_out = now
                    continue
                if isinstance(event, Exception):
                    raise event
                kind, payload = event
                if not prompted:
                    # Sent only once the stream is live, so nothing of the turn is
                    # missed and nothing of an earlier one is taken for it.
                    if kind == "caught-up":
                        prompted = True
                        threading.Thread(target=self.send, args=(text, sink), daemon=True).start()
                    continue
                last_out = now
                if self.handle(kind, payload):
                    done = True
                    return self.finish()
        finally:
            stop.set()
            try:
                if conn.sock:
                    conn.sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            conn.close()
            if prompted and not done:
                self.upstream.abort(self.session)

    def finish(self):
        if self.failure:
            raise TurnError(self.failure)
        return self.reply()

    def handle(self, kind, payload):
        """Apply one event of this turn; True when the turn is over."""
        if kind == "sent":
            if payload.get("failed"):
                raise TurnError(str(payload["failed"]))
            if payload.get("unsent"):
                raise TurnError("the message was not sent: the session was stopped")
            self.started = True
        elif kind == "agent_start":
            self.started, self.settled_at = True, None
        elif kind == "message_update":
            inner = payload.get("assistantMessageEvent") or {}
            delta = inner.get("delta")
            if not isinstance(delta, str) or not delta:
                return False
            if inner.get("type") == "text_delta":
                self.text((self.message, inner.get("contentIndex") or 0), delta)
            elif inner.get("type") == "thinking_delta":
                self.emit("reasoning", delta)
        elif kind == "message_end":
            self.message_end(payload.get("message") or {})
        elif kind == "tool_execution_start" and self.config.activity:
            self.note(f"[tool: {payload.get('toolName') or 'tool'}]")
        elif kind == "tool_execution_end" and self.config.activity and payload.get("isError"):
            self.note(f"[tool failed: {payload.get('toolName') or 'tool'}]")
        elif kind == "extension_ui_request":
            self.answer_dialog(payload)
        elif kind == "portal_question":
            self.answer_dialog({**payload, "method": "questions"})
        elif kind == "portal_notice":
            self.notice(payload)
        elif kind == "agent_settled":
            self.settled_at = time.monotonic()   # the portal's own "idle" follows
        elif kind == "portal_status":
            return self.status(payload)
        return False

    def message_end(self, message):
        if message.get("role") != "assistant":
            return
        number, self.message = self.message, self.message + 1
        if message.get("stopReason") == "error":
            # pi retries some failures. What the failed try said is not part of a
            # whole reply; a streaming client has it already.
            self.failure = str(message.get("errorMessage") or "the model server failed")
            for key in [k for k in self.final if k[0] == number]:
                del self.final[key]
            return
        self.failure = None
        content = message.get("content")
        if isinstance(content, str):
            content = [{"type": "text", "text": content}]
        for index, part in enumerate(content or []):
            if isinstance(part, dict) and part.get("type") == "text" and isinstance(part.get("text"), str):
                self.text((number, index), part["text"], full=True)

    def notice(self, payload):
        """The portal's own words in the chat: a slash command's output, or the
        failure of a model that pi gave up on. An extension's news is not ours."""
        text = payload.get("text")
        if payload.get("from") == "extension" or not isinstance(text, str) or not text.strip():
            return
        if payload.get("error"):
            self.failure = text.strip()
        else:
            self.text(("notice", len(self.final)), text.strip(), full=True)

    def status(self, payload):
        status = payload.get("status")
        if status == "running":
            self.started, self.settled_at = True, None
        elif status == "error":
            raise TurnError(str(payload.get("error") or self.failure or "the run failed"))
        elif status == "interrupted" or (status == "idle" and payload.get("aborted")):
            raise TurnError("the run was stopped in Pithagoras")
        elif status == "idle" and self.started:
            return True
        return False


# --- the OpenAI side ----------------------------------------------------------------

class Proxy:
    def __init__(self, config):
        self.config = config
        self.upstream = Upstream(config)
        self.store = Store(config.state)
        self.turns = threading.BoundedSemaphore(config.max_turns)
        self.session_locks = {}
        self.locks_guard = threading.Lock()

    def session_lock(self, session):
        with self.locks_guard:
            return self.session_locks.setdefault(session, threading.Lock())

    def session_for(self, system, prior, user):
        """(session, prompt text, new?) for this request."""
        session = self.store.lookup(conversation_key(prior)) if prior else None
        if session:
            try:
                found = self.upstream.request("GET", session_path(session)) or {}
            except UpstreamError as exc:
                if exc.status != 404:
                    raise
                self.store.forget(session)
            else:
                if found.get("status") == "running":
                    raise UpstreamError(409, "this conversation's Pithagoras session is busy (its web UI shows with what)")
                return session, user, False
        title = "Open WebUI: " + " ".join(user.split())[:60]
        session = (self.upstream.request("POST", "/api/sessions", {"title": title}) or {}).get("id")
        if not session:
            raise UpstreamError(502, "Pithagoras did not create a session")
        return session, first_prompt(system, prior, user), True

    def complete(self, body, emit, tick, streaming=True):
        """Run one chat request; returns the reply content."""
        system, prior, user = split_messages(body.get("messages"))
        if not self.turns.acquire(blocking=False):
            raise UpstreamError(429, f"Pithagoras is already running {self.config.max_turns} chat turns; try again shortly")
        try:
            session, text, new = self.session_for(system, prior, user)
            lock = self.session_lock(session)
            if not lock.acquire(timeout=5):
                raise UpstreamError(409, "this conversation's Pithagoras session is busy with another request")
            try:
                LOG.info("%s session %s", "new" if new else "continuing", session)
                content = Turn(self.config, self.upstream, session, emit, tick, streaming).run(text)
            finally:
                lock.release()
            self.store.advance(session, conversation_key(prior + [("user", user), ("assistant", content)]))
            return content
        finally:
            self.turns.release()


def make_handler(proxy):
    config = proxy.config

    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        server_version = "pithagoras-api"

        def log_message(self, fmt, *args):
            LOG.debug("%s " + fmt, self.address_string(), *args)

        def send_json(self, status, value):
            payload = json.dumps(value).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)

        def error(self, status, message, kind="invalid_request_error"):
            self.send_json(status, {"error": {"message": message, "type": kind}})

        def authorised(self):
            header = self.headers.get("Authorization", "")
            given = header[7:] if header.lower().startswith("bearer ") else ""
            if given and hmac.compare_digest(given.encode(), config.api_key.encode()):
                return True
            self.error(401, "Invalid or missing API key", "authentication_error")
            return False

        def do_GET(self):
            path = self.path.split("?", 1)[0].rstrip("/")
            if path == "/healthz":
                try:
                    proxy.upstream.request("GET", "/api/settings", timeout=10)
                    self.send_json(200, {"ok": True})
                except UpstreamError as exc:
                    self.send_json(503, {"ok": False, "error": str(exc)})
                return
            if not self.authorised():
                return
            if path in ("/v1/models", "/models"):
                self.send_json(200, {"object": "list", "data": [
                    {"id": config.model, "object": "model", "created": 0, "owned_by": "pithagoras"}]})
            elif path in (f"/v1/models/{config.model}", f"/models/{config.model}"):
                self.send_json(200, {"id": config.model, "object": "model", "created": 0, "owned_by": "pithagoras"})
            else:
                self.error(404, "Not found")

        def do_POST(self):
            path = self.path.split("?", 1)[0].rstrip("/")
            if path not in ("/v1/chat/completions", "/chat/completions"):
                self.error(404, "Not found")
                return
            if not self.authorised():
                return
            try:
                length = int(self.headers.get("Content-Length") or 0)
                body = json.loads(self.rfile.read(length) or b"{}")
                if not isinstance(body, dict):
                    raise ValueError("the body must be a JSON object")
                if body.get("model") not in (None, config.model):
                    raise LookupError(f"Unknown model {body.get('model')!r}; this endpoint serves {config.model!r}")
                split_messages(body.get("messages"))
            except LookupError as exc:
                self.error(404, str(exc))
                return
            except ValueError as exc:
                self.error(400, f"Invalid request: {exc}")
                return
            if body.get("stream"):
                self.stream(body)
            else:
                self.whole(body)

        def whole(self, body):
            started = int(time.time())
            try:
                content = proxy.complete(body, lambda kind, text: None, lambda: None, streaming=False)
            except UpstreamError as exc:
                self.error(exc.status if exc.status in (409, 429) else 502, str(exc), "upstream_error")
                return
            except TurnError as exc:
                self.error(502, f"Pithagoras: {exc}", "upstream_error")
                return
            self.send_json(200, {
                "id": f"chatcmpl-{uuid.uuid4().hex}", "object": "chat.completion", "created": started,
                "model": config.model,
                "choices": [{"index": 0, "message": {"role": "assistant", "content": content},
                             "finish_reason": "stop"}],
                "usage": {"prompt_tokens": 0, "completion_tokens": 0, "total_tokens": 0},
            })

        def stream(self, body):
            ident, started = f"chatcmpl-{uuid.uuid4().hex}", int(time.time())
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Cache-Control", "no-cache")
            self.send_header("Connection", "close")
            self.end_headers()
            self.close_connection = True

            def write(raw):
                try:
                    self.wfile.write(raw)
                    self.wfile.flush()
                except OSError as exc:
                    raise ClientGone() from exc

            def chunk(delta, finish=None):
                value = {"id": ident, "object": "chat.completion.chunk", "created": started, "model": config.model,
                         "choices": [{"index": 0, "delta": delta, "finish_reason": finish}]}
                write(f"data: {json.dumps(value)}\n\n".encode())

            def emit(kind, text):
                chunk({"content": text} if kind == "content" else {"reasoning_content": text})

            try:
                chunk({"role": "assistant", "content": ""})
                try:
                    proxy.complete(body, emit, lambda: write(b": keepalive\n\n"))
                except (UpstreamError, TurnError) as exc:
                    chunk({"content": f"\n\n**Pithagoras error:** {exc}"})
                chunk({}, "stop")
                write(b"data: [DONE]\n\n")
            except ClientGone:
                LOG.info("the client closed the connection; the turn was stopped")

    return Handler


def main():
    logging.basicConfig(level=os.environ.get("PITHAGORAS_API_LOG_LEVEL", "INFO"),
                        format="%(levelname)s %(message)s", stream=sys.stderr)
    config = Config()
    proxy = Proxy(config)
    server = http.server.ThreadingHTTPServer((config.bind, config.port), make_handler(proxy))
    server.daemon_threads = True
    LOG.info("serving model %s on %s:%s for Pithagoras at %s:%s (confirmations: %s)", config.model, config.bind,
             config.port, config.upstream_host, config.upstream_port, config.permissions)
    server.serve_forever()


if __name__ == "__main__":
    main()
