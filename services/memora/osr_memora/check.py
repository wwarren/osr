"""Checks of a running installation, for install-target.sh.

  python -m osr_memora.check models     both loopback model servers answer
  python -m osr_memora.check service    the service answers with Open WebUI's
        key (on stdin) and searches: a round trip through the MCP server
"""

import json
import sys
import urllib.error
import urllib.request

from .config import Settings
from .errors import Permanent, Transient
from .models import ChatModel, EmbeddingModel


def models(settings):
    from pydantic import BaseModel

    class Ready(BaseModel):
        ready: bool

    ChatModel.settings = EmbeddingModel.settings = settings
    size = len(EmbeddingModel().generate_embeddings(["ready"])[0])
    ChatModel().invoke('Return {{"ready": true}} for {name}.', {"name": "Memora"}, Ready)
    print(f"The chat model answers in JSON; embeddings have {size} dimensions.")


def service(settings, key):
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    headers = {"Authorization": "Bearer " + key, "X-User-Id": "osr-install-check", "Content-Type": "application/json"}

    def call(message):
        request = urllib.request.Request(f"http://127.0.0.1:{settings.port}/mcp", json.dumps({"jsonrpc": "2.0", "id": 1, **message}).encode(), headers)
        with opener.open(request, timeout=60) as answer:
            session = answer.headers.get("Mcp-Session-Id")
            if session:
                headers["Mcp-Session-Id"] = session
            return json.load(answer)["result"]

    call({"method": "initialize", "params": {"protocolVersion": "2025-06-18"}})
    result = call({"method": "tools/call", "params": {"name": "memora_recall", "arguments": {"query": "install check"}}})
    if result["isError"] or result["structuredContent"]["memories"]:
        raise ValueError("the MCP server did not answer a search as expected")
    print("The MCP server answers with Open WebUI's key.")


if __name__ == "__main__":
    try:
        if sys.argv[1:] == ["models"]:
            models(Settings())
        elif sys.argv[1:] == ["service"]:
            service(Settings(), sys.stdin.read().strip())
        else:
            sys.exit(__doc__)
    except (Permanent, Transient, ValueError, KeyError, OSError, urllib.error.URLError) as exc:
        sys.exit(f"Memora check: {exc}")
