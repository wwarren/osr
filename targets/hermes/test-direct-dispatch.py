"""Integration checks for Hermes's loopback dispatcher; no real router/GPU."""

import contextlib
import http.client
import importlib.util
import io
import json
import pathlib
import socket
import struct
import tempfile
import threading
import time
import unittest
from unittest import mock
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen


spec = importlib.util.spec_from_file_location("direct_dispatch", pathlib.Path(__file__).with_name("direct-dispatch.py"))
direct = importlib.util.module_from_spec(spec)
spec.loader.exec_module(direct)


def serve(handler):
    server = ThreadingHTTPServer(("127.0.0.1", 0), handler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    return server


class Quiet(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def send_json(self, data):
        body = json.dumps(data).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


class Backend(Quiet):
    requests = []
    errors = {}
    stream_gate = threading.Event()
    models = None      # /v1/models entries, None for the two plain ids
    shows = {}         # /api/show answers by model
    lmstudio = {}      # LM Studio's native lists by path

    def do_GET(self):
        self.requests.append((self.server.server_port, self.path,
                              self.headers.get("Authorization"), None))
        if self.path == "/v1/models":
            self.send_json({"data": self.models or [{"id": "tool-model"}, {"id": "other-model"}]})
        elif self.path in self.lmstudio:
            self.send_json(self.lmstudio[self.path])
        elif self.path == "/api/tags":
            self.send_json({"models": [{"name": "llama3:8b"}, {"model": "gemma4:12b"}]})
        else:
            self.send_response(404)
            self.send_header("Content-Length", "0")
            self.end_headers()

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        self.requests.append((self.server.server_port, self.path,
                              self.headers.get("Authorization"), body))
        if self.path == "/api/show":
            if body["model"] in self.shows:
                self.send_json(self.shows[body["model"]])
            else:
                self.send_error(404)
            return
        if self.server.server_port in self.errors:
            code, data = self.errors[self.server.server_port]
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
            return
        if body.get("stream"):
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            self.wfile.write(b'data: {"chunk":1}\n\n')
            self.wfile.flush()
            self.stream_gate.wait(5)
            self.wfile.write(b'data: [DONE]\n\n')
            self.wfile.flush()
            return
        self.send_json({"model": body["model"], "choices": [{"message": {"content": "ready"}}]})


class Router(Quiet):
    inventory = {}
    rankings = []
    requests = []
    extra_models = ()
    clients = []       # who sent the POSTs (load reports and placements name themselves)

    def do_GET(self):
        self.requests.append(("GET", self.path, self.headers.get("Authorization")))
        if self.path == "/v1/models":
            self.send_json({"data": [{"id": name} for name in
                                     ("auto", "small", "medium", "large", "xlarge",
                                      "tool-model", "other-model", *self.extra_models)]})
        else:
            self.send_json(self.inventory)

    def do_POST(self):
        self.requests.append(("POST", self.path, self.headers.get("Authorization")))
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        self.clients.append(body.get("client"))
        self.send_json({"candidates": self.rankings})


class TestDirect(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.hot = serve(Backend)
        cls.cold = serve(Backend)
        cls.router = serve(Router)
        cls.proxy = serve(direct.Handler)

    @classmethod
    def tearDownClass(cls):
        for server in (cls.proxy, cls.router, cls.hot, cls.cold):
            server.shutdown()
            server.server_close()

    def setUp(self):
        Backend.requests = []
        Backend.errors = {}
        Backend.stream_gate.clear()
        Router.requests = []
        Router.extra_models = ()
        hot = f"strata+http://127.0.0.1:{self.hot.server_port}"
        cold = f"strata+http://127.0.0.1:{self.cold.server_port}"
        Router.inventory = {
            "enabled": True, "servers": [hot, cold],
            "server_status": {hot: {"up": True}, cold: {"up": True}},
            "models": [
                {"server": hot, "name": "tool-model", "loaded": True,
                 "tools": True, "is_embedding": False},
                {"server": cold, "name": "other-model", "loaded": None,
                 "tools": True, "is_embedding": False},
                {"server": cold, "name": "embed-model", "loaded": True,
                 "tools": False, "is_embedding": True},
            ],
        }
        Router.rankings = [{"server": cold, "model": "other-model"},
                           {"server": hot, "model": "tool-model"}]
        direct.Handler.dispatcher = direct.Dispatcher(
            f"http://127.0.0.1:{self.router.server_port}", "router-secret",
            {"STRATA_API_KEY": "backend-secret"})
        self.base = f"http://127.0.0.1:{self.proxy.server_port}"

    def post(self, body):
        request = Request(self.base + "/v1/chat/completions",
                          data=json.dumps(body).encode(),
                          headers={"Content-Type": "application/json",
                                   "Authorization": "Bearer local-placeholder"})
        with urlopen(request, timeout=5) as response:
            return response, json.load(response)

    def test_inventory_and_direct_auth(self):
        with urlopen(self.base + "/v1/models", timeout=5) as response:
            names = {m["id"] for m in json.load(response)["data"]}
        self.assertEqual(names, {"auto", "small", "medium", "large", "xlarge",
                                 "tool-model", "other-model"})
        response, answer = self.post({"model": "auto", "messages": [{"role": "user", "content": "Do work"}],
                                      "tools": [{"type": "function"}]})
        self.assertEqual(answer["model"], "tool-model")
        self.assertEqual(response.headers["X-Hermes-Direct-Server"], Router.inventory["servers"][0])
        self.assertEqual(len(Backend.requests), 1)
        port, path, auth, body = Backend.requests[0]
        self.assertEqual((port, path, auth, body["model"]),
                         (self.hot.server_port, "/v1/chat/completions",
                          "Bearer backend-secret", "tool-model"))
        self.assertTrue(Router.requests)
        self.assertTrue(all(req[2] == "Bearer router-secret" for req in Router.requests))
        self.assertFalse(any(req[1] == "/v1/chat/completions" for req in Router.requests))

    def test_task_stays_on_one_model(self):
        first = {"model": "auto", "messages": [{"role": "user", "content": "Build a script"}]}
        self.post(first)
        Router.rankings.reverse()
        self.post({"model": "auto", "messages": first["messages"] +
                   [{"role": "assistant", "content": "step 1"},
                    {"role": "user", "content": "continue"}]})
        self.assertEqual([req[0] for req in Backend.requests],
                         [self.hot.server_port, self.hot.server_port])
        self.assertEqual(sum(req[0] == "POST" for req in Router.requests), 1)

    def test_explicit_model_and_unavailable(self):
        _, answer = self.post({"model": "other-model", "messages": []})
        self.assertEqual(answer["model"], "other-model")
        with self.assertRaises(HTTPError) as context:
            self.post({"model": "embed-model", "messages": []})
        self.assertEqual(context.exception.code, 503)
        context.exception.close()

    def test_router_tier_alias_is_selected_directly(self):
        _, answer = self.post({"model": "large", "messages": [{"role": "user", "content": "Plan it"}]})
        self.assertEqual(answer["model"], "tool-model")
        self.assertEqual(Backend.requests[0][0], self.hot.server_port)

    def test_unregistered_destination_is_rejected(self):
        Router.inventory["models"].append({"server": "strata+http://127.0.0.1:1",
                                           "name": "bad", "loaded": True})
        with self.assertRaises(HTTPError) as context:
            self.post({"model": "bad", "messages": []})
        self.assertEqual(context.exception.code, 503)
        context.exception.close()

    def test_same_model_host_failover(self):
        hot, cold = Router.inventory["servers"]
        Router.inventory["models"].append({"server": cold, "name": "tool-model",
                                            "loaded": None, "tools": True,
                                            "is_embedding": False})
        Router.rankings.append({"server": cold, "model": "tool-model"})
        Backend.errors[self.hot.server_port] = (503, b'{}')
        _, answer = self.post({"model": "auto", "messages": [{"role": "user", "content": "Fail over"}]})
        self.assertEqual(answer["model"], "tool-model")
        self.assertEqual([req[0] for req in Backend.requests],
                         [self.hot.server_port, self.cold.server_port])
        Backend.requests.clear()
        self.post({"model": "auto", "messages": [{"role": "user", "content": "Fail over"}]})
        self.assertEqual([req[0] for req in Backend.requests], [self.cold.server_port])

    def test_tool_rejection_tries_another_model(self):
        Backend.errors[self.hot.server_port] = (400, b'{"error":{"message":"does not support tools"}}')
        _, answer = self.post({"model": "auto", "messages": [{"role": "user", "content": "Use tools"}],
                               "tools": [{"type": "function"}]})
        self.assertEqual(answer["model"], "other-model")
        self.assertEqual([req[0] for req in Backend.requests],
                         [self.hot.server_port, self.cold.server_port])

    def spy_backends(self):
        """Record the server of every direct attempt, in order."""
        attempts = []
        dispatcher = direct.Handler.dispatcher
        real_open = dispatcher.open_backend

        def spy(entry, body):
            attempts.append(entry["server"])
            return real_open(entry, body)
        dispatcher.open_backend = spy
        return attempts

    def test_portless_urls_use_the_scheme_default(self):
        self.assertEqual(direct.server_parts("http://models.lan"), ("ollama", "http://models.lan"))
        self.assertEqual(direct.server_parts("strata+https://models.lan/"), ("strata", "https://models.lan"))
        self.assertEqual(direct.server_parts("kindi+http://10.0.0.14:8093"), ("kindi", "http://10.0.0.14:8093"))
        # Each kind gets only its own key: Kindi's is never sent to Strata.
        dispatcher = direct.Dispatcher("http://127.0.0.1:1", "router-secret",
                                       {"STRATA_API_KEY": "strata-secret", "KINDI_API_KEY": "kindi-secret"})
        self.assertEqual(dispatcher.backend_key("kindi+http://10.0.0.14:8093"), "kindi-secret")
        self.assertEqual(dispatcher.backend_key("strata+http://10.0.0.9:8080"), "strata-secret")
        self.assertEqual(dispatcher.backend_key("avalon+http://10.0.0.13:8080"), "")
        with mock.patch.object(direct.BACKEND, "open") as open_backend:
            dispatcher.open_backend({"server": "kindi+http://10.0.0.14:8093", "name": "bonsai2-2b"},
                                    {"messages": [{"role": "user", "content": "hi"}]})
            self.assertEqual(open_backend.call_args.kwargs["timeout"], direct.KINDI_READ_TIMEOUT)
        for bad in ("http://models.lan:0", "http://models.lan:70000", "ftp://models.lan"):
            with self.assertRaises(ValueError):
                direct.server_parts(bad)

    def test_kindi_timeout_follows_a_lower_router_budget_only(self):
        """The router's current Kindi budget applies when it is lower; a higher
        one is logged with the fix, since this CT's callers were sized for the
        budget it was configured with."""
        dispatcher = direct.Dispatcher("http://127.0.0.1:1", "router-secret")
        kindi = {"server": "kindi+http://10.0.0.14:8093", "name": "bonsai2-2b"}
        body = {"messages": [{"role": "user", "content": "hi"}]}

        def timeout_with(budget):
            inventory = {"enabled": True, "models": []}
            if budget is not None:
                inventory["kindi_read_timeout_seconds"] = budget
            dispatcher._inventory, dispatcher._inventory_time = inventory, time.monotonic()
            with mock.patch.object(direct.BACKEND, "open") as open_backend:
                dispatcher.open_backend(kindi, body)
            return open_backend.call_args.kwargs["timeout"]

        configured = direct.KINDI_READ_TIMEOUT
        self.assertEqual(timeout_with(None), configured)
        self.assertEqual(timeout_with(configured - 600), configured - 600)
        self.assertEqual(timeout_with(1), direct.READ_TIMEOUT)
        with self.assertLogs("hermes-direct", "WARNING") as logged:
            self.assertEqual(timeout_with(configured + 1800), configured)
        self.assertIn("--reconfigure", logged.output[0])
        with mock.patch.object(direct.LOG, "warning") as warning:
            timeout_with(configured + 1800)
        warning.assert_not_called()
        self.assertEqual(timeout_with(True), configured)
        with mock.patch.object(direct.BACKEND, "open") as open_backend:
            dispatcher.open_backend({"server": "http://10.0.0.51:11434", "name": "qwen3:8b"}, body)
        self.assertEqual(open_backend.call_args.kwargs["timeout"], direct.READ_TIMEOUT)

    def test_kindi_timeout_refresh_does_not_block_the_request(self):
        """A hung router cannot delay a direct Kindi request."""
        dispatcher = direct.Dispatcher("http://127.0.0.1:1", "router-secret")
        started, release = threading.Event(), threading.Event()

        def hung_router(timeout):
            self.assertEqual(timeout, 2)
            started.set()
            release.wait(3)
            raise OSError("down")

        with mock.patch.object(dispatcher, "inventory", side_effect=hung_router) as inventory:
            try:
                began = time.monotonic()
                for _ in range(3):
                    self.assertEqual(dispatcher.kindi_timeout(), direct.KINDI_READ_TIMEOUT)
                self.assertLess(time.monotonic() - began, 1)
                self.assertTrue(started.wait(1))
            finally:
                release.set()
        self.assertEqual(inventory.call_count, 1)

    def test_background_refresh_uses_a_lower_live_budget(self):
        dispatcher = direct.Dispatcher("http://127.0.0.1:1", "router-secret")
        ready = threading.Event()
        lower = direct.KINDI_READ_TIMEOUT - 600

        def inventory(url, key, body=None, timeout=10):
            self.assertEqual(timeout, 2)
            ready.set()
            return {"enabled": True, "servers": [], "server_status": {}, "models": [],
                    "kindi_read_timeout_seconds": lower}

        with mock.patch.object(direct, "request_json", side_effect=inventory):
            self.assertEqual(dispatcher.kindi_timeout(), direct.KINDI_READ_TIMEOUT)
            self.assertTrue(ready.wait(1))
            deadline = time.monotonic() + 1
            while dispatcher.kindi_timeout() != lower and time.monotonic() < deadline:
                time.sleep(0.01)
            self.assertEqual(dispatcher.kindi_timeout(), lower)

    def test_routed_silent_kindi_returns_nonretryable_error(self):
        requests = []

        class SilentKindi(Quiet):
            def do_GET(self):
                self.send_json({"busy": {"phase": "prompt"}})

            def do_POST(self):
                self.rfile.read(int(self.headers["Content-Length"]))
                requests.append(self.path)
                time.sleep(0.8)

        backend = serve(SilentKindi)
        self.addCleanup(backend.server_close)
        self.addCleanup(backend.shutdown)
        kindi = f"kindi+http://127.0.0.1:{backend.server_port}"
        Router.inventory = {
            "enabled": True, "servers": [kindi], "server_status": {kindi: {"up": True}},
            "models": [{"server": kindi, "name": "bonsai2-2b", "loaded": True,
                        "tools": True, "is_embedding": False}],
        }
        Router.rankings = [{"server": kindi, "model": "bonsai2-2b"}]
        with mock.patch.object(direct, "KINDI_READ_TIMEOUT", 0.2), \
                mock.patch.object(direct, "READ_TIMEOUT", 0.1):
            with self.assertRaises(HTTPError) as failed:
                self.post({"model": "auto", "messages": [{"role": "user", "content": "hi"}]})
        self.assertEqual(failed.exception.code, 424)
        self.assertEqual(failed.exception.headers["x-should-retry"], "false")
        failed.exception.close()
        self.assertEqual(requests, ["/v1/chat/completions"])

        # Hermes and OpenClaw can fall back from their routed provider to a
        # named provider. Both URLs share this dispatcher, so even if the
        # client elects to fall back it cannot queue a second Kindi POST.
        direct.Handler.dispatcher.targets["kindi-a"] = kindi
        request = Request(self.base + "/t/kindi-a/v1/chat/completions",
                          data=json.dumps({"model": "bonsai2-2b", "messages": []}).encode(),
                          headers={"Content-Type": "application/json"})
        with self.assertRaises(HTTPError) as fallback:
            urlopen(request, timeout=5)
        self.assertEqual(fallback.exception.code, 503)
        fallback.exception.close()
        self.assertEqual(requests, ["/v1/chat/completions"])

    def test_last_fallback_503_does_not_hide_kindi_no_reply(self):
        requests = []

        class SilentKindi(Quiet):
            def do_POST(self):
                self.rfile.read(int(self.headers["Content-Length"]))
                requests.append(self.path)
                time.sleep(0.8)

        backend = serve(SilentKindi)
        self.addCleanup(backend.server_close)
        self.addCleanup(backend.shutdown)
        kindi = f"kindi+http://127.0.0.1:{backend.server_port}"
        hot = Router.inventory["servers"][0]
        Router.inventory["servers"] = [kindi, hot]
        Router.inventory["server_status"] = {kindi: {"up": True}, hot: {"up": True}}
        Router.inventory["models"] = [
            {"server": kindi, "name": "bonsai2-2b", "loaded": True,
             "tools": True, "is_embedding": False},
            {"server": hot, "name": "tool-model", "loaded": True,
             "tools": True, "is_embedding": False},
        ]
        Router.rankings = [{"server": kindi, "model": "bonsai2-2b"},
                           {"server": hot, "model": "tool-model"}]
        Backend.errors = {self.hot.server_port: (503, b'{"error":"unavailable"}')}
        with mock.patch.object(direct, "KINDI_READ_TIMEOUT", 0.2):
            with self.assertRaises(HTTPError) as failed:
                self.post({"model": "auto", "messages": [{"role": "user", "content": "hi"}]})
        self.assertEqual(failed.exception.code, 424)
        self.assertEqual(failed.exception.headers["x-should-retry"], "false")
        failed.exception.close()
        self.assertEqual(requests, ["/v1/chat/completions"])
        self.assertEqual(len(Backend.requests), 1)

    def test_unreachable_server_is_skipped(self):
        # A port with nothing listening: the connection is refused.
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", 0))
            dead = f"strata+http://127.0.0.1:{probe.getsockname()[1]}"
        hot = Router.inventory["servers"][0]
        Router.inventory["servers"].append(dead)
        Router.inventory["server_status"][dead] = {"up": True}
        Router.inventory["models"].append({"server": dead, "name": "tool-model", "loaded": True,
                                           "tools": True, "is_embedding": False})
        Router.rankings.insert(0, {"server": dead, "model": "tool-model"})
        attempts = self.spy_backends()
        _, answer = self.post({"model": "auto", "messages": [{"role": "user", "content": "First task"}]})
        self.assertEqual(answer["model"], "tool-model")
        self.assertEqual(attempts, [dead, hot])
        attempts.clear()
        self.post({"model": "auto", "messages": [{"role": "user", "content": "Second task"}]})
        self.assertEqual(attempts, [hot], "a server that just failed was tried again")
        # Once SKIP_SECONDS have passed, it is tried again.
        attempts.clear()
        with mock.patch.object(direct, "SKIP_SECONDS", 0):
            self.post({"model": "auto", "messages": [{"role": "user", "content": "Third task"}]})
        self.assertEqual(attempts, [dead, hot])

    def test_a_failed_server_is_still_tried_when_nothing_else_is_left(self):
        hot = Router.inventory["servers"][0]
        direct.Handler.dispatcher.mark_failed(hot)
        attempts = self.spy_backends()
        _, answer = self.post({"model": "tool-model", "messages": []})
        self.assertEqual((answer["model"], attempts), ("tool-model", [hot]))
        attempts.clear()
        self.post({"model": "auto", "messages": [{"role": "user", "content": "Back again"}]})
        self.assertEqual(attempts, [hot], "a server that answered stayed on the skip list")

    def test_pinned_task_falls_back_when_its_server_fails(self):
        hot, cold = Router.inventory["servers"]
        first_user = {"role": "user", "content": "Keep working on this task"}
        self.post({"model": "auto", "messages": [first_user]})
        dispatcher = direct.Handler.dispatcher
        real_open = dispatcher.open_backend
        attempts = []

        def fail_hot(entry, body):
            attempts.append(entry["server"])
            if entry["server"] == hot:
                raise OSError("server is unreachable")
            return real_open(entry, body)

        later = {"model": "auto", "messages": [first_user,
                 {"role": "assistant", "content": "step one"},
                 {"role": "user", "content": "continue"}]}
        with mock.patch.object(dispatcher, "open_backend", side_effect=fail_hot):
            _, answer = self.post(later)
            self.assertEqual(answer["model"], "other-model")
            self.assertEqual(attempts, [hot, cold])
            attempts.clear()
            self.post(later)
            self.assertEqual(attempts, [cold], "the task was not pinned to the healthy fallback")

    def test_incomplete_backend_stream_is_quarantined(self):
        hot, cold = Router.inventory["servers"]
        original = Backend.do_POST

        def drop_stream(handler):
            if handler.server.server_port != self.hot.server_port:
                return original(handler)
            handler.rfile.read(int(handler.headers["Content-Length"]))
            handler.send_response(200)
            handler.send_header("Content-Type", "text/event-stream")
            handler.send_header("Transfer-Encoding", "chunked")
            handler.end_headers()
            handler.wfile.write(b"7\r\npartial\r\n")
            handler.wfile.flush()
            handler.close_connection = True  # no terminating chunk

        body = {"model": "auto", "messages": [{"role": "user", "content": "Stream this"}],
                "stream": True}
        request = Request(self.base + "/v1/chat/completions",
                          data=json.dumps(body).encode(),
                          headers={"Content-Type": "application/json"})
        handler_errors = []
        with mock.patch.object(Backend, "do_POST", drop_stream), \
                mock.patch.object(self.proxy, "handle_error",
                                  side_effect=lambda *args: handler_errors.append(args)):
            with urlopen(request, timeout=5) as response:
                # The client must see a broken response, not a short answer.
                with self.assertRaises(http.client.IncompleteRead) as broken:
                    response.read()
                self.assertEqual(broken.exception.partial, b"partial")
            self.assertFalse(handler_errors, "the incomplete stream escaped the handler")
            self.assertIn(hot, direct.Handler.dispatcher._failed)
            attempts = self.spy_backends()
            _, answer = self.post({"model": "auto", "messages": body["messages"]})
            self.assertEqual(answer["model"], "other-model")
            self.assertEqual(attempts, [cold])

    def test_short_backend_body_reaches_the_client_as_incomplete(self):
        hot, cold = Router.inventory["servers"]
        original = Backend.do_POST

        def short_body(handler):
            if handler.server.server_port != self.hot.server_port:
                return original(handler)
            handler.rfile.read(int(handler.headers["Content-Length"]))
            handler.send_response(200)
            handler.send_header("Content-Type", "application/json")
            handler.send_header("Content-Length", "500")
            handler.end_headers()
            handler.wfile.write(b'{"choices": [{"message": {"content": "par')
            handler.wfile.flush()
            handler.close_connection = True

        with mock.patch.object(Backend, "do_POST", short_body):
            with self.assertRaises(http.client.IncompleteRead) as broken:
                self.post({"model": "tool-model", "messages": []})
        self.assertTrue(broken.exception.partial.startswith(b'{"choices"'))
        self.assertIn(hot, direct.Handler.dispatcher._failed)

    def test_eof_delimited_json_must_be_complete(self):
        hot = Router.inventory["servers"][0]
        original = Backend.do_POST

        def unframed(handler):
            if handler.server.server_port != self.hot.server_port:
                return original(handler)
            body = json.loads(handler.rfile.read(int(handler.headers["Content-Length"])))
            data = (b'{"model":"tool-model","choices":[]}' if body["messages"][0]["content"] == "valid"
                    else b'{"choices": [{"message": {"content": "par')
            handler.send_response(200)
            handler.send_header("Content-Type", "application/json")
            handler.end_headers()  # no Content-Length or Transfer-Encoding
            handler.wfile.write(data)
            handler.wfile.flush()
            handler.close_connection = True

        with mock.patch.object(Backend, "do_POST", unframed):
            _, answer = self.post({"model": "tool-model", "messages": [
                {"role": "user", "content": "valid"}]})
            self.assertEqual(answer["model"], "tool-model")
            with self.assertRaises(http.client.IncompleteRead):
                self.post({"model": "tool-model", "messages": [
                    {"role": "user", "content": "cut off"}]})
        self.assertIn(hot, direct.Handler.dispatcher._failed)

    def test_eof_delimited_sse_needs_done(self):
        hot = Router.inventory["servers"][0]
        original = Backend.do_POST

        def unframed(handler):
            if handler.server.server_port != self.hot.server_port:
                return original(handler)
            handler.rfile.read(int(handler.headers["Content-Length"]))
            handler.send_response(200)
            handler.send_header("Content-Type", "text/event-stream")
            handler.end_headers()  # no Content-Length or Transfer-Encoding
            handler.wfile.write(b'data: {"chunk":1}\n\n')
            handler.wfile.flush()
            handler.close_connection = True

        request = Request(self.base + "/v1/chat/completions",
                          data=json.dumps({"model": "tool-model", "messages": [], "stream": True}).encode(),
                          headers={"Content-Type": "application/json"})
        with mock.patch.object(Backend, "do_POST", unframed):
            with urlopen(request, timeout=5) as response:
                with self.assertRaises(http.client.IncompleteRead):
                    response.read()
        self.assertIn(hot, direct.Handler.dispatcher._failed)

    def test_done_marker_split_across_backend_reads(self):
        done = direct._SSEDone()
        done.feed(b'data: {"chunk":1}\n\ndata: [DO')
        self.assertFalse(done.seen)
        done.feed(b'NE]\r\n\r\n')
        self.assertTrue(done.seen)

    def test_done_marker_without_a_line_end_counts_at_eof(self):
        done = direct._SSEDone()
        done.feed(b'data: {"chunk":1}\n\ndata: [DONE]')
        self.assertFalse(done.seen)
        self.assertTrue(done.finish())
        cut = direct._SSEDone()
        cut.feed(b'data: {"chunk":1}\n\ndata: [DO')
        self.assertFalse(cut.finish(), "a cut-off [DONE] was accepted")
        long_line = direct._SSEDone()
        long_line.feed(b"data: " + b"x" * 200)
        self.assertFalse(long_line.finish())

    def unframed_sse(self, data):
        """A backend that streams SSE without framing and then closes."""
        original = Backend.do_POST

        def handler_fn(handler):
            if handler.server.server_port != self.hot.server_port:
                return original(handler)
            handler.rfile.read(int(handler.headers["Content-Length"]))
            handler.send_response(200)
            handler.send_header("Content-Type", "text/event-stream")
            handler.end_headers()
            handler.wfile.write(data)
            handler.wfile.flush()
            handler.close_connection = True
        return mock.patch.object(Backend, "do_POST", handler_fn)

    def stream_request(self):
        return Request(self.base + "/v1/chat/completions",
                       data=json.dumps({"model": "tool-model", "messages": [], "stream": True}).encode(),
                       headers={"Content-Type": "application/json"})

    def test_eof_delimited_sse_with_a_final_done_and_no_line_end(self):
        hot = Router.inventory["servers"][0]
        with self.unframed_sse(b'data: {"chunk":1}\n\ndata: [DONE]'):
            with urlopen(self.stream_request(), timeout=5) as response:
                self.assertTrue(response.read().endswith(b"data: [DONE]"))
        self.assertNotIn(hot, direct.Handler.dispatcher._failed)

    def test_framed_sse_without_done_is_complete(self):
        # Chunked encoding marks the end, so [DONE] is not required.
        hot = Router.inventory["servers"][0]
        original = Backend.do_POST
        event = b'data: {"choices":[{"delta":{"content":"hi"},"finish_reason":"stop"}]}\n\n'

        def chunked(handler):
            if handler.server.server_port != self.hot.server_port:
                return original(handler)
            handler.rfile.read(int(handler.headers["Content-Length"]))
            handler.send_response(200)
            handler.send_header("Content-Type", "text/event-stream")
            handler.send_header("Transfer-Encoding", "chunked")
            handler.end_headers()
            handler.wfile.write(b"%x\r\n%s\r\n0\r\n\r\n" % (len(event), event))
            handler.wfile.flush()
            handler.close_connection = True

        with mock.patch.object(Backend, "do_POST", chunked):
            with urlopen(self.stream_request(), timeout=5) as response:
                self.assertEqual(response.read(), event)
        self.assertNotIn(hot, direct.Handler.dispatcher._failed)

    def test_complete_responses_are_chunked_and_the_connection_kept(self):
        connection = http.client.HTTPConnection("127.0.0.1", self.proxy.server_port, timeout=5)
        try:
            for content in ("one", "two"):
                connection.request("POST", "/v1/chat/completions",
                                   json.dumps({"model": "tool-model", "messages": [
                                       {"role": "user", "content": content}]}),
                                   {"Content-Type": "application/json"})
                response = connection.getresponse()
                self.assertEqual(response.getheader("Transfer-Encoding"), "chunked")
                self.assertEqual(json.loads(response.read())["model"], "tool-model")
            # An error is answered with Connection: close (the body may be unread).
            connection.request("POST", "/nowhere", b"{}", {"Content-Type": "application/json"})
            response = connection.getresponse()
            response.read()
            self.assertEqual((response.status, response.getheader("Connection")), (404, "close"))
        finally:
            connection.close()

    def pin(self, server, name, first_user):
        dispatcher = direct.Handler.dispatcher
        session = dispatcher.pin_key({"model": "auto", "messages": [first_user]})
        dispatcher._sessions[session] = (server, name, direct.time.monotonic())

    def test_pinned_fallback_follows_the_router_ranking(self):
        hot = Router.inventory["servers"][0]
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", 0))
            dead = f"strata+http://127.0.0.1:{probe.getsockname()[1]}"
        Router.inventory["servers"].append(dead)
        Router.inventory["server_status"][dead] = {"up": True}
        # Inventory order puts the small model first; the router ranks big-b first.
        Router.inventory["models"] = [
            {"server": dead, "name": "big-a", "loaded": True, "tools": True},
            {"server": hot, "name": "tiny-1b", "loaded": True, "tools": True},
            {"server": hot, "name": "big-b", "loaded": False, "tools": True}]
        Router.rankings = [{"server": dead, "model": "big-a"},
                           {"server": hot, "model": "big-b"},
                           {"server": hot, "model": "tiny-1b"}]
        first_user = {"role": "user", "content": "A long agent task"}
        self.pin(dead, "big-a", first_user)
        attempts = self.spy_backends()
        later = {"model": "auto", "tools": [{"type": "function"}],
                 "messages": [first_user, {"role": "assistant", "content": "step"},
                              {"role": "user", "content": "continue"}]}
        _, answer = self.post(later)
        self.assertEqual((answer["model"], attempts), ("big-b", [dead, hot]))
        # The task is now pinned to the fallback, without asking the router.
        attempts.clear()
        Router.requests.clear()
        _, answer = self.post(later)
        self.assertEqual((answer["model"], attempts), ("big-b", [hot]))
        self.assertFalse([r for r in Router.requests if r[1] == "/routing/explain"])

    def test_pinned_replica_error_falls_back_instead_of_failing(self):
        hot, cold = Router.inventory["servers"]
        first_user = {"role": "user", "content": "Another task"}
        self.pin(hot, "tool-model", first_user)
        Backend.errors[self.hot.server_port] = (503, b'{"error": "busy"}')
        _, answer = self.post({"model": "auto", "messages": [first_user]})
        self.assertEqual(answer["model"], "other-model")
        self.assertEqual([req[0] for req in Backend.requests],
                         [self.hot.server_port, self.cold.server_port])

    def twins(self):
        """tool-model on both servers, loaded on both."""
        hot, cold = Router.inventory["servers"]
        for entry in Router.inventory["models"]:
            entry["loaded"] = True
        Router.inventory["models"].append({"server": cold, "name": "tool-model", "loaded": True,
                                           "tools": True, "is_embedding": False})
        return hot, cold

    def test_a_named_model_takes_its_idle_replica(self):
        hot, cold = self.twins()
        dispatcher = direct.Handler.dispatcher
        busy = dispatcher.count_request("r1", {"server": hot, "name": "tool-model"})
        for text in ("one", "two", "three"):
            self.post({"model": "tool-model", "messages": [{"role": "user", "content": text}]})
        self.assertEqual({r[0] for r in Backend.requests}, {self.cold.server_port})
        dispatcher.uncount_request(busy)
        self.assertEqual(dispatcher._active, {})
        # What other CTs have in flight comes with the router's inventory.
        dispatcher._inventory = None
        Router.inventory["load"], Router.inventory["slots"] = {cold: 2}, {cold: 1, hot: 1}
        Backend.requests.clear()
        self.post({"model": "tool-model", "messages": [{"role": "user", "content": "four"}]})
        self.assertEqual(Backend.requests[0][0], self.hot.server_port)

    def test_a_named_conversation_keeps_its_replica(self):
        self.twins()
        body = {"model": "tool-model", "messages": [{"role": "user", "content": "Long task"}]}
        for _ in range(4):
            self.post(body)
        self.assertEqual(len({r[0] for r in Backend.requests}), 1)

    def test_equal_replicas_take_turns(self):
        self.twins()
        for text in "abcd":
            self.post({"model": "tool-model", "messages": [{"role": "user", "content": text}]})
        ports = [r[0] for r in Backend.requests]
        self.assertEqual(sorted(ports), sorted([self.hot.server_port, self.cold.server_port] * 2))

    def test_failed_requests_are_uncounted(self):
        Backend.errors = {self.hot.server_port: (500, b"{}"), self.cold.server_port: (500, b"{}")}
        with self.assertRaises(HTTPError) as context:
            self.post({"model": "auto", "messages": [{"role": "user", "content": "x"}]})
        context.exception.close()
        deadline = time.time() + 2
        while direct.Handler.dispatcher._active and time.time() < deadline:
            time.sleep(0.01)
        self.assertEqual(direct.Handler.dispatcher._active, {})

    def test_an_older_router_gets_no_reports_or_placements(self):
        self.post({"model": "auto", "messages": [{"role": "user", "content": "x"}]})
        time.sleep(0.1)
        self.assertNotIn(direct.Handler.dispatcher.client_id, Router.clients)

    def test_a_placement_that_fails_falls_back_to_the_ranking(self):
        Router.inventory["leases"] = True
        real = direct.request_json

        def fail_place(url, *args, **kwargs):
            if url.endswith("/routing/place"):
                raise URLError("no")
            return real(url, *args, **kwargs)
        with mock.patch.object(direct, "request_json", fail_place), self.assertLogs(direct.LOG, "WARNING"):
            _, answer = self.post({"model": "auto", "messages": [{"role": "user", "content": "x"}]})
        self.assertEqual(answer["model"], "tool-model")
        self.assertIn("/routing/explain", {r[1] for r in Router.requests})

    def test_model_list_offers_subagent_when_the_router_does(self):
        hot, cold = Router.inventory["servers"]
        dispatcher = direct.Handler.dispatcher
        self.assertNotIn("subagent", {m["id"] for m in dispatcher.model_list()["data"]})
        Router.inventory["models"][0]["served_context_length"] = 32768
        Router.inventory["models"][1]["served_context_length"] = 65536
        Router.inventory["subagents"] = {"enabled": True, "models": ["tool-model", "other-model"]}
        Router.inventory["slots"] = {hot: 4, cold: 1}
        dispatcher._inventory = None
        self.assertEqual(next(m for m in dispatcher.model_list()["data"] if m["id"] == "subagent"),
                         {"id": "subagent", "object": "model", "context_length": 32768, "slots": 5})

    def add_unusable(self, name, **fields):
        """A loaded model on the hot server that the router ranks first."""
        hot = Router.inventory["servers"][0]
        Router.inventory["models"].insert(0, {"server": hot, "name": name, "loaded": True,
                                              "is_embedding": False, **fields})
        Router.rankings.insert(0, {"server": hot, "model": name})
        Router.extra_models = (name,)

    def test_a_model_without_tools_is_never_used(self):
        # AirLLM's shape: no tools. Not even for a request that offers none.
        self.add_unusable("airllm-72b", tools=False, context_length=2048)
        attempts = self.spy_backends()
        _, answer = self.post({"model": "auto", "messages": [{"role": "user", "content": "Summarize"}]})
        self.assertNotEqual(answer["model"], "airllm-72b")
        self.assertTrue(attempts)
        self.assertNotIn("airllm-72b", [m["name"] for m in direct.Handler.dispatcher.candidates(
            {"model": "auto", "messages": [{"role": "user", "content": "x"}]})])

    def test_a_model_with_too_little_context_is_never_used(self):
        direct.Handler.dispatcher.min_context = 64000
        self.add_unusable("small-ctx", tools=True, context_length=8192)
        names = [m["name"] for m in direct.Handler.dispatcher.candidates(
            {"model": "auto", "messages": [{"role": "user", "content": "x"}]})]
        self.assertNotIn("small-ctx", names)
        # Unknown context (None) and enough context are both usable.
        self.assertIn("tool-model", names)
        Router.inventory["models"][0]["context_length"] = 65536
        direct.Handler.dispatcher._inventory = None
        self.assertIn("small-ctx", [m["name"] for m in direct.Handler.dispatcher.candidates(
            {"model": "auto", "messages": [{"role": "user", "content": "y"}]})])

    def test_a_model_served_with_too_little_context_is_never_used(self):
        dispatcher = direct.Handler.dispatcher
        dispatcher.min_context = 64000
        self.add_unusable("small-window", tools=True, context_length=131072, served_context_length=4096)
        entry = Router.inventory["models"][0]
        attempts = self.spy_backends()
        _, answer = self.post({"model": "auto", "messages": [{"role": "user", "content": "x"}]})
        self.assertNotEqual(answer["model"], "small-window")
        self.assertTrue(attempts)
        self.assertNotIn("small-window", {m["id"] for m in dispatcher.model_list()["data"]})
        del attempts[:]
        with self.assertRaises(HTTPError) as refused:
            self.post({"model": "small-window", "messages": [{"role": "user", "content": "x"}]})
        self.assertEqual(refused.exception.code, 503)
        refused.exception.close()
        self.assertEqual(attempts, [])
        # The minimum itself, and a server that does not report its window, are usable.
        for served, usable in ((63999, False), (64000, True), (None, True)):
            entry["served_context_length"] = served
            self.assertIs(dispatcher.usable(entry), usable, served)

    def test_naming_an_unusable_model_is_refused_not_rerouted(self):
        self.add_unusable("airllm-72b", tools=False)
        attempts = self.spy_backends()
        with self.assertRaises(HTTPError) as refused:
            self.post({"model": "airllm-72b", "messages": [{"role": "user", "content": "hi"}]})
        self.assertEqual(refused.exception.code, 503)
        self.assertIn("tool support", json.loads(refused.exception.read())["error"]["message"])
        refused.exception.close()
        self.assertEqual(attempts, [])

    def test_model_list_leaves_out_unusable_models(self):
        self.add_unusable("airllm-72b", tools=False)
        with urlopen(self.base + "/v1/models", timeout=5) as response:
            names = {m["id"] for m in json.load(response)["data"]}
        self.assertNotIn("airllm-72b", names)
        self.assertIn("tool-model", names)

    def listed_contexts(self):
        direct.Handler.dispatcher._inventory = None
        with urlopen(self.base + "/v1/models", timeout=5) as response:
            return {m["id"]: m.get("context_length") for m in json.load(response)["data"]}

    def test_model_list_reports_the_served_context(self):
        # Hermes, without a context_length pin, takes its window from here.
        direct.Handler.dispatcher.min_context = direct.Handler.dispatcher.assumed_context = 64000
        models = Router.inventory["models"]
        models[0]["served_context_length"] = 262144   # LM Studio's loaded instance
        contexts = self.listed_contexts()
        self.assertEqual(contexts["tool-model"], 262144)
        # A server that reports only the model's limit counts as the floor;
        # auto and a tier alias may land on either model.
        self.assertEqual((contexts["other-model"], contexts["auto"], contexts["large"]), (64000,) * 3)
        models[1]["served_context_length"] = 131072
        contexts = self.listed_contexts()
        self.assertEqual((contexts["other-model"], contexts["auto"], contexts["small"]), (131072,) * 3)
        # A replica that serves less lowers its model's window.
        Router.inventory["models"].append({"server": models[1]["server"], "name": "tool-model",
                                           "tools": True, "is_embedding": False,
                                           "served_context_length": 98304})
        self.assertEqual(self.listed_contexts()["tool-model"], 98304)

    def test_auto_assumes_the_pool_default_but_never_past_the_model_limit(self):
        dispatcher = direct.Handler.dispatcher
        dispatcher.min_context, dispatcher.assumed_context = 32768, 65536
        models = Router.inventory["models"]
        models[0].update(context_length=262144)          # a limit only: Ollama without num_ctx
        models[1].update(context_length=40960)           # a model that cannot hold 65536
        contexts = self.listed_contexts()
        self.assertEqual((contexts["tool-model"], contexts["other-model"], contexts["auto"]),
                         (65536, 40960, 40960))
        models[0]["served_context_length"] = 131072      # Strata started with --context 131072
        self.assertEqual(self.listed_contexts()["tool-model"], 131072)

    def test_model_list_reports_nothing_unknown_without_a_floor(self):
        Router.extra_models = ("openai/gpt-example",)
        contexts = self.listed_contexts()
        self.assertEqual(set(contexts.values()), {None})
        Router.inventory["models"][0]["served_context_length"] = 65536
        contexts = self.listed_contexts()
        self.assertEqual((contexts["tool-model"], contexts["auto"], contexts["openai/gpt-example"]),
                         (65536, None, None))

    def test_main_reads_auto_as_hermes_minimum(self):
        with tempfile.TemporaryDirectory() as root:
            etc, home = pathlib.Path(root, "etc"), pathlib.Path(root, "home")
            etc.mkdir()
            home.mkdir()
            (etc / "settings").write_text("ROUTER_URL=http://r:8000\nHERMES_CONTEXT_LENGTH=auto\n")
            (home / ".env").write_text("ROUTER_API_KEY=k\n")
            env = {"HERMES_ETC": str(etc), "HERMES_HOME": str(home)}
            with mock.patch.dict("os.environ", env), \
                    mock.patch.object(direct, "DispatchServer"), \
                    mock.patch.object(direct.logging, "basicConfig"):
                direct.main()
            self.assertEqual((direct.Handler.dispatcher.min_context,
                              direct.Handler.dispatcher.assumed_context), (64000, 65536))
            # OpenClaw and OpenCode take a lower minimum from their unit.
            with mock.patch.dict("os.environ", dict(env, DIRECT_AUTO_MIN_CONTEXT="32768")), \
                    mock.patch.object(direct, "DispatchServer"), \
                    mock.patch.object(direct.logging, "basicConfig"):
                direct.main()
            self.assertEqual((direct.Handler.dispatcher.min_context,
                              direct.Handler.dispatcher.assumed_context), (32768, 65536))

    def test_main_reads_the_context_floor_from_the_settings(self):
        with tempfile.TemporaryDirectory() as root:
            etc, home = pathlib.Path(root, "etc"), pathlib.Path(root, "home")
            etc.mkdir()
            home.mkdir()
            (etc / "settings").write_text("ROUTER_URL=http://r:8000\nHERMES_CONTEXT_LENGTH=65536\n")
            (home / ".env").write_text("ROUTER_API_KEY=k\n")
            (etc / "targets").write_text("strata-a=strata+http://10.0.0.5:8080\n")
            env = {"HERMES_ETC": str(etc), "HERMES_HOME": str(home)}
            with mock.patch.dict("os.environ", env), \
                    mock.patch.object(direct, "DispatchServer"), \
                    mock.patch.object(direct.logging, "basicConfig"):
                direct.main()
            self.assertEqual(direct.Handler.dispatcher.min_context, 65536)
            self.assertEqual(direct.Handler.dispatcher.targets, {"strata-a": "strata+http://10.0.0.5:8080"})
            (etc / "settings").write_text("ROUTER_URL=http://r:8000\nHERMES_CONTEXT_LENGTH=lots\n")
            with mock.patch.dict("os.environ", env), \
                    mock.patch.object(direct, "DispatchServer"), \
                    mock.patch.object(direct.logging, "basicConfig"), \
                    self.assertRaises(SystemExit):
                direct.main()

    def test_main_takes_another_targets_files(self):
        # The OpenClaw target runs this dispatcher with its own settings,
        # router key file and context setting.
        with tempfile.TemporaryDirectory() as root:
            etc = pathlib.Path(root, "openclaw-target")
            etc.mkdir()
            (etc / "settings").write_text(
                "ROUTER_URL=http://r:8000\nHERMES_CONTEXT_LENGTH=99999\nOPENCLAW_CONTEXT_LENGTH=40000\n")
            (etc / "router.env").write_text("ROUTER_API_KEY=openclaw-key\n")
            (etc / "backend-keys").write_text("STRATA_API_KEY=sk-b\n")
            env = {"DIRECT_ETC": str(etc), "DIRECT_SECRETS_FILE": str(etc / "router.env"),
                   "DIRECT_CONTEXT_SETTING": "OPENCLAW_CONTEXT_LENGTH",
                   "HERMES_ETC": str(pathlib.Path(root, "missing")), "HERMES_HOME": str(pathlib.Path(root, "none"))}
            with mock.patch.dict("os.environ", env), \
                    mock.patch.object(direct, "DispatchServer"), \
                    mock.patch.object(direct.logging, "basicConfig"):
                direct.main()
            dispatcher = direct.Handler.dispatcher
            self.assertEqual(dispatcher.min_context, 40000)
            self.assertEqual(dispatcher.router_key, "openclaw-key")
            self.assertEqual(dispatcher.backend_keys, {"STRATA_API_KEY": "sk-b"})
            self.assertEqual(dispatcher.router_url, "http://r:8000")

    def test_connect_timeout_is_short_and_read_timeout_long(self):
        made = []
        real = socket.create_connection

        def spy(address, timeout, *args, **kwargs):
            sock = real(address, timeout, *args, **kwargs)
            made.append((timeout, sock))
            return sock
        request = Request(f"http://127.0.0.1:{self.hot.server_port}/v1/chat/completions",
                          data=b'{"model": "tool-model", "messages": []}',
                          headers={"Content-Type": "application/json"})
        with mock.patch("socket.create_connection", spy):
            with direct.BACKEND.open(request, timeout=direct.READ_TIMEOUT) as response:
                self.assertEqual(made[0][1].gettimeout(), direct.READ_TIMEOUT)
                response.read()
        self.assertEqual(made[0][0], direct.CONNECT_TIMEOUT)
        self.assertLess(direct.CONNECT_TIMEOUT, direct.READ_TIMEOUT)

    def test_sse_is_forwarded_before_completion(self):
        body = {"model": "tool-model", "messages": [], "stream": True}
        request = Request(self.base + "/v1/chat/completions", data=json.dumps(body).encode(),
                          headers={"Content-Type": "application/json"})
        with urlopen(request, timeout=2) as response:
            self.assertEqual(response.readline(), b'data: {"chunk":1}\n')
            Backend.stream_gate.set()
            self.assertIn(b"[DONE]", response.read())


class TestDirectTargets(unittest.TestCase):
    """Targets picked by name in Hermes bypass the router completely."""

    @classmethod
    def setUpClass(cls):
        cls.backend = serve(Backend)
        cls.router = serve(Router)
        cls.proxy = serve(direct.Handler)

    @classmethod
    def tearDownClass(cls):
        for server in (cls.proxy, cls.router, cls.backend):
            server.shutdown()
            server.server_close()

    def setUp(self):
        Backend.requests = []
        Backend.errors = {}
        Backend.models, Backend.shows, Backend.lmstudio = None, {}, {}
        Router.requests = []
        port = self.backend.server_port
        self.strata = f"strata+http://127.0.0.1:{port}"
        self.ollama = f"http://127.0.0.1:{port}"
        self.lmstudio = f"lmstudio+http://127.0.0.1:{port}"
        self.dispatcher(f"http://127.0.0.1:{self.router.server_port}")
        self.base = f"http://127.0.0.1:{self.proxy.server_port}"

    def dispatcher(self, router_url):
        direct.Handler.dispatcher = direct.Dispatcher(
            router_url, "router-secret",
            {"STRATA_API_KEY": "backend-secret", "LMSTUDIO_API_TOKEN": "lm-secret"}, 65536,
            {"strata-a": self.strata, "ollama-b": self.ollama, "lm-c": self.lmstudio})

    def get(self, path):
        with urlopen(self.base + path, timeout=5) as response:
            return json.load(response)

    def chat(self, target, body):
        request = Request(f"{self.base}/t/{target}/v1/chat/completions",
                          data=json.dumps(body).encode(),
                          headers={"Content-Type": "application/json"})
        with urlopen(request, timeout=5) as response:
            return response, json.load(response)

    def test_a_target_lists_its_own_models_with_its_key(self):
        listed = self.get("/t/strata-a/v1/models")
        self.assertEqual([m["id"] for m in listed["data"]], ["tool-model", "other-model"])
        self.assertEqual(Backend.requests[-1][1:3], ("/v1/models", "Bearer backend-secret"))
        self.assertEqual(Router.requests, [])

    def contexts(self, target):
        return {m["id"]: m.get("context_length") for m in self.get(f"/t/{target}/v1/models")["data"]}

    def cache(self, *models):
        dispatcher = direct.Handler.dispatcher
        dispatcher._inventory = {"models": list(models)}
        dispatcher._inventory_time = direct.time.monotonic()

    def test_a_target_listing_reads_contexts_from_the_server(self):
        Backend.models = [{"id": "a", "context_length": 131072}, {"id": "b", "max_model_len": 98304},
                          {"id": "c", "meta": {"n_ctx": 262144, "n_ctx_train": 1048576}},
                          {"id": "d", "context_length": "junk", "meta": []}]
        # An older inventory does not override what the server says now.
        self.cache({"server": self.strata, "name": "a", "served_context_length": 32768})
        self.assertEqual(self.contexts("strata-a"), {"a": 131072, "b": 98304, "c": 262144, "d": 65536})
        self.assertEqual(Router.requests, [])

    def test_an_ollama_listing_reads_api_show(self):
        Backend.shows = {
            "llama3:8b": {"model_info": {"llama.context_length": 131072}, "parameters": "stop x\nnum_ctx 98304"},
            # Only the model's limit: it caps the assumed window.
            "gemma4:12b": {"model_info": {"gemma4.context_length": 8192}, "parameters": None}}
        self.assertEqual(self.contexts("ollama-b"), {"llama3:8b": 98304, "gemma4:12b": 8192})
        self.assertEqual(Router.requests, [])

    def test_an_unanswered_context_comes_from_a_recent_inventory_only(self):
        dispatcher = direct.Handler.dispatcher
        self.assertEqual(self.contexts("ollama-b"), {"llama3:8b": 65536, "gemma4:12b": 65536})
        self.cache({"server": self.ollama, "name": "llama3:8b", "served_context_length": 262144},
                   {"server": self.strata, "name": "gemma4:12b", "served_context_length": 131072})
        self.assertEqual(self.contexts("ollama-b"), {"llama3:8b": 262144, "gemma4:12b": 65536})
        dispatcher._inventory_time -= direct.CACHED_INVENTORY_SECONDS
        self.assertEqual(self.contexts("ollama-b"), {"llama3:8b": 65536, "gemma4:12b": 65536})
        self.assertEqual(Router.requests, [])

    def test_a_hung_api_show_does_not_hold_the_listing(self):
        release = threading.Event()
        self.addCleanup(release.set)
        real = direct.request_json

        def request_json(url, *args, **kwargs):
            if url.endswith("/api/show"):
                release.wait(5)
                raise TimeoutError("hung")
            return real(url, *args, **kwargs)

        with mock.patch.object(direct, "request_json", request_json), \
                mock.patch.object(direct, "CONTEXT_SECONDS", 0.2):
            began = time.monotonic()
            self.assertEqual(self.contexts("ollama-b"), {"llama3:8b": 65536, "gemma4:12b": 65536})
            self.assertLess(time.monotonic() - began, 2)

    def lm_model(self, key, *instances):
        return {"key": key, "max_context_length": 262144, "loaded_instances": [
            {"id": name, "config": {"context_length": context, "parallel": parallel}}
            for name, context, parallel in instances]}

    def test_an_lmstudio_listing_reads_the_loaded_instance(self):
        Backend.models = [{"id": "tool-model"}, {"id": "tool-model:2"}, {"id": "cold"}]
        Backend.lmstudio = {"/api/v1/models": {"models": [
            self.lm_model("tool-model", ("tool-model", 262144, 1), ("tool-model:2", 131072, 1)),
            self.lm_model("cold")]}}
        self.assertEqual(self.contexts("lm-c"), {"tool-model": 131072, "tool-model:2": 131072, "cold": 65536})
        self.assertEqual(Backend.requests[-1][1:3], ("/api/v1/models", "Bearer lm-secret"))
        self.assertEqual(Router.requests, [])

    def test_lmstudio_slots_share_the_context_unless_the_router_says_unified(self):
        Backend.models = [{"id": "tool-model"}]
        Backend.lmstudio = {"/api/v1/models": {"models": [
            self.lm_model("tool-model", ("tool-model", 262144, 4))]}}
        old = Router.inventory
        self.addCleanup(setattr, Router, "inventory", old)
        for served, expected in ((262144, 262144), (65536, 65536)):
            Router.inventory = {"enabled": True, "servers": [self.lmstudio],
                                "server_status": {self.lmstudio: {"up": True}},
                                "models": [{"server": self.lmstudio, "name": "tool-model",
                                            "served_context_length": served}]}
            self.dispatcher(f"http://127.0.0.1:{self.router.server_port}")
            self.assertEqual(self.contexts("lm-c"), {"tool-model": expected})
        with socket.socket() as unused:
            unused.bind(("127.0.0.1", 0))
            self.dispatcher(f"http://127.0.0.1:{unused.getsockname()[1]}")
        self.assertEqual(self.contexts("lm-c"), {"tool-model": 65536})

    def test_an_older_lmstudio_gives_only_the_model_limit(self):
        Backend.models = [{"id": "small"}, {"id": "big"}]
        Backend.lmstudio = {"/api/v0/models": {"data": [
            {"id": "small", "max_context_length": 8192}, {"id": "big", "max_context_length": 262144}]}}
        self.assertEqual(self.contexts("lm-c"), {"small": 8192, "big": 65536})

    def test_an_ollama_target_lists_api_tags_without_a_key(self):
        listed = self.get("/t/ollama-b/v1/models")
        self.assertEqual([m["id"] for m in listed["data"]], ["llama3:8b", "gemma4:12b"])
        self.assertEqual(Backend.requests[0][1:3], ("/api/tags", None))
        self.assertEqual({r[1:3] for r in Backend.requests[1:]}, {("/api/show", None)})

    def test_chat_goes_to_the_target_only(self):
        response, data = self.chat("strata-a", {"model": "other-model", "messages": []})
        self.assertEqual(data["model"], "other-model")
        self.assertEqual(response.headers["X-Hermes-Direct-Server"], self.strata)
        port, path, auth, body = Backend.requests[-1]
        self.assertEqual((path, auth, body["model"]), ("/v1/chat/completions", "Bearer backend-secret", "other-model"))
        self.assertEqual(Router.requests, [])

    def test_targets_work_while_the_router_is_down(self):
        with socket.socket() as unused:
            unused.bind(("127.0.0.1", 0))
            dead = f"http://127.0.0.1:{unused.getsockname()[1]}"
        self.dispatcher(dead)
        self.assertEqual(len(self.get("/t/strata-a/v1/models")["data"]), 2)
        _, data = self.chat("strata-a", {"model": "tool-model", "messages": []})
        self.assertEqual(data["model"], "tool-model")

    def test_kindi_chat_does_not_wait_for_a_hung_router(self):
        release, entered = threading.Event(), threading.Event()

        class HungRouter(Quiet):
            def do_GET(self):
                entered.set()
                release.wait(3)

        router = serve(HungRouter)
        self.addCleanup(router.server_close)
        self.addCleanup(router.shutdown)
        kindi = f"kindi+http://127.0.0.1:{self.backend.server_port}"
        direct.Handler.dispatcher = direct.Dispatcher(
            f"http://127.0.0.1:{router.server_port}", "router-secret",
            targets={"kindi-a": kindi})
        try:
            began = time.monotonic()
            _, data = self.chat("kindi-a", {"model": "tool-model", "messages": []})
            self.assertEqual(data["model"], "tool-model")
            self.assertLess(time.monotonic() - began, 1.5)
            self.assertTrue(entered.wait(1))
        finally:
            release.set()

    def test_silent_kindi_returns_nonretryable_error(self):
        requests = []

        class SilentKindi(Quiet):
            def do_POST(self):
                self.rfile.read(int(self.headers["Content-Length"]))
                requests.append(self.path)
                time.sleep(0.8)

        backend = serve(SilentKindi)
        self.addCleanup(backend.server_close)
        self.addCleanup(backend.shutdown)
        kindi = f"kindi+http://127.0.0.1:{backend.server_port}"
        direct.Handler.dispatcher = direct.Dispatcher(
            f"http://127.0.0.1:{self.router.server_port}", "router-secret",
            targets={"kindi-a": kindi})
        with mock.patch.object(direct, "KINDI_READ_TIMEOUT", 0.2), \
                mock.patch.object(direct, "READ_TIMEOUT", 0.1):
            with self.assertRaises(HTTPError) as failed:
                self.chat("kindi-a", {"model": "tool-model", "messages": []})
        self.assertEqual(failed.exception.code, 424)
        self.assertEqual(failed.exception.headers["x-should-retry"], "false")
        error = json.load(failed.exception)["error"]
        self.assertEqual(error["type"], "upstream_no_reply")
        # OpenClaw classifies a message naming a timeout as one, and may retry it.
        self.assertNotRegex(error["message"], r"(?i)timed out|timeout")
        failed.exception.close()
        self.assertEqual(requests, ["/v1/chat/completions"])

    def test_kindi_headers_without_body_remain_nonretryable(self):
        requests = []

        class HeadersOnlyKindi(Quiet):
            def do_POST(self):
                self.rfile.read(int(self.headers["Content-Length"]))
                requests.append(self.path)
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", "10")
                self.end_headers()
                self.wfile.flush()
                time.sleep(0.8)

        backend = serve(HeadersOnlyKindi)
        self.addCleanup(backend.server_close)
        self.addCleanup(backend.shutdown)
        kindi = f"kindi+http://127.0.0.1:{backend.server_port}"
        direct.Handler.dispatcher = direct.Dispatcher(
            f"http://127.0.0.1:{self.router.server_port}", "router-secret",
            targets={"kindi-a": kindi})
        with mock.patch.object(direct, "KINDI_READ_TIMEOUT", 0.2), \
                mock.patch.object(direct, "READ_TIMEOUT", 0.1):
            with self.assertRaises(HTTPError) as failed:
                self.chat("kindi-a", {"model": "tool-model", "messages": []})
        self.assertEqual(failed.exception.code, 424)
        self.assertEqual(failed.exception.headers["x-should-retry"], "false")
        failed.exception.close()
        self.assertEqual(requests, ["/v1/chat/completions"])

    def test_kindi_partial_nonstreaming_body_timeout_remains_nonretryable(self):
        requests = []

        class PartialKindi(Quiet):
            def do_POST(self):
                self.rfile.read(int(self.headers["Content-Length"]))
                requests.append(self.path)
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", "100")
                self.end_headers()
                self.wfile.write(b'{"choices":')
                self.wfile.flush()
                time.sleep(0.8)

        backend = serve(PartialKindi)
        self.addCleanup(backend.server_close)
        self.addCleanup(backend.shutdown)
        kindi = f"kindi+http://127.0.0.1:{backend.server_port}"
        direct.Handler.dispatcher = direct.Dispatcher(
            f"http://127.0.0.1:{self.router.server_port}", "router-secret",
            targets={"kindi-a": kindi})
        with mock.patch.object(direct, "KINDI_READ_TIMEOUT", 0.2):
            with self.assertRaises(HTTPError) as failed:
                self.chat("kindi-a", {"model": "tool-model", "messages": []})
        self.assertEqual(failed.exception.code, 424)
        self.assertEqual(failed.exception.headers["x-should-retry"], "false")
        failed.exception.close()
        self.assertEqual(requests, ["/v1/chat/completions"])

    def test_kindi_dropped_after_headers_is_a_plain_failure(self):
        """A Kindi that sends chunked headers and then drops the connection is
        answered with a 502, not a handler crash that closes the socket."""
        requests = []

        class DroppingKindi(Quiet):
            protocol_version = "HTTP/1.1"

            def do_POST(self):
                self.rfile.read(int(self.headers["Content-Length"]))
                requests.append(self.path)
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Transfer-Encoding", "chunked")
                self.end_headers()
                self.wfile.flush()
                self.connection.shutdown(socket.SHUT_RDWR)

        backend = serve(DroppingKindi)
        self.addCleanup(backend.server_close)
        self.addCleanup(backend.shutdown)
        kindi = f"kindi+http://127.0.0.1:{backend.server_port}"
        direct.Handler.dispatcher = direct.Dispatcher(
            f"http://127.0.0.1:{self.router.server_port}", "router-secret",
            targets={"kindi-a": kindi})
        with self.assertRaises(HTTPError) as failed:
            self.chat("kindi-a", {"model": "tool-model", "messages": [], "stream": True})
        self.assertEqual(failed.exception.code, 502)
        self.assertIn("IncompleteRead", json.load(failed.exception)["error"]["message"])
        failed.exception.close()
        self.assertEqual(requests, ["/v1/chat/completions"])

    def test_kindi_busy_after_no_reply_gets_nothing_until_idle(self):
        """After a request got no reply, nothing more is sent to that Kindi
        while its /health shows work in progress: those requests get a
        retryable 503. Once it is idle, requests go through again."""
        requests, state = [], {"silent": True, "busy": {"phase": "prompt"}}

        class Kindi(Quiet):
            def do_GET(self):
                self.reply(200, {"ok": True, "kindi": "0.4.0", "busy": state["busy"]})

            def do_POST(self):
                self.rfile.read(int(self.headers["Content-Length"]))
                requests.append(self.path)
                if state["silent"]:
                    time.sleep(0.8)
                    return
                self.reply(200, {"model": "tool-model", "choices": []})

            def reply(self, status, payload):
                data = json.dumps(payload).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

        backend = serve(Kindi)
        self.addCleanup(backend.server_close)
        self.addCleanup(backend.shutdown)
        kindi = f"kindi+http://127.0.0.1:{backend.server_port}"
        direct.Handler.dispatcher = direct.Dispatcher(
            f"http://127.0.0.1:{self.router.server_port}", "router-secret",
            targets={"kindi-a": kindi})
        with mock.patch.object(direct, "KINDI_READ_TIMEOUT", 0.2), \
                mock.patch.object(direct, "READ_TIMEOUT", 0.1):
            with self.assertRaises(HTTPError) as failed:
                self.chat("kindi-a", {"model": "tool-model", "messages": []})
            self.assertEqual(failed.exception.code, 424)
            failed.exception.close()
            state["silent"] = False
            with self.assertRaises(HTTPError) as failed:
                self.chat("kindi-a", {"model": "tool-model", "messages": []})
            self.assertEqual(failed.exception.code, 503)
            self.assertEqual(failed.exception.headers["Retry-After"], "15")
            self.assertEqual(json.load(failed.exception)["error"]["type"], "kindi_busy")
            failed.exception.close()
            self.assertEqual(requests, ["/v1/chat/completions"])
            state["busy"] = None
            direct.Handler.dispatcher._kindi_draining[kindi] = (float("-inf"), True)
            _, data = self.chat("kindi-a", {"model": "tool-model", "messages": []})
        self.assertEqual(data["model"], "tool-model")
        self.assertEqual(requests, ["/v1/chat/completions"] * 2)
        self.assertNotIn(kindi, direct.Handler.dispatcher._kindi_draining)

    def test_kindi_draining_needs_a_confirmed_idle_health(self):
        dispatcher = direct.Dispatcher("http://127.0.0.1:1", "router-secret")
        kindi = "kindi+http://127.0.0.1:1"
        dispatcher._kindi_draining[kindi] = (time.monotonic() - 3600, True)
        with mock.patch.object(direct, "request_json", side_effect=[
                {"busy": {"phase": "prompt"}}, OSError("probe failed"),
                http.client.BadStatusLine("broken health reply"), {}, {"busy": None}]):
            for _ in range(4):
                self.assertTrue(dispatcher.kindi_busy(kindi))
                dispatcher._kindi_draining[kindi] = (float("-inf"), True)
            self.assertFalse(dispatcher.kindi_busy(kindi))
        self.assertNotIn(kindi, dispatcher._kindi_draining)

    def test_kindi_newer_busy_request_keeps_gate_closed(self):
        """A newer request may run while the unanswered one is still queued."""
        dispatcher = direct.Dispatcher("http://127.0.0.1:1", "router-secret")
        kindi = "kindi+http://127.0.0.1:1"
        clock = [1000.0]
        responses = iter([{"busy": {"phase": "prompt", "elapsed_s": 3}},
                          {"busy": {"phase": "prompt", "elapsed_s": 1}},
                          {"busy": None}])
        with mock.patch.object(direct.time, "monotonic", lambda: clock[0]), \
                mock.patch.object(direct, "request_json", side_effect=lambda *a, **kw: next(responses)):
            dispatcher.mark_kindi_draining(kindi)
            clock[0] += 600  # ten minutes after the hang-up
            self.assertTrue(dispatcher.kindi_busy(kindi))
            clock[0] += direct.KINDI_HEALTH_CACHE_SECONDS
            self.assertTrue(dispatcher.kindi_busy(kindi))
            clock[0] += direct.KINDI_HEALTH_CACHE_SECONDS
            self.assertFalse(dispatcher.kindi_busy(kindi))
        self.assertNotIn(kindi, dispatcher._kindi_draining)

    def test_kindi_connect_failure_keeps_retryable_status(self):
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", 0))
            dead = f"kindi+http://127.0.0.1:{probe.getsockname()[1]}"
        direct.Handler.dispatcher = direct.Dispatcher(
            f"http://127.0.0.1:{self.router.server_port}", "router-secret",
            targets={"kindi-a": dead})
        with self.assertRaises(HTTPError) as failed:
            self.chat("kindi-a", {"model": "tool-model", "messages": []})
        self.assertEqual(failed.exception.code, 502)
        self.assertIsNone(failed.exception.headers.get("x-should-retry"))
        failed.exception.close()

    def test_connect_timeout_is_distinct_from_post_timeout(self):
        self.assertFalse(direct.uncertain_kindi_timeout(
            URLError(direct.BackendConnectTimeout("connect timed out"))))
        self.assertTrue(direct.uncertain_kindi_timeout(URLError(TimeoutError("read timed out"))))

    def test_a_backend_error_is_passed_on(self):
        Backend.errors = {self.backend.server_port: (404, b'{"error":"no such model"}')}
        with self.assertRaises(HTTPError) as failed:
            self.chat("strata-a", {"model": "missing", "messages": []})
        self.assertEqual(failed.exception.code, 404)

    def test_unknown_targets_and_missing_models_are_refused(self):
        with self.assertRaises(HTTPError) as failed:
            self.get("/t/nope/v1/models")
        self.assertEqual(failed.exception.code, 404)
        with self.assertRaises(HTTPError) as failed:
            self.chat("nope", {"model": "x", "messages": []})
        self.assertEqual(failed.exception.code, 404)
        with self.assertRaises(HTTPError) as failed:
            self.chat("strata-a", {"messages": []})
        self.assertEqual(failed.exception.code, 400)
        self.assertEqual(Backend.requests, [])

    def test_the_routed_model_list_is_unchanged(self):
        names = [m["id"] for m in self.get("/v1/models")["data"]]
        self.assertNotIn("strata-a", names)

    def test_load_targets_keeps_only_valid_lines(self):
        with tempfile.TemporaryDirectory() as root:
            path = pathlib.Path(root, "targets")
            path.write_text("strata-a=strata+http://10.0.0.5:8080\n"
                            "Bad_Name=http://10.0.0.6:11434\n"
                            "ftp-x=ftp://10.0.0.7:21\n"
                            "ollama-b=http://10.0.0.8:11434/a=b\n")
            self.assertEqual(direct.load_targets(str(path)),
                             {"strata-a": "strata+http://10.0.0.5:8080",
                              "ollama-b": "http://10.0.0.8:11434/a=b"})
            self.assertEqual(direct.load_targets(str(path) + ".missing"), {})


class TestServerErrors(unittest.TestCase):
    def setUp(self):
        self.server = direct.DispatchServer(("127.0.0.1", 0), Quiet)
        self.addCleanup(self.server.server_close)

    def report(self, exc):
        stderr = io.StringIO()
        with contextlib.redirect_stderr(stderr), self.assertLogs(direct.LOG, "DEBUG") as logs:
            direct.LOG.debug("start")
            try:
                raise exc
            except Exception:
                self.server.handle_error(None, ("127.0.0.1", 1))
        return stderr.getvalue(), logs.output

    def test_a_dropped_client_connection_is_one_debug_line(self):
        for exc in (ConnectionResetError(104, "Connection reset by peer"), BrokenPipeError()):
            stderr, logs = self.report(exc)
            self.assertEqual(stderr, "")
            self.assertIn("closed the connection", logs[-1])

    def test_other_errors_keep_the_traceback(self):
        stderr, _ = self.report(ValueError("boom"))
        self.assertIn("Traceback", stderr)
        self.assertIn("ValueError: boom", stderr)

    def test_a_real_reset_between_requests_prints_no_traceback(self):
        server = direct.DispatchServer(("127.0.0.1", 0), Quiet)
        self.addCleanup(server.server_close)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.shutdown)
        stderr = io.StringIO()
        with contextlib.redirect_stderr(stderr):
            client = socket.create_connection(("127.0.0.1", server.server_port))
            # SO_LINGER 0: close() sends a reset, as Hermes's pool does.
            client.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
            time.sleep(0.2)
            client.close()
            time.sleep(0.3)
        self.assertNotIn("Traceback", stderr.getvalue())


if __name__ == "__main__":
    unittest.main()
