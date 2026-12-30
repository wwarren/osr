#!/usr/bin/env python3
"""The chat proxy's model choice and probe, with a fake router and model server."""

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
from urllib.error import HTTPError
from urllib.request import Request, urlopen

HERE = pathlib.Path(__file__).parent
ANSWER = '{"classifications": [{"memory_id": 7, "relationship": "DUPLICATE", "reason": "same"}]}'
sys.path.insert(0, str(HERE))
spec = importlib.util.spec_from_file_location("agentic_memora_proxy", HERE / "agentic-memora-proxy.py")
proxy = importlib.util.module_from_spec(spec)
spec.loader.exec_module(proxy)


class Fixture(BaseHTTPRequestHandler):
    """The router and the model server in one; the key tells them apart."""

    def log_message(self, *_args):
        pass

    def reply(self, status, body):
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        state = self.server.state
        if self.headers.get("Authorization") != "Bearer router-key":
            return self.reply(401, {})
        here = "strata+http://127.0.0.1:%s" % self.server.server_port
        if self.path == "/routing/inventory":
            models = [{"name": "chat-model", "server": here, "tools": False, "context_length": state["context"],
                       "served_context_length": state.get("served"), "loaded": True, "is_embedding": False},
                      {"name": "embed-model", "server": here, "is_embedding": True, "context_length": 65536, "loaded": True}]
            return self.reply(200, {"enabled": True, "servers": [here], "server_status": {here: {"up": True}}, "models": models})
        if self.path == "/v1/models":
            return self.reply(200, {"data": [{"id": name} for name in ("small", *([] if state["hidden"] else ["chat-model"]))]})
        self.reply(404, {})

    def do_POST(self):
        state = self.server.state
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        state["paths"].append(self.path)
        if self.path == "/routing/refresh?probe=false":
            state["hidden"] = max(0, state["hidden"] - 1)
            return self.reply(200, {})
        if self.path == "/routing/explain":
            return self.reply(200, {"candidates": [{"model": "chat-model", "server": "strata+http://127.0.0.1:%s" % self.server.server_port}]})
        if self.path == "/v1/chat/completions" and self.headers.get("Authorization") == "Bearer backend-key":
            state["chat"].append(body)
            if state["reply"] is None:
                return self.reply(400, {"error": "no json mode"})
            return self.reply(200, {"choices": [{"message": {"role": "assistant", "content": state["reply"]}}]})
        self.reply(404, {})


class ProxyTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.directory = temp.name
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Fixture)
        self.state = self.server.state = {"context": 65536, "hidden": 0, "reply": ANSWER, "chat": [], "paths": []}
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        self.write("router-api-key", "router-key\n")
        self.write("backend-keys", "STRATA_API_KEY=backend-key\n")
        self.settings()

    def write(self, name, text):
        pathlib.Path(self.directory, name).write_text(text)

    def settings(self, **changes):
        values = {"ROUTER_URL": "http://127.0.0.1:%s" % self.server.server_port, "AGENTIC_MEMORA_MODEL": "small",
                  "AGENTIC_MEMORA_SKIP_CHAT_PROBE": "false", **changes}
        self.write("proxy.settings", "".join("%s=%s\n" % pair for pair in values.items()))

    def probe(self):
        out, self.stderr = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(self.stderr):
            proxy.probe(self.directory)
        return out.getvalue().strip()

    def test_the_probe_names_a_model_that_answers_in_json(self):
        self.assertEqual("chat-model", self.probe(), "tool support is not needed")
        self.assertNotIn("response_format", self.state["chat"][0], "Memora does not send it either")
        self.state["reply"] = "```json\n" + ANSWER + "\n```"
        self.assertEqual("chat-model", self.probe())
        for reply in ("They are the same.", '{"classifications": []}', '{"relationship": "DUPLICATE"}', "[]", "", None,
                      "<think>Both name the boat.</think>" + ANSWER):
            self.state["reply"] = reply
            with self.assertRaisesRegex(ValueError, "AGENTIC_MEMORA_SKIP_CHAT_PROBE=true"):
                self.probe()
        self.settings(AGENTIC_MEMORA_SKIP_CHAT_PROBE="true")
        self.assertEqual("chat-model", self.probe())

    def test_a_reasoning_model_gets_room_to_answer(self):
        """Memora allows 200 to 600 tokens, which reasoning alone can use up."""
        self.assertEqual("chat-model", self.probe())
        self.assertEqual(4096, self.state["chat"][-1]["max_tokens"])
        dispatcher = proxy.dispatcher_for(self.directory)[1]
        entry = {"name": "chat-model", "server": "strata+http://127.0.0.1:%s" % self.server.server_port}
        for sent, expected in ((200, 4096), (8000, 8000), (None, None)):
            body = {"messages": []} if sent is None else {"messages": [], "max_tokens": sent}
            dispatcher.open_backend(entry, body).close()
            self.assertEqual(expected, self.state["chat"][-1].get("max_tokens"))

    def test_a_small_or_unknown_window_is_refused(self):
        for context in (8192, None, True):
            self.state["context"] = context
            with self.assertRaisesRegex(ValueError, "16384 tokens or more"):
                self.probe()
        self.state.update(context=131072, served=8192)
        with self.assertRaisesRegex(ValueError, "active context window of 16384"):
            self.probe()
        self.assertEqual([], self.state["chat"])
        self.state["served"] = 16384
        self.assertEqual("chat-model", self.probe())
        self.state["served"] = None
        self.assertEqual("chat-model", self.probe(), "a model without a reported served window keeps the previous behavior")

    def test_a_served_window_that_shrinks_after_setup_is_refused(self):
        self.settings(RESOLVED_MODEL="chat-model")
        dispatcher = proxy.dispatcher_for(self.directory)[1]
        self.state["served"] = 4096
        self.assertEqual([], list(dispatcher.candidates({"model": "small", "messages": []})))
        proxy.direct.Handler.dispatcher = dispatcher
        local = proxy.direct.DispatchServer(("127.0.0.1", 0), proxy.direct.Handler)
        threading.Thread(target=local.serve_forever, daemon=True).start()
        self.addCleanup(local.server_close)
        self.addCleanup(local.shutdown)
        body = json.dumps({"model": "small", "messages": [{"role": "user", "content": "x"}]}).encode()
        with self.assertRaises(HTTPError) as refused:
            urlopen(Request(f"http://127.0.0.1:{local.server_port}/v1/chat/completions", body,
                            {"Content-Type": "application/json"}), timeout=10)
        message = json.load(refused.exception)["error"]["message"]
        refused.exception.close()
        self.assertEqual(503, refused.exception.code)
        self.assertIn("16384 tokens of context", message)
        self.assertNotIn("tool support", message)

    def test_chat_goes_to_the_tested_model_only(self):
        self.settings(RESOLVED_MODEL="chat-model")
        _config, dispatcher = proxy.dispatcher_for(self.directory)
        proxy.direct.Handler.dispatcher = dispatcher
        local = proxy.direct.DispatchServer(("127.0.0.1", 0), proxy.direct.Handler)
        threading.Thread(target=local.serve_forever, daemon=True).start()
        self.addCleanup(local.server_close)
        self.addCleanup(local.shutdown)
        base = "http://127.0.0.1:%s" % local.server_port
        with urlopen(base + "/healthz", timeout=10) as response:
            self.assertEqual(200, response.status)
        with urlopen(base + "/v1/models", timeout=10) as response:
            self.assertEqual(["small"], [item["id"] for item in json.load(response)["data"]])

        def chat(model):
            body = json.dumps({"model": model, "messages": [{"role": "user", "content": "x"}]}).encode()
            with urlopen(Request(base + "/v1/chat/completions", body, {"Content-Type": "application/json"}), timeout=10) as response:
                return json.load(response)
        self.assertEqual(ANSWER, chat("small")["choices"][0]["message"]["content"])
        self.assertEqual("chat-model", self.state["chat"][-1]["model"])
        with self.assertRaises(HTTPError) as caught:
            chat("another")
        caught.exception.close()
        self.settings(RESOLVED_MODEL="gone-model")
        self.assertEqual([], list(proxy.dispatcher_for(self.directory)[1].candidates({"model": "small", "messages": []})))

    def test_a_model_the_router_lists_late_is_waited_for(self):
        self.settings(AGENTIC_MEMORA_MODEL="Chat-Model")
        dispatcher, clock = proxy.dispatcher_for(self.directory)[1], [0.0]

        def wait(model):
            with contextlib.redirect_stderr(io.StringIO()):
                proxy.wait_for_model(dispatcher, model, wait=30, poll=10,
                                     sleep=lambda s: clock.__setitem__(0, clock[0] + s), clock=lambda: clock[0])
        self.state["hidden"] = 2
        wait("Chat-Model")
        self.assertEqual(2, self.state["paths"].count("/routing/refresh?probe=false"))
        with self.assertRaisesRegex(ValueError, "Memora can use now: chat-model$"):
            wait("gone-model")

    def test_settings_must_be_complete(self):
        self.settings(AGENTIC_MEMORA_MODEL="")
        with self.assertRaisesRegex(ValueError, "AGENTIC_MEMORA_MODEL"):
            proxy.settings(self.directory)
        self.settings()
        with self.assertRaisesRegex(ValueError, "RESOLVED_MODEL"):
            proxy.serve(self.directory)


if __name__ == "__main__":
    unittest.main()
