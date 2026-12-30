#!/usr/bin/env python3
"""test-pinned-upstream.py TRASHCANAI_CHECKOUT LLAMA_CHECKOUT

Check install-target.sh against TrashCanAI and llama.cpp at the commits this
target is tested with (upstream-commit.txt, llama-commit.txt), without a GPU, a
model or a build:

  * validate_checkout accepts upstream's preset file, for every preset;
  * the presets installed here are upstream's, each with a pinned file;
  * served_presets keeps every option of a preset except those it sets itself
    (paths, threads, cards), for two cards, one card and the CPU;
  * llama.cpp knows every option of the served presets and of the unit, and
    every CMake option the build passes;
  * llama.cpp knows the architectures of the presets' models;
  * the model router's /v1/models still has "owned_by": "llamacpp" and a
    status with args and failed, and only /health is public (the readiness
    probe, the router and the manager's detection rely on them).

Change either pin only after this passes against the new commit.
"""
import os
import re
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
PINS = {name: (HERE / f"{name}-commit.txt").read_text().strip() for name in ("upstream", "llama")}
if not all(re.fullmatch(r"[0-9a-f]{40}", pin) for pin in PINS.values()):
    raise SystemExit("Invalid upstream-commit.txt or llama-commit.txt")
INSTALLER = HERE / "install-target.sh"
# What the presets' models are, as llama.cpp names architectures.
ARCHITECTURES = {"qwen2", "qwen35", "qwen35moe", "gemma4", "phi2", "maple"}
OWN = {"model", "mmproj", "threads", "load-on-startup", "n-gpu-layers", "split-mode", "tensor-split"}
failures = []


def check(ok, what):
    print(("PASS " if ok else "FAIL ") + what)
    if not ok:
        failures.append(what)


def helpers(checkout, script, **env):
    """Run SCRIPT with install-target.sh's helper block sourced."""
    prelude = ("note() { printf '%s\\n' \"$*\" >&2; }; die() { note \"$*\"; exit 1; }\n"
               "source <(awk '/^# Install helpers/ {c=1; next} /^# End install helpers\\./ {c=0} c' "
               f"'{INSTALLER}')\n")
    base = {"TRASHCANAI_DIR": str(checkout), "TRASHCANAI_DATA_DIR": "/var/lib/trashcanai", "source_dir": str(HERE),
            "TRASHCANAI_CONFIG_DIR": "/etc/trashcanai", "TRASHCANAI_BACKEND": "vulkan", "TRASHCANAI_PORT": "8080",
            "TRASHCANAI_CONTEXT": "auto", "TRASHCANAI_THREADS": "12", "TRASHCANAI_VERIFY": "true",
            "TRASHCANAI_LLAMA_COMMIT": PINS["llama"], "CPUINFO": "/proc/cpuinfo", "gpu_count": "2"}
    return subprocess.run(["bash", "-c", prelude + script], env={**os.environ, **base, **env},
                          capture_output=True, text=True)


def sections(text):
    """An INI preset file as {section: {option: value}}."""
    found, section = {}, None
    for line in text.splitlines():
        line = line.strip()
        if not line or line[0] in ";#":
            continue
        if line.startswith("["):
            section = found.setdefault(line[1:-1], {})
        elif section is not None:
            key, _, value = line.partition("=")
            section[key.strip()] = value.strip()
    return found


