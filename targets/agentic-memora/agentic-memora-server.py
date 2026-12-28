#!/usr/bin/env python3
"""Start agentic-box/memora (the pinned release) for this CT, on loopback.

  agentic-memora-server.py SERVER_DIR

Upstream's own start-up serves databases that are all known when it starts, to
anybody who reaches its port, with a graph page and an administration API beside
them. This CT needs something else, so it builds the same MCP server itself:

* a SQLite file per scope (one agent, or one Open WebUI user), made when the
  scope is first used: POST /mcp/<scope> works on STORES/<scope>.db and nothing
  else. Upstream reads its list of databases for every call, so adding to it
  needs no restart;
* only for the gateway, which has the key: other accounts in the CT can reach a
  loopback port too;
* no sessions. Upstream ties a session to the database it was opened on; here
  every request names its own;
* only the tools in TOOLS. Others read or write files, or move data elsewhere;
* no local files as images. Upstream copies the file a memory's metadata names
  into the memory, which would hand any client another scope's database;
* no memories in the log. Upstream logs the texts of a replaced memory;
* embedding inputs cut to what the embedding server takes in one piece, a few at
  a time, and no retry behind a slow chat model.
"""

import hmac
import json
import logging
import os
import re
import sys
import threading
import urllib.request

EMBEDDING_URL = os.environ.get("AGENTIC_MEMORA_EMBEDDING_URL", "http://127.0.0.1:8766")
CHAT_URL = os.environ.get("AGENTIC_MEMORA_CHAT_URL", "http://127.0.0.1:8765/v1")
# The embedding server's context is 2048 tokens, end markers included.
EMBEDDING_TOKENS = 2000
# Upstream gives up on an embedding request after 90 seconds, and sends all
# parts of a document in one. The CPU needs seconds for a long text.
EMBEDDING_BATCH = 4
SCOPE_RE = re.compile(r"[A-Za-z0-9_-]{1,100}")
HEALTH_SCOPE = "osr-health-check"
# Upstream's "leader" tools, without memory_list and memory_digest (their work is
# done by memory_list_compact and memory_context, and every tool costs the model
# context) and memory_tags (it lists the allowed tags, and here all are), and with the one that deletes a stored document.
TOOLS = frozenset((
    "memory_absorb", "memory_context", "memory_create", "memory_create_issue", "memory_create_section",
    "memory_create_todo", "memory_delete", "memory_delete_document", "memory_get", "memory_get_document",
    "memory_hybrid_search", "memory_link", "memory_list_compact", "memory_related", "memory_semantic_search",
    "memory_stats", "memory_store_document", "memory_update"))


def environment(stores, chat_model, chat_timeout):
    """What upstream reads from the environment, most of it when imported."""
    return {
        "MEMORA_DATABASES": json.dumps({HEALTH_SCOPE: os.path.join(stores, HEALTH_SCOPE + ".db")}),
        "MEMORA_DEFAULT_DB": HEALTH_SCOPE,
        "MEMORA_DB_PATH": os.path.join(stores, HEALTH_SCOPE + ".db"),
        "MEMORA_ALLOW_ANY_TAG": "1",
        # Never upstream's word-count vectors in place of the model's.
        "MEMORA_EMBEDDING_MODEL": "openai", "MEMORA_EMBEDDING_STRICT": "1",
        "MEMORA_EMBEDDING_BASE_URL": EMBEDDING_URL + "/v1", "MEMORA_EMBEDDING_API_KEY": "local",
        "OPENAI_EMBEDDING_MODEL": "qwen3-embedding-0.6b",
        "OPENAI_BASE_URL": CHAT_URL, "OPENAI_API_KEY": "local",
        "MEMORA_LLM_MODEL": chat_model, "MEMORA_LLM_TIMEOUT": chat_timeout}


def ask_embedding_server(path, payload):
    request = urllib.request.Request(EMBEDDING_URL + path, json.dumps(payload).encode(),
                                     {"Content-Type": "application/json"})
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    with opener.open(request, timeout=60) as response:
        return json.load(response)


def fit(text, ask=ask_embedding_server):
    """TEXT, or its first EMBEDDING_TOKENS tokens. A token is at least a byte."""
    if len(text.encode("utf-8", "replace")) <= EMBEDDING_TOKENS:
        return text
    tokens = ask("/tokenize", {"content": text})["tokens"]
    if len(tokens) <= EMBEDDING_TOKENS:
        return text
    return ask("/detokenize", {"tokens": tokens[:EMBEDDING_TOKENS]})["content"]


