"""The OpenAI-compatible proxy against a fake Pithagoras portal (login, sessions,
prompts, the SSE event stream, dialogs, aborts).

Run: python3 targets/pithagoras/test-openai-proxy.py (stdlib only).
"""
import http.client
import http.server
import importlib.util
import json
import pathlib
import socket
import tempfile
import threading
import time
import unittest
import urllib.parse
from unittest.mock import patch

SCRIPT = pathlib.Path(__file__).with_name("openai-proxy.py")
SPEC = importlib.util.spec_from_file_location("pithagoras_openai_proxy", SCRIPT)
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)

PASSWORD = "server-password"
API_KEY = "proxy-key-0123456789"


class FakePithagoras:
    """The parts of the portal's API the proxy uses. Every event of a session is
    stored with a number, and a stream sends those after "since", then the
    live ones, as the portal does."""

    def __init__(self):
        self.sessions = {}
        self.events = {}      # session -> [(type, payload)]
        self.prompts = []
        self.answers = []
        self.aborts = []
        self.logins = 0
        self.cookies = set()
        self.changed = threading.Condition()
        self.prompt_reply = {"ok": True, "status": "running"}
        # script(session, text) -> events (or seconds to wait) after the prompt.
        self.script = lambda session, text: run(["Hello", " there"])
        self.hold = None      # an Event the script waits for before its events

    def publish(self, session, kind, payload):
        with self.changed:
            self.events[session].append((kind, payload))
            self.changed.notify_all()


def text(delta, index=0):
    return ("message_update", {"assistantMessageEvent": {"type": "text_delta", "contentIndex": index, "delta": delta}})


def ended(*parts, **extra):
    return ("message_end", {"message": {"role": "assistant", "stopReason": "stop",
                                        "content": [{"type": "text", "text": t} for t in parts], **extra}})


START = ("agent_start", {})
IDLE = ("portal_status", {"status": "idle"})
ENDING = [("agent_end", {}), ("agent_settled", {}), IDLE]


def run(deltas, extra=()):
    return [("portal_status", {"status": "running"}), START, *extra, *[text(d) for d in deltas],
            ended("".join(deltas)), *ENDING]


