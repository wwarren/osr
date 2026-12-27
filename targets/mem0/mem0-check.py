#!/usr/bin/env python3
"""Store, find and delete one memory through the running Mem0 server: proves the
database, the vector size and the embedding server together, without the chat
model. Run by install-target.sh; MEM0_ADMIN_API_KEY comes from the environment."""

import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request

USER = "osr-install-check"
TEXT = "The installer checks that Mem0 can store this sentence."


def call(method, path, body=None):
    request = urllib.request.Request(os.environ.get("MEM0_API_URL", "http://127.0.0.1:8010") + path,
                                     None if body is None else json.dumps(body).encode(),
                                     {"X-API-Key": os.environ["MEM0_ADMIN_API_KEY"], "Content-Type": "application/json"},
                                     method=method)
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    with opener.open(request, timeout=180) as response:
        return json.load(response)


def main():
    mine = "/memories?" + urllib.parse.urlencode({"user_id": USER})
    call("DELETE", mine)
    try:
        call("POST", "/memories", {"messages": [{"role": "user", "content": TEXT}], "user_id": USER, "infer": False})
        found = call("POST", "/search", {"query": "What does the installer check?", "filters": {"user_id": USER}})
        if [item.get("memory") for item in found.get("results", [])] != [TEXT]:
            raise ValueError("a stored memory was not found again")
    finally:
        call("DELETE", mine)
    if call("GET", mine).get("results"):
        raise ValueError("a deleted memory is still there")
    print("Mem0 stores, finds and deletes memories.")


if __name__ == "__main__":
    try:
        main()
    except urllib.error.HTTPError as exc:
        sys.exit(f"Mem0 check: HTTP {exc.code}: {exc.read(500).decode(errors='replace')}")
    except (OSError, ValueError, KeyError) as exc:
        sys.exit(f"Mem0 check: {exc}")
