#!/usr/bin/env python3
"""How long the router must wait for this TrashCanAI server to read a prompt.

Runs inside the TrashCanAI CT as root; set-router-timeout.sh on the Proxmox
host sends it there. Nothing arrives from llama.cpp while it reads a prompt, so
the router's read_timeout_seconds has to outlast a prompt that fills the
context. For each served preset this measures the reading speed with one prompt
of about a thousand tokens and divides the context of one slot by it. Reading
slows down as the context fills, hence the margin. Prints the seconds the
slowest preset needs, in whole minutes; the measurements go to stderr.
"""
import json
import math
import os
import sys
import urllib.request

MARGIN = 1.5
SAMPLE_TOKENS = 1024
WORDS = ("river stone window garden letter music winter bridge "
         "paper silver market forest engine doctor island summer").split()


def note(text):
    print(text, file=sys.stderr)


def presets(path):
    """[(name, tokens per slot)] from models.ini; the one loaded at start last,
    so that it is the one left in memory."""
    sections, current = {}, {}  # lines above the first section are dropped
    with open(path, encoding="utf-8") as source:
        for line in source:
            line = line.strip()
            if not line or line[0] in ";#":
                continue
            if line.startswith("[") and line.endswith("]"):
                current = sections.setdefault(line[1:-1], {})
                continue
            key, _, value = line.partition("=")
            current[key.strip()] = value.strip()
    shared = sections.pop("*", {})
    found = []
    for name, own in sections.items():
        options = {**shared, **own}
        slot = int(options["ctx-size"]) // max(1, int(options.get("parallel", 1)))
        found.append((own.get("load-on-startup") == "true", name, slot))
    return [(name, slot) for _, name, slot in sorted(found, key=lambda item: item[0])]


def reading_speed(url, key, preset, slot):
    """Prompt tokens per second, by llama.cpp's own timings."""
    count = min(SAMPLE_TOKENS, slot // 2)
    text = " ".join(WORDS[(i * 7 + i // 16) % len(WORDS)] for i in range(count))
    body = {"model": preset, "max_tokens": 1, "temperature": 0, "cache_prompt": False,
            "messages": [{"role": "user", "content": text}]}
    request = urllib.request.Request(url, json.dumps(body).encode(), {
        "Authorization": "Bearer " + key, "Content-Type": "application/json"})
    with urllib.request.urlopen(request, timeout=1800) as response:
        timings = json.load(response).get("timings") or {}
    tokens, speed = int(timings.get("prompt_n", 0)), float(timings.get("prompt_per_second", 0))
    # A handful of tokens says nothing about a long prompt.
    if tokens < count // 2 or not math.isfinite(speed) or speed <= 0:
        raise ValueError("the server reported no usable timings")
    return speed


def seconds_needed(slot, speed):
    return math.ceil(slot / speed * MARGIN / 60) * 60


def main():
    config = os.environ.get("TRASHCANAI_CONFIG_DIR", "/etc/trashcanai")
    etc = os.environ.get("TRASHCANAI_ETC_DIR", "/etc/trashcanai-target")
    try:
        served = presets(os.path.join(config, "models.ini"))
        with open(os.path.join(config, "api-key"), encoding="utf-8") as source:
            key = source.read().strip()
        with open(os.path.join(etc, "trashcanai.env"), encoding="utf-8") as source:
            port = next(int(line.partition("=")[2]) for line in source if line.startswith("TRASHCANAI_PORT="))
    except (OSError, KeyError, ValueError, StopIteration) as exc:
        note(f"Cannot read the TrashCanAI settings of this CT: {exc!r}")
        return 1
    needed = []
    for preset, slot in served:
        note(f"Measuring how fast {preset} reads a prompt...")
        try:
            speed = reading_speed(f"http://127.0.0.1:{port}/v1/chat/completions", key, preset, slot)
        except (OSError, ValueError) as exc:
            note(f"  {preset} could not be measured: {exc}")
            return 1
        needed.append(seconds_needed(slot, speed))
        note(f"  {speed:.0f} tokens/s: {slot} tokens take about {slot / speed:.0f} s; "
             f"with a margin, {needed[-1]} s.")
    if not needed:
        note("This CT serves no preset.")
        return 1
    print(max(needed))
    return 0


if __name__ == "__main__":
    sys.exit(main())
