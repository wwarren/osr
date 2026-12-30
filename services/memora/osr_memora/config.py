"""Settings, read from the environment (memora.env, then site.env)."""

import os
from dataclasses import dataclass, field


def _number(name, default, minimum, maximum, kind=int):
    raw = os.environ.get(name, "").strip()
    value = kind(raw) if raw else default
    if not minimum <= value <= maximum:
        raise ValueError(f"{name}={value} is not between {minimum} and {maximum}")
    return value


def _str(name, default=""):
    return os.environ.get(name, "").strip() or default


def _bool(name, default):
    value = _str(name, "true" if default else "false")
    if value not in ("true", "false"):
        raise ValueError(f"{name} is true or false")
    return value == "true"


@dataclass
class Settings:
    clients_file: str = field(default_factory=lambda: _str("MEMORA_CLIENTS_FILE", "/etc/osr-memora/clients.json"))
    data_dir: str = field(default_factory=lambda: _str("MEMORA_DATA_DIR", "/var/lib/osr-memora"))

    host: str = field(default_factory=lambda: _str("MEMORA_HOST", "0.0.0.0"))
    port: int = field(default_factory=lambda: _number("MEMORA_PORT", 8095, 0, 65535))
    allowed_origins: tuple = field(default_factory=lambda: tuple(_str("MEMORA_ALLOWED_ORIGINS").split()))
    max_connections: int = field(default_factory=lambda: _number("MEMORA_MAX_CONNECTIONS", 32, 1, 1024))
    session_idle: int = field(default_factory=lambda: _number("MEMORA_MCP_SESSION_IDLE_SECONDS", 86400, 60, 31536000))
    sessions_per_client: int = field(default_factory=lambda: _number("MEMORA_MCP_SESSIONS_PER_CLIENT", 256, 1, 100000))

    # Both on this CT's loopback: osr-memora-proxy and osr-memora-embedding.
    chat_url: str = field(default_factory=lambda: _str("MEMORA_CHAT_URL", "http://127.0.0.1:8765/v1").rstrip("/"))
    chat_model: str = field(default_factory=lambda: _str("MEMORA_MODEL", "small"))
    chat_timeout: int = field(default_factory=lambda: _number("MEMORA_CHAT_TIMEOUT", 3900, 1, 86400))
    structured_output: str = field(default_factory=lambda: _str("MEMORA_STRUCTURED_OUTPUT_MODE", "json_schema"))
    max_output_tokens: int = field(default_factory=lambda: _number("MEMORA_MAX_OUTPUT_TOKENS", 8192, 256, 131072))
    embedding_url: str = field(default_factory=lambda: _str("MEMORA_EMBEDDING_URL", "http://127.0.0.1:8766/v1").rstrip("/"))
    embedding_model: str = field(default_factory=lambda: _str("MEMORA_EMBEDDING_MODEL", "qwen3-embedding-0.6b"))
    embedding_timeout: int = field(default_factory=lambda: _number("MEMORA_EMBEDDING_TIMEOUT", 60, 1, 3600))

    query_threshold: float = field(default_factory=lambda: _number("MEMORA_QUERY_THRESHOLD", 0.4, 0, 1, float))
    update_threshold: float = field(default_factory=lambda: _number("MEMORA_UPDATE_THRESHOLD", 0.8, 0, 1, float))
    cue_index: bool = field(default_factory=lambda: _bool("MEMORA_CUE_INDEX", True))
    hybrid_search: bool = field(default_factory=lambda: _bool("MEMORA_HYBRID_SEARCH", True))
    deep_steps: int = field(default_factory=lambda: _number("MEMORA_DEEP_STEPS", 3, 1, 10))
    deep_timeout: int = field(default_factory=lambda: _number("MEMORA_DEEP_TIMEOUT", 90, 5, 3600))

    max_content: int = field(default_factory=lambda: _number("MEMORA_MAX_CONTENT_CHARS", 60000, 1000, 1000000))
    segment: int = field(default_factory=lambda: _number("MEMORA_SEGMENT_CHARS", 6000, 500, 100000))
    max_memories: int = field(default_factory=lambda: _number("MEMORA_MAX_MEMORIES", 10000, 1, 1000000))
    max_pending: int = field(default_factory=lambda: _number("MEMORA_MAX_PENDING", 100, 1, 100000))
    job_attempts: int = field(default_factory=lambda: _number("MEMORA_JOB_ATTEMPTS", 10, 1, 100))
    job_retry: int = field(default_factory=lambda: _number("MEMORA_JOB_RETRY_SECONDS", 30, 0, 3600))

    def __post_init__(self):
        if self.structured_output not in ("json_schema", "json_object"):
            raise ValueError("MEMORA_STRUCTURED_OUTPUT_MODE is json_schema or json_object")

    @property
    def max_body(self):
        return self.max_content * 6 + 65536         # JSON may write one character as \uXXXX

    @property
    def jobs_file(self):
        return os.path.join(self.data_dir, "jobs.db")

    @property
    def chroma_dir(self):
        return os.path.join(self.data_dir, "chroma")