def adapt_embeddings(embeddings):
    request = embeddings._request_embeddings

    def in_pieces(openai_module, value, model):
        if isinstance(value, str):
            return request(openai_module, fit(value), model)
        whole, data = None, []
        for start in range(0, len(value), EMBEDDING_BATCH):
            answer = request(openai_module, [fit(text) for text in value[start:start + EMBEDDING_BATCH]], model)
            for item in answer[0].data:
                item.index += start
                data.append(item)
            whole = whole or answer
        whole[0].data = data
        return whole
    embeddings._request_embeddings = in_pieces


def image_source(src, *_args, **_kwargs):
    """In place of upstream's function, which also reads the file SRC names."""
    if isinstance(src, str) and src.startswith(("data:image/", "https://", "http://")):
        return src
    raise ValueError("an image must be a data:image/ URI or a web address; files are not read here")


def adapt_llm(storage):
    client = storage._get_llm_client()          # upstream keeps this one for good
    storage._llm_client_cache["llm_client"] = client.with_options(max_retries=0)


class Stores:
    """The database of each scope, added to upstream's list when first used."""

    def __init__(self, directory):
        self.directory = directory
        self.known = json.loads(os.environ["MEMORA_DATABASES"])
        self.lock = threading.Lock()

    def open(self, scope):
        if scope in self.known:
            return
        with self.lock:
            known = {**self.known, scope: os.path.join(self.directory, scope + ".db")}
            os.environ["MEMORA_DATABASES"] = json.dumps(known)
            self.known = known


def guard(app, stores, key):
    """APP for requests to /mcp/<scope> that carry KEY; nothing else exists."""
    expected = b"Bearer " + key.encode()

    async def guarded(scope, receive, send):
        if scope["type"] == "lifespan":
            return await app(scope, receive, send)
        if scope["type"] != "http":
            return None
        given = dict(scope["headers"]).get(b"authorization", b"")
        prefix, _, name = scope["path"].rpartition("/")
        status = (401 if not hmac.compare_digest(given, expected) else
                  404 if prefix != "/mcp" or not SCOPE_RE.fullmatch(name) else None)
        if status:
            await send({"type": "http.response.start", "status": status, "headers": [(b"content-length", b"0")]})
            return await send({"type": "http.response.body", "body": b""})
        stores.open(name)
        return await app(scope, receive, send)
    return guarded


def load(server_dir, stores, key, chat_model, chat_timeout):
    """Upstream's MCP server as an ASGI application, set up for this CT."""
    # First of all: importing upstream reads the environment.
    os.environ.update(environment(stores, chat_model, chat_timeout))
    os.makedirs(stores, mode=0o700, exist_ok=True)
    sys.path.insert(0, server_dir)
    from memora import db_routing, embeddings, server, storage

    for name in ("memora", "mcp", "httpx"):
        logging.getLogger(name).setLevel(logging.WARNING)
    for name in {tool.name for tool in server.mcp._tool_manager.list_tools()} - TOOLS:
        server.mcp.remove_tool(name)
    missing = TOOLS - {tool.name for tool in server.mcp._tool_manager.list_tools()}
    if missing:
        raise RuntimeError("this release of Memora has no " + ", ".join(sorted(missing)))
    server._sanitize_tool_schemas(server.mcp)
    adapt_embeddings(embeddings)
    storage._process_image_for_storage = image_source
    adapt_llm(storage)
    server.mcp.settings.stateless_http = True
    server.mcp.settings.json_response = True
    app = db_routing.make_router(server.mcp.streamable_http_app(), read_enabled=False)
    return guard(app, Stores(stores), key)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("Usage: agentic-memora-server.py SERVER_DIR")
    server_key = os.environ.get("AGENTIC_MEMORA_SERVER_KEY", "")
    if len(server_key) < 32:
        sys.exit("AGENTIC_MEMORA_SERVER_KEY is missing (/etc/agentic-memora-target/server.env)")
    import uvicorn
    uvicorn.run(load(sys.argv[1], os.environ.get("AGENTIC_MEMORA_STORES", "/var/lib/agentic-memora/stores"), server_key,
                     os.environ.get("AGENTIC_MEMORA_CHAT_MODEL", "local"),
                     os.environ.get("AGENTIC_MEMORA_CHAT_TIMEOUT", "7200")),
                host="127.0.0.1", port=int(os.environ.get("AGENTIC_MEMORA_SERVER_PORT", "8010")), access_log=False)
