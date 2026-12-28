#!/usr/bin/env python3
"""Store, find and delete one memory through the running Memora server: proves the
database and the embedding server together, without the chat model. Run by
install-target.sh; AGENTIC_MEMORA_SERVER_KEY comes from the environment."""

import json
import os
import sys
import urllib.error
import urllib.request

# A fixed scope of its own, which no client can be given (it has a database of
# its own like any other, and is empty again afterwards).
SCOPE = "osr-health-check"
TEXT = "The installer checks that Memora can store this sentence."


def tool(name, **arguments):
    request = urllib.request.Request(
        os.environ.get("AGENTIC_MEMORA_SERVER_URL", "http://127.0.0.1:8010") + "/mcp/" + SCOPE,
        json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": name, "arguments": arguments}}).encode(),
        {"Authorization": "Bearer " + os.environ["AGENTIC_MEMORA_SERVER_KEY"], "Content-Type": "application/json",
         "Accept": "application/json, text/event-stream"})
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    with opener.open(request, timeout=180) as response:
        answer = json.load(response)
    if "error" in answer or answer["result"].get("isError"):
        raise ValueError(f"{name}: {json.dumps(answer)[:500]}")
    data = answer["result"]["structuredContent"]["result"]
    if data.get("error"):
        raise ValueError(f"{name}: {json.dumps(data)[:500]}")
    return data


def ids():
    return [memory["id"] for memory in tool("memory_list_compact", limit=100)["memories"]]


def main():
    for left in ids():                          # by a check that was stopped
        tool("memory_delete", memory_id=left)
    at = tool("memory_create", content=TEXT, suggest_similar=False)["memory"]["id"]
    try:
        found = tool("memory_semantic_search", query="What does the installer check?")
        if at not in [item["memory"]["id"] for item in found["results"]]:
            raise ValueError("a stored memory was not found again")
    finally:
        tool("memory_delete", memory_id=at)
    if ids():
        raise ValueError("a deleted memory is still there")
    print("Memora stores, finds and deletes memories.")


if __name__ == "__main__":
    try:
        main()
    except urllib.error.HTTPError as exc:
        sys.exit(f"Agentic Memora check: HTTP {exc.code}: {exc.read(500).decode(errors='replace')}")
    except (OSError, ValueError, KeyError) as exc:
        sys.exit(f"Agentic Memora check: {type(exc).__name__}: {exc}")