def main(checkout, llama):
    checkout, llama = Path(checkout).resolve(), Path(llama).resolve()
    for path, pin in ((checkout, PINS["upstream"]), (llama, PINS["llama"])):
        commit = subprocess.run(["git", "-C", str(path), "rev-parse", "HEAD"], capture_output=True, text=True)
        check(commit.stdout.strip() == pin, f"{path.name} is the pinned commit {pin}")

    upstream = sections((checkout / "scripts/trashcan-models.ini").read_text())
    names = helpers(checkout, 'printf "%s\\n" "${PRESET_IDS[@]}"').stdout.split()
    check(set(names) == set(upstream) - {"*"}, f"the target offers upstream's {len(names)} presets")
    everything = ",".join(names)
    r = helpers(checkout, f"validate_checkout '{checkout}'", TRASHCANAI_MODELS=everything)
    check(r.returncode == 0, "validate_checkout accepts every preset" + (f": {r.stderr.strip()}" if r.stderr else ""))
    rows = helpers(checkout, 'weight_rows "$source_dir/trashcanai-weights.txt" "${PRESET_IDS[@]}"')
    check(rows.returncode == 0 and {row.split()[0] for row in rows.stdout.splitlines()} == set(names),
          "every preset has pinned model files")

    used = set()
    for label, env in (("two cards", {}), ("one card", {"gpu_count": "1"}),
                       ("the CPU", {"TRASHCANAI_BACKEND": "cpu", "gpu_count": "0"})):
        served = sections(helpers(checkout, "served_presets", TRASHCANAI_MODELS=everything, **env).stdout)
        kept = set(served) == set(upstream) and all(
            {k: v for k, v in served[name].items() if k not in OWN} == {k: v for k, v in options.items() if k not in OWN}
            for name, options in upstream.items())
        check(kept, f"served presets keep upstream's options on {label}")
        used |= {key for options in served.values() for key in options}
    default = helpers(checkout, "served_presets", TRASHCANAI_MODELS=names[0]).stdout
    check(set(sections(default)) == {"*", names[0]}, "only a selected preset is served")

    known = (llama / "common/arg.cpp").read_text(errors="replace")
    unknown = sorted(k for k in used if f'"--{k}"' not in known and f'{{"{k}"}}' not in known)
    check(not unknown, f"llama.cpp knows the {len(used)} preset options {unknown or ''}".rstrip())
    unit = (HERE / "trashcanai.service").read_text()
    flags = re.findall(r"(?<= )--[a-z-]+", next(line for line in unit.splitlines() if line.startswith("ExecStart=")))
    unknown = [flag for flag in flags if f'"{flag}"' not in known]
    check(len(flags) >= 8 and not unknown, f"llama.cpp knows the unit's {len(flags)} options {unknown or ''}".rstrip())

    cmake = "\n".join(p.read_text(errors="replace") for p in [
        llama / "CMakeLists.txt", llama / "ggml/CMakeLists.txt", *llama.glob("*/CMakeLists.txt"),
        *llama.glob("tools/*/CMakeLists.txt")])
    options = set(re.findall(r"-D((?:GGML|LLAMA)_[A-Z0-9_]+)=", INSTALLER.read_text())) | {
        f"GGML_{name}" for name in re.findall(r"\b\w+:([A-Z0-9]+)\b", helpers(checkout, "declare -f cpu_cmake_args").stdout)}
    unknown = sorted(o for o in options if not re.search(rf"\b{o}\b", cmake))
    check(len(options) >= 10 and not unknown, f"llama.cpp has the {len(options)} CMake options {unknown or ''}".rstrip())

    architectures = set(re.findall(r'\{ *LLM_ARCH_\w+, *"([^"]+)"', (llama / "src/llama-arch.cpp").read_text()))
    check(ARCHITECTURES <= architectures,
          f"llama.cpp knows the models' architectures {sorted(ARCHITECTURES - architectures) or ''}".rstrip())
    models = (llama / "tools/server/server-models.cpp").read_text()
    check(re.search(r'"owned_by",\s*"llamacpp"', models) is not None, '/v1/models says "owned_by": "llamacpp"')
    check('"args"' in models and '"failed"' in models, "a model's status has its args and failed")
    http = (llama / "tools/server/server-http.cpp").read_text()
    public = re.search(r"get_public_endpoints.*?endpoints \{(.*?)\}", http, re.S)
    check(public is not None and re.findall(r'"([^"]+)"', public.group(1)) == ["/health", "/v1/health"],
          "only /health answers without the key")

    print(f"{'FAILED' if failures else 'OK'}: {len(failures)} failure(s) against TrashCanAI {PINS['upstream']} "
          f"and llama.cpp {PINS['llama']}")
    return 1 if failures else 0


if __name__ == "__main__":
    if len(sys.argv) != 3:
        raise SystemExit(__doc__)
    sys.exit(main(sys.argv[1], sys.argv[2]))
