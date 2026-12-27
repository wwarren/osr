#!/usr/bin/env python3
"""Start Mem0's own REST server (server/ of the pinned release) for this CT.

  mem0-server.py SERVER_DIR

Upstream's server/main.py takes its models and database from the environment,
but not everything this CT needs. This changes, before main.py is imported:

* vectors of 1024 values (upstream assumes 1536), from the CT's own embedding
  server, while chat goes to the CT's proxy: upstream has one base URL for both;
* exact vector search instead of an HNSW index. The index finds the nearest
  memories of everybody and only then drops other users', so a user with few
  memories among many would get none back;
* embedding inputs cut to what the embedding server takes in one piece;
* a chat timeout that outlasts the proxy's, and no retry behind a slow model;
* deleting all memories of a user also deletes the last messages Mem0 keeps to
  give the next extraction context. Otherwise it could learn from them again;
* no request log in the database: only upstream's dashboard, which is not
  installed, reads it, and nothing removes old rows.
"""

import json
import os
import sys
import urllib.request

EMBEDDING_URL = os.environ.get("MEM0_EMBEDDING_URL", "http://127.0.0.1:8766")
CHAT_URL = os.environ.get("MEM0_CHAT_URL", "http://127.0.0.1:8765/v1")
DIMENSIONS = 1024
# The embedding server's context is 2048 tokens, end markers included.
EMBEDDING_TOKENS = 2000


def adapt_config(config):
    """Upstream's DEFAULT_CONFIG for this CT's database, proxy and embeddings."""
    config["vector_store"]["config"].update(embedding_model_dims=DIMENSIONS, hnsw=False)
    config["llm"]["config"]["openai_base_url"] = CHAT_URL
    # No embedding_dims: Mem0 would send it as "dimensions", which llama-server refuses.
    config["embedder"]["config"]["openai_base_url"] = EMBEDDING_URL + "/v1"
    return config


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


def adapt_embedder(cls):
    embed, embed_batch = cls.embed, cls.embed_batch
    cls.embed = lambda self, text, *args, **kwargs: embed(self, fit(text), *args, **kwargs)
    cls.embed_batch = lambda self, texts, *args, **kwargs: embed_batch(self, [fit(t) for t in texts], *args, **kwargs)


def adapt_delete_all(cls, session_scope):
    delete_all = cls.delete_all

    def wrapped(self, user_id=None, agent_id=None, run_id=None):
        result = delete_all(self, user_id=user_id, agent_id=agent_id, run_id=run_id)
        scope = session_scope({"user_id": user_id, "agent_id": agent_id, "run_id": run_id})
        with self.db._lock:
            self.db.connection.execute("DELETE FROM messages WHERE session_scope = ?", (scope,))
            self.db.connection.commit()
        return result
    cls.delete_all = wrapped


def load(server_dir):
    """Upstream's main module, set up for this CT."""
    sys.path.insert(0, server_dir)
    import server_state
    from mem0.embeddings.openai import OpenAIEmbedding
    from mem0.memory import main as memory

    adapt_embedder(OpenAIEmbedding)
    adapt_delete_all(memory.Memory, memory._build_session_scope)
    initialize = server_state.initialize_state

    def initialize_state(config):
        initialize(adapt_config(config))
        llm = server_state.get_memory_instance().llm
        llm.client = llm.client.with_options(timeout=float(os.environ["MEM0_CHAT_TIMEOUT"]), max_retries=0)
    server_state.initialize_state = initialize_state   # main.py calls it when imported
    import main
    main._persist_request_log = lambda *args: None
    return main


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("Usage: mem0-server.py SERVER_DIR")
    import uvicorn
    uvicorn.run(load(sys.argv[1]).app, host="127.0.0.1", port=int(os.environ.get("MEM0_API_PORT", "8010")),
                access_log=False)
