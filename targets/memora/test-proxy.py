#!/usr/bin/env python3
"""memora-proxy.py with fake router and model hosts."""

import contextlib
import importlib.util
import io
import json
import pathlib
import sys
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from unittest import mock
from urllib.error import HTTPError
from urllib.request import Request, urlopen

HERE = pathlib.Path(__file__).parent
sys.path.insert(0, str(HERE.parent / "honcho"))     # direct_dispatch.py, as the provisioner pushes it
spec = importlib.util.spec_from_file_location("memora_proxy", HERE / "memora-proxy.py")
proxy = importlib.util.module_from_spec(spec)
spec.loader.exec_module(proxy)


class Fake(BaseHTTPRequestHandler):
    def log_message(self, *_args):
        pass

    def reply(self, status, body):
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def router(self):
        state = self.server.state
        if self.headers.get("Authorization") != "Bearer router-key":
            return self.reply(401, {})
        server = "strata+" + state["model_host"]
        if self.path == "/routing/inventory":
            models = [{"name": name, "server": server, "tools": False, "context_length": state["context"], "loaded": True,
                       "served_context_length": state.get("served"), "is_embedding": False} for name in state["models"]]
            return self.reply(200, {"enabled": True, "servers": [server], "server_status": {server: {"up": True}}, "models": models})
        if self.path == "/v1/models":
            return self.reply(200, {"data": [{"id": name} for name in state["listed"]]})
        if self.path == "/routing/explain":
            return self.reply(200, {"candidates": [{"model": name, "server": server} for name in state["models"]]})
        if self.path == "/routing/refresh?probe=false":
            state["listed"] = state["models"] + ["small"]
            return self.reply(200, {"models": []})
        self.reply(500, {"error": "inference reached the router"})

    def do_GET(self):
        self.router()

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        state = self.server.state
        if "model_host" in state:
            return self.router()
        state["chat"].append((self.headers.get("Authorization"), body))
        if "refuse" in state and body["response_format"]["type"] == state["refuse"]:
            return self.reply(400, {})
        self.reply(200, {"choices": [{"message": {"role": "assistant", "content": state["answer"]}}]})


