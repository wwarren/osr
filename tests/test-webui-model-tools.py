"""tools/webui-model-tools.py against stand-ins for the router and Open WebUI,
and tools/webui-model-tools.sh against a fake pct.

Run: python3 tests/test-webui-model-tools.py (stdlib only).
"""
import http.server
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import threading
import unittest
from urllib.parse import parse_qs, urlparse

ROOT = pathlib.Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "tools" / "webui-model-tools.py"
RAG, HONCHO = "server:mcp:osr-rag", "server:mcp:honcho"


class Handler(http.server.BaseHTTPRequestHandler):
    """Both servers: the paths do not overlap."""

    def log_message(self, *_args):
        pass

    def reply(self, status, body):
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        s, url = self.server, urlparse(self.path)
        router = url.path in ("/routing/inventory", "/v1/models")
        if self.headers.get("Authorization") != ("Bearer router-key" if router else "Bearer admin-key"):
            return self.reply(401, {})
        if url.path == "/routing/inventory":
            return self.reply(200, {"models": s.inventory, "errors": s.errors})
        if url.path == "/v1/models":
            return self.reply(200, {"data": s.listed})
        if url.path == "/api/v1/configs/tool_servers":
            return self.reply(200, {"TOOL_SERVER_CONNECTIONS": s.connections})
        if url.path == "/api/models":
            rows = {i: {"id": i, "name": i} for i in s.base}
            for i, row in s.rows.items():
                rows[i] = {"id": i, "name": row["name"], "info": {"id": i, "base_model_id": row["base_model_id"]}}
            return self.reply(200, {"data": list(rows.values())})
        if url.path == "/api/v1/models/model":
            return self.reply(200, s.rows[parse_qs(url.query)["id"][0]])
        return self.reply(404, {})

    def do_POST(self):
        s, form = self.server, json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        s.writes.append(form)
        if form["id"] in s.refuse:
            return self.reply(400, {})
        s.rows[form["id"]] = {**s.rows.get(form["id"], {}), **form}
        return self.reply(200, form)


