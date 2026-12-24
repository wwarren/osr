"""Settings, read from the environment (rag.env, site.env and the secrets files)."""

import os
from dataclasses import dataclass, field

# The stored vector column is vector(1024); another size needs a migration, so
# it is a constant here and not a setting (RAG_ARCHITECTURE.md, Storage).
VECTOR_DIMENSIONS = 1024
MCP_TOOLS = ("knowledge_search", "knowledge_get_document",
             "knowledge_list_collections", "knowledge_list_sources")
# Offered only to the per-user client: it writes to the signed-in user's own
# private collection and nowhere else.
USER_TOOLS = ("knowledge_add_document",)


def _int(name, default, minimum=0, maximum=None):
    raw = os.environ.get(name, "").strip()
    value = int(raw) if raw else default
    if value < minimum or (maximum is not None and value > maximum):
        raise ValueError(f"{name}={value} is out of range")
    return value


def _str(name, default=""):
    return os.environ.get(name, "").strip() or default


def _list(name):
    return tuple(item for item in os.environ.get(name, "").replace(",", " ").split() if item)


@dataclass
class Settings:
    database: str = field(default_factory=lambda: _str(
        "RAG_DATABASE", "host=/var/run/postgresql dbname=osr_rag user=osr-rag"))
    tenant: str = field(default_factory=lambda: _str("RAG_TENANT", "default"))
    clients_file: str = field(default_factory=lambda: _str("RAG_CLIENTS_FILE", "/etc/osr-rag/clients.json"))
    credentials_dir: str = field(default_factory=lambda: _str("RAG_CREDENTIALS_DIR", "/etc/osr-rag/credentials"))
    state_dir: str = field(default_factory=lambda: _str("RAG_STATE_DIR", "/var/lib/osr-rag"))
    import_root: str = field(default_factory=lambda: _str("RAG_IMPORT_ROOT", "/srv/osr-rag/import"))

    api_host: str = field(default_factory=lambda: _str("RAG_API_HOST", "0.0.0.0"))
    api_port: int = field(default_factory=lambda: _int("RAG_API_PORT", 8090, 0, 65535))
    gateway_host: str = field(default_factory=lambda: _str("RAG_GATEWAY_HOST", "0.0.0.0"))
    gateway_port: int = field(default_factory=lambda: _int("RAG_GATEWAY_PORT", 8091, 0, 65535))
    # Not a setting of the target: the MCP server trusts the gateway's identity
    # headers, so it is never bound to anything but loopback.
    mcp_host: str = "127.0.0.1"
    mcp_port: int = field(default_factory=lambda: _int("RAG_MCP_PORT", 8092, 0, 65535))
    internal_key: str = field(default_factory=lambda: _str("RAG_INTERNAL_KEY"), repr=False)
    allowed_origins: tuple = field(default_factory=lambda: _list("RAG_ALLOWED_ORIGINS"))
    max_connections: int = field(default_factory=lambda: _int("RAG_MAX_CONNECTIONS", 32, 1))
    max_mcp_body: int = field(default_factory=lambda: _int("RAG_MAX_MCP_BODY_KB", 256, 1) * 1024)
    session_idle: int = field(default_factory=lambda: _int("RAG_MCP_SESSION_IDLE_SECONDS", 86400, 60))
    sessions_per_client: int = field(default_factory=lambda: _int("RAG_MCP_SESSIONS_PER_CLIENT", 256, 1))

    embedding_url: str = field(default_factory=lambda: _str("RAG_EMBEDDING_URL", "http://127.0.0.1:8766/v1").rstrip("/"))
    embedding_model: str = field(default_factory=lambda: _str("RAG_EMBEDDING_MODEL", "qwen3-embedding-0.6b"))
    embedding_key: str = field(default_factory=lambda: _str("RAG_EMBEDDING_API_KEY"), repr=False)
    embedding_batch: int = field(default_factory=lambda: _int("RAG_EMBEDDING_BATCH", 32, 1, 256))
    embedding_timeout: int = field(default_factory=lambda: _int("RAG_EMBEDDING_TIMEOUT", 600, 1))
    query_timeout: int = field(default_factory=lambda: _int("RAG_QUERY_TIMEOUT", 60, 1))
    # Qwen3-Embedding is trained with an instruction on the query side only.
    query_instruction: str = field(default_factory=lambda: _str(
        "RAG_QUERY_INSTRUCTION",
        "Given a web search query, retrieve relevant passages that answer the query"))

    chunk_target: int = field(default_factory=lambda: _int("RAG_CHUNK_TARGET_TOKENS", 700, 50))
    chunk_max: int = field(default_factory=lambda: _int("RAG_CHUNK_MAX_TOKENS", 1000, 50, 1500))
    chunk_overlap: int = field(default_factory=lambda: _int("RAG_CHUNK_OVERLAP_TOKENS", 100, 0))
    max_document: int = field(default_factory=lambda: _int("RAG_MAX_DOCUMENT_MB", 50, 1, 200) * 1024 * 1024)
    context_tokens: int = field(default_factory=lambda: _int("RAG_CONTEXT_TOKENS", 8000, 500))
    url_allowlist: tuple = field(default_factory=lambda: _list("RAG_URL_ALLOWLIST"))
    extract_timeout: int = field(default_factory=lambda: _int("RAG_EXTRACT_TIMEOUT", 120, 1))
    git_timeout: int = field(default_factory=lambda: _int("RAG_GIT_TIMEOUT", 900, 1))
    worker_poll: int = field(default_factory=lambda: _int("RAG_WORKER_POLL_SECONDS", 2, 1))
    # How long knowledge_add_document waits for the worker before it answers "queued".
    add_wait: int = field(default_factory=lambda: _int("RAG_ADD_WAIT_SECONDS", 20, 0, 60))

    def __post_init__(self):
        if not self.chunk_overlap < self.chunk_target <= self.chunk_max:
            raise ValueError("chunk sizes must satisfy overlap < target <= max")