class ProxyTest(unittest.TestCase):
    def serve(self, server):
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        return "http://127.0.0.1:%d" % server.server_port

    def fake(self, state):
        server = ThreadingHTTPServer(("127.0.0.1", 0), Fake)
        server.state = state
        return self.serve(server)

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.directory = pathlib.Path(temp.name)
        self.model = {"chat": [], "answer": '{"ready": true}'}
        self.router = {"model_host": self.fake(self.model), "models": ["plain-model"], "listed": ["small", "plain-model"], "context": 32768}
        self.router_url = self.fake(self.router)
        (self.directory / "router-api-key").write_text("router-key\n")
        (self.directory / "backend-keys").write_text("STRATA_API_KEY=backend-key\n")
        self.settings()

    def settings(self, **changes):
        values = {"ROUTER_URL": self.router_url, "MEMORA_MODEL": "small", "MEMORA_STRUCTURED_OUTPUT_MODE": "json_schema", **changes}
        (self.directory / "proxy.settings").write_text("".join("%s=%s\n" % pair for pair in values.items()))

    def probe(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            proxy.probe(str(self.directory))
        return out.getvalue().strip()

    def test_probe_takes_a_model_without_tool_support(self):
        self.assertEqual("plain-model", self.probe())
        auth, body = self.model["chat"][0]
        self.assertEqual("Bearer backend-key", auth)
        self.assertEqual("json_schema", body["response_format"]["type"])

    def test_probe_reads_reasoning_and_fences(self):
        self.model["answer"] = '<think>{"ready": false}</think>\n```json\n{"ready": true}\n```'
        self.assertEqual("plain-model", self.probe())

    def test_probe_refuses_with_a_way_out(self):
        for answer in ("Sure, ready!", '{"ready": false}', "[]"):
            self.model["answer"] = answer
            with self.assertRaisesRegex(ValueError, "json_object"):
                self.probe()
        self.model["refuse"] = "json_schema"
        with self.assertRaisesRegex(ValueError, "rejected structured output"):
            self.probe()
        self.model["answer"] = '{"ready": true}'
        self.settings(MEMORA_STRUCTURED_OUTPUT_MODE="json_object")
        self.assertEqual("plain-model", self.probe())
        self.model["answer"] = "no"
        self.settings(MEMORA_SKIP_CHAT_PROBE="true")
        self.assertEqual("plain-model", self.probe(), "the check can be skipped")

    def test_a_small_or_unknown_context_is_refused(self):
        for context in (8192, None):
            self.router["context"] = context
            with self.assertRaisesRegex(ValueError, "at least 16384"):
                self.probe()
        self.router.update(context=65536, served=4096)
        with self.assertRaisesRegex(ValueError, "active context windows"):
            self.probe()
        self.assertEqual([], self.model["chat"])
        self.router["served"] = 16384
        self.assertEqual("plain-model", self.probe())
        self.router["served"] = None
        self.assertEqual("plain-model", self.probe(), "a model without a reported served window keeps the previous behavior")

    def test_a_served_window_that_shrinks_after_setup_is_refused(self):
        self.settings(RESOLVED_MODEL="plain-model")
        dispatcher = proxy.MemoraDispatcher(proxy.settings(str(self.directory)), "router-key", {})
        self.router["served"] = 4096
        self.assertEqual([], list(dispatcher.candidates({"model": "small", "messages": []})))
        proxy.direct.Handler.dispatcher = dispatcher
        local = proxy.direct.DispatchServer(("127.0.0.1", 0), proxy.direct.Handler)
        base = self.serve(local)
        body = json.dumps({"model": "small", "messages": [{"role": "user", "content": "x"}]}).encode()
        with self.assertRaises(HTTPError) as refused:
            urlopen(Request(base + "/v1/chat/completions", body, {"Content-Type": "application/json"}), timeout=10)
        message = json.load(refused.exception)["error"]["message"]
        refused.exception.close()
        self.assertEqual(503, refused.exception.code)
        self.assertIn("16384 tokens of context", message)
        self.assertNotIn("tool support", message)

    def test_a_model_that_is_starting_is_waited_for(self):
        self.router["listed"] = []
        with mock.patch.object(proxy.time, "sleep"):
            self.assertEqual("plain-model", self.probe())
        self.settings(MEMORA_MODEL="gone")
        with mock.patch.object(proxy, "WAIT_SECONDS", 0), self.assertRaisesRegex(ValueError, "does not list 'gone'"):
            self.probe()

    def test_requests_go_to_the_probed_model_only(self):
        self.router["models"] = ["other-model", "plain-model"]
        self.settings(RESOLVED_MODEL="plain-model")
        proxy.direct.Handler.dispatcher = proxy.MemoraDispatcher(
            proxy.settings(str(self.directory)), "router-key", {"STRATA_API_KEY": "backend-key"})
        base = self.serve(proxy.direct.DispatchServer(("127.0.0.1", 0), proxy.direct.Handler))
        with urlopen(base + "/healthz", timeout=10) as response:
            self.assertEqual(200, response.status)
        with urlopen(base + "/v1/models", timeout=10) as response:
            self.assertEqual(["small"], [item["id"] for item in json.load(response)["data"]])
        request = Request(base + "/v1/chat/completions", json.dumps(
            {"model": "small", "messages": [{"role": "user", "content": "x"}]}).encode(), {"Content-Type": "application/json"})
        with urlopen(request, timeout=10) as response:
            self.assertEqual('{"ready": true}', json.load(response)["choices"][0]["message"]["content"])
        self.assertEqual("plain-model", self.model["chat"][-1][1]["model"])

    def test_serve_needs_a_probed_model(self):
        with self.assertRaisesRegex(ValueError, "RESOLVED_MODEL"):
            proxy.serve(str(self.directory))


if __name__ == "__main__":
    unittest.main()