class ModelTools(unittest.TestCase):
    def setUp(self):
        self.server = s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.addCleanup(s.server_close)
        self.addCleanup(s.shutdown)
        threading.Thread(target=s.serve_forever, daemon=True).start()
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = pathlib.Path(tmp.name)
        (self.dir / ".env").write_text(f"ROUTER_PORT={s.server_port}\n")
        (self.dir / "secrets.env").write_text("ROUTER_API_KEY=router-key\n")
        (self.dir / "token").write_text("admin-key\n")
        s.inventory = [{"name": "qwen", "tools": True}, {"name": "small", "tools": True}, {"name": "gemma", "tools": False},
                       {"name": "mystery", "tools": None}, {"name": "two", "tools": False}, {"name": "two", "tools": True},
                       {"name": "embed", "tools": None, "is_embedding": True}]
        s.listed = [{"id": "auto", "owned_by": "router"}, {"id": "openai/gpt-x", "owned_by": "openai"},
                    {"id": "free/x", "owned_by": "freellmapi"}, {"id": "qwen", "owned_by": "strata", "context_length": 65536},
                    {"id": "small", "owned_by": "ollama", "context_length": 16384}, {"id": "gemma", "owned_by": "ollama"},
                    {"id": "mystery", "owned_by": "llamacpp"}, {"id": "two", "owned_by": "ollama"}]
        s.connections = [{"info": {"id": name}, "config": {"enable": True}} for name in ("honcho", "osr-rag")]
        s.base = [item["id"] for item in s.listed] + ["hermes-agent"]
        s.rows, s.writes, s.refuse, s.errors = {}, [], set(), {}

    def run_script(self, *names, rc=0):
        done = subprocess.run([sys.executable, str(SCRIPT), *[n for n in names if n.startswith("--")],
                               f"http://127.0.0.1:{self.server.server_port}", str(self.dir / "token"),
                               *[n for n in names if not n.startswith("--")]],
                              capture_output=True, text=True, env={**os.environ, "OSR_ROUTER_DIR": str(self.dir)})
        self.assertEqual(done.returncode, rc, done.stdout + done.stderr)
        return done.stdout + done.stderr

    def tools(self):
        return {name: row["meta"].get("toolIds") for name, row in self.server.rows.items()}

    def test_only_models_that_take_tools(self):
        out = self.run_script("osr-rag")
        self.assertEqual(self.tools(), {name: [RAG] for name in ("auto", "openai/gpt-x", "qwen", "small", "two")})
        self.assertIn("do not say whether they take tools: free/x, mystery", out)
        # As without an entry: administrators only.
        self.assertTrue(all(form["access_grants"] == [] for form in self.server.writes))

    def test_a_small_context_does_not_get_honcho(self):
        self.assertIn("under 32768: small", self.run_script())
        self.assertEqual(self.tools()["small"], [RAG])
        self.assertEqual(self.tools()["qwen"], [HONCHO, RAG])

    def test_a_preset_keeps_everything_else(self):
        self.server.rows["mine"] = {"id": "mine", "name": "Mine", "base_model_id": "qwen", "params": {"system": "Be brief"},
                                    "meta": {"description": "d", "toolIds": [HONCHO, "own"], "chat_variables_schema": []}}
        self.run_script("osr-rag")
        form = next(form for form in self.server.writes if form["id"] == "mine")
        self.assertEqual(form["meta"]["toolIds"], [HONCHO, "own", RAG])
        self.assertEqual((form["name"], form["base_model_id"], form["params"], form["meta"]["description"]),
                         ("Mine", "qwen", {"system": "Be brief"}, "d"))
        # Not sent, so Open WebUI leaves them; the last is Open WebUI's own addition.
        self.assertFalse({"access_grants", "is_active"} & set(form) or "chat_variables_schema" in form["meta"])

    def test_switched_off_stays_off(self):
        self.run_script()
        self.server.rows["qwen"]["meta"]["toolIds"] = []
        self.server.writes.clear()
        self.assertIn("no model to switch it on for", self.run_script())
        self.assertEqual((self.server.writes, self.tools()["qwen"]), ([], []))

    def test_every_router_model_is_accounted_for(self):
        self.server.base.remove("two")
        self.server.errors = {"http://192.0.2.9:11434": "ConnectError"}
        out = self.run_script("osr-rag")
        self.assertIn("reports that they do not take tools: gemma", out)
        self.assertIn("Not in Open WebUI's model list, so perhaps disabled there: two", out)
        self.assertIn("cannot read http://192.0.2.9:11434, so its models are missing here: ConnectError", out)
        self.assertNotIn("Unchanged", out)
        self.assertIn("on already or switched off by an administrator: auto, openai/gpt-x, qwen, small", self.run_script("osr-rag"))
        for name in ("free/x", "mystery"):
            self.assertIn(name, out)

    def test_many_models_of_one_provider_are_counted(self):
        self.server.listed += [{"id": f"free/{n}", "owned_by": "freellmapi"} for n in range(20)]
        self.server.base += [f"free/{n}" for n in range(20)]
        out = self.run_script("osr-rag")
        self.assertIn("whether they take tools: free/* (21 models), mystery", out)

    def test_dry_run_changes_nothing(self):
        self.assertIn("would be on in new chats with: auto", self.run_script("--dry-run"))
        self.assertEqual(self.server.writes, [])

    def test_no_tool_capable_model(self):
        self.server.inventory = [{"name": "gemma", "tools": False}]
        self.server.listed = [{"id": "auto", "owned_by": "router"}, {"id": "gemma", "owned_by": "ollama"}]
        self.run_script()
        self.assertEqual(self.server.writes, [])

    def test_an_empty_inventory_is_an_error(self):
        self.server.inventory, self.server.listed = [], [{"id": "auto", "owned_by": "router"}]
        self.assertIn("lists no models now", self.run_script(rc=1))
        self.assertEqual(self.server.writes, [])

    def test_an_unregistered_server_is_not_switched_on(self):
        self.server.connections = self.server.connections[1:]
        self.assertIn("Honcho Memory is not registered", self.run_script("honcho"))
        self.run_script()
        self.assertEqual(self.tools()["qwen"], [RAG])

    def test_one_refusal_does_not_stop_the_rest(self):
        self.server.refuse = {"auto"}
        self.assertIn("Open WebUI refused: auto", self.run_script("osr-rag", rc=1))
        self.assertEqual(self.tools()["qwen"], [RAG])


