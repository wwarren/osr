#!/usr/bin/env python3
"""Time a batch of sub-tasks with and without the router's "subagent" model.

Each round sends one parent request on the parent's model, then a batch of
sub-tasks together: once on the parent's model (what an agent set to "inherit"
does) and once on "subagent". Which goes first alternates, every prompt is
different, and an untimed round runs first so that loading a model is not
measured. The model servers do real work: run it while they are otherwise idle.

    python3 tools/compare-subagents.py --url http://<router>:8000 --key-file key.txt

An agent CT's dispatcher (http://127.0.0.1:8765, in that CT, no key) works as
--url too. The key comes from --key-file or ROUTER_API_KEY, never from argv.
"""
import argparse
import json
import os
import pathlib
import statistics
import sys
import threading
import time
import urllib.error
import urllib.request
import uuid
from collections import Counter

TOPICS = ("log rotation", "database backups", "unit tests", "DNS caching", "file permissions",
          "message queues", "TLS certificates", "code review", "memory leaks", "rate limiting")
# Agents always send tools, and tool requests only go to models that take them.
TOOLS = [{"type": "function", "function": {
    "name": "read_file", "description": "Read a file. Not needed for this task.",
    "parameters": {"type": "object", "properties": {"path": {"type": "string"}}, "required": ["path"]}}}]


def ask(url, key, model, text, max_tokens, timeout):
    """One request: seconds, output tokens (0 if unreported), who answered, error."""
    headers = {"Content-Type": "application/json"}
    if key:
        headers["Authorization"] = "Bearer " + key
    body = {"model": model, "max_tokens": max_tokens, "tools": TOOLS,
            "messages": [{"role": "user", "content": text}]}
    request = urllib.request.Request(url + "/v1/chat/completions", json.dumps(body).encode(), headers)
    result = {"tokens": 0, "server": "?", "model": "?", "error": ""}
    started = time.monotonic()
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            answer, given = json.load(response), response.headers
        result["server"] = given.get("X-Router-Server") or given.get("X-Hermes-Direct-Server") or "?"
        result["model"] = (given.get("X-Router-Model") or given.get("X-Hermes-Direct-Model")
                           or answer.get("model") or "?")
        result["tokens"] = int((answer.get("usage") or {}).get("completion_tokens") or 0)
    except urllib.error.HTTPError as exc:
        with exc:
            result["error"] = f"HTTP {exc.code}: {exc.read(300).decode('utf-8', 'replace')}"
    except (OSError, ValueError, AttributeError) as exc:
        result["error"] = f"{type(exc).__name__}: {exc}"
    result["seconds"] = time.monotonic() - started
    return result


def run_batch(send, parent, model, tasks):
    """A parent turn, then TASKS requests on MODEL at once."""
    first = send(parent, f"[{uuid.uuid4().hex}] In one sentence: how would you split a server review?")
    if first["error"]:
        return {"seconds": 0.0, "results": [first], "parent": "?"}
    results = [None] * tasks

    def work(index):
        results[index] = send(model, f"[{uuid.uuid4().hex}] Write a detailed guide to "
                                     f"{TOPICS[index % len(TOPICS)]}. Do not call a tool.")
    threads = [threading.Thread(target=work, args=(i,)) for i in range(tasks)]
    started = time.monotonic()
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()
    return {"seconds": time.monotonic() - started, "results": results, "parent": first["server"]}


def summary(batches):
    results = [r for b in batches for r in b["results"]]
    good = [b for b in batches if not any(r["error"] for r in b["results"])]
    seconds = [b["seconds"] for b in good]
    tokens = sum(r["tokens"] for b in good for r in b["results"])
    return {"batches": len(batches), "failed_batches": len(batches) - len(good),
            "median_seconds": round(statistics.median(seconds), 2) if seconds else None,
            "all_seconds": [round(s, 2) for s in seconds],
            "tokens_per_second": round(tokens / sum(seconds), 1) if tokens else None,
            "used": dict(Counter(f"{r['model']} @ {r['server']}" for r in results if not r["error"])),
            "errors": sorted({r["error"] for r in results if r["error"]})}


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--url", required=True, help="router or dispatcher base URL, without /v1")
    parser.add_argument("--key-file", help="file holding ROUTER_API_KEY")
    parser.add_argument("--parent-model", default="auto", help="the parent's model (default: auto)")
    parser.add_argument("--tasks", type=int, default=6, help="sub-tasks at once (default: 6)")
    parser.add_argument("--rounds", type=int, default=3, help="timed batches of each kind (default: 3)")
    parser.add_argument("--max-tokens", type=int, default=256, help="longest reply (default: 256)")
    parser.add_argument("--timeout", type=float, default=900, help="seconds for one request (default: 900)")
    parser.add_argument("--no-warm-up", action="store_true", help="skip the untimed first round")
    parser.add_argument("--json", action="store_true", help="print the results as JSON")
    args = parser.parse_args(argv)
    if min(args.tasks, args.rounds, args.max_tokens) < 1 or args.timeout <= 0:
        parser.error("--tasks, --rounds, --max-tokens and --timeout must be positive")
    url = args.url.rstrip("/")
    try:
        key = pathlib.Path(args.key_file).read_text(encoding="utf-8").strip() if args.key_file \
            else os.environ.get("ROUTER_API_KEY", "")
    except OSError as exc:
        parser.error(f"--key-file: {exc}")

    def send(model, text):
        return ask(url, key, model, text, args.max_tokens, args.timeout)

    models = {"inherit": args.parent_model, "subagent": "subagent"}
    batches = {name: [] for name in models}
    for number in range(0 if args.no_warm_up else -1, args.rounds):
        order = list(models) if number % 2 == 0 else list(reversed(models))
        for name in order:
            batch = run_batch(send, args.parent_model, models[name], args.tasks)
            errors = [r["error"] for r in batch["results"] if r["error"]]
            label = "warm-up" if number < 0 else f"round {number + 1}"
            print(f"{label:8} {name:9} " + (f"{len(errors)} failed: {errors[0]}" if errors
                                            else f"{batch['seconds']:7.1f} s"), file=sys.stderr, flush=True)
            if number >= 0:
                batches[name].append(batch)
            elif errors:
                print("The warm-up failed; nothing was measured.", file=sys.stderr)
                return 1

    report = {name: summary(done) for name, done in batches.items()}
    old, new = report["inherit"]["median_seconds"], report["subagent"]["median_seconds"]
    report["speedup"] = round(old / new, 2) if old and new else None
    if args.json:
        print(json.dumps(report, indent=2))
    else:
        for name in models:
            part = report[name]
            speed = f", {part['tokens_per_second']} tokens/s" if part["tokens_per_second"] else ""
            print(f"\n{name} ({models[name]}): median {part['median_seconds']} s for {args.tasks} sub-tasks{speed}")
            for used, count in sorted(part["used"].items()):
                print(f"  {count:3} x {used}")
            for error in part["errors"]:
                print(f"  failed: {error}")
        if report["speedup"]:
            print(f"\nBatches on \"subagent\" took {new / old:.0%} of the time ({report['speedup']}x as fast).")
            print("Different models may write replies of different length: compare tokens/s too.")
    return 1 if any(report[name]["failed_batches"] for name in models) else 0


if __name__ == "__main__":
    sys.exit(main())
