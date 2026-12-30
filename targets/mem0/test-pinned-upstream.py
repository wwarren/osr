#!/usr/bin/env python3
"""test-pinned-upstream.py MEM0_CHECKOUT

Run the Mem0 release this target installs, for real, behind this target's
launcher and gateway: its server, migrations and library on a PostgreSQL with
pgvector of the test's own, with a fake chat model and a fake embedding server
that is as strict as llama-server. Needs the packages of requirements.lock, and
PostgreSQL's programs in MEM0_TEST_PG_BIN. The mem0-upstream CI job runs it.

Change the pin in install-target.sh only after this passes against it.
"""

import atexit
import hashlib
import http.server
import json
import math
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
CHECKOUT = Path(sys.argv.pop(1)).resolve()
SERVER = CHECKOUT / "server"
INSTALLER = (HERE / "install-target.sh").read_text(encoding="utf-8")
PG = Path(os.environ.get("MEM0_TEST_PG_BIN", "/usr/lib/postgresql/17/bin"))
TMP = Path(tempfile.mkdtemp(prefix="osr-mem0-test."))
atexit.register(shutil.rmtree, TMP, True)
KEYS = {"openwebui": "webui-key", "hermes-201": "hermes-key", "openclaw-202": "claw-key"}
ALICE, BOB = {"X-User-Id": "alice"}, {"X-User-Id": "bob"}
processes = []


def free_port():
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


PORTS = {name: free_port() for name in ("postgres", "api", "gateway")}


def words(text):
    return re.findall(r"\w+", text.lower())


def vector(text):
    """Words hashed into a unit vector: texts that share words are near."""
    values = [0.0] * 1024
    for word in words(text):
        values[int(hashlib.sha256(word.encode()).hexdigest(), 16) % 1024] += 1.0
    size = math.sqrt(sum(value * value for value in values)) or 1.0
    return [value / size for value in values]


