"""A real PostgreSQL with pgvector, a fake embedding endpoint, and the services.

PostgreSQL and pgvector (0.8 or newer) are the system's packages: the tests
start a server of their own from them and need no running one.
"""

import atexit
import hashlib
import http.server
import json
import math
import os
import pwd
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "services" / "rag"))
os.environ["PYTHONPATH"] = str(ROOT / "services" / "rag")      # the extraction child

import psycopg  # noqa: E402
from osr_rag import api, clients, gateway, mcp_server, worker  # noqa: E402
from osr_rag.config import Settings  # noqa: E402
from osr_rag.core import Core  # noqa: E402
from osr_rag.migrate import migrate  # noqa: E402

TMP = tempfile.mkdtemp(prefix="osr-rag-test.", dir=os.environ.get("TMPDIR", "/tmp"))
atexit.register(shutil.rmtree, TMP, True)
_admin_dsn = None


def postgres_programs():
    """The newest installed PostgreSQL (RAG_TEST_PG_BIN chooses), or None."""
    chosen = os.environ.get("RAG_TEST_PG_BIN")
    found = [Path(chosen)] if chosen else sorted(Path("/usr/lib/postgresql").glob("*/bin"), key=lambda p: int(p.parent.name), reverse=True)
    return next((p for p in found if (p / "initdb").exists()), None)


def start_postgres():
    """A PostgreSQL of the tests' own, on a Unix socket."""
    programs = postgres_programs()
    # PostgreSQL refuses to run as root, which is what CI runs the suites as.
    account = {"user": "nobody", "group": pwd.getpwnam("nobody").pw_gid, "extra_groups": []} if os.geteuid() == 0 else {}
    base = tempfile.mkdtemp(prefix="osr-rag-pg.", dir="/tmp")       # a socket path has a length limit
    if account:
        os.chown(base, pwd.getpwnam("nobody").pw_uid, account["group"])

    def run(program, *args):
        subprocess.run([str(programs / program), "-D", base + "/data", *args], check=True, cwd="/", stdin=subprocess.DEVNULL,
                       stdout=subprocess.DEVNULL, **account)

    def stop():
        subprocess.run([str(programs / "pg_ctl"), "-D", base + "/data", "-m", "immediate", "stop"], cwd="/",
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, **account)
        shutil.rmtree(base, True)

    atexit.register(stop)
    run("initdb", "-U", "postgres", "-A", "trust", "-E", "UTF8", "--locale=C", "--no-sync")
    run("pg_ctl", "-w", "-l", base + "/log", "-o", f"-k {base} -c listen_addresses='' -c fsync=off", "start")
    return f"host={base} user=postgres dbname=postgres"


def admin_dsn():
    global _admin_dsn
    if _admin_dsn is None:
        _admin_dsn = start_postgres()
    return _admin_dsn


def fresh_database(name="osr_rag_test"):
    """An empty, migrated database, and its conninfo as the service role."""
    with psycopg.connect(admin_dsn(), autocommit=True) as conn:
        conn.execute(f'DROP DATABASE IF EXISTS "{name}" WITH (FORCE)')
        if not conn.execute("SELECT 1 FROM pg_roles WHERE rolname = 'osr-rag'").fetchone():
            conn.execute('CREATE ROLE "osr-rag" LOGIN')
        conn.execute(f'CREATE DATABASE "{name}"')
    owner = psycopg.conninfo.make_conninfo(admin_dsn(), dbname=name)
    migrate(owner, "osr-rag")
    return owner, psycopg.conninfo.make_conninfo(admin_dsn(), dbname=name, user="osr-rag")


def vector(text, size=1024):
    """Words hashed into a unit vector: texts that share words are near."""
    out = [0.0] * size
    for word in re.findall(r"[a-z0-9]+", text.lower()):
        out[int(hashlib.md5(word.encode()).hexdigest(), 16) % size] += 1.0
    length = math.sqrt(sum(x * x for x in out)) or 1.0
    return [x / length for x in out] if any(out) else [1.0] + out[1:]


class Embeddings(http.server.ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self):
        self.size, self.status, self.calls = 1024, 200, []

        class Reply(http.server.BaseHTTPRequestHandler):
            def log_message(self, *_):
                pass

            def do_POST(self):
                server = self.server
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                server.calls.append((self.path, body, self.headers.get("Authorization")))
                data = json.dumps({"data": [{"index": i, "embedding": vector(t, server.size)}
                                            for i, t in enumerate(body["input"])]}).encode()
                self.send_response(server.status)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

        super().__init__(("127.0.0.1", 0), Reply)
        threading.Thread(target=self.serve_forever, daemon=True).start()


