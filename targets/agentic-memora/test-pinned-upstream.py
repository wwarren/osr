#!/usr/bin/env python3
"""test-pinned-upstream.py MEMORA_CHECKOUT

Run the agentic-box/memora release this target installs, for real, behind this
target's launcher and gateway, with a fake chat model and a fake embedding server
that is as strict as llama-server. Needs the packages of requirements.lock. The
agentic-memora-upstream CI job runs it.

Change the pin in install-target.sh only after this passes against it.
"""

import atexit
import concurrent.futures
import hashlib
import http.server
import json
import math
import os
import re
import shutil
import socket
import sqlite3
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
INSTALLER = (HERE / "install-target.sh").read_text(encoding="utf-8")
TMP = Path(tempfile.mkdtemp(prefix="osr-agentic-memora-test."))
atexit.register(shutil.rmtree, TMP, True)
STORES = TMP / "stores"
SERVER_KEY = "s" * 64
KEYS = {"openwebui": "webui-key", "hermes-201": "hermes-key", "openclaw-202": "claw-key"}
ALICE, BOB = {"X-User-Id": "alice"}, {"X-User-Id": "bob"}
processes = []


def free_port():
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


PORTS = {name: free_port() for name in ("server", "gateway")}


def vector(text):
    """Words hashed into a unit vector: texts that share words are near."""
    values = [0.0] * 1024
    for word in re.findall(r"\w+", text.lower()):
        values[int(hashlib.sha256(word.encode()).hexdigest(), 16) % 1024] += 1.0
    size = math.sqrt(sum(value * value for value in values)) or 1.0
    return [value / size for value in values]