@unittest.skipIf(os.name == "nt", "needs bash")
class HostScript(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = pathlib.Path(tmp.name)
        pct = self.dir / "bin" / "pct"
        pct.parent.mkdir()
        pct.write_text('''#!/usr/bin/env bash
printf '%s\\n' "$*" >> "$FAKE/calls"
case "$*" in
  status*) echo 'status: running' ;;
  *'mktemp -d'*) echo /root/webui-model-tools.abc123 ;;
  *'cat > '*) cat > "$FAKE/token" ;;
  *PORT=*) echo 8081 ;;
esac
''')
        pct.chmod(0o755)
        # The router CT is on another node, reached over a fake ssh.
        ssh = pct.with_name("ssh")
        ssh.write_text('#!/usr/bin/env bash\nfor a in "$@"; do case $a in root@*) echo "$a" >> "$FAKE/ssh" ;; esac; done\nexec bash -c "${!#}"\n')
        ssh.chmod(0o755)
        self.conf = self.dir / "nodes" / "pve2" / "lxc"
        self.conf.mkdir(parents=True)
        (self.conf / "280.conf").write_text("tags: ai;osr-router\n[old]\ntags: x\n")
        (self.conf / "281.conf").write_text("tags: ai\n[old]\ntags: osr-router\n")

    def run_script(self, *args, **env):
        base = {**os.environ, "PATH": f"{self.dir / 'bin'}:{os.environ['PATH']}", "FAKE": str(self.dir),
                "PVE_NODES_DIR": str(self.dir / "nodes"), "OSR_PVE_NODES_DIR": str(self.dir / "nodes"),
                "OSR_PVE_MEMBERS": str(self.dir / "members"), "OSR_LOCAL_NODE": "pve1",
                "OSR_REMOTE_PCT": str(self.dir / "bin" / "pct"), "OPENWEBUI_ADMIN_TOKEN": "admin-secret", **env}
        base.pop("ROUTER_CT_ID", None)
        return subprocess.run(["bash", str(ROOT / "tools" / "webui-model-tools.sh"), *args],
                              capture_output=True, text=True, env=base, stdin=subprocess.DEVNULL)

    def test_the_router_is_found_on_another_node(self):
        done = self.run_script("--dry-run", "osr-rag")
        self.assertEqual(done.returncode, 0, done.stderr)
        calls = (self.dir / "calls").read_text()
        self.assertIn("webui-model-tools.py --dry-run http://127.0.0.1:8081 /root/webui-model-tools.abc123/admin-token osr-rag", calls)
        self.assertIn("root@pve2", (self.dir / "ssh").read_text())
        self.assertNotIn("admin-secret", calls)
        self.assertEqual((self.dir / "token").read_text(), "admin-secret\n")
        self.assertIn("rm -rf -- /root/webui-model-tools.abc123", calls.splitlines()[-1])

    def test_two_routers_are_not_guessed_between(self):
        (self.conf / "290.conf").write_text("tags: osr-router\n")
        done = self.run_script()
        self.assertNotEqual(done.returncode, 0)
        self.assertIn("280 290", done.stderr)

    def test_an_admin_key_is_needed(self):
        done = self.run_script(OPENWEBUI_ADMIN_TOKEN="")
        self.assertNotEqual(done.returncode, 0)
        self.assertIn("Set OPENWEBUI_ADMIN_TOKEN", done.stderr)


if __name__ == "__main__":
    unittest.main()