def make_handler(fake):
    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *_args):
            pass

        def reply(self, status, value=None, cookie=None):
            payload = json.dumps(value).encode() if value is not None else b""
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            if cookie:
                self.send_header("Set-Cookie", f"{cookie}; Path=/; HttpOnly; SameSite=Lax")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)

        def authorised(self):
            if self.headers.get("Cookie") in fake.cookies:
                return True
            self.reply(401, {"error": "Unauthorized"})
            return False

        def do_GET(self):
            if not self.authorised():
                return
            url = urllib.parse.urlsplit(self.path)
            query = urllib.parse.parse_qs(url.query)
            parts = url.path.strip("/").split("/")
            if url.path == "/api/settings":
                self.reply(200, {"settings": {}})
                return
            if parts[:2] != ["api", "sessions"] or parts[2] not in fake.sessions:
                self.reply(404, {"error": "Session not found"})
                return
            session, stored = parts[2], fake.events[parts[2]]
            if len(parts) == 3:
                self.reply(200, fake.sessions[session])
            elif parts[3:] == ["events", "before"]:
                self.reply(200, {"events": [{"seq": len(stored), "type": "x", "payload": {}}] if stored else []})
            elif parts[3:] == ["events"]:
                self.stream(session, int(query["since"][0]))

        def stream(self, session, sent):
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            stored = fake.events[session]
            live = len(stored)
            caught_up = False
            try:
                while True:
                    while sent < len(stored):
                        if sent == live and not caught_up:
                            break
                        kind, payload = stored[sent]
                        sent += 1
                        row = {"seq": sent, "type": kind, "at": 0, "payload": payload}
                        self.wfile.write(f"id: {sent}\ndata: {json.dumps(row)}\n\n".encode())
                    if not caught_up:
                        caught_up = True
                        self.wfile.write(b"event: caught-up\ndata: {}\n\n")
                    else:
                        self.wfile.write(b"event: ping\ndata: {}\n\n")
                    self.wfile.flush()
                    with fake.changed:
                        if sent == len(stored):
                            fake.changed.wait(0.2)
            except OSError:
                pass

        def do_POST(self):
            parts = urllib.parse.urlsplit(self.path).path.strip("/").split("/")
            body = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)) or b"{}")
            if parts == ["api", "auth", "login"]:
                fake.logins += 1
                if body.get("password") != PASSWORD:
                    self.reply(401, {"error": "Wrong password"})
                    return
                cookie = f"pi_portal_auth=c{fake.logins}"
                fake.cookies.add(cookie)
                self.reply(200, {"ok": True}, cookie)
                return
            if not self.authorised():
                return
            if parts == ["api", "sessions"]:
                session = f"s{len(fake.events) + 1}"
                fake.sessions[session] = {"id": session, "title": body.get("title"), "status": "idle", "asked": body}
                fake.events[session] = []
                self.reply(200, fake.sessions[session])
                return
            session = parts[2]
            if session not in fake.sessions:
                self.reply(404, {"error": "Session not found"})
            elif parts[3] == "prompt":
                fake.prompts.append({"session": session, "text": body["message"]})
                fake.publish(session, "message_start", {"message": {"role": "user"}})
                self.reply(200, fake.prompt_reply)

                def play():
                    items = fake.script(session, body["message"])
                    if fake.hold is not None:
                        fake.hold.wait(5)
                    for item in items:
                        if isinstance(item, (int, float)):
                            time.sleep(item)
                        else:
                            fake.publish(session, *item)
                threading.Thread(target=play, daemon=True).start()
            elif parts[3] == "ui-response":
                fake.answers.append({"session": session, **body})
                self.reply(200, {"ok": True})
            elif parts[3] == "abort":
                fake.aborts.append(session)
                fake.publish(session, "portal_status", {"status": "idle", "aborted": True})
                self.reply(200, {"ok": True})
            else:
                self.reply(404, {"error": "Not found"})

    return Handler