class Models(http.server.BaseHTTPRequestHandler):
    """The chat proxy and the embedding server in one."""

    relationship, chats, longest, largest_batch, chat_status, chat_seconds = "RELATED", [], 0, 0, 200, 0

    def log_message(self, *_):
        pass

    def chat(self, body):
        """An answer to each of the questions memory_absorb asks."""
        prompt = body["messages"][-1]["content"]
        if "Merge these related facts" in prompt:
            return "Merged: " + " ".join(re.findall(r"^  - (.*)$", prompt, re.M))
        if '"classifications"' in prompt:
            return json.dumps({"classifications": [
                {"memory_id": int(at), "relationship": Models.relationship, "reason": "test"}
                for at in re.findall(r"^  \[#(\d+)\]", prompt, re.M)], "suggested_tags": []})
        return json.dumps({"same_project": True, "same_entity": True, "fully_replaces": True, "related": True, "reason": "test"})

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        status, reply = 200, None
        if self.path == "/tokenize":            # a token is four characters
            reply = {"tokens": re.findall(r"(?s).{1,4}", body["content"])}
        elif self.path == "/detokenize":
            reply = {"content": "".join(body["tokens"])}
        elif self.path == "/v1/embeddings":
            texts = body["input"] if isinstance(body["input"], list) else [body["input"]]
            Models.longest = max([Models.longest, *(len(text) // 4 for text in texts)])
            Models.largest_batch = max(Models.largest_batch, len(texts))
            if "dimensions" in body or Models.longest > 2046:
                status, reply = 400, {"error": {"message": "refused"}}
            else:
                reply = {"object": "list", "model": body["model"], "usage": {"prompt_tokens": 1, "total_tokens": 1},
                         "data": [{"object": "embedding", "index": i, "embedding": vector(text)} for i, text in enumerate(texts)]}
        elif self.path == "/v1/chat/completions":
            Models.chats.append(body)
            time.sleep(Models.chat_seconds)
            status = Models.chat_status
            reply = {"id": "1", "object": "chat.completion", "created": 0, "model": body["model"], "choices": [
                {"index": 0, "finish_reason": "stop", "message": {"role": "assistant", "content": self.chat(body)}}]}
        data = json.dumps(reply).encode()
        self.send_response(status if reply else 404)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


def start(program, *args, **environment):
    with open(TMP / f"{program}.log", "ab") as log:
        processes.append(subprocess.Popen([sys.executable, str(HERE / program), *args], stdout=log, stderr=log, cwd=CHECKOUT,
                                          env={**os.environ, "HOME": str(TMP), "AGENTIC_MEMORA_SERVER_KEY": SERVER_KEY,
                                               "AGENTIC_MEMORA_SERVER_PORT": str(PORTS["server"]), **environment}))


def request(port, method, path, body, headers):
    asked = urllib.request.Request(f"http://127.0.0.1:{port}{path}", None if body is None else json.dumps(body).encode(),
                                   {"Content-Type": "application/json", "Accept": "application/json, text/event-stream", **headers},
                                   method=method)
    try:
        with urllib.request.urlopen(asked, timeout=60) as response:
            return response.status, json.loads(response.read() or b"null")
    except urllib.error.HTTPError as exc:
        return exc.code, json.loads(exc.read() or b"null")


def call(method, path, body=None, key="hermes-key", headers=None):
    return request(PORTS["gateway"], method, path, body, {"Authorization": "Bearer " + key, **(headers or {})})


def setUpModule():
    models = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Models)
    threading.Thread(target=models.serve_forever, daemon=True).start()
    url = f"http://127.0.0.1:{models.server_port}"
    start("agentic-memora-server.py", str(CHECKOUT), AGENTIC_MEMORA_STORES=str(STORES), AGENTIC_MEMORA_EMBEDDING_URL=url,
          AGENTIC_MEMORA_CHAT_URL=url + "/v1", AGENTIC_MEMORA_CHAT_MODEL="small", AGENTIC_MEMORA_CHAT_TIMEOUT="20")
    clients = {name: {"key_sha256": hashlib.sha256(key.encode()).hexdigest(),
                      **({"per_user": True} if name == "openwebui" else {"scope": name})} for name, key in KEYS.items()}
    (TMP / "clients.json").write_text(json.dumps({"clients": clients}), encoding="utf-8")
    start("agentic-memora-gateway.py", AGENTIC_MEMORA_GATEWAY_PORT=str(PORTS["gateway"]), AGENTIC_MEMORA_GATEWAY_HOST="127.0.0.1",
          AGENTIC_MEMORA_CLIENTS_FILE=str(TMP / "clients.json"), AGENTIC_MEMORA_GATEWAY_RECORDS=str(TMP / "users"))
    deadline = time.monotonic() + 90
    while True:
        try:
            if call("GET", "/health")[0] == 200:
                return
        except OSError:
            pass
        if time.monotonic() > deadline or any(process.poll() is not None for process in processes):
            tearDownModule()
            raise SystemExit("Memora did not start:\n" + (TMP / "agentic-memora-server.py.log").read_text(errors="replace")[-6000:])
        time.sleep(0.5)


def tearDownModule():
    for process in processes:
        process.terminate()
        process.wait(20)


class Pinned(unittest.TestCase):
    def setUp(self):
        Models.relationship, Models.chat_status, Models.chat_seconds = "RELATED", 200, 0
        Models.chats.clear()

    def tool(self, name, key="hermes-key", headers=None, status=200, **arguments):
        got, body = call("POST", "/tools/" + name, arguments, key, headers)
        self.assertEqual(got, status, body)
        return body

    def remember(self, text, **options):
        return self.tool("memory_create", content=text, suggest_similar=False, **options)["memory"]["id"]

    def found(self, query, **options):
        return [item["memory"]["id"] for item in self.tool("memory_semantic_search", query=query, min_score=0.2, **options)["results"]]

    def previews(self, **options):
        return sorted(memory["preview"] for memory in self.tool("memory_list_compact", limit=100, **options)["memories"])

    def test_checkout_is_the_pinned_release(self):
        pinned = re.search(r"^memora_commit=(\w+)$", INSTALLER, re.M)[1]
        head = subprocess.run(["git", "-C", str(CHECKOUT), "rev-parse", "HEAD"], check=True, capture_output=True, text=True)
        self.assertEqual(head.stdout.strip(), pinned)

    def test_installer_check(self):
        checked = subprocess.run([sys.executable, str(HERE / "agentic-memora-check.py")], capture_output=True, text=True, timeout=60,
                                 env={**os.environ, "AGENTIC_MEMORA_SERVER_URL": f"http://127.0.0.1:{PORTS['server']}",
                                      "AGENTIC_MEMORA_SERVER_KEY": SERVER_KEY})
        self.assertEqual(checked.returncode, 0, checked.stderr)
        self.assertIn("stores, finds and deletes", checked.stdout)

    def test_every_scope_has_a_database_of_its_own(self):
        """IDs are small numbers that repeat in every database, so a mix-up would
        show another scope's memory instead of an error."""
        owners = {"alice": {"key": "webui-key", "headers": ALICE}, "bob": {"key": "webui-key", "headers": BOB}, "claw": {"key": "claw-key"}}
        for name, who in owners.items():
            at = self.remember(f"The secret of {name} is {name}word", **who)
            self.assertEqual(self.tool("memory_get", memory_id=at, **who)["memory"]["content"], f"The secret of {name} is {name}word")
        for name, who in owners.items():
            shown = json.dumps([self.previews(**who), self.tool("memory_hybrid_search", query="secret word", **who),
                                self.tool("memory_context", query="secret", **who), self.tool("memory_stats", **who)])
            for other in owners:
                (self.assertIn if other == name else self.assertNotIn)(other + "word", shown)
        for who in owners.values():
            scope = call("GET", "/osr/v1/whoami", **who)[1]["scope"]
            with sqlite3.connect(STORES / f"{scope}.db") as db:
                self.assertEqual(db.execute("SELECT count(*) FROM memories").fetchone()[0], len(self.previews(**who)))

    def test_scopes_do_not_mix_under_load(self):
        """Stateless requests at once, the first of each opening a new database."""
        def one(number):
            who = {"key": "webui-key", "headers": {"X-User-Id": f"load-{number % 12}"}}
            self.remember(f"Note {number} of load-{number % 12}", **who)
            return self.previews(**who)
        with concurrent.futures.ThreadPoolExecutor(12) as pool:
            list(pool.map(one, range(48)))
        for user in range(12):
            self.assertEqual(self.previews(key="webui-key", headers={"X-User-Id": f"load-{user}"}),
                             sorted(f"Note {number} of load-{user}" for number in range(48) if number % 12 == user))

    def test_one_slow_chat_model_does_not_hold_up_others(self):
        who = {"key": "webui-key", "headers": {"X-User-Id": "slow"}}
        self.remember("The garden shed is painted green", **who)
        Models.chat_seconds = 4
        worker = threading.Thread(target=self.tool, args=("memory_absorb",),
                                  kwargs={"facts": ["The garden shed has a green door"], **who})
        worker.start()
        time.sleep(1)
        started = time.monotonic()
        self.remember("Something else entirely", key="claw-key")
        self.previews(**who)
        self.assertLess(time.monotonic() - started, 2)
        worker.join()

    def test_no_file_gets_into_a_memory(self):
        """Upstream reads a local file a client names as an image: here that would
        be the way to another scope's database."""
        self.remember("Something private", key="webui-key", headers=BOB)
        victim = next(STORES.glob("openwebui-u-*.db"))
        at = self.remember("A picture")
        for source in (str(victim), victim.as_uri(), "../stores/" + victim.name, "~/x.db", "FILE://" + str(victim), "data:,x"):
            images = {"images": [{"src": source}]}
            self.tool("memory_create", status=400, content="With an image", metadata=images)
            self.assertEqual(self.tool("memory_update", memory_id=at, metadata=images).get("error"), "invalid_input")
            for name, more in (("memory_absorb", {"facts": ["Zebras have stripes " + hashlib.sha256(source.encode()).hexdigest()]}),
                               ("memory_store_document", {"content": "# T\n\nText.", "document_key": "image"})):
                call("POST", "/tools/" + name, {**more, "metadata": images})
        for file in STORES.glob("*.db"):
            self.assertNotIn(b"application/octet-stream", file.read_bytes())
        shown = json.dumps([self.tool("memory_get", memory_id=memory["id"], include_images=True)
                            for memory in self.tool("memory_list_compact", limit=100)["memories"]])
        self.assertNotIn("base64", shown)
        picture = "data:image/png;base64,iVBORw0KGgo="
        kept = self.tool("memory_create", content="A real picture", metadata={"images": [{"src": picture}]})["memory"]["id"]
        self.assertIn(picture, json.dumps(self.tool("memory_get", memory_id=kept, include_images=True)))
        self.tool("memory_delete", memory_id=kept)

    def test_facts_are_absorbed_through_the_proxy(self):
        who = {"key": "webui-key", "headers": {"X-User-Id": "dora"}}
        first = self.tool("memory_absorb", facts=["The boat of Dora is called Marlin"], **who)
        self.assertEqual((first["created"], Models.chats), (1, []), "with nothing alike there is nothing to ask")
        Models.relationship = "UPDATE"
        second = self.tool("memory_absorb", facts=["The boat of Dora is called Tuna"], **who)
        self.assertEqual(second["superseded"], 1, second)
        self.assertEqual({chat["model"] for chat in Models.chats}, {"small"})
        self.assertGreaterEqual(len(Models.chats), 2, "sorted, then checked")
        self.assertEqual(self.tool("memory_hybrid_search", query="boat called", follow="active", **who)["results"][0]["memory"]
                         ["content_preview"], "The boat of Dora is called Tuna")
        log = (TMP / "agentic-memora-server.py.log").read_text(errors="replace")
        self.assertNotIn("Marlin", log, "memories are private")

    def test_a_chat_model_that_fails_loses_nothing_and_is_asked_once(self):
        who = {"key": "webui-key", "headers": {"X-User-Id": "eve"}}
        self.remember("The bicycle of Eve is red", **who)
        Models.chat_status = 500
        self.tool("memory_absorb", facts=["The bicycle of Eve has a bell"], **who)
        self.assertIn("The bicycle of Eve has a bell", self.previews(**who))
        self.assertEqual(len(Models.chats), 1)

    def test_long_texts_fit_the_embedding_server(self):
        at = self.remember("report " * 5000)
        self.assertEqual(Models.longest, 2000)
        self.assertIn(at, self.found("report"))
        text = "\n\n".join(f"## Part {i}\n\nParagraph {i} is about subject{i}." for i in range(30))
        stored = self.tool("memory_store_document", content="# Manual\n\n" + text, document_key="manual", key="claw-key")
        self.assertGreaterEqual(stored["fragment_count"], 30)
        self.assertLessEqual(Models.largest_batch, 4)
        hits = self.tool("memory_semantic_search", query="subject17 paragraph 17", key="claw-key", content_mode="full")["results"]
        self.assertIn("subject17", json.dumps(hits[0]), "the vectors belong to their own parts")
        self.assertIn("subject29", json.dumps(self.tool("memory_get_document", document_key="manual", content_mode="full", key="claw-key")))
        self.tool("memory_delete_document", document_key="manual", key="claw-key")
        self.assertNotIn("subject", " ".join(self.previews(key="claw-key")))

    def test_every_tool_works(self):
        who = {"key": "webui-key", "headers": {"X-User-Id": "tools"}}

        def tool(name, **arguments):
            body = call("POST", "/mcp", {"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                         "params": {"name": name, "arguments": arguments}}, **who)[1]["result"]
            self.assertFalse(body["isError"], body)
            self.assertNotIn("error", body["structuredContent"])
            used.add(name)
            return body["structuredContent"]
        used = set()
        listed = {item["name"]: item for item in call("POST", "/mcp", {"jsonrpc": "2.0", "id": 1, "method": "tools/list"}, **who)
                  [1]["result"]["tools"]}
        cat = tool("memory_create", content="The cat is called Ada", tags=["home/pets"], metadata={"about": "cat"})["memory"]["id"]
        dog = tool("memory_create", content="The dog is called Bo", tags=["home/pets"])["memory"]["id"]
        for name in ("memory_semantic_search", "memory_hybrid_search"):
            self.assertEqual(tool(name, query="cat called Ada", top_k=3)["results"][0]["memory"]["id"], cat)
        self.assertEqual(tool("memory_context", query="cat called Ada", tags_any=["home/pets"])["hits"][0]["id"], cat)
        tool("memory_update", memory_id=cat, content="The cat is called Eve")
        self.assertEqual(tool("memory_get", memory_id=cat)["memory"]["content"], "The cat is called Eve")
        tool("memory_link", from_id=cat, to_id=dog)
        self.assertIn(str(dog), json.dumps(tool("memory_related", memory_id=cat)))
        tool("memory_create_todo", content="Feed the cat", priority="high")
        tool("memory_create_issue", content="The cat flap is stuck")
        tool("memory_create_section", content="All about the house", section="Home")
        tool("memory_absorb", facts=["Volcanoes erupt lava"])
        tool("memory_store_document", content="# Rules\n\nNo dogs on the sofa.", document_key="rules")
        tool("memory_get_document", document_key="rules")
        tool("memory_delete_document", document_key="rules")
        self.assertEqual(tool("memory_stats")["tag_counts"]["home/pets"], 2)
        tool("memory_delete", memory_id=cat)
        self.assertNotIn(cat, [memory["id"] for memory in tool("memory_list_compact")["memories"]])
        self.assertEqual(used, set(listed), "each tool the gateway offers exists in this release")
        for name, item in listed.items():
            self.assertFalse(re.search(r"anyOf|\$ref|oneOf", json.dumps(item)), f"{name}: some clients refuse such schemas")

    def test_memories_are_on_disk(self):
        at = self.remember("Kept on disk", key="claw-key")
        with sqlite3.connect(STORES / "openclaw-202.db") as db:
            self.assertEqual(db.execute("PRAGMA integrity_check").fetchone()[0], "ok")
            self.assertEqual(db.execute("SELECT content FROM memories WHERE id = ?", (at,)).fetchone()[0], "Kept on disk")

    def test_the_server_is_for_the_gateway_only(self):
        listing = {"jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": {}}
        good = {"Authorization": "Bearer " + SERVER_KEY}
        self.assertEqual(request(PORTS["server"], "POST", "/mcp/hermes-201", listing, good)[0], 200)
        for headers in ({}, {"Authorization": "Bearer wrong"}, {"Authorization": SERVER_KEY}):
            self.assertEqual(request(PORTS["server"], "POST", "/mcp/hermes-201", listing, headers)[0], 401)
        for path in ("/", "/mcp", "/mcp/", "/mcp/a/b", "/mcp/..", "/mcp/a.b", "/mcp/a%2Fb", "/mcp-read/hermes-201", "/health", "/admin/stores",
                     "/api/v1/stores", "/graph"):
            self.assertEqual(request(PORTS["server"], "POST", path, listing, good)[0], 404, path)
        for name in ("memory_upload_image", "memory_export_graph", "memory_import", "memory_export", "memory_migrate_images"):
            answer = request(PORTS["server"], "POST", "/mcp/hermes-201",
                             {**listing, "method": "tools/call", "params": {"name": name, "arguments": {}}}, good)[1]
            self.assertIn("Unknown tool", json.dumps(answer), name)
        self.assertEqual({file.suffix for file in STORES.iterdir()} - {".db", ".db-wal", ".db-shm", ".db-journal", ".lock"}, set())


if __name__ == "__main__":
    unittest.main(verbosity=2)
