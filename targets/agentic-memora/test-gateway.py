#!/usr/bin/env python3
"""The client gateway and agentic-memora-clients against a fake Memora server. The
real one is tested by test-pinned-upstream.py."""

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
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("agentic_memora_gateway", HERE / "agentic-memora-gateway.py")
gateway = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gateway)
gateway.log.disabled = True
SERVER_KEY = "a" * 64
GROUP = grp.getgrgid(os.getgid()).gr_name


def described(name):
    """A tool as Memora describes it, with an argument each call here uses."""
    properties = {key: {"type": "string", "title": key.title()} for key in ("content", "query", "facts", "metadata", "limit")}
    return {"name": name, "description": "About " + name, "inputSchema": {"type": "object", "title": "x", "properties": properties},
            "outputSchema": {"type": "object"}}


class Upstream(http.server.BaseHTTPRequestHandler):
    """As much of Memora's MCP server as the gateway uses; keeps every tool call."""

    def log_message(self, *_):
        pass

    def do_POST(self):
        server = self.server
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        status, result = 200, None
        if self.headers.get("Authorization") != "Bearer " + SERVER_KEY or self.headers.get("X-User-Id"):
            status = 401
        elif server.fail:
            status, result = server.fail
        elif body["method"] == "tools/list":
            server.listings.append(self.path)
            result = {"tools": [described(name) for name in (*gateway.TOOLS, "memory_export", "memory_upload_image")]}
        else:
            scope, params = self.path.removeprefix("/mcp/"), body["params"]
            if scope != gateway.HEALTH_SCOPE:
                server.calls.append((scope, params["name"], params["arguments"]))
            if params["name"] in gateway.SLOW:
                server.release.wait(5)
            result = server.answer or {"structuredContent": {"result": {"scope": scope, "profile": {"seconds": 1}}}, "isError": False}
        data = b"" if result is None else json.dumps({"jsonrpc": "2.0", "id": body["id"], "result": result}).encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


class GatewayTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.dir = Path(temp.name)
        self.upstream = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Upstream)
        self.upstream.calls, self.upstream.listings, self.upstream.fail, self.upstream.answer = [], [], None, None
        self.upstream.release = threading.Event()
        self.upstream.release.set()
        self.keys = {name: self.clients("issue", name, *args).strip() for name, args in
                     (("openwebui", ["--per-user"]), ("hermes-201", []), ("claw-202", []))}
        with mock.patch.dict(os.environ, {
                "AGENTIC_MEMORA_GATEWAY_HOST": "127.0.0.1", "AGENTIC_MEMORA_GATEWAY_PORT": "1",
                "AGENTIC_MEMORA_SERVER_KEY": SERVER_KEY, "AGENTIC_MEMORA_SERVER_PORT": str(self.upstream.server_port),
                "AGENTIC_MEMORA_CLIENTS_FILE": str(self.dir / "clients.json"),
                "AGENTIC_MEMORA_GATEWAY_RECORDS": str(self.dir / "users")}):
            settings = gateway.Settings()
        settings.port = 0
        self.server = gateway.Gateway(settings)
        for server in (self.upstream, self.server):
            threading.Thread(target=server.serve_forever, daemon=True).start()
            self.addCleanup(server.server_close)
            self.addCleanup(server.shutdown)

    def manage(self, *args):
        return subprocess.run([sys.executable, str(HERE / "agentic-memora-clients"), *args], capture_output=True, text=True,
                              env={**os.environ, "AGENTIC_MEMORA_ETC": str(self.dir), "AGENTIC_MEMORA_GATEWAY_GROUP": GROUP,
                                   "AGENTIC_MEMORA_GATEWAY_RECORDS": str(self.dir / "users")})

    def clients(self, *args, rc=0):
        done = self.manage(*args)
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

    def test_keys_name_their_client(self):
        self.assertEqual(self.call("GET", "/osr/v1/whoami"),
                         (200, {"client": "hermes-201", "user": None, "scope": "hermes-201", "per_user": False}))
        self.assertEqual(self.call("GET", "/osr/v1/whoami", client="openwebui")[1],
                         {"client": "openwebui", "user": None, "scope": None, "per_user": True})
        with_header = self.call("GET", "/osr/v1/whoami", client="", headers={"X-API-Key": self.keys["claw-202"], "Authorization": ""})
        self.assertEqual(with_header[1]["client"], "claw-202")
        for client in ("wrong", "", SERVER_KEY):
            for path in ("/osr/v1/whoami", "/tools", "/mcp", "/admin"):
                self.assertEqual(self.call("GET", path, client=client)[0], 401)
        self.assertEqual(self.call("POST", "/tools/memory_stats", {}, user="alice")[0], 403, "an agent cannot name a user")
        self.assertEqual(self.call("POST", "/tools/memory_stats", {}, client="openwebui")[0], 400, "Open WebUI must")
        self.assertEqual(self.call("POST", "/tools/memory_stats", {}, client="openwebui", user="a b")[0], 400)
        self.assertEqual(self.upstream.calls, [])

    def test_every_request_goes_to_the_scope_of_its_key(self):
        alice = gateway.scope_name("openwebui", "alice")
        self.assertNotEqual(alice, gateway.scope_name("openwebui", "bob"))
        who = {"client": "openwebui", "user": "alice"}
        self.assertEqual(self.call("POST", "/tools/memory_create", {"content": "x"}, **who), (200, {"scope": alice}))
        self.assertEqual(self.tool("memory_create", {"content": "y"}, **who)["structuredContent"], {"scope": alice})
        self.assertEqual(self.tool("memory_create", {"content": "z"})["structuredContent"], {"scope": "hermes-201"})
        self.assertEqual(self.upstream.calls, [(alice, "memory_create", {"content": "x"}), (alice, "memory_create", {"content": "y"}),
                                               ("hermes-201", "memory_create", {"content": "z"})])
        listed = self.clients("users").split("\t")
        self.assertEqual(listed[:3], [alice, "openwebui", "alice"])

    def test_nothing_in_a_request_reaches_another_scope(self):
        for name, arguments in (("memory_create", {"content": "x", "database": "claw-202"}), ("memory_create", {"db": "claw-202"}),
                                ("memory_absorb", {"facts": ["x"], "user_id": "claw-202"}), ("memory_stats", ["x"]), ("memory_stats", "x"),
                                ("memory_absorb", {"facts": "x"}), ("memory_absorb", {"facts": [1]}), ("memory_absorb", {})):
            self.assertEqual(self.call("POST", "/tools/" + name, arguments)[0], 400, arguments)
            self.assertTrue(self.tool(name, arguments)["isError"], arguments)
        for scope in ("/claw-202", "/hermes-201", "/../mcp/claw-202", "?db=claw-202/x"):
            self.call("POST", "/mcp" + scope, {"jsonrpc": "2.0", "id": 1, "method": "ping"})
        self.assertEqual(self.upstream.calls, [])

    def test_facts_must_fit_the_chat_model(self):
        self.assertEqual(self.call("POST", "/tools/memory_absorb", {"facts": ["x" * 12000] * 2})[0], 200)
        self.assertEqual(self.call("POST", "/tools/memory_absorb", {"facts": ["x" * 12000, "x" * 12001]})[0], 413)
        self.assertEqual(self.call("POST", "/tools/memory_absorb", {"facts": ["\u8a18" * 8001]})[0], 413, "counted in bytes")
        self.assertEqual(self.call("POST", "/tools/memory_create", {"content": "x" * 50000})[0], 200, "a note does not go there")

    def test_only_the_listed_routes_and_tools_exist(self):
        for method, path in (("GET", "/"), ("GET", "/graph"), ("GET", "/admin/stores"), ("POST", "/api/v1/stores"), ("GET", "/docs"),
                             ("PATCH", "/tools"), ("GET", "/tools/memory_stats"), ("POST", "/tools/memory_export"),
                             ("POST", "/tools/memory_upload_image"), ("POST", "/tools/"), ("POST", "/tools/memory_stats/x")):
            self.assertEqual(self.call(method, path, {} if method == "POST" else None)[0], 404, path)
        self.assertEqual(self.call("GET", "/tools", headers={"Origin": "http://192.0.2.1"})[0], 403)
        self.assertEqual(self.call("POST", "/tools/memory_stats", raw=b"{")[0], 400)
        self.assertEqual(self.call("POST", "/tools/memory_stats", raw=b"[" * 100000)[0], 400)
        self.assertEqual(self.call("POST", "/tools/memory_stats", headers={"Content-Length": "9999999"})[0], 413)
        self.assertEqual(self.upstream.calls, [])

    def test_an_unread_body_is_not_taken_for_a_request(self):
        conn = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=10)
        self.addCleanup(conn.close)
        conn.request("POST", "/tools/memory_stats", "GET /tools HTTP/1.1\r\n\r\n", {"Authorization": "Bearer wrong"})
        response = conn.getresponse()
        self.assertEqual((response.status, response.getheader("Connection")), (401, "close"))

    def test_upstream_failures(self):
        self.upstream.answer = {"content": [{"type": "text", "text": "Memora says why"}], "isError": True}
        self.assertEqual(self.call("POST", "/tools/memory_stats", {}), (400, {"detail": "Memora says why"}))
        self.assertEqual(self.tool("memory_stats", {}), {"content": [{"type": "text", "text": "Memora says why"}], "isError": True})
        for answer, expected in (({"content": [{"type": "text", "text": "plain"}]}, {"result": "plain"}),
                                 ({"structuredContent": {"result": [1]}}, {"result": [1]})):
            self.upstream.answer = answer
            self.assertEqual(self.call("POST", "/tools/memory_stats", {}), (200, expected))
        self.upstream.answer = None
        self.upstream.fail = (500, None)
        self.assertEqual(self.call("POST", "/tools/memory_stats", {})[0], 502)
        self.upstream.fail = (401, None)
        status, body = self.call("POST", "/tools/memory_stats", {})
        self.assertEqual((status, "reconfigure" in body["detail"]), (502, True), "not the client's key")
        self.assertEqual(self.call("GET", "/health", client="")[0], 503)
        self.upstream.fail = None
        self.assertEqual(self.call("GET", "/health", client="")[0], 503, "asked at most every 5 seconds")
        self.server.health = (0.0, False)
        self.assertEqual(self.call("GET", "/health", client=""), (200, {"status": "ok"}))

    def test_mcp_protocol(self):
        status, body = self.rpc("initialize", {"protocolVersion": "2025-06-18"}, client="openwebui")
        self.assertEqual((status, body["result"]["protocolVersion"]), (200, "2025-06-18"))
        self.assertEqual(self.rpc("initialize", {"protocolVersion": "1"})[1]["result"]["protocolVersion"], gateway.PROTOCOLS[0])
        self.assertEqual(self.rpc("ping")[1]["result"], {})
        self.assertEqual(self.rpc("other")[1]["error"]["code"], -32601)
        self.assertEqual(self.rpc("tools/call", {"name": "memory_export"})[1]["error"]["code"], -32602)
        self.assertEqual(self.call("POST", "/mcp", {"jsonrpc": "2.0", "method": "notifications/initialized"}), (202, None))
        self.assertEqual(self.call("GET", "/mcp")[0], 405)
        self.assertEqual(self.call("POST", "/mcp", {}, headers={"MCP-Protocol-Version": "1"})[0], 400)
        ping = {"jsonrpc": "2.0", "id": 1, "method": "ping"}
        self.assertEqual(len(self.call("POST", "/mcp", [ping, ping])[1]), 2)
        for batch in ([], [ping] * 21):
            self.assertEqual(self.call("POST", "/mcp", batch)[0], 400)
        self.assertTrue(self.tool("memory_stats", {}, client="openwebui")["isError"], "without a user there is no memory")
        self.assertEqual(self.upstream.calls, [])

    def test_tools_are_described_by_the_server(self):
        self.upstream.fail = (500, None)
        self.assertEqual(self.rpc("tools/list")[1]["error"]["code"], -32603)
        self.upstream.fail = None
        tools = {tool["name"]: tool for tool in self.rpc("tools/list", client="openwebui")[1]["result"]["tools"]}
        self.assertEqual(set(tools), set(gateway.TOOLS), "only the listed ones")
        self.assertEqual(self.call("GET", "/tools")[1]["tools"], list(tools.values()))
        self.assertEqual(self.upstream.listings, ["/mcp/" + gateway.HEALTH_SCOPE], "asked once")
        stats = tools["memory_stats"]
        self.assertEqual((stats["description"], stats["annotations"]["readOnlyHint"]), ("About memory_stats", True))
        self.assertTrue(tools["memory_delete"]["annotations"]["destructiveHint"])
        self.assertNotIn("outputSchema", stats)
        self.assertEqual(stats["inputSchema"]["properties"]["query"], {"type": "string"})

    def test_a_slow_save_goes_on_after_the_answer(self):
        self.upstream.release.clear()
        with mock.patch.object(gateway, "PATIENCE", 0.2):
            answer = self.tool("memory_absorb", {"facts": ["slow"]})
        self.assertFalse(answer["isError"])
        self.assertIn("Still being worked on", answer["structuredContent"]["message"])
        self.upstream.release.set()
        for worker in [thread for thread in threading.enumerate() if thread.name == "memory_absorb"]:
            worker.join(10)
        with mock.patch.object(gateway, "saving", threading.Semaphore(0)):
            self.assertTrue(self.tool("memory_absorb", {"facts": ["one too many"]})["isError"])
            self.assertFalse(self.tool("memory_stats", {})["isError"], "others do not wait for it")

    def test_client_list(self):
        text = (self.dir / "clients.json").read_text()
        self.assertFalse([key for key in self.keys.values() if key in text], "only hashes are stored")
        sha = hashlib.sha256(self.keys["hermes-201"].encode()).hexdigest()
        self.clients("has", "hermes-201", sha)
        self.clients("has", "hermes-201", sha, "--scope", "other", rc=1)
        self.clients("has", "claw-202", sha, rc=1)
        for bad in (["issue", "Bad Name"], ["issue", "x", "--scope", "openwebui-u-0123456789abcdef"], ["issue", "x", "--scope", "a b"],
                    ["issue", "x", "--scope", gateway.HEALTH_SCOPE], ["issue", gateway.HEALTH_SCOPE]):
            self.assertNotEqual(self.manage(*bad).returncode, 0, bad)
        self.clients("revoke", "hermes-201")
        self.assertEqual(self.call("GET", "/osr/v1/whoami")[0], 401, "at once")
        self.assertEqual(self.call("GET", "/osr/v1/whoami", client="claw-202")[0], 200)
        data = json.loads((self.dir / "clients.json").read_text())
        del data["clients"]["claw-202"]["scope"]
        data["clients"]["hermes-203"] = {"key_sha256": hashlib.sha256(b"health").hexdigest(), "scope": gateway.HEALTH_SCOPE}
        (self.dir / "clients.json").write_text(json.dumps(data))
        self.assertEqual(self.call("GET", "/osr/v1/whoami", client="health")[0], 401, "nobody gets the health check's")
        self.assertEqual(self.call("GET", "/osr/v1/whoami", client="claw-202")[0], 401, "no scope is not a per-user client")
        (self.dir / "clients.json").write_text("{")
        self.assertEqual(self.call("GET", "/osr/v1/whoami", client="openwebui")[0], 503)


if __name__ == "__main__":
    unittest.main()
