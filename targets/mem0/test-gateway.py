#!/usr/bin/env python3
"""The client gateway and mem0-clients against a fake Mem0 server. The real one
is tested by test-pinned-upstream.py."""

import grp
import hashlib
import http.client
import http.server
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import threading
import unittest
import uuid
from pathlib import Path
from unittest import mock
from urllib.parse import parse_qs, urlsplit

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("mem0_gateway", HERE / "mem0-gateway.py")
gateway = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gateway)
gateway.log.disabled = True
ADMIN = "a" * 64
GROUP = grp.getgrgid(os.getgid()).gr_name


class Upstream(http.server.BaseHTTPRequestHandler):
    """As much of Mem0's server as the gateway uses; keeps every request."""

    def log_message(self, *_):
        pass

    def handle_any(self):
        server, url = self.server, urlsplit(self.path)
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)) or b"null")
        query = {key: values[0] for key, values in parse_qs(url.query).items()}
        server.calls.append((self.command, url.path, query, body))
        status, reply = 200, {"message": "done"}
        if self.headers.get("X-API-Key") != ADMIN or self.headers.get("Authorization") or self.headers.get("X-User-Id"):
            status, reply = 401, {"detail": "bad key"}
        elif server.fail:
            status, reply = server.fail
        elif url.path == "/memories" and self.command == "GET":
            reply = {"results": [item for item in server.memories.values() if item["user_id"] == query["user_id"]]}
        elif url.path.startswith("/memories/") and self.command == "GET" and not url.path.endswith("/history"):
            reply = server.memories.get(url.path.rsplit("/", 1)[1])
        elif url.path == "/memories" and self.command == "POST":
            server.release.wait(5)
        data = json.dumps(reply).encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    do_GET = do_POST = do_PUT = do_DELETE = handle_any


class GatewayTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.dir = Path(temp.name)
        self.upstream = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Upstream)
        self.upstream.calls, self.upstream.memories, self.upstream.fail = [], {}, None
        self.upstream.release = threading.Event()
        self.upstream.release.set()
        self.keys = {name: self.clients("issue", name, *args).strip() for name, args in
                     (("openwebui", ["--per-user"]), ("hermes-201", []), ("claw-202", []))}
        with mock.patch.dict(os.environ, {
                "MEM0_GATEWAY_HOST": "127.0.0.1", "MEM0_GATEWAY_PORT": "1", "MEM0_ADMIN_API_KEY": ADMIN,
                "MEM0_API_PORT": str(self.upstream.server_port), "MEM0_CLIENTS_FILE": str(self.dir / "clients.json"),
                "MEM0_GATEWAY_RECORDS": str(self.dir / "users")}):
            settings = gateway.Settings()
        settings.port = 0
        self.server = gateway.Gateway(settings)
        for server in (self.upstream, self.server):
            threading.Thread(target=server.serve_forever, daemon=True).start()
            self.addCleanup(server.server_close)
            self.addCleanup(server.shutdown)

    def clients(self, *args, rc=0):
        done = subprocess.run([sys.executable, str(HERE / "mem0-clients"), *args], capture_output=True, text=True,
                              env={**os.environ, "MEM0_ETC": str(self.dir), "MEM0_GATEWAY_RECORDS": str(self.dir / "users"),
                                   "MEM0_GATEWAY_GROUP": GROUP})
        self.assertEqual(done.returncode, rc, done.stderr)
        return done.stdout

    def call(self, method, path, body=None, client="hermes-201", user=None, headers=None, raw=None):
        sent = {"Authorization": "Bearer " + self.keys.get(client, client), **(headers or {})}
        if user:
            sent["X-User-Id"] = user
        conn = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=10)
        self.addCleanup(conn.close)
        conn.request(method, path, raw if raw is not None else None if body is None else json.dumps(body), sent)
        response = conn.getresponse()
        return response.status, json.loads(response.read() or b"null")

    def rpc(self, method, params=None, **options):
        return self.call("POST", "/mcp", {"jsonrpc": "2.0", "id": 7, "method": method, "params": params or {}}, **options)

    def tool(self, name, arguments, **options):
        return self.rpc("tools/call", {"name": name, "arguments": arguments}, **options)[1]["result"]

    def memory(self, scope):
        at = str(uuid.uuid4())
        self.upstream.memories[at] = {"id": at, "user_id": scope, "memory": "text of " + scope}
        return at

    def test_keys_name_their_client(self):
        self.assertEqual(self.call("GET", "/osr/v1/whoami"),
                         (200, {"client": "hermes-201", "user": None, "scope": "hermes-201", "per_user": False}))
        self.assertEqual(self.call("GET", "/osr/v1/whoami", client="openwebui")[1],
                         {"client": "openwebui", "user": None, "scope": None, "per_user": True})
        with_header = self.call("GET", "/osr/v1/whoami", client="", headers={"X-API-Key": self.keys["claw-202"], "Authorization": ""})
        self.assertEqual(with_header[1]["client"], "claw-202")
        for client in ("wrong", ""):
            for path in ("/osr/v1/whoami", "/memories", "/mcp", "/configure"):
                self.assertEqual(self.call("GET", path, client=client)[0], 401)
        self.assertEqual(self.call("GET", "/memories", user="alice")[0], 403, "an agent cannot name a user")
        self.assertEqual(self.call("GET", "/memories", client="openwebui")[0], 400, "Open WebUI must")
        self.assertEqual(self.call("GET", "/memories", client="openwebui", user="a b")[0], 400)
        self.assertEqual(self.upstream.calls, [])

    def test_every_request_carries_the_scope_of_its_key(self):
        alice = gateway.scope_name("openwebui", "alice")
        self.assertNotEqual(alice, gateway.scope_name("openwebui", "bob"))
        who = {"client": "openwebui", "user": "alice"}
        message = {"messages": [{"role": "user", "content": "hi"}]}
        self.call("POST", "/memories", {**message, "user_id": "bob", "infer": False, "expiration_date": "2030-01-01"}, **who)
        self.call("POST", "/search", {"query": "x", "user_id": "bob", "filters": {"user_id": "bob", "topic": "y"}}, **who)
        self.call("GET", "/memories?user_id=bob&top_k=5", **who)
        self.call("DELETE", "/memories?user_id=bob", **who)
        self.assertEqual(self.upstream.calls, [
            ("POST", "/memories", {}, {**message, "user_id": alice, "infer": False, "expiration_date": "2030-01-01"}),
            ("POST", "/search", {}, {"query": "x", "filters": {"user_id": alice, "topic": "y"}, "top_k": 10}),
            ("GET", "/memories", {"user_id": alice, "top_k": "5"}, None),
            ("DELETE", "/memories", {"user_id": alice}, None)])
        listed = self.clients("users").split("\t")
        self.assertEqual(listed[:3], [alice, "openwebui", "alice"])

    def test_nothing_in_a_request_reaches_another_scope(self):
        message = {"messages": [{"role": "user", "content": "hi"}]}
        for path, body in (
                ("/search", {"query": "x", "filters": {"AND": [{"user_id": "claw-202"}]}}),
                ("/search", {"query": "x", "filters": {"OR": [{"user_id": "claw-202"}]}}),
                ("/search", {"query": "x", "filters": {"$or": [{"user_id": "claw-202"}]}}),
                ("/search", {"query": "x", "filters": {"NOT": "x"}}),
                ("/search", {"query": "x", "filters": {"topic": {"ne": "x"}}}),
                ("/search", {"query": "x", "filters": {"agent_id": "claw"}}),
                ("/search", {"query": "x", "agent_id": "claw"}),
                ("/search", {"query": "x", "filters": ["user_id"]}),
                ("/search", {"query": "x", "top_k": 1000}), ("/search", {"query": "x", "top_k": True}),
                ("/search", {"query": "x", "threshold": "0"}), ("/search", {"query": " "}), ("/search", ["x"]),
                ("/memories", {**message, "metadata": {"user_id": "claw-202"}}),
                ("/memories", {**message, "run_id": "r"}), ("/memories", {**message, "prompt": "p"}),
                ("/memories", {**message, "infer": "no"}), ("/memories", {**message, "expiration_date": "soon"}),
                ("/memories", {"messages": "hi"}), ("/memories", {"messages": []}),
                ("/memories", {"messages": [{"role": "tool", "content": "x"}]}),
                ("/memories", {"messages": [{"role": "user", "content": [{"type": "image_url"}]}]})):
            self.assertEqual(self.call("POST", path, body)[0], 400, body)
        self.assertEqual(self.call("POST", "/memories", {"messages": [{"role": "user", "content": "x" * 25000}] * 2})[0], 413)
        self.assertEqual(self.call("GET", "/memories?agent_id=x")[0], 400)
        self.assertEqual(self.call("GET", "/memories?top_k=-1")[0], 400)
        self.assertEqual(self.call("DELETE", "/memories?run_id=x")[0], 400, "not taken for all of them")
        self.assertEqual(self.upstream.calls, [])

    def test_a_memory_is_reached_by_its_owner_only(self):
        mine, other = self.memory("hermes-201"), self.memory("claw-202")
        for at in (other, str(uuid.uuid4()), "x", "..%2fconfigure", "%2e%2e"):
            for method, path, body in (("GET", "", None), ("GET", "/history", None), ("PUT", "", {"text": "x"}), ("DELETE", "", None)):
                self.assertEqual(self.call(method, f"/memories/{at}{path}", body)[0], 404)
        self.assertTrue(all(call[0] == "GET" and not call[1].endswith("history") for call in self.upstream.calls))
        self.assertEqual(self.call("GET", f"/memories/{mine}")[1]["memory"], "text of hermes-201")
        self.assertEqual(self.call("GET", f"/memories/{mine}/history")[0], 200)
        self.assertEqual(self.call("PUT", f"/memories/{mine}", {"text": "new", "expiration_date": None})[0], 200)
        self.assertEqual(self.upstream.calls[-1], ("PUT", f"/memories/{mine}", {}, {"text": "new", "expiration_date": None}))
        for body in ({}, {"text": ""}, {"metadata": {"user_id": "x"}}, {"user_id": "x"}):
            self.assertEqual(self.call("PUT", f"/memories/{mine}", body)[0], 400)
        self.assertEqual(self.call("DELETE", f"/memories/{mine}")[0], 200)

    def test_only_the_listed_routes_exist(self):
        for method, path in (("GET", "/configure"), ("POST", "/configure"), ("POST", "/reset"), ("GET", "/entities"),
                             ("GET", "/requests"), ("POST", "/auth/login"), ("GET", "/docs"), ("GET", "/openapi.json"),
                             ("PATCH", "/memories"), ("GET", "/search"), ("GET", "/memories/")):
            self.assertEqual(self.call(method, path, {} if method == "POST" else None)[0], 404, path)
        self.assertEqual(self.call("GET", "/memories", headers={"Origin": "http://192.0.2.1"})[0], 403)
        self.assertEqual(self.call("POST", "/search", raw=b"{")[0], 400)
        self.assertEqual(self.call("POST", "/search", raw=b"[" * 100000)[0], 400)
        self.assertEqual(self.call("POST", "/search", headers={"Content-Length": "9999999"})[0], 413)
        self.assertEqual(self.upstream.calls, [])

    def test_an_unread_body_is_not_taken_for_a_request(self):
        conn = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=10)
        self.addCleanup(conn.close)
        conn.request("POST", "/search", "GET /memories HTTP/1.1\r\n\r\n", {"Authorization": "Bearer wrong"})
        response = conn.getresponse()
        self.assertEqual((response.status, response.getheader("Connection")), (401, "close"))

    def test_upstream_failures(self):
        self.upstream.fail = (502, {"detail": "Mem0 says why"})
        self.assertEqual(self.call("GET", "/memories"), (502, {"detail": "Mem0 says why"}))
        self.upstream.fail = (422, {"detail": [{"loc": "x"}]})
        self.assertEqual(self.call("GET", "/memories")[0], 422)
        self.upstream.fail = (401, {"detail": "secret"})
        self.assertEqual(self.call("GET", "/memories")[0], 502, "not the client's key")
        self.assertEqual(self.call("GET", "/health", client="")[0], 503)
        self.upstream.fail = None
        self.assertEqual(self.call("GET", "/health", client="")[0], 503, "asked at most every 5 seconds")
        self.server.health = (0.0, False)
        self.assertEqual(self.call("GET", "/health", client=""), (200, {"status": "ok"}))

    def test_mcp_protocol(self):
        status, body = self.rpc("initialize", {"protocolVersion": "2025-06-18"}, client="openwebui")
        self.assertEqual((status, body["result"]["protocolVersion"]), (200, "2025-06-18"))
        self.assertEqual(self.rpc("initialize", {"protocolVersion": "1"})[1]["result"]["protocolVersion"], gateway.PROTOCOLS[0])
        tools = self.rpc("tools/list", client="openwebui")[1]["result"]["tools"]
        self.assertEqual([tool["name"] for tool in tools], list(gateway.TOOLS))
        self.assertEqual(self.rpc("ping")[1]["result"], {})
        self.assertEqual(self.rpc("other")[1]["error"]["code"], -32601)
        self.assertEqual(self.rpc("tools/call", {"name": "reset"})[1]["error"]["code"], -32602)
        self.assertEqual(self.call("POST", "/mcp", {"jsonrpc": "2.0", "method": "notifications/initialized"}), (202, None))
        self.assertEqual(self.call("GET", "/mcp")[0], 405)
        self.assertEqual(self.call("POST", "/mcp", {}, headers={"MCP-Protocol-Version": "1"})[0], 400)
        ping = {"jsonrpc": "2.0", "id": 1, "method": "ping"}
        self.assertEqual(len(self.call("POST", "/mcp", [ping, ping])[1]), 2)
        for batch in ([], [ping] * 21):
            self.assertEqual(self.call("POST", "/mcp", batch)[0], 400)
        self.assertTrue(self.tool("get_memories", {}, client="openwebui")["isError"], "without a user there is no memory")
        self.assertEqual(self.upstream.calls, [])

    def test_tools(self):
        mine, other = self.memory("hermes-201"), self.memory("claw-202")
        self.assertEqual([item["id"] for item in self.tool("get_memories", {})["structuredContent"]["results"]], [mine])
        self.assertFalse(self.tool("get_memory", {"memory_id": mine})["isError"])
        for name, arguments in (("get_memory", {"memory_id": other}), ("delete_memory", {"memory_id": other}), ("delete_memory", {}),
                                ("update_memory", {"memory_id": other, "text": "x"}), ("update_memory", {"memory_id": mine}),
                                ("add_memory", {}), ("add_memory", {"text": "x", "user_id": "claw-202"}), ("search_memories", {}),
                                ("delete_all_memories", {}), ("delete_all_memories", {"confirm": "true"}),
                                ("delete_all_memories", {"confirm": True, "user_id": "claw-202"})):
            self.assertTrue(self.tool(name, arguments)["isError"], (name, arguments))
        self.assertTrue(all(call[0] == "GET" for call in self.upstream.calls))
        self.tool("add_memory", {"text": "I like tea", "metadata": {"a": "b"}})
        self.assertEqual(self.upstream.calls[-1][3], {"messages": [{"role": "user", "content": "I like tea"}],
                                                      "user_id": "hermes-201", "metadata": {"a": "b"}})
        self.tool("delete_all_memories", {"confirm": True})
        self.assertEqual(self.upstream.calls[-1], ("DELETE", "/memories", {"user_id": "hermes-201"}, None))

    def test_a_slow_extraction_goes_on_after_the_answer(self):
        self.upstream.release.clear()
        with mock.patch.object(gateway, "ADD_PATIENCE", 0.2):
            answer = self.tool("add_memory", {"text": "slow"})
        self.assertFalse(answer["isError"])
        self.assertIn("still being picked out", answer["structuredContent"]["status"])
        self.upstream.release.set()
        for worker in [thread for thread in threading.enumerate() if thread.name == "add_memory"]:
            worker.join(10)
        with mock.patch.object(gateway, "adding", threading.Semaphore(0)):
            self.assertTrue(self.tool("add_memory", {"text": "one too many"})["isError"])

    def test_client_list(self):
        text = (self.dir / "clients.json").read_text()
        self.assertFalse([key for key in self.keys.values() if key in text], "only hashes are stored")
        sha = hashlib.sha256(self.keys["hermes-201"].encode()).hexdigest()
        self.clients("has", "hermes-201", sha)
        self.clients("has", "hermes-201", sha, "--scope", "other", rc=1)
        self.clients("has", "claw-202", sha, rc=1)
        for bad in (["issue", "Bad Name"], ["issue", "x", "--scope", "openwebui-u-0123456789abcdef"], ["issue", "x", "--scope", "a b"]):
            self.assertNotEqual(subprocess.run([sys.executable, str(HERE / "mem0-clients"), *bad], capture_output=True,
                                               env={**os.environ, "MEM0_ETC": str(self.dir), "MEM0_GATEWAY_GROUP": GROUP}).returncode, 0)
        self.clients("revoke", "hermes-201")
        self.assertEqual(self.call("GET", "/osr/v1/whoami")[0], 401, "at once")
        self.assertEqual(self.call("GET", "/osr/v1/whoami", client="claw-202")[0], 200)
        data = json.loads((self.dir / "clients.json").read_text())
        del data["clients"]["claw-202"]["scope"]
        (self.dir / "clients.json").write_text(json.dumps(data))
        self.assertEqual(self.call("GET", "/osr/v1/whoami", client="claw-202")[0], 401, "no scope is not a per-user client")
        (self.dir / "clients.json").write_text("{")
        self.assertEqual(self.call("GET", "/osr/v1/whoami", client="openwebui")[0], 503)


if __name__ == "__main__":
    unittest.main()