class ProxyTests(unittest.TestCase):
    def setUp(self):
        self.fake = FakePithagoras()
        self.upstream = http.server.ThreadingHTTPServer(("127.0.0.1", 0), make_handler(self.fake))
        self.upstream.daemon_threads = True
        threading.Thread(target=self.upstream.serve_forever, daemon=True).start()
        self.temp = tempfile.TemporaryDirectory()
        self.start_proxy()

    def start_proxy(self, **env):
        settings = {"PITHAGORAS_PASSWORD": PASSWORD, "PITHAGORAS_API_KEY": API_KEY,
                    "PITHAGORAS_PORT": str(self.upstream.server_port), "PITHAGORAS_API_PORT": "0",
                    "PITHAGORAS_API_BIND": "127.0.0.1",
                    "PITHAGORAS_API_STATE": str(pathlib.Path(self.temp.name, "sessions.json")),
                    "PITHAGORAS_API_TURN_TIMEOUT": "10", **env}
        self.config = MODULE.Config(settings)
        self.proxy = MODULE.Proxy(self.config)
        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), MODULE.make_handler(self.proxy))
        self.server.daemon_threads = True
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def stop_proxy(self):
        self.server.shutdown()
        self.server.server_close()

    def tearDown(self):
        self.stop_proxy()
        self.upstream.shutdown()
        self.upstream.server_close()
        self.temp.cleanup()

    def call(self, method, path, body=None, key=API_KEY, raw=False):
        conn = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=20)
        headers = {"Content-Type": "application/json"}
        if key:
            headers["Authorization"] = f"Bearer {key}"
        conn.request(method, path, body=json.dumps(body) if body is not None else None, headers=headers)
        response = conn.getresponse()
        data = response.read()
        conn.close()
        if raw:
            return response.status, data.decode()
        return response.status, json.loads(data) if data else None

    def chat(self, messages, **extra):
        return self.call("POST", "/v1/chat/completions", {"model": "pithagoras", "messages": messages, **extra})

    def stream(self, messages):
        status, text = self.call("POST", "/v1/chat/completions",
                                 {"model": "pithagoras", "messages": messages, "stream": True}, raw=True)
        self.assertEqual(status, 200)
        chunks = [json.loads(line[6:]) for line in text.splitlines()
                  if line.startswith("data: ") and line != "data: [DONE]"]
        self.assertTrue(text.rstrip().endswith("data: [DONE]"), text)
        content = "".join(c["choices"][0]["delta"].get("content", "") for c in chunks)
        reasoning = "".join(c["choices"][0]["delta"].get("reasoning_content", "") for c in chunks)
        return chunks, content, reasoning

    # --- models and requests -------------------------------------------------

    def test_models_need_the_key(self):
        self.assertEqual(self.call("GET", "/v1/models", key=None)[0], 401)
        self.assertEqual(self.call("GET", "/v1/models", key="wrong")[0], 401)
        status, body = self.call("GET", "/v1/models")
        self.assertEqual(status, 200)
        self.assertEqual([m["id"] for m in body["data"]], ["pithagoras"])
        self.assertEqual(self.call("POST", "/v1/chat/completions", {"messages": []}, key=None)[0], 401)

    def test_health_follows_pithagoras(self):
        self.assertEqual(self.call("GET", "/healthz", key=None), (200, {"ok": True}))
        self.upstream.shutdown()
        self.upstream.server_close()
        status, body = self.call("GET", "/healthz", key=None)
        self.assertEqual(status, 503)
        self.assertFalse(body["ok"])
        self.upstream = http.server.ThreadingHTTPServer(("127.0.0.1", 0), make_handler(self.fake))
        threading.Thread(target=self.upstream.serve_forever, daemon=True).start()

    def test_bad_requests(self):
        self.assertEqual(self.chat([{"role": "user", "content": "hi"}], model="other")[0], 404)
        self.assertEqual(self.chat([])[0], 400)
        self.assertEqual(self.chat([{"role": "assistant", "content": "only me"}])[0], 400)
        self.assertEqual(self.chat([{"role": "user", "content": "hi"}, {"role": "assistant", "content": "x"}])[0], 400)
        self.assertEqual(self.fake.prompts, [])

    # --- conversations ---------------------------------------------------------

    def test_a_new_chat_opens_a_session_in_the_agents_home(self):
        status, body = self.chat([{"role": "user", "content": "hi"}])
        self.assertEqual(status, 200, body)
        self.assertEqual(body["choices"][0]["message"], {"role": "assistant", "content": "Hello there"})
        self.assertEqual(len(self.fake.sessions), 1)
        session = next(iter(self.fake.sessions.values()))
        self.assertEqual(session["asked"], {"title": "Open WebUI: hi"})   # no workspace: the agent's home
        self.assertEqual(self.fake.prompts, [{"session": "s1", "text": "hi"}])

    def test_the_next_turn_continues_the_session_as_open_webui_sends_it_back(self):
        self.chat([{"role": "user", "content": "hi"}])
        # Open WebUI keeps reasoning in a details block and may reflow white space.
        history = [{"role": "system", "content": "Be brief."},
                   {"role": "user", "content": [{"type": "text", "text": "hi"}]},
                   {"role": "assistant", "content": '<details type="reasoning" done="true">\nthought\n</details>\nHello  there\n'},
                   {"role": "user", "content": "and now?"}]
        status, body = self.chat(history)
        self.assertEqual(status, 200, body)
        self.assertEqual(len(self.fake.sessions), 1)
        self.assertEqual([p["session"] for p in self.fake.prompts], ["s1", "s1"])
        self.assertEqual(self.fake.prompts[1]["text"], "and now?")

    def test_a_regenerated_reply_gets_a_new_session_with_the_earlier_turns(self):
        self.chat([{"role": "user", "content": "first"}])
        self.chat([{"role": "user", "content": "first"}, {"role": "assistant", "content": "Hello there"},
                   {"role": "user", "content": "second"}])
        # Regenerate the second reply: the same history again, but its session has moved on.
        status, _ = self.chat([{"role": "system", "content": "Be brief."},
                               {"role": "user", "content": "first"}, {"role": "assistant", "content": "Hello there"},
                               {"role": "user", "content": "second"}])
        self.assertEqual(status, 200)
        self.assertEqual(len(self.fake.sessions), 2)
        text = self.fake.prompts[2]["text"]
        self.assertIn("Instructions from the chat client:\nBe brief.", text)
        self.assertIn("User: first", text)
        self.assertIn("Assistant: Hello there", text)
        self.assertTrue(text.endswith("Current message:\nsecond"))

    def test_a_chat_started_elsewhere_or_a_deleted_session_starts_again(self):
        self.chat([{"role": "user", "content": "q"}])
        self.fake.sessions.clear()
        status, _ = self.chat([{"role": "user", "content": "q"}, {"role": "assistant", "content": "Hello there"},
                               {"role": "user", "content": "more"}])
        self.assertEqual(status, 200)
        self.assertEqual(len(self.fake.sessions), 1)
        self.assertIn("User: q", self.fake.prompts[1]["text"])

    def test_the_mapping_survives_a_restart(self):
        self.chat([{"role": "user", "content": "hi"}])
        self.stop_proxy()
        self.start_proxy()
        self.chat([{"role": "user", "content": "hi"}, {"role": "assistant", "content": "Hello there"},
                   {"role": "user", "content": "again"}])
        self.assertEqual(len(self.fake.sessions), 1)

    # --- streaming --------------------------------------------------------------

    def test_streaming_deltas_parts_tools_and_missed_text(self):
        self.fake.script = lambda s, t: [
            START,
            ("message_update", {"assistantMessageEvent": {"type": "thinking_delta", "delta": "thinking"}}),
            text("Let me "),
            # "look." was missed live; message_end carries the whole part.
            ended("Let me look."),
            ("tool_execution_start", {"toolName": "bash"}), ("tool_execution_end", {"toolName": "bash", "isError": True}),
            ("message_end", {"message": {"role": "toolResult", "content": [{"type": "text", "text": "noise"}]}}),
            text("Done."), ended("Done."), *ENDING]
        chunks, content, reasoning = self.stream([{"role": "user", "content": "go"}])
        self.assertEqual(chunks[0]["choices"][0]["delta"]["role"], "assistant")
        self.assertEqual(chunks[-1]["choices"][0]["finish_reason"], "stop")
        self.assertEqual(content, "Let me look.\n\nDone.")
        self.assertIn("thinking", reasoning)
        self.assertIn("[tool: bash]", reasoning)
        self.assertIn("[tool failed: bash]", reasoning)
        # The stored state is the content that was sent, so the next turn continues.
        self.fake.script = lambda s, t: run(["ok"])
        self.chat([{"role": "user", "content": "go"}, {"role": "assistant", "content": content},
                   {"role": "user", "content": "next"}])
        self.assertEqual(len(self.fake.sessions), 1)

    def test_agent_end_is_not_the_end(self):
        # A failed try that pi repeats: its text is left out of a whole reply.
        self.fake.script = lambda s, t: [
            START, text("half"), ended("half", stopReason="error", errorMessage="overloaded"), ("agent_end", {}), 0.3,
            START, text("whole"), ended("whole"), *ENDING]
        status, body = self.chat([{"role": "user", "content": "x"}])
        self.assertEqual((status, body["choices"][0]["message"]["content"]), (200, "whole"))

    def test_a_run_that_only_settles_still_ends(self):
        with patch.object(MODULE, "SETTLE_SECONDS", 0.5):
            self.fake.script = lambda s, t: [START, text("fine"), ended("fine"), ("agent_end", {}), ("agent_settled", {})]
            self.assertEqual(self.chat([{"role": "user", "content": "x"}])[1]["choices"][0]["message"]["content"], "fine")
        self.assertEqual(self.fake.aborts, [])

    def test_earlier_events_are_not_this_turn(self):
        self.chat([{"role": "user", "content": "hi"}])
        self.fake.script = lambda s, t: run(["mine"])
        _, body = self.chat([{"role": "user", "content": "hi"}, {"role": "assistant", "content": "Hello there"},
                             {"role": "user", "content": "x"}])
        self.assertEqual(body["choices"][0]["message"]["content"], "mine")

    # --- dialogs, failures, disconnects -----------------------------------------------

    CONFIRM = ("extension_ui_request", {"id": "d1", "method": "confirm", "title": "Run it?", "message": "m"})

    def test_confirmations_are_rejected_by_default(self):
        self.fake.script = lambda s, t: run(["ok"], extra=[self.CONFIRM, self.CONFIRM, 0.2])
        _, _, reasoning = self.stream([{"role": "user", "content": "x"}])
        self.assertEqual(self.fake.answers, [{"session": "s1", "id": "d1", "cancelled": True}])
        self.assertIn("[confirmation rejected: Run it?]", reasoning)

    def test_confirmations_can_be_allowed_but_questions_are_cancelled(self):
        self.stop_proxy()
        self.start_proxy(PITHAGORAS_API_PERMISSIONS="allow")
        self.fake.script = lambda s, t: run(["ok"], extra=[
            self.CONFIRM, ("extension_ui_request", {"id": "d2", "method": "select", "title": "Which?"}),
            ("extension_ui_request", {"id": "d3", "method": "notify", "message": "news"}),
            ("portal_question", {"id": "d4", "questions": []}), 0.2])
        self.chat([{"role": "user", "content": "x"}])
        self.assertEqual(self.fake.answers, [{"session": "s1", "id": "d1", "value": True},
                                             {"session": "s1", "id": "d2", "cancelled": True},
                                             {"session": "s1", "id": "d4", "cancelled": True}])

    def test_a_failed_run_is_reported(self):
        self.fake.script = lambda s, t: [START, text("partial"),
                                         ("portal_status", {"status": "error", "error": "model unavailable"})]
        status, body = self.chat([{"role": "user", "content": "x"}])
        self.assertEqual(status, 502)
        self.assertIn("model unavailable", body["error"]["message"])
        _, content, _ = self.stream([{"role": "user", "content": "x"}])
        self.assertIn("partial", content)
        self.assertIn("**Pithagoras error:** model unavailable", content)
        # A failed turn is not a state to continue from.
        self.fake.script = lambda s, t: run(["fine"])
        self.chat([{"role": "user", "content": "x"}, {"role": "assistant", "content": "partial"},
                   {"role": "user", "content": "retry"}])
        self.assertEqual(len(self.fake.sessions), 3)

    def test_a_model_error_that_ends_idle_is_reported(self):
        self.fake.script = lambda s, t: [START, ended(stopReason="error", errorMessage="400"),
                                         ("portal_notice", {"text": "Model error: 400", "error": True}), *ENDING]
        status, body = self.chat([{"role": "user", "content": "x"}])
        self.assertEqual(status, 502)
        self.assertIn("Model error: 400", body["error"]["message"])

    def test_notices_are_the_reply_of_a_slash_command_but_not_an_extensions(self):
        self.fake.script = lambda s, t: [("portal_notice", {"text": "news", "from": "extension", "error": True}),
                                         ("portal_notice", {"text": "42 tokens"}), 0.2, IDLE]
        self.assertEqual(self.chat([{"role": "user", "content": "/usage"}])[1]["choices"][0]["message"]["content"],
                         "42 tokens")

    def test_a_prompt_the_portal_does_not_take(self):
        self.fake.script = lambda s, t: []
        self.fake.prompt_reply = {"ok": True, "failed": "no model"}
        status, body = self.chat([{"role": "user", "content": "x"}])
        self.assertEqual(status, 502)
        self.assertIn("no model", body["error"]["message"])

    def test_a_session_busy_in_the_web_ui_is_not_joined(self):
        self.chat([{"role": "user", "content": "hi"}])
        self.fake.sessions["s1"]["status"] = "running"
        status, _ = self.chat([{"role": "user", "content": "hi"}, {"role": "assistant", "content": "Hello there"},
                               {"role": "user", "content": "more"}])
        self.assertEqual((status, len(self.fake.prompts)), (409, 1))

    def test_a_client_that_goes_away_stops_the_turn(self):
        self.fake.script = lambda s, t: [START, text("working"), 30]
        payload = json.dumps({"model": "pithagoras", "stream": True,
                              "messages": [{"role": "user", "content": "long job"}]}).encode()
        client = socket.create_connection(("127.0.0.1", self.server.server_port), timeout=10)
        client.sendall(b"POST /v1/chat/completions HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\n"
                       + f"Authorization: Bearer {API_KEY}\r\nContent-Length: {len(payload)}\r\n\r\n".encode()
                       + payload)
        seen = b""
        while b"working" not in seen:
            seen += client.recv(4096)
        client.close()
        for _ in range(100):
            if self.fake.aborts:
                break
            time.sleep(0.1)
        self.assertEqual(self.fake.aborts, ["s1"])

    def test_a_turn_that_takes_too_long_is_stopped(self):
        self.stop_proxy()
        self.start_proxy(PITHAGORAS_API_TURN_TIMEOUT="1")
        self.fake.script = lambda s, t: [START, 30]
        status, body = self.chat([{"role": "user", "content": "x"}])
        self.assertEqual(status, 502)
        self.assertIn("longer than 1 seconds", body["error"]["message"])
        self.assertEqual(self.fake.aborts, ["s1"])

    # --- the login ----------------------------------------------------------------

    def test_one_login_is_kept_and_renewed_when_it_expires(self):
        self.chat([{"role": "user", "content": "a"}])
        self.chat([{"role": "user", "content": "b"}])
        self.assertEqual(self.fake.logins, 1)
        self.fake.cookies.clear()
        self.assertEqual(self.chat([{"role": "user", "content": "c"}])[0], 200)
        self.assertEqual(self.fake.logins, 2)

    def test_a_refused_password_is_not_tried_again_and_again(self):
        # The portal locks an address out after ten failed logins.
        self.stop_proxy()
        self.start_proxy(PITHAGORAS_PASSWORD="wrong")
        for _ in range(4):
            status, body = self.chat([{"role": "user", "content": "x"}])
            self.assertEqual(status, 502)
            self.assertIn("refused the login", body["error"]["message"])
        self.assertEqual(self.call("GET", "/healthz", key=None)[0], 503)
        self.assertEqual((self.fake.logins, self.fake.prompts), (1, []))

    def test_turns_are_limited(self):
        self.stop_proxy()
        self.start_proxy(PITHAGORAS_API_MAX_TURNS="1")
        self.fake.hold = threading.Event()
        results = []
        first = threading.Thread(target=lambda: results.append(self.chat([{"role": "user", "content": "a"}])[0]))
        first.start()
        time.sleep(0.5)
        status, body = self.chat([{"role": "user", "content": "b"}])
        self.fake.hold.set()
        first.join()
        self.assertEqual(status, 429)
        self.assertEqual(results, [200])

    # --- helpers ------------------------------------------------------------------

    def test_helpers(self):
        self.assertEqual(MODULE.normalise('<details type="reasoning">a\nb</details> x  \n y <think>z</think>'), "x y")
        self.assertEqual(MODULE.conversation_key([("user", "a b")]), MODULE.conversation_key([("user", " a\n b ")]))
        self.assertNotEqual(MODULE.conversation_key([("user", "a")]), MODULE.conversation_key([("assistant", "a")]))
        system, prior, user = MODULE.split_messages([
            {"role": "system", "content": "S"}, {"role": "user", "content": "u1"},
            {"role": "assistant", "content": ""}, {"role": "tool", "content": "t"},
            {"role": "user", "content": [{"type": "text", "text": "u2"}, {"type": "image_url", "image_url": {}}]}])
        self.assertEqual((system, prior, user), ("S", [("user", "u1")], "u2"))
        self.assertEqual(MODULE.first_prompt("", [], "hi"), "hi")
        with self.assertRaises(SystemExit):
            MODULE.Config({"PITHAGORAS_PASSWORD": "p", "PITHAGORAS_API_KEY": "k", "PITHAGORAS_API_PERMISSIONS": "maybe"})
        with self.assertRaises(SystemExit):
            MODULE.Config({"PITHAGORAS_PASSWORD": "p"})


if __name__ == "__main__":
    unittest.main()