class Models(http.server.BaseHTTPRequestHandler):
    """The chat proxy and the embedding server in one."""

    facts, chats, longest = [], [], 0

    def log_message(self, *_):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        status, reply = 200, None
        if self.path == "/tokenize":            # a token is four characters
            reply = {"tokens": re.findall(r"(?s).{1,4}", body["content"])}
        elif self.path == "/detokenize":
            reply = {"content": "".join(body["tokens"])}
        elif self.path == "/v1/embeddings":
            Models.longest = max([Models.longest, *(len(text) // 4 for text in body["input"])])
            if "dimensions" in body or body.get("encoding_format") != "float" or Models.longest > 2046:
                status, reply = 400, {"error": {"message": "refused"}}
            else:
                reply = {"object": "list", "model": body["model"], "usage": {"prompt_tokens": 1, "total_tokens": 1},
                         "data": [{"object": "embedding", "index": i, "embedding": vector(text)}
                                  for i, text in enumerate(body["input"])]}
        elif self.path == "/v1/chat/completions":
            Models.chats.append(body)
            content = json.dumps({"memory": [{"id": str(i), "text": fact} for i, fact in enumerate(Models.facts)]})
            reply = {"id": "1", "object": "chat.completion", "created": 0, "model": body["model"],
                     "choices": [{"index": 0, "finish_reason": "stop", "message": {"role": "assistant", "content": content}}]}
        data = json.dumps(reply).encode()
        self.send_response(status if reply else 404)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


def installed_environment():
    """mem0.env as install-target.sh writes it, moved to this test's ports."""
    end = INSTALLER.index('} | put 0600 root:root "$etc/mem0.env"')
    block = INSTALLER[INSTALLER.rindex("\n{\n", 0, end):end] + "}\n"
    for name in ("db-password", "jwt-secret", "admin-api-key"):
        (TMP / name).write_text(hashlib.sha256(name.encode()).hexdigest() + "\n", encoding="utf-8", newline="\n")
    lines = subprocess.run([shutil.which("bash"), "-c", block], cwd=TMP, check=True, capture_output=True, text=True,
                           env={**os.environ, "etc": ".", "home": ".", "model": "small", "kindi_timeout": "20"}).stdout
    values = dict(line.split("=", 1) for line in lines.splitlines())
    values["POSTGRES_PORT"] = str(PORTS["postgres"])
    for name in ("HOME", "MEM0_DIR"):
        values[name] = str(TMP)
    values["HISTORY_DB_PATH"] = str(TMP / "history.db")
    values["MEM0_TELEMETRY_STATE_PATH"] = str(TMP / "telemetry.json")
    return values


def start_postgres(password):
    # PostgreSQL refuses to run as root, which is what some CI runners are.
    account = {}
    if hasattr(os, "geteuid") and os.geteuid() == 0:
        import pwd
        nobody = pwd.getpwnam("nobody")
        account = {"user": "nobody", "group": nobody.pw_gid, "extra_groups": []}
        os.chmod(TMP, 0o711)
        os.mkdir(TMP / "pg")
        os.chown(TMP / "pg", nobody.pw_uid, nobody.pw_gid)
    base = TMP / "pg"
    base.mkdir(exist_ok=True)
    data = str(base / "data")
    options = f"-p {PORTS['postgres']} -c listen_addresses=127.0.0.1 -c fsync=off"
    if os.name != "nt":
        options += f" -k {base}"

    def run(program, *args, check=True):
        subprocess.run([str(PG / program), "-D", data, *args], check=check, cwd=base, stdin=subprocess.DEVNULL,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, **account)
    run("initdb", "-U", "postgres", "-A", "trust", "-E", "UTF8", "--locale=C", "--no-sync")
    run("pg_ctl", "-w", "-l", str(base / "log"), "-o", options, "start")
    atexit.register(run, "pg_ctl", "-m", "immediate", "stop", check=False)
    import psycopg
    admin = f"host=127.0.0.1 port={PORTS['postgres']} user=postgres"
    with psycopg.connect(admin + " dbname=postgres", autocommit=True) as conn:
        conn.execute(f"CREATE ROLE mem0 LOGIN NOSUPERUSER PASSWORD '{password}'")
        conn.execute("CREATE DATABASE mem0 OWNER mem0")
    with psycopg.connect(admin + " dbname=mem0", autocommit=True) as conn:
        conn.execute("CREATE EXTENSION vector")
    return admin + " dbname=mem0"


def start(program, *args, **environment):
    with open(TMP / f"{program}.log", "ab") as log:
        processes.append(subprocess.Popen([sys.executable, str(HERE / program), *args], stdout=log, stderr=log,
                                          cwd=SERVER, env={**os.environ, **environment}))


def call(method, path, body=None, key="hermes-key", headers=None):
    request = urllib.request.Request(f"http://127.0.0.1:{PORTS['gateway']}{path}",
                                     None if body is None else json.dumps(body).encode(),
                                     {"Authorization": "Bearer " + key, "Content-Type": "application/json", **(headers or {})},
                                     method=method)
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            return response.status, json.loads(response.read() or b"null")
    except urllib.error.HTTPError as exc:
        return exc.code, json.loads(exc.read() or b"null")


def setUpModule():
    global environment, dsn
    models = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Models)
    threading.Thread(target=models.serve_forever, daemon=True).start()
    url = f"http://127.0.0.1:{models.server_port}"
    environment = installed_environment()
    dsn = start_postgres(environment["POSTGRES_PASSWORD"])
    subprocess.run([sys.executable, "-m", "alembic", "upgrade", "head"], cwd=SERVER, check=True,
                   env={**os.environ, **environment}, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    start("mem0-server.py", str(SERVER), **environment, MEM0_API_PORT=str(PORTS["api"]), MEM0_EMBEDDING_URL=url,
          MEM0_CHAT_URL=url + "/v1")
    clients = {name: {"key_sha256": hashlib.sha256(key.encode()).hexdigest(),
                      **({"per_user": True} if name == "openwebui" else {"scope": name})} for name, key in KEYS.items()}
    (TMP / "clients.json").write_text(json.dumps({"clients": clients}), encoding="utf-8")
    start("mem0-gateway.py", MEM0_ADMIN_API_KEY=environment["ADMIN_API_KEY"], MEM0_API_PORT=str(PORTS["api"]),
          MEM0_GATEWAY_PORT=str(PORTS["gateway"]), MEM0_GATEWAY_HOST="127.0.0.1",
          MEM0_CLIENTS_FILE=str(TMP / "clients.json"), MEM0_GATEWAY_RECORDS=str(TMP / "users"))
    deadline = time.monotonic() + 90
    while True:
        try:
            if call("GET", "/health")[0] == 200:
                return
        except OSError:
            pass
        if time.monotonic() > deadline or any(process.poll() is not None for process in processes):
            tearDownModule()
            raise SystemExit("Mem0 did not start:\n" + (TMP / "mem0-server.py.log").read_text(errors="replace")[-6000:])
        time.sleep(0.5)


def tearDownModule():
    for process in processes:
        process.terminate()
        process.wait(20)


def texts(answer):
    return sorted(item["memory"] for item in answer[1]["results"])


class Pinned(unittest.TestCase):
    def remember(self, text, **options):
        status, body = call("POST", "/memories", {"messages": [{"role": "user", "content": text}], "infer": False}, **options)
        self.assertEqual(status, 200, body)
        return body["results"][0]["id"]

    def test_checkout_is_the_pinned_release(self):
        pinned = re.search(r"^mem0_commit=(\w+)$", INSTALLER, re.M)[1]
        head = subprocess.run(["git", "-C", str(CHECKOUT), "rev-parse", "HEAD"], check=True, capture_output=True, text=True)
        self.assertEqual(head.stdout.strip(), pinned)

    def test_installer_check(self):
        checked = subprocess.run([sys.executable, str(HERE / "mem0-check.py")], capture_output=True, text=True, timeout=60,
                                 env={**os.environ, "MEM0_API_URL": f"http://127.0.0.1:{PORTS['api']}",
                                      "MEM0_ADMIN_API_KEY": environment["ADMIN_API_KEY"]})
        self.assertEqual(checked.returncode, 0, checked.stderr)
        self.assertIn("stores, finds and deletes", checked.stdout)

    def test_facts_are_extracted_once_through_the_proxy(self):
        Models.facts, Models.chats = ["Alice grows tomatoes in raised beds"], []
        status, body = call("POST", "/memories", {"messages": [{"role": "user", "content": "I grow tomatoes, in raised beds"}],
                                                  "metadata": {"project": "garden"}}, "webui-key", ALICE)
        self.assertEqual((status, [item["memory"] for item in body["results"]]), (200, Models.facts))
        self.assertEqual((len(Models.chats), Models.chats[0]["model"]), (1, "small"))
        self.assertEqual(Models.chats[0]["response_format"], {"type": "json_object"})
        found = call("POST", "/search", {"query": "tomatoes in beds", "filters": {"project": "garden"}}, "webui-key", ALICE)
        self.assertEqual(texts(found), Models.facts)
        for filters in ({"project": "house"}, {}):
            other = call("POST", "/search", {"query": "tomatoes in beds", "filters": filters}, "webui-key", ALICE if filters else BOB)
            self.assertEqual(texts(other), [])

    def test_a_long_message_fits_the_embedding_server(self):
        Models.facts = ["The report is long"]
        status, body = call("POST", "/memories", {"messages": [{"role": "user", "content": "report " * 5000}]}, "claw-key")
        self.assertEqual((status, len(body["results"])), (200, 1))
        self.assertEqual(Models.longest, 2000)

    def test_one_user_cannot_reach_anothers_memory(self):
        at = self.remember("Bob keeps bees", key="webui-key", headers=BOB)
        for method, path, body in (("GET", "", None), ("GET", "/history", None), ("PUT", "", {"text": "changed"}), ("DELETE", "", None)):
            for who in ({"key": "webui-key", "headers": ALICE}, {"key": "hermes-key"}):
                self.assertEqual(call(method, f"/memories/{at}{path}", body, **who)[0], 404)
        bob = {"key": "webui-key", "headers": BOB}
        self.assertEqual(call("GET", f"/memories/{at}", **bob)[1]["memory"], "Bob keeps bees")
        self.assertEqual(call("PUT", f"/memories/{at}", {"text": "Bob keeps hens"}, **bob)[0], 200)
        self.assertEqual(texts(call("POST", "/search", {"query": "hens"}, **bob)), ["Bob keeps hens"])
        self.assertEqual(len(call("GET", f"/memories/{at}/history", **bob)[1]), 2)
        self.assertEqual(call("DELETE", f"/memories/{at}", **bob)[0], 200)
        self.assertEqual(call("GET", f"/memories/{at}", **bob)[0], 404)

    def test_a_small_memory_is_found_among_many(self):
        """An HNSW index would return the nearest of everybody, then drop them."""
        import psycopg
        self.remember("The boat is called Marlin", key="webui-key", headers={"X-User-Id": "carol"})
        with psycopg.connect(dsn) as conn:
            self.assertEqual(conn.execute("SELECT count(*) FROM pg_indexes WHERE tablename = 'memories' AND indexdef LIKE '%hnsw%'").fetchone()[0], 0)
            near = json.dumps(vector("what is the boat called"))
            conn.execute("INSERT INTO memories (id, vector, payload) SELECT gen_random_uuid(), %s::vector, "
                         "jsonb_build_object('user_id', 'crowd', 'data', 'x') FROM generate_series(1, 2000)", (near,))
        found = call("POST", "/search", {"query": "what is the boat called"}, "webui-key", {"X-User-Id": "carol"})
        self.assertEqual(texts(found), ["The boat is called Marlin"])

    def test_forgetting_everything_leaves_no_messages_to_learn_from(self):
        import sqlite3
        Models.facts = ["Dave's code word is xylophone"]
        dave = {"key": "webui-key", "headers": {"X-User-Id": "dave"}}
        kept = self.remember("Not Dave's", key="hermes-key")
        call("POST", "/memories", {"messages": [{"role": "user", "content": "My code word is xylophone"}]}, **dave)
        scope = call("GET", "/osr/v1/whoami", **dave)[1]["scope"]

        def messages():
            with sqlite3.connect(TMP / "history.db") as db:
                return db.execute("SELECT count(*) FROM messages WHERE session_scope LIKE ?", (f"%{scope}%",)).fetchone()[0]
        self.assertGreater(messages(), 0)
        status, body = call("POST", "/mcp", {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {
            "name": "delete_all_memories", "arguments": {"confirm": True}}}, **dave)
        self.assertEqual((status, body["result"]["isError"]), (200, False))
        self.assertEqual((texts(call("GET", "/memories", **dave)), messages()), ([], 0))
        self.assertEqual(call("GET", f"/memories/{kept}")[0], 200)

    def test_every_tool_works(self):
        def tool(name, **arguments):
            body = call("POST", "/mcp", {"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                         "params": {"name": name, "arguments": arguments}}, "claw-key")[1]["result"]
            self.assertFalse(body["isError"], body)
            return body["structuredContent"]
        at = tool("add_memory", text="The cat is called Ada", infer=False, metadata={"about": "cat"})["results"][0]["id"]
        self.assertEqual(tool("search_memories", query="cat called", filters={"about": "cat"}, top_k=3)["results"][0]["id"], at)
        self.assertIn(at, [item["id"] for item in tool("get_memories", top_k=50)["results"]])
        tool("update_memory", memory_id=at, text="The cat is called Eve")
        self.assertEqual(tool("get_memory", memory_id=at)["memory"], "The cat is called Eve")
        tool("delete_memory", memory_id=at)
        self.assertNotIn(at, [item["id"] for item in tool("get_memories")["results"]])

    def test_requests_are_not_logged_in_the_database(self):
        import psycopg
        call("GET", "/memories")
        with psycopg.connect(dsn) as conn:
            self.assertEqual(conn.execute("SELECT count(*) FROM request_logs").fetchone()[0], 0)


if __name__ == "__main__":
    unittest.main(verbosity=2)