class Stack:
    """API, MCP server, gateway and worker on free loopback ports."""

    def __init__(self):
        self.owner, dsn = fresh_database()
        self.dir = tempfile.mkdtemp(dir=TMP)
        self.embeddings = Embeddings()
        os.makedirs(os.path.join(self.dir, "import"))
        os.makedirs(os.path.join(self.dir, "credentials"))
        os.environ.update(RAG_DATABASE=dsn, RAG_CLIENTS_FILE=os.path.join(self.dir, "clients.json"))
        self.settings = Settings(
            state_dir=self.dir, import_root=os.path.join(self.dir, "import"), credentials_dir=os.path.join(self.dir, "credentials"),
            api_host="127.0.0.1", api_port=0, gateway_host="127.0.0.1", gateway_port=0, mcp_port=0, internal_key="i" * 40,
            embedding_url=f"http://127.0.0.1:{self.embeddings.server_port}/v1", query_timeout=5)
        self.core = Core(self.settings)
        self.core.db.open()
        self.worker = worker.Worker(self.core)
        self.keys = {"admin": self.client("admin", "issue", "--surface", "api", "--admin")}
        self.api = api.ApiServer(self.core)
        self.mcp = mcp_server.McpServer(self.core)
        self.settings.mcp_port = self.mcp.server_port
        self.gateway = gateway.GatewayServer(self.settings)
        for server in (self.api, self.mcp, self.gateway):
            threading.Thread(target=server.serve_forever, daemon=True).start()

    def close(self):
        for server in (self.api, self.mcp, self.gateway, self.embeddings):
            server.shutdown()
            server.server_close()
        self.core.db.close()

    def client(self, name, command, *args):
        """Run rag-clients COMMAND NAME ARGS; its output."""
        import contextlib
        import io
        out, argv = io.StringIO(), sys.argv
        sys.argv = ["rag-clients", command, *([name] if name else []), *args]
        try:
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
                clients.main()
        finally:
            sys.argv = argv
        return out.getvalue().strip()

    def sql(self, query, *params):
        with psycopg.connect(self.owner, autocommit=True, row_factory=psycopg.rows.dict_row) as conn:
            cursor = conn.execute(query, params)
            return cursor.fetchall() if cursor.description else None

    def request(self, method, path, body=None, who="admin", port=None, headers=None, key=None):
        """(status, decoded reply, headers)."""
        data = body if isinstance(body, bytes) or body is None else json.dumps(body).encode()
        headers = {**({"Authorization": "Bearer " + (key or self.keys[who])} if (key or who) else {}), **(headers or {})}
        request = urllib.request.Request(f"http://127.0.0.1:{port or self.api.server_port}{path}", data, headers, method=method)
        try:
            with urllib.request.urlopen(request, timeout=30) as reply:
                raw, status, got = reply.read(), reply.status, reply.headers
        except urllib.error.HTTPError as exc:
            raw, status, got = exc.read(), exc.code, exc.headers
        try:
            return status, json.loads(raw) if raw else None, got
        except ValueError:
            return status, raw.decode(), got

    def ok(self, method, path, body=None, **kwargs):
        status, reply, _ = self.request(method, path, body, **kwargs)
        assert status < 300, (method, path, status, reply)
        return reply

    def drain(self):
        while self.worker.run_one():
            pass

    def job(self, job):
        """Run the queue, then the job's final row."""
        self.drain()
        return self.sql("SELECT * FROM ingestion_jobs WHERE job_id = %s", job["job_id"])[0]

    def upload(self, collection, name, content, who="admin", **query):
        from urllib.parse import urlencode
        content = content.encode() if isinstance(content, str) else content
        return self.job(self.ok("POST", "/v1/documents?" + urlencode({"collection_id": collection, "filename": name, **query}), content, who=who))

    def search(self, query, who="admin", **body):
        return self.ok("POST", "/v1/search", {"query": query, **body}, who=who)["results"]

    def document(self, uri):
        rows = self.sql("SELECT * FROM documents WHERE source_uri = %s", uri)
        return rows[0] if rows else None

    def rpc(self, message, who, session=None, headers=None):
        headers = {"Content-Type": "application/json", "Accept": "application/json, text/event-stream",
                   **({"Mcp-Session-Id": session} if session else {}), **(headers or {})}
        return self.request("POST", "/mcp", message, who=who, port=self.gateway.server_port, headers=headers)

    def session(self, who):
        status, _, headers = self.rpc({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
            "protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "test", "version": "1"}}}, who)
        assert status == 200, status
        return headers["Mcp-Session-Id"]

    def tool(self, who, name, session=None, **arguments):
        _, reply, _ = self.rpc({"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": name, "arguments": arguments}},
                               who, session or self.session(who))
        return reply["result"]
