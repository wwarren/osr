#!/usr/bin/env bash
# Run as root in the dedicated Pithagoras LXC (provision-lxc.sh pushes this file,
# the units, the dispatcher, the chat endpoint and the router's API key).
# Pithagoras discovers models through the router but sends inference to model
# servers through a local loopback dispatcher (the Hermes target's
# direct-dispatch.py). With PITHAGORAS_API=true an OpenAI-compatible chat endpoint
# (openai-proxy.py, its own account) puts Pithagoras in Open WebUI.
#
# Pithagoras is a Node.js web portal around the pi coding agent. It is not on
# npm, so this target builds it from its GitHub source: the pinned release is
# checked against its recorded commit, and npm ci installs exactly what the
# source's lock file names. The build runs under an account of its own. The
# running portal is always /opt/pithagoras/app (pi records that path for the
# portal's extensions); the release before it is kept in
# /opt/pithagoras/releases, so a failed run can switch back.
#
#   bash install-target.sh            install, or apply changed settings
#   bash install-target.sh --dry-run  print the plan; change nothing
set -Eeuo pipefail
# Signal rollback helper
# A signal (Ctrl-C, a closed SSH session, kill) runs the same rollback as a
# failure: whatever the ERR trap holds at that moment, so a half-applied
# upgrade is undone; outside a rollback window it just stops the run. Further
# signals are ignored meanwhile, and after a hangup the output goes to
# OSR_INTERRUPT_LOG, so writes to the closed terminal cannot fail the rollback.
# Every copy matches targets/signal-rollback.sh (tests/test-signal-rollback.sh).
on_signal() {
    local status=$1 handler action
    local -a parts=()
    trap '' INT TERM HUP
    if [[ $status == 129 ]]; then
        exec >>"${OSR_INTERRUPT_LOG:-/var/log/osr-install-interrupted.log}" 2>&1 || exec >/dev/null 2>&1
    fi
    printf '%s: stopped by a signal (status %s).\n' "${0##*/}" "$status" >&2
    handler=$(trap -p ERR)
    if [[ -n $handler ]]; then
        eval "parts=($handler)"
        action=${parts[2]}
        # The rollback handlers end in "exit 1": keep the signal's status.
        [[ $action != *'; exit 1' ]] || action="${action%exit 1}exit $status"
        trap - ERR
        eval "$action"
    fi
    exit "$status"
}
trap 'on_signal 130' INT
trap 'on_signal 143' TERM
trap 'on_signal 129' HUP
# End signal rollback helper.
umask 077

# Paths are overridable for tests only; the units use the defaults.
PT_USER=${PT_USER:-pithagoras}
PT_USER_HOME=${PT_USER_HOME:-/home/pithagoras}
BUILD_USER=${BUILD_USER:-pithagoras-build}
DIRECT_USER=${DIRECT_USER:-pithagoras-direct}
API_USER=${API_USER:-pithagoras-api}
PT_ETC=${PT_ETC:-/etc/pithagoras-target}
OPT_DIR=${OPT_DIR:-/opt/pithagoras}
# pi's own command line, the version the portal runs.
BIN_LINK=${BIN_LINK:-/usr/local/bin/pi}
# uv and uvx, for the agent.
UV_DIR=${UV_DIR:-/usr/local/bin}
UNIT_DIR=${UNIT_DIR:-/etc/systemd/system}
DIRECT_LIB=${DIRECT_LIB:-/usr/local/lib/pithagoras-direct.py}
API_LIB=${API_LIB:-/usr/local/lib/pithagoras-api.py}
LOCK_FILE=${LOCK_FILE:-/etc/pithagoras-target.lock}
NODESOURCE_KEYRING=${NODESOURCE_KEYRING:-/usr/share/keyrings/nodesource.gpg}
NODESOURCE_LIST=${NODESOURCE_LIST:-/etc/apt/sources.list.d/nodesource.list}
HEALTH_TIMEOUT=${HEALTH_TIMEOUT:-180}
# One real direct chat request with a tool, to prove auth and inference.
CHAT_PROBE_TIMEOUT=${CHAT_PROBE_TIMEOUT:-300}
# Pithagoras's system prompt, tool schemas and history need room. Below 32K a
# coding turn does not fit.
MIN_CONTEXT=32768
# The release this target was checked against (login, sessions and event stream
# of its HTTP API, pi's models.json, settings.json and mcp.json) on 2026-12-27.
DEFAULT_PITHAGORAS_VERSION=0.3.0
DEFAULT_PITHAGORAS_COMMIT=fd4678692c209de5e736255e240350fe9d3132d4
PITHAGORAS_REPO=https://github.com/thecodacus/pithagoras.git
# uv, which starts Python MCP servers (uvx) and brings the agent Python packages:
# the version of upstream's image, with the SHA-256 of its release files.
UV_VERSION=0.12.1
UV_SHA256_X86_64=47823f814693bab8623308341369190de30b5c621eec5b1ee20352eae8c7982c
UV_SHA256_AARCH64=ce218dad9eb48a39dd86160bec6291fac7275f20a9cabcc4bc10dd2c757208f8

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
note() { printf '%s\n' "$*" >&2; }
usage() {
  cat <<'USAGE'
Usage: bash install-target.sh [--dry-run]

Inside an existing Pithagoras CT, a direct interactive run asks for the router
base URL when ROUTER_URL is unset. An unattended run must set ROUTER_URL.
CT ID and CT IP are chosen by provision-lxc.sh on the Proxmox host.

Builds Pithagoras from its GitHub source at a pinned release and points pi (the
coding agent in it) at a local direct dispatcher, as its provider "osr".
The dispatcher uses the router's inventory and ranking, then calls
model servers itself. Each model server in the targets file is also a
provider, <target>/<model>, that the dispatcher reaches without the router.
Rerun to change settings; an unchanged, healthy installation is left alone.

Environment:
  ROUTER_URL                   router base URL (host and port, no /v1)
  ROUTER_API_KEY_FILE          file holding the router's ROUTER_API_KEY
                               (default: router-api-key next to this script;
                               absent: keep the key already configured)
  PITHAGORAS_MODEL=auto          default model: an ID from the router's /v1/models
  PITHAGORAS_SUBAGENT_MODEL=subagent
                               the model of sub-tasks: subagent (OSR sends each
                               to the least busy capable server), inherit (the
                               parent's model), or a model ID. A sub-task model
                               you set in Pithagoras yourself is kept
  PITHAGORAS_CONTEXT_LENGTH=auto   auto: each model's window as its server serves it,
                                 from the dispatcher's /v1/models (65536 for a
                                 server that does not say, or the model's limit
                                 if smaller; applied on every install and
                                 --reconfigure). A number (>=32768) pins that
                                 window for every model; the hosts must serve it
  PITHAGORAS_MAX_TOKENS=8192     output tokens per reply Pithagoras may ask for
  PITHAGORAS_VERSION=0.3.0       exact Pithagoras release, or latest
  PITHAGORAS_PORT=4100           web UI and HTTP API port (every CT address; the
                               portal always asks for its password)
  PITHAGORAS_EXTENSIONS=terminal,files,themes,git,subagent
                               the extensions a new portal starts with: off, a
                               preset (minimal, developer, creative, everything)
                               or a comma list. Read once, on the first start
  PITHAGORAS_API=false           true: an OpenAI-compatible chat endpoint (model
                               "pithagoras", bearer key in api-key) for Open WebUI
  PITHAGORAS_API_PORT=4101       its port
  PITHAGORAS_API_PERMISSIONS=reject  what it answers when Pithagoras asks to
                               confirm something (nobody is there to ask): reject
                               or allow. Pithagoras asks when its guard suspects
                               a prompt injection
  HONCHO_URL                   Honcho API (http://IP:port): long-term memory
                               through Honcho's MCP server on port 3000 of the
                               same host; empty after a run that set it turns it off
  HONCHO_API_KEY_FILE          this CT's Honcho key (default: honcho-api-key
                               next to this script)
  OPEN_TERMINAL_URL            Open Terminal gateway (http://IP:port): Pithagoras's
                               own workspace there, as MCP server open-terminal;
                               empty after a run that set it disconnects it
  OPEN_TERMINAL_KEY_FILE       this CT's client key (default: open-terminal-key
                               next to this script, pushed by provision-lxc.sh)
  PITHAGORAS_SKIP_CHAT_PROBE=false  true: skip the test chat request
USAGE
}

# Install helpers (sourced by test-install.sh) -------------------------------

# context_label: the context setting as a person reads it.
context_label() {
  if [[ $PITHAGORAS_CONTEXT_LENGTH == auto ]]; then echo "auto, each model's served window"
  else echo "$PITHAGORAS_CONTEXT_LENGTH"; fi
}
# context_floor: the least context a model must serve to be used.
context_floor() {
  if [[ $PITHAGORAS_CONTEXT_LENGTH == auto ]]; then echo "$MIN_CONTEXT"; else echo "$PITHAGORAS_CONTEXT_LENGTH"; fi
}

# settings_record: the settings this installation runs with. Keys are
# recorded only as hashes, so rotating one is a change.
settings_record() {
  printf 'ROUTER_URL=%s\n' "$ROUTER_URL"
  printf 'PITHAGORAS_MODEL=%s\n' "$PITHAGORAS_MODEL"
  printf 'PITHAGORAS_SUBAGENT_MODEL=%s\nSUBAGENT_OFFERED=%s\n' "$PITHAGORAS_SUBAGENT_MODEL" "$subagent_offered"
  printf 'PITHAGORAS_CONTEXT_LENGTH=%s\n' "$PITHAGORAS_CONTEXT_LENGTH"
  printf 'PITHAGORAS_MAX_TOKENS=%s\n' "$PITHAGORAS_MAX_TOKENS"
  printf 'KINDI_READ_TIMEOUT_SECONDS=%s\n' "${KINDI_READ_TIMEOUT_SECONDS:-3600}"
  printf 'PITHAGORAS_VERSION=%s\n' "$PITHAGORAS_VERSION"
  printf 'PITHAGORAS_RELEASE=%s\n' "$release_name"
  printf 'PITHAGORAS_EXTENSIONS=%s\n' "$PITHAGORAS_EXTENSIONS"
  printf 'PITHAGORAS_PORT=%s\n' "$PITHAGORAS_PORT"
  printf 'PITHAGORAS_API=%s\nPITHAGORAS_API_PORT=%s\nPITHAGORAS_API_PERMISSIONS=%s\nAPI_KEY_SHA256=%s\n' \
    "$PITHAGORAS_API" "$PITHAGORAS_API_PORT" "$PITHAGORAS_API_PERMISSIONS" "$api_key_sha256"
  printf 'HONCHO_URL=%s\nHONCHO_KEY_SHA256=%s\nHONCHO_WORKSPACE=%s\n' \
    "$HONCHO_URL" "$honcho_key_sha256" "$honcho_workspace"
  printf 'OPEN_TERMINAL_URL=%s\nOPEN_TERMINAL_KEY_SHA256=%s\n' "$OPEN_TERMINAL_URL" "$ot_key_sha256"
  printf 'ROUTER_KEY_SHA256=%s\n' "$router_key_sha256"
  printf 'BACKEND_KEYS_SHA256=%s\n' "$backend_keys_sha256"
  printf 'TARGETS_SHA256=%s\n' "$targets_sha256"
  printf 'PROVIDERS_SHA256=%s\n' "$providers_sha256"
  printf 'UNIT_SHA256=%s\n' "$unit_sha256"
}

# env_file_update FILE: set or remove KEY=VALUE lines in a dotenv file. The
# changes come from the environment (ENV_SET_<KEY>=value sets, ENV_UNSET_<KEY>
# removes), never from argv.
env_file_update() {
  python3 - "$1" <<'PY'
import os
import sys

path = sys.argv[1]
sets = {k[len("ENV_SET_"):]: v for k, v in os.environ.items() if k.startswith("ENV_SET_")}
unsets = {k[len("ENV_UNSET_"):] for k in os.environ if k.startswith("ENV_UNSET_")}
try:
    with open(path, encoding="utf-8") as f:
        lines = f.read().splitlines()
except FileNotFoundError:
    lines = []
out, done = [], set()
for line in lines:
    key, sep, value = line.partition("=")
    key = key.strip()
    if sep and key in unsets:
        continue
    if sep and key in sets:
        if key in done:
            continue
        line = f"{key}={sets[key]}"
        done.add(key)
    out.append(line)
for key, value in sets.items():
    if key not in done:
        out.append(f"{key}={value}")
with open(path, "w", encoding="utf-8", newline="\n") as f:
    f.write("\n".join(out) + ("\n" if out else ""))
PY
}

# env_file_get FILE KEY: the first KEY=value in a dotenv file (empty if none).
env_file_get() {
  [[ -f $1 ]] || return 0
  awk -v k="$2" -F= '$1==k {sub(/^[^=]*=/,""); print; exit}' "$1"
}

# models_has ID < /v1/models JSON: is ID listed?
models_has() {
  python3 -c 'import json,sys
data = json.load(sys.stdin)
sys.exit(0 if any(isinstance(m, dict) and m.get("id") == sys.argv[1] for m in data.get("data", [])) else 1)' "$1"
}

# chat_probe_body MODEL: a minimal chat request that offers one tool, so the
# router has to pick (or the named model has to be) tool-capable.
chat_probe_body() {
  python3 -c 'import json,sys
print(json.dumps({"model": sys.argv[1], "max_tokens": 16, "stream": False,
  "messages": [{"role": "user", "content": "Reply with the single word: ready"}],
  "tools": [{"type": "function", "function": {"name": "noop",
    "description": "Does nothing.", "parameters": {"type": "object", "properties": {}}}}]}))' "$1"
}

# error_message < JSON: the error text of an OpenAI-style error body.
error_message() {
  python3 -c 'import json,sys
try:
    body = json.load(sys.stdin)
except ValueError:
    sys.exit(0)
error = body.get("error") if isinstance(body, dict) else None
if isinstance(error, dict):
    print(error.get("message") or error.get("code") or "")
elif isinstance(body, dict) and (body.get("detail") or body.get("message")):
    print(body.get("detail") or body.get("message"))
' 2>/dev/null || true
}

# exact_version SPEC: is PITHAGORAS_VERSION an exact release (not "latest")?
exact_version() { [[ $1 =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9.]+)?$ ]]; }

# tag_commit VERSION < `git ls-remote --tags` output: the commit release tag
# vVERSION names (an annotated tag's commit, not the tag object).
tag_commit() {
  awk -v ref="refs/tags/v$1" '$2 == ref {plain = $1} $2 == ref "^{}" {peeled = $1}
    END {commit = peeled ? peeled : plain; if (commit !~ /^[0-9a-f]{40}$/) exit 1; print commit}'
}
# newest_version < `git ls-remote --tags` output: the highest vX.Y.Z tag
# (pre-releases are left out).
newest_version() {
  sed -nE 's#^[0-9a-f]{40}[[:space:]]+refs/tags/v([0-9]+\.[0-9]+\.[0-9]+)$#\1#p' | sort -V | tail -n 1 | grep .
}

# source_field DIR KEY: VERSION or COMMIT of a complete release directory.
# SOURCE is written last, so an interrupted build has none.
source_field() {
  [[ -s $1/SOURCE && -f $1/core/server/dist/index.js && -f $1/core/web/dist/index.html ]] || return 0
  env_file_get "$1/SOURCE" "$2"
}

# node_ok: Node.js 24.24.0 / 26.15.1 or newer. Pithagoras runs on 22.19; the
# later releases have the December 2026 security fixes (the DeepSeek target's
# minimum too).
node_ok() {
  command -v node >/dev/null 2>&1 &&
    node -e 'const [a,b,c]=process.versions.node.split(".").map(Number); process.exit(a>26 || a===26 && (b>15 || b===15 && c>=1) || a===24 && b>=24 ? 0 : 1)'
}
# nodesource_repo KEYRING LIST: NodeSource's signing key and apt source, both
# world-readable: this script runs under umask 077, and apt on Debian 13 checks
# signatures as its unprivileged _apt user.
nodesource_repo() {
  local keyring=$1 list=$2
  install -d -m 0755 "$(dirname -- "$keyring")" "$(dirname -- "$list")"
  ( umask 022
    curl --fail --silent --show-error --location \
      https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key |
      gpg --batch --yes --dearmor -o "$keyring"
    printf 'deb [signed-by=%s] https://deb.nodesource.com/node_24.x nodistro main\n' "$keyring" > "$list" )
  chmod 0644 -- "$keyring" "$list"
}

# uv_asset MACHINE: the uv release file for `uname -m`, and its SHA-256.
uv_asset() {
  case $1 in
    x86_64) printf 'uv-x86_64-unknown-linux-musl.tar.gz %s\n' "$UV_SHA256_X86_64" ;;
    aarch64) printf 'uv-aarch64-unknown-linux-musl.tar.gz %s\n' "$UV_SHA256_AARCH64" ;;
    *) return 1 ;;
  esac
}
# uv_ok: the pinned uv and uvx are installed.
uv_ok() {
  local version
  [[ -x $UV_DIR/uv && -x $UV_DIR/uvx ]] || return 1
  version=$("$UV_DIR/uv" --version 2>/dev/null) || return 1
  [[ "$version " == "uv $UV_VERSION "* ]]
}
# install_uv WORK_DIR: download uv there, check it and put it in UV_DIR.
install_uv() {
  local work=$1 asset sum
  read -r asset sum < <(uv_asset "$(uname -m)") || { note "No uv release is recorded here for $(uname -m)."; return 1; }
  curl --fail --silent --show-error --location --max-time 300 -o "$work/uv.tar.gz" \
    "https://github.com/astral-sh/uv/releases/download/$UV_VERSION/$asset" || return 1
  printf '%s  %s\n' "$sum" "$work/uv.tar.gz" | sha256sum --check --status ||
    { note "$asset does not have the recorded SHA-256."; return 1; }
  mkdir -p "$work/uv" &&
    tar -xzf "$work/uv.tar.gz" -C "$work/uv" --strip-components=1 --no-same-owner &&
    install -m 0755 "$work/uv/uv" "$work/uv/uvx" "$UV_DIR/" && uv_ok
}

# providers_json CONTEXT MAX_TOKENS DIRECT_URL PREVIOUS NAME=MODELS_FILE...: pi's
# providers (models.json). "osr" is the router-ranked dispatcher; every other
# NAME is one model server under DIRECT_URL/t/NAME. MODELS_FILE is that
# endpoint's /v1/models answer, or "-" when it could not be listed: then the
# entry in PREVIOUS (the last providers written, or "-") is kept, so a model
# server that is down for a moment keeps its provider.
providers_json() {
  python3 - "$@" <<'PY'
import json, sys
# CONTEXT is a number for every model, or auto: each model's context_length
# from the dispatcher's /v1/models (what its servers serve), else 65536.
fixed = None if sys.argv[1] == "auto" else int(sys.argv[1])
max_tokens, direct = int(sys.argv[2]), sys.argv[3].rstrip("/")
AUTO_ASSUMED_CONTEXT = 65536
previous = {}
if sys.argv[4] != "-":
    try:
        with open(sys.argv[4], encoding="utf-8") as f:
            previous = json.load(f)
    except (OSError, ValueError):
        previous = {}
out = {}
for item in sys.argv[5:]:
    name, _, path = item.partition("=")
    if path == "-":
        if isinstance(previous.get(name), dict):
            out[name] = previous[name]
        continue
    with open(path, encoding="utf-8") as f:
        listed = json.load(f)
    ids = sorted({m["id"] for m in listed.get("data") or []
                  if isinstance(m, dict) and isinstance(m.get("id"), str) and m["id"]})
    served = {m["id"]: m.get("context_length") for m in listed.get("data") or []
              if isinstance(m, dict) and isinstance(m.get("id"), str)}

    def window(model_id):
        value = served.get(model_id)
        if fixed:
            return fixed
        return value if isinstance(value, int) and not isinstance(value, bool) and value > 0 else AUTO_ASSUMED_CONTEXT
    if name == "osr" and "auto" in ids:
        ids = ["auto"] + [i for i in ids if i != "auto"]
    if not ids:
        continue
    base = f"{direct}/v1" if name == "osr" else f"{direct}/t/{name}/v1"
    # max_tokens is the field every pool server (Ollama, llama.cpp, vLLM-style)
    # accepts; none knows the developer role or reasoning_effort. pi lists only
    # a provider that has a key, and the dispatcher needs none.
    out[name] = {
        "name": "OSR (router-ranked)" if name == "osr" else f"OSR server {name}",
        "baseUrl": base,
        "api": "openai-completions",
        "apiKey": "no-key",
        "compat": {"maxTokensField": "max_tokens", "supportsDeveloperRole": False,
                   "supportsReasoningEffort": False, "supportsStore": False},
        "models": [{"id": i, "name": i, "input": ["text"], "reasoning": False,
                    "contextWindow": window(i), "maxTokens": min(max_tokens, window(i) // 2)}
                   for i in ids],
    }
print(json.dumps(out, sort_keys=True, separators=(",", ":")))
PY
}

# provider_ids < PROVIDERS JSON: the provider names, one per line.
provider_ids() {
  python3 -c 'import json,sys
try: data = json.load(sys.stdin)
except ValueError: data = {}
print("\n".join(sorted(data)))'
}

# provider_has PROVIDERS_FILE MODEL: does provider osr offer MODEL?
provider_has() {
  python3 -c 'import json,sys
models = json.load(open(sys.argv[1], encoding="utf-8")).get("osr", {}).get("models", [])
sys.exit(0 if any(m.get("id") == sys.argv[2] for m in models) else 1)' "$1" "$2"
}

# pi_config AGENT_DIR NEW_PROVIDERS OLD_PROVIDERS MODEL: write this target's part
# of pi's models.json, settings.json and mcp.json, and keep everything else in
# them. Providers listed in OLD_PROVIDERS ("-" for none) and no longer in
# NEW_PROVIDERS are removed. From the environment:
#   PT_OT_URL            the Open Terminal gateway (empty: none)
#   PT_OT_PREV=1         remove an earlier open-terminal server
#   PT_HONCHO_MCP        Honcho's MCP endpoint (empty: none)
#   PT_HONCHO_WORKSPACE  this agent's workspace there
#   PT_HONCHO_PREV=1     remove an earlier honcho server
#   PT_IDLE_TIMEOUT_MS   the least time pi waits for a silent model server
# No key is written: pi expands ${NAME} in a header from the portal's
# environment. A file with comments is refused, not rewritten without them.
pi_config() {
  python3 - "$@" <<'PY'
import json, os, sys
directory, new_path, old_path, model = sys.argv[1:5]

def read(name):
    path = os.path.join(directory, name)
    try:
        with open(path, encoding="utf-8") as f:
            text = f.read()
    except FileNotFoundError:
        text = ""
    try:
        value = json.loads(text) if text.strip() else {}
    except ValueError as exc:
        sys.exit(f"{path} is not plain JSON ({exc}); remove its comments or move it aside, then rerun.")
    if not isinstance(value, dict):
        sys.exit(f"{path} does not hold a JSON object.")
    return value

def section(value, key):
    return value[key] if isinstance(value.get(key), dict) else {}

models, settings, mcp = read("models.json"), read("settings.json"), read("mcp.json")
with open(new_path, encoding="utf-8") as f:
    new = json.load(f)
old = {}
if old_path != "-":
    try:
        with open(old_path, encoding="utf-8") as f:
            old = json.load(f)
    except (OSError, ValueError):
        old = {}
providers = section(models, "providers")
for name in old:
    if name not in new:
        providers.pop(name, None)
providers.update(new)
models["providers"] = providers

settings["defaultProvider"], settings["defaultModel"] = "osr", model
settings.setdefault("enableInstallTelemetry", False)
settings.setdefault("enableAnalytics", False)
idle = int(os.environ.get("PT_IDLE_TIMEOUT_MS") or 0)
current = settings.get("httpIdleTimeoutMs", 300000)
if idle and isinstance(current, (int, float)) and 0 < current < idle:   # 0: no limit
    settings["httpIdleTimeoutMs"] = idle

servers = section(mcp, "mcpServers")
ot_url, honcho = os.environ.get("PT_OT_URL", ""), os.environ.get("PT_HONCHO_MCP", "")
if ot_url:
    servers["open-terminal"] = {
        "url": ot_url + "/mcp", "headers": {"Authorization": "Bearer ${OSR_OPEN_TERMINAL_KEY}"}, "timeout": 660,
        "description": "This agent's own Linux workspace in the Open Terminal container: run commands, read and write files"}
elif os.environ.get("PT_OT_PREV") == "1":
    servers.pop("open-terminal", None)
if honcho:
    servers["honcho"] = {
        "url": honcho, "timeout": 300,
        "headers": {"Authorization": "Bearer ${OSR_HONCHO_KEY}",
                    "X-Honcho-Workspace-ID": os.environ["PT_HONCHO_WORKSPACE"],
                    "X-Honcho-Plugin": "osr-pithagoras"},
        "description": "This agent's long-term memory: what it learned about the user, search it and record exchanges"}
elif os.environ.get("PT_HONCHO_PREV") == "1":
    servers.pop("honcho", None)
mcp["mcpServers"] = servers

for name, value in (("models.json", models), ("settings.json", settings), ("mcp.json", mcp)):
    path = os.path.join(directory, name)
    with open(path + ".new", "w", encoding="utf-8") as f:
        os.fchmod(f.fileno(), 0o600)
        json.dump(value, f, indent=2)
        f.write("\n")
    os.replace(path + ".new", path)
PY
}

# honcho_block FILE [WORKSPACE]: the managed Honcho instructions in pi's global
# AGENTS.md (every chat reads it), or without WORKSPACE that block removed.
# Everything outside the markers is kept; a file left empty is removed.
honcho_block() {
  python3 - "$@" <<'PY'
import os, sys
path, workspace = sys.argv[1], sys.argv[2] if len(sys.argv) > 2 else ""
BEGIN = "<!-- osr-honcho:begin (managed by Open Smart Router; edits inside are replaced) -->"
END = "<!-- osr-honcho:end -->"
try:
    with open(path, encoding="utf-8") as f:
        text = f.read()
except FileNotFoundError:
    text = ""
start = text.find(BEGIN)
end = text.find(END, start) if start != -1 else -1
if end != -1:
    text = text[:start] + text[end + len(END):].lstrip("\n")
text = text.rstrip() + "\n" if text.strip() else ""
if workspace:
    block = f"""{BEGIN}
## Long-term memory (Honcho)

The `mcp__honcho__*` tools are this assistant's long-term memory, in a
workspace of its own, so use Honcho's memory-store mode, not recall only. When
they are not in your list of tools, find them with `tool_search`.

- Workspace: `{workspace}`. The person you work with is peer `user`; you are peer `pithagoras`.
- At the start of a task where earlier context may matter, call
  `get_peer_context` for `user`, or `chat` with `peer_id: "pithagoras"` and
  `target_peer_id: "user"` for a specific question.
- Once per conversation, `create_session` with a unique id such as
  `pithagoras-<date>-<topic>`, `create_peer` for `user` and `pithagoras` (both
  are get-or-create), and `add_peers_to_session` with `user` observed
  (`observe_me: true`) and `pithagoras` not observed (`observe_me: false`).
- Record each exchange with `add_messages_to_session` (the user's message as
  `user`, your reply as `pithagoras`). When the user asks you to remember
  something, record it right away.
- Never store secrets: API keys, passwords, tokens or private keys.
{END}
"""
    text = text + "\n" + block if text else block
if text:
    with open(path + ".new", "w", encoding="utf-8", newline="\n") as f:
        f.write(text)
    os.replace(path + ".new", path)
elif os.path.exists(path):
    os.unlink(path)
PY
}

# subagent_config FILE MODEL PREVIOUS: the subagent extension's model. MODEL
# "auto" is the chat's own model, the extension's default. A model other than
# PREVIOUS (what this target wrote before) is the operator's: it is kept, and
# printed.
subagent_config() {
  python3 - "$@" <<'PY'
import json, os, sys
path, model, previous = sys.argv[1:4]
try:
    with open(path, encoding="utf-8") as f:
        data = json.load(f)
    if not isinstance(data, dict):
        data = {}
except (OSError, ValueError):
    data = {}
current = data.get("model")
if current and current != previous:
    print(current)
    sys.exit(0)
data.pop("model", None)
if model != "auto":
    data["model"] = model
with open(path + ".new", "w", encoding="utf-8") as f:
    os.fchmod(f.fileno(), 0o600)
    json.dump(data, f, indent=2)
    f.write("\n")
os.replace(path + ".new", path)
PY
}

# portal_offers MODEL < /api/models JSON: does the portal list osr/MODEL?
portal_offers() {
  python3 -c 'import json,sys
try:
    models = json.load(sys.stdin).get("models") or []
except (ValueError, AttributeError):
    sys.exit(1)
sys.exit(0 if any(m.get("provider") == "osr" and m.get("id") == sys.argv[1] for m in models) else 1)' "$1"
}
# portal_default FIELD < /api/settings JSON: provider/model as pi's files say
# (defaults), or as a new chat gets it (settings: the portal's own choice wins).
portal_default() {
  python3 -c 'import json,sys
try:
    d = json.load(sys.stdin).get(sys.argv[1]) or {}
except (ValueError, AttributeError):
    d = {}
print("%s/%s" % (d.get("provider", ""), d.get("model", "")))' "$1"
}

# kindi_target_names TARGETS_FILE: the names of its Kindi servers (NAME=SERVER).
kindi_target_names() { [[ -f $1 ]] && awk -F= '$2 ~ /^kindi[+]/ {print $1}' "$1" || true; }
# End install helpers. ----------------------------------------------------------

dry_run=0
while (( $# )); do
  case $1 in
    --dry-run) dry_run=1 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
  shift
done

source_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ROUTER_URL=${ROUTER_URL:-}
ROUTER_API_KEY_FILE=${ROUTER_API_KEY_FILE:-$source_dir/router-api-key}
PITHAGORAS_MODEL=${PITHAGORAS_MODEL:-auto}
PITHAGORAS_CONTEXT_LENGTH=${PITHAGORAS_CONTEXT_LENGTH:-auto}
PITHAGORAS_MAX_TOKENS=${PITHAGORAS_MAX_TOKENS:-8192}
PITHAGORAS_SUBAGENT_MODEL=${PITHAGORAS_SUBAGENT_MODEL:-subagent}
# "fast" is what the small tier was called before.
[[ $PITHAGORAS_MODEL != fast ]] || PITHAGORAS_MODEL=small
[[ $PITHAGORAS_SUBAGENT_MODEL != fast ]] || PITHAGORAS_SUBAGENT_MODEL=small
subagent_offered=true
PITHAGORAS_VERSION=${PITHAGORAS_VERSION:-$DEFAULT_PITHAGORAS_VERSION}
PITHAGORAS_PORT=${PITHAGORAS_PORT:-4100}
PITHAGORAS_EXTENSIONS=${PITHAGORAS_EXTENSIONS:-terminal,files,themes,git,subagent}
PITHAGORAS_API=${PITHAGORAS_API:-false}
PITHAGORAS_API_PORT=${PITHAGORAS_API_PORT:-4101}
PITHAGORAS_API_PERMISSIONS=${PITHAGORAS_API_PERMISSIONS:-reject}
HONCHO_URL=${HONCHO_URL:-}
HONCHO_API_KEY_FILE=${HONCHO_API_KEY_FILE:-$source_dir/honcho-api-key}
honcho_key_owned=false
[[ $HONCHO_API_KEY_FILE != "$source_dir/honcho-api-key" ]] || honcho_key_owned=true
# Open Terminal: Pithagoras's own workspace in the terminal CT, reached as MCP
# tools (the gateway's /mcp) with this CT's client key.
OPEN_TERMINAL_URL=${OPEN_TERMINAL_URL:-}
OPEN_TERMINAL_KEY_FILE=${OPEN_TERMINAL_KEY_FILE:-$source_dir/open-terminal-key}
ot_key_owned=false
[[ $OPEN_TERMINAL_KEY_FILE != "$source_dir/open-terminal-key" ]] || ot_key_owned=true
PITHAGORAS_SKIP_CHAT_PROBE=${PITHAGORAS_SKIP_CHAT_PROBE:-false}
# pi's own folder: models.json, settings.json, mcp.json and the global AGENTS.md.
PI_DIR=$PT_USER_HOME/.pi/agent
# The portal's data: its database, transcripts and extensions' settings.
PT_DATA=$PT_USER_HOME/portal
SUBAGENT_CONFIG=$PT_DATA/extension-data/pithagoras-subagent/settings.json
PT_ENV=$PT_ETC/pithagoras.env
PT_PASSWORD=$PT_ETC/password
RELEASES=$OPT_DIR/releases
APP=$OPT_DIR/app
UNIT=pithagoras.service
DIRECT_UNIT=pithagoras-direct.service
API_UNIT=pithagoras-api.service
API_ENV=$PT_ETC/api.env
API_KEY=$PT_ETC/api-key
# The name Open WebUI shows (integrate-webui.py --model-name).
API_MODEL=pithagoras
DIRECT_URL=http://127.0.0.1:8765
BACKEND_KEYS_FILE=${BACKEND_KEYS_FILE:-$source_dir/backend-keys}
# NAME=SERVER per model server, from the router's inventory (provision-lxc.sh).
TARGETS_FILE=${TARGETS_FILE:-$source_dir/targets}
# target_names FILE: the direct target names in a targets file.
target_names() { [[ -f $1 ]] && cut -d= -f1 "$1" || true; }
# This run's targets: the pushed file, else the installed one.
targets_source=$TARGETS_FILE
[[ -f $targets_source ]] || targets_source=$PT_ETC/targets
KINDI_READ_TIMEOUT_SECONDS=${KINDI_READ_TIMEOUT_SECONDS:-3600}
[[ $KINDI_READ_TIMEOUT_SECONDS =~ ^[1-9][0-9]{0,5}$ ]] || die 'Invalid KINDI_READ_TIMEOUT_SECONDS.'

if [[ -z $ROUTER_URL && ${NONINTERACTIVE:-false} != true && -t 0 ]]; then
  IFS= read -r -p 'Router base URL (http(s)://router-address:port): ' ROUTER_URL ||
    die 'No router URL was entered.'
fi
[[ -n $ROUTER_URL ]] ||
  die 'ROUTER_URL is unset. Resume from the Proxmox host with provision-lxc.sh --reconfigure; unattended guest runs must set ROUTER_URL=http://router-address:8000.'
[[ $ROUTER_URL =~ ^https?://[A-Za-z0-9][A-Za-z0-9._-]*:[0-9]{1,5}/?$ ]] ||
  die 'ROUTER_URL must be an HTTP(S) host and port, such as http://router-address:8000.'
ROUTER_URL=${ROUTER_URL%/}
[[ -z $HONCHO_URL || $HONCHO_URL =~ ^https?://[A-Za-z0-9][A-Za-z0-9._-]*:[0-9]{1,5}/?$ ]] || die 'Invalid HONCHO_URL.'
HONCHO_URL=${HONCHO_URL%/}
# The Honcho target serves its MCP endpoint on port 3000 of the API's host.
honcho_mcp=''
[[ -z $HONCHO_URL ]] || honcho_mcp=${HONCHO_URL%:*}:3000/mcp
[[ -z $OPEN_TERMINAL_URL || $OPEN_TERMINAL_URL =~ ^https?://[A-Za-z0-9][A-Za-z0-9._-]*:[0-9]{1,5}/?$ ]] || die 'Invalid OPEN_TERMINAL_URL.'
OPEN_TERMINAL_URL=${OPEN_TERMINAL_URL%/}
[[ $PITHAGORAS_MODEL =~ ^[A-Za-z0-9][A-Za-z0-9._:/+-]*$ ]] || die 'Invalid PITHAGORAS_MODEL.'
[[ $PITHAGORAS_CONTEXT_LENGTH == auto ]] ||
  { [[ $PITHAGORAS_CONTEXT_LENGTH =~ ^[1-9][0-9]{4,6}$ ]] && (( PITHAGORAS_CONTEXT_LENGTH >= MIN_CONTEXT )); } ||
  die "PITHAGORAS_CONTEXT_LENGTH must be auto or at least $MIN_CONTEXT: Pithagoras's prompt, tools and history need it. The model's host must serve that much too."
[[ $PITHAGORAS_SUBAGENT_MODEL =~ ^[A-Za-z0-9][A-Za-z0-9._:/+-]*$ ]] || die 'Invalid PITHAGORAS_SUBAGENT_MODEL.'
[[ $PITHAGORAS_MAX_TOKENS =~ ^[1-9][0-9]{2,6}$ ]] && (( PITHAGORAS_MAX_TOKENS >= 256 && PITHAGORAS_MAX_TOKENS * 2 <= $(context_floor) )) ||
  die "PITHAGORAS_MAX_TOKENS must be at least 256 and at most half of PITHAGORAS_CONTEXT_LENGTH (of $MIN_CONTEXT with auto)."
[[ $PITHAGORAS_VERSION == latest ]] || exact_version "$PITHAGORAS_VERSION" ||
  die 'PITHAGORAS_VERSION must be latest or an exact Pithagoras release such as 0.3.0.'
[[ $PITHAGORAS_EXTENSIONS =~ ^[a-z0-9][a-z0-9-]*(,[a-z0-9][a-z0-9-]*)*$ ]] ||
  die 'PITHAGORAS_EXTENSIONS must be off, a preset (minimal, developer, creative, everything) or a comma list of extension folders.'
[[ $PITHAGORAS_SKIP_CHAT_PROBE =~ ^(true|false)$ ]] || die 'PITHAGORAS_SKIP_CHAT_PROBE must be true or false.'
[[ $PITHAGORAS_PORT =~ ^[1-9][0-9]{0,4}$ ]] && (( PITHAGORAS_PORT <= 65535 )) || die 'Invalid PITHAGORAS_PORT.'
(( PITHAGORAS_PORT != 8765 )) || die 'PITHAGORAS_PORT 8765 is the local dispatcher.'
[[ $PITHAGORAS_API =~ ^(true|false)$ ]] || die 'PITHAGORAS_API must be true or false.'
[[ $PITHAGORAS_API_PORT =~ ^[1-9][0-9]{0,4}$ ]] && (( PITHAGORAS_API_PORT <= 65535 )) || die 'Invalid PITHAGORAS_API_PORT.'
(( PITHAGORAS_API_PORT != 8765 && PITHAGORAS_API_PORT != PITHAGORAS_PORT )) ||
  die 'PITHAGORAS_API_PORT must differ from PITHAGORAS_PORT and 8765 (the local dispatcher).'
[[ $PITHAGORAS_API_PERMISSIONS =~ ^(allow|reject)$ ]] || die 'PITHAGORAS_API_PERMISSIONS must be allow or reject.'
[[ $HEALTH_TIMEOUT =~ ^[1-9][0-9]{0,4}$ ]] || die 'Invalid HEALTH_TIMEOUT.'
[[ $CHAT_PROBE_TIMEOUT =~ ^[1-9][0-9]{0,4}$ ]] || die 'Invalid CHAT_PROBE_TIMEOUT.'
for path_var in PT_USER_HOME PT_ETC OPT_DIR BIN_LINK UV_DIR UNIT_DIR LOCK_FILE DIRECT_LIB API_LIB NODESOURCE_KEYRING NODESOURCE_LIST; do
  [[ ${!path_var} =~ ^/[A-Za-z0-9._/-]+$ && ${!path_var} != *..* ]] || die "Invalid $path_var."
done
for user_var in PT_USER BUILD_USER DIRECT_USER API_USER; do
  [[ ${!user_var} =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "Invalid $user_var."
done
[[ -r $source_dir/$UNIT && -r $source_dir/$DIRECT_UNIT && -r $source_dir/direct-dispatch.py &&
   -r $source_dir/$API_UNIT && -r $source_dir/openai-proxy.py ]] ||
  die 'Missing the Pithagoras units, direct dispatcher or chat endpoint (provision-lxc.sh pushes them).'

if (( dry_run )); then
  printf '+ verify %s/v1/models (with the router API key) advertises %s\n' "$ROUTER_URL" "$PITHAGORAS_MODEL"
  printf '+ apt-get install ca-certificates curl git openssh-client ripgrep fd-find file wget python3 build-essential openssl util-linux iproute2 gh\n'
  printf '+ install Node.js 24 from the NodeSource signed apt repository unless a current one is there\n'
  printf '+ install uv and uvx %s from its GitHub release in %s, checked against the recorded SHA-256\n' "$UV_VERSION" "$UV_DIR"
  printf '+ create unprivileged users %s (agent), %s (build) and %s (dispatcher)\n' "$PT_USER" "$BUILD_USER" "$DIRECT_USER"
  if [[ $PITHAGORAS_VERSION == "$DEFAULT_PITHAGORAS_VERSION" ]]; then
    printf '+ fetch %s v%s, which must be commit %s\n' "$PITHAGORAS_REPO" "$PITHAGORAS_VERSION" "$DEFAULT_PITHAGORAS_COMMIT"
  else
    printf '+ resolve release %s of %s to its commit and fetch that\n' "$PITHAGORAS_VERSION" "$PITHAGORAS_REPO"
  fi
  printf '+ build it as %s (npm ci, npm run build) in %s/<version>-<commit>, then hand it to root\n' "$BUILD_USER" "$RELEASES"
  printf '+ stop %s, back up its database, put the release in %s and link %s\n' "$UNIT" "$APP" "$BIN_LINK"
  printf '+ install %s, start %s; discover models via the router and dispatch inference directly\n' \
    "$DIRECT_LIB" "$DIRECT_UNIT"
  [[ $PITHAGORAS_SKIP_CHAT_PROBE == true ]] ||
    printf '+ send one chat request offering a tool through the local dispatcher to a model server (model %s)\n' "$PITHAGORAS_MODEL"
  printf '+ configure provider osr (baseUrl %s/v1, apiKey <local placeholder>), model osr/%s, context %s\n' \
    "$DIRECT_URL" "$PITHAGORAS_MODEL" "$(context_label)"
  printf '+ configure direct providers <target> (baseUrl %s/t/<target>/v1) for: %s\n' \
    "$DIRECT_URL" "$(target_names "$targets_source" | paste -sd' ' - | sed 's/^$/none/')"
  printf '+ web UI on http://<CT IPv4 addresses>:%s/ (generated password in %s; the portal keeps its hash)\n' \
    "$PITHAGORAS_PORT" "$PT_PASSWORD"
  if [[ -n $HONCHO_URL ]]; then
    printf '+ check %s with this CT'\''s key; MCP server honcho there (key in %s), instructions in %s/AGENTS.md\n' \
      "$honcho_mcp" "$PT_ENV" "$PI_DIR"
  fi
  if [[ -n $OPEN_TERMINAL_URL ]]; then
    printf '+ check %s/osr/v1/whoami with this CT'\''s key; MCP server open-terminal at %s/mcp (key in %s)\n' \
      "$OPEN_TERMINAL_URL" "$OPEN_TERMINAL_URL" "$PT_ENV"
  fi
  printf '+ install %s/%s, enable and start it, wait for /api/health, a login and the model osr/%s\n' \
    "$UNIT_DIR" "$UNIT" "$PITHAGORAS_MODEL"
  if [[ $PITHAGORAS_API == true ]]; then
    printf '+ create unprivileged user %s; bearer key in %s; %s (root 0600) holds it and the portal password\n' \
      "$API_USER" "$API_KEY" "$API_ENV"
    printf '+ install %s and %s/%s: OpenAI-compatible endpoint http://<CT IPv4>:%s/v1, model %s, guard questions: %s\n' \
      "$API_LIB" "$UNIT_DIR" "$API_UNIT" "$PITHAGORAS_API_PORT" "$API_MODEL" "$PITHAGORAS_API_PERMISSIONS"
    printf '+ wait for /healthz and /v1/models (with the key) on port %s\n' "$PITHAGORAS_API_PORT"
  else
    printf '+ no OpenAI-compatible endpoint (stop and remove %s if present)\n' "$API_UNIT"
  fi
  exit 0
fi

[[ $EUID -eq 0 ]] || die 'Run as root inside the Pithagoras CT.'
# A minimal Debian template may not have Python or curl, which the router
# probes need. Install only these before touching Pithagoras.
if ! command -v python3 >/dev/null || ! command -v curl >/dev/null || ! command -v flock >/dev/null || ! command -v git >/dev/null; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y --no-install-recommends ca-certificates curl git python3 util-linux
fi

# One run at a time. The lock is released when this shell exits.
exec {install_lock_fd}>>"$LOCK_FILE"
flock -n "$install_lock_fd" || die "Another install-target.sh run holds $LOCK_FILE."

stage=$(mktemp -d "${TMPDIR:-/tmp}/pithagoras-target.XXXXXX")
build_home=''
cleanup() {
  rm -rf -- "$stage"
  [[ -z $build_home ]] || rm -rf -- "$build_home"
}
trap cleanup EXIT

# --- the router key: the pushed file, else the one already configured ----------
router_key=''
key_source='none'
if [[ -f $ROUTER_API_KEY_FILE ]]; then
  router_key=$(tr -d '\r\n' < "$ROUTER_API_KEY_FILE")
  key_source=$ROUTER_API_KEY_FILE
elif [[ -f $PT_ETC/router.env ]]; then
  router_key=$(env_file_get "$PT_ETC/router.env" ROUTER_API_KEY | tr -d '\r\n')
  [[ -z $router_key ]] || key_source="$PT_ETC/router.env"
fi
[[ -z $router_key || $router_key =~ ^[A-Za-z0-9._~+/=-]{8,512}$ ]] ||
  die "The router API key in ${ROUTER_API_KEY_FILE} has unexpected characters."
router_key_sha256=none
honcho_key_sha256=none
honcho_key=''
# The Honcho URL of the last completed run, read before this run rewrites the
# settings: an empty HONCHO_URL turns off only a Honcho this target set up.
prev_honcho_url=$(env_file_get "$PT_ETC/settings" HONCHO_URL 2>/dev/null || true)
if [[ -n $HONCHO_URL ]]; then
  [[ -s $HONCHO_API_KEY_FILE ]] || die "HONCHO_URL needs $HONCHO_API_KEY_FILE."
  honcho_key=$(tr -d '\r\n\t ' < "$HONCHO_API_KEY_FILE")
  [[ $honcho_key =~ ^[A-Za-z0-9._~+/=-]{16,512}$ ]] || die "$HONCHO_API_KEY_FILE does not hold a usable key."
  honcho_key_sha256=$(printf '%s' "$honcho_key" | sha256sum | cut -d' ' -f1)
fi
ot_key_sha256=none
ot_key=''
prev_ot_url=$(env_file_get "$PT_ETC/settings" OPEN_TERMINAL_URL 2>/dev/null || true)
if [[ -n $OPEN_TERMINAL_URL ]]; then
  [[ -s $OPEN_TERMINAL_KEY_FILE ]] || die "OPEN_TERMINAL_URL needs $OPEN_TERMINAL_KEY_FILE (provision-lxc.sh pushes it)."
  ot_key=$(tr -d '\r\n\t ' < "$OPEN_TERMINAL_KEY_FILE")
  [[ $ot_key =~ ^[A-Za-z0-9._~+/=-]{16,512}$ ]] || die "$OPEN_TERMINAL_KEY_FILE does not hold a usable key."
  ot_key_sha256=$(printf '%s' "$ot_key" | sha256sum | cut -d' ' -f1)
fi
if [[ -n $router_key ]]; then
  router_key_sha256=$(printf '%s' "$router_key" | sha256sum | cut -d' ' -f1)
  # curl reads the header from this file, so the key never appears in argv.
  printf 'Authorization: Bearer %s\n' "$router_key" > "$stage/router-auth"
fi
targets_sha256=none
if [[ -f $targets_source ]]; then
  if grep -Evq '^[a-z0-9][a-z0-9-]{0,62}=[^[:space:]]+$' "$targets_source"; then
    die "$targets_source has an invalid line; rerun provision-lxc.sh --reconfigure."
  fi
  ! grep -q '^osr=' "$targets_source" || die "$targets_source names a target osr, which is the router's provider."
  targets_sha256=$(sha256sum "$targets_source" | cut -d' ' -f1)
fi
backend_keys_sha256=none
if [[ -f $BACKEND_KEYS_FILE ]]; then
  backend_keys_sha256=$(sha256sum "$BACKEND_KEYS_FILE" | cut -d' ' -f1)
elif [[ -f $PT_ETC/backend-keys ]]; then
  backend_keys_sha256=$(sha256sum "$PT_ETC/backend-keys" | cut -d' ' -f1)
fi

# api URL AUTH_FILE [BODY_FILE] [TIMEOUT]: print the HTTP status ("000" when no
# connection); the body is left in $stage/response.
api() {
  local url=$1 auth=$2 body=${3:-} timeout=${4:-15}
  local -a args=(--silent --show-error --max-time "$timeout" -o "$stage/response" -w '%{http_code}')
  if [[ -s $auth ]]; then args+=(-H "@$auth"); fi
  if [[ -n $body ]]; then args+=(-H 'Content-Type: application/json' --data-binary "@$body"); fi
  : > "$stage/response"
  curl "${args[@]}" "$url" 2>"$stage/curl-error" || true
}

# --- the router answers, accepts the key and serves the model -------------------
status=$(api "$ROUTER_URL/v1/models" "$stage/router-auth")
case $status in
  200) ;;
  401|403)
    if [[ -z $router_key ]]; then
      die "The router at $ROUTER_URL requires its API key. Run provision-lxc.sh --reconfigure, or put ROUTER_API_KEY from the router's /app/router/secrets.env into $ROUTER_API_KEY_FILE."
    fi
    die "The router at $ROUTER_URL rejected the API key from $key_source (HTTP $status). It may have been rotated with set-api-key: run provision-lxc.sh --reconfigure." ;;
  000) die "The router at $ROUTER_URL is unreachable: $(head -c 300 "$stage/curl-error")" ;;
  *) die "The router at $ROUTER_URL answered /v1/models with HTTP $status." ;;
esac
models_has "$PITHAGORAS_MODEL" < "$stage/response" ||
  die "The router does not advertise model '$PITHAGORAS_MODEL'. Choose one from $ROUTER_URL/v1/models."

# --- the Open Terminal gateway admits this CT and accepts its key ---------------
if [[ -n $OPEN_TERMINAL_URL ]]; then
  printf 'Authorization: Bearer %s\n' "$ot_key" > "$stage/open-terminal-auth"
  status=$(api "$OPEN_TERMINAL_URL/osr/v1/whoami" "$stage/open-terminal-auth")
  case $status in
    200) ;;
    401|403) die "Open Terminal at $OPEN_TERMINAL_URL rejected this CT's key. Rerun provision-lxc.sh --reconfigure with OPEN_TERMINAL_CT_ID to issue a new one." ;;
    000) die "Open Terminal at $OPEN_TERMINAL_URL is unreachable from this CT: $(head -c 300 "$stage/curl-error"). Its firewall must admit this CT (provision-lxc.sh does that with OPEN_TERMINAL_CT_ID)." ;;
    *) die "Open Terminal at $OPEN_TERMINAL_URL answered /osr/v1/whoami with HTTP $status (is it the workspace gateway?)." ;;
  esac
fi

# --- the Honcho gateway accepts this CT's key and names its workspace -----------
# OSR's Honcho gives each agent a workspace of its own and says which one at
# /osr/v1/whoami. A Honcho without that gateway (404) gets HONCHO_WORKSPACE,
# osr by default.
honcho_workspace=none
if [[ -n $HONCHO_URL ]]; then
  printf 'Authorization: Bearer %s\n' "$honcho_key" > "$stage/honcho-auth"
  status=$(api "${honcho_mcp%/mcp}/osr/v1/whoami" "$stage/honcho-auth")
  case $status in
    200) honcho_workspace=$(python3 -c 'import json, sys
d = json.load(open(sys.argv[1]))
w = d.get("workspace") if isinstance(d, dict) and not d.get("per_user") else None
print(w if isinstance(w, str) else "")' "$stage/response" 2>/dev/null || true) ;;
    404) honcho_workspace=${HONCHO_WORKSPACE:-osr} ;;
    401|403) die "Honcho at $HONCHO_URL rejected this CT's key. Rerun provision-lxc.sh --reconfigure with HONCHO_CT_ID to issue a new one." ;;
    000) die "Honcho's MCP server at $honcho_mcp is unreachable from this CT: $(head -c 300 "$stage/curl-error"). Its firewall must admit this CT (HONCHO_CLIENT_IPS of targets/honcho/provision-lxc.sh)." ;;
    *) die "Honcho at $HONCHO_URL answered /osr/v1/whoami with HTTP $status." ;;
  esac
  [[ $honcho_workspace =~ ^[A-Za-z0-9_-]{1,100}$ ]] ||
    die "Honcho at $HONCHO_URL names no workspace of its own for this CT's key (Open WebUI's key?). Rerun provision-lxc.sh --reconfigure with HONCHO_CT_ID."
  # One MCP initialize, as pi will send it, so a wrong address fails here.
  printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"osr-pithagoras","version":"1"}}}' > "$stage/initialize.json"
  { cat "$stage/honcho-auth"
    printf 'X-Honcho-Workspace-ID: %s\nX-Honcho-Plugin: osr-pithagoras\nAccept: application/json, text/event-stream\n' "$honcho_workspace"
  } > "$stage/honcho-headers"
  status=$(api "$honcho_mcp" "$stage/honcho-headers" "$stage/initialize.json")
  [[ $status == 200 ]] && grep -q '"protocolVersion"' "$stage/response" ||
    die "Honcho's MCP server at $honcho_mcp did not answer an initialize request (HTTP $status): $(head -c 300 "$stage/response")"
fi

# --- health checks and the commands they need ---------------------------------
# run_as_build ARG...: a command of the build, as the account made for it, with
# nothing of this script's environment, in the build folder: npm fails in one it
# cannot read, such as root's home. run_in DIR is the same in DIR.
run_as_build() { run_in "$build_home" "$@"; }
run_in() {
  local dir=$1; shift
  runuser -u "$BUILD_USER" -- env -i -C "$dir" HOME="$build_home" USER="$BUILD_USER" PATH="/usr/local/bin:/usr/bin:/bin" \
    npm_config_cache="$build_home/npm-cache" npm_config_update_notifier=false CI=1 "$@"
}

# portal_request PATH: GET a portal route with the login cookie; the status.
portal_request() {
  curl --silent --show-error --max-time 30 -o "$stage/response" -w '%{http_code}' -b "$stage/cookies" \
    "http://127.0.0.1:$portal_port$1" 2>"$stage/curl-error" || true
}
# portal_login: sign in with the password file; prints the status. The portal
# allows ten failures per address in 15 minutes, so a login that worked is kept
# and none is tried in a loop.
portal_login() {
  if [[ -s $stage/cookies && $(portal_request /api/settings) == 200 ]]; then echo 200; return 0; fi
  [[ -s $PT_PASSWORD ]] || { echo none; return 0; }
  rm -f -- "$stage/cookies"
  python3 -c 'import json,sys
print(json.dumps({"password": open(sys.argv[1], encoding="utf-8").read().strip()}))' "$PT_PASSWORD" > "$stage/login.json"
  curl --silent --show-error --max-time 30 -o "$stage/response" -w '%{http_code}' -c "$stage/cookies" \
    -H 'Content-Type: application/json' --data-binary "@$stage/login.json" \
    "http://127.0.0.1:$portal_port/api/auth/login" 2>"$stage/curl-error" || true
}
portal_port=$PITHAGORAS_PORT
portal_up() { [[ $(api "http://127.0.0.1:$portal_port/api/health" /dev/null) == 200 ]]; }
# server_healthy [PORT [MODEL]]: the portal answers, takes the password, and
# offers osr/MODEL as pi's default, which proves it read this configuration.
# Default: the settings of this run.
server_healthy() {
  local model=${2:-$PITHAGORAS_MODEL}
  portal_port=${1:-$PITHAGORAS_PORT}
  portal_up || return 1
  [[ $(portal_login) == 200 ]] || return 1
  [[ $(portal_request /api/models) == 200 ]] && portal_offers "$model" < "$stage/response" || return 1
  [[ $(portal_request /api/settings) == 200 && $(portal_default defaults < "$stage/response") == "osr/$model" ]]
}
wait_portal() {
  local deadline=$(( SECONDS + HEALTH_TIMEOUT ))
  while (( SECONDS < deadline )); do
    portal_up && return 0
    sleep 2
  done
  return 1
}
# wait_server [PORT [MODEL]]: up first, then the checks that sign in, a few times.
wait_server() {
  local tries=0
  portal_port=${1:-$PITHAGORAS_PORT}
  wait_portal || return 1
  while (( tries++ < 3 )); do
    server_healthy "$@" && return 0
    sleep 3
  done
  return 1
}
# api_healthy: the chat endpoint is up on this run's port, reaches Pithagoras,
# and lists its model to the bearer key.
api_healthy() {
  local port=$PITHAGORAS_API_PORT auth=$stage/api-auth
  [[ -s $API_KEY ]] || return 1
  printf 'Authorization: Bearer %s\n' "$(tr -d '\r\n' < "$API_KEY")" > "$auth"
  [[ $(api "http://127.0.0.1:$port/healthz" /dev/null) == 200 ]] || return 1
  [[ $(api "http://127.0.0.1:$port/v1/models" "$auth") == 200 ]] || return 1
  models_has "$API_MODEL" < "$stage/response"
}
wait_api() {
  local deadline=$(( SECONDS + HEALTH_TIMEOUT ))
  while (( SECONDS < deadline )); do
    api_healthy && return 0
    sleep 2
  done
  return 1
}
# api_state_ok: the chat endpoint is as this run wants it (running and healthy,
# or not running).
api_state_ok() {
  if [[ $PITHAGORAS_API == true ]]; then
    systemctl is-active --quiet "$API_UNIT" && api_healthy
  else
    ! systemctl is-active --quiet "$API_UNIT" 2>/dev/null
  fi
}
direct_healthy() {
  [[ $(api "$DIRECT_URL/healthz" /dev/null) == 200 ]] || return 1
  [[ $(api "$DIRECT_URL/v1/models" /dev/null) == 200 ]] || return 1
  models_has auto < "$stage/response"
}
wait_direct() {
  local deadline=$(( SECONDS + HEALTH_TIMEOUT ))
  while (( SECONDS < deadline )); do
    direct_healthy && return 0
    sleep 2
  done
  return 1
}
# build_providers OUT: the providers for this run, listed by the running
# dispatcher: osr, then each direct target.
build_providers() {
  local out=$1 name previous=- n=0
  local -a lists=()
  [[ ! -s $PT_ETC/providers.json ]] || previous=$PT_ETC/providers.json
  if [[ $(api "$DIRECT_URL/v1/models" /dev/null) == 200 ]]; then
    cp "$stage/response" "$stage/models-osr.json"; lists+=("osr=$stage/models-osr.json")
  else
    lists+=("osr=-")
  fi
  while IFS= read -r name; do
    [[ -n $name ]] || continue
    n=$((n + 1))
    if [[ $(api "$DIRECT_URL/t/$name/v1/models" /dev/null) == 200 ]]; then
      cp "$stage/response" "$stage/models-$n.json"; lists+=("$name=$stage/models-$n.json")
    else
      note "Could not list the models of $name ($(error_message < "$stage/response")); keeping its previous provider, if any."
      lists+=("$name=-")
    fi
  done < <(target_names "$targets_source")
  providers_json "$PITHAGORAS_CONTEXT_LENGTH" "$PITHAGORAS_MAX_TOKENS" "$DIRECT_URL" "$previous" "${lists[@]}" > "$out"
}
# --- which release this run wants ------------------------------------------------
# The pinned release has its commit recorded here, and one that is installed
# needs no network; any other is resolved through GitHub's release tags.
app_version=$(source_field "$APP" VERSION)
app_commit=$(source_field "$APP" COMMIT)
want_version=$PITHAGORAS_VERSION
if [[ $PITHAGORAS_VERSION == "$DEFAULT_PITHAGORAS_VERSION" ]]; then
  want_commit=$DEFAULT_PITHAGORAS_COMMIT
elif [[ $PITHAGORAS_VERSION == "$app_version" ]]; then
  want_commit=$app_commit
else
  GIT_TERMINAL_PROMPT=0 timeout 60 git ls-remote --tags "$PITHAGORAS_REPO" > "$stage/tags" 2>"$stage/git-error" ||
    die "Could not list the releases of $PITHAGORAS_REPO: $(head -c 300 "$stage/git-error")"
  if [[ $PITHAGORAS_VERSION == latest ]]; then
    want_version=$(newest_version < "$stage/tags") || die "$PITHAGORAS_REPO lists no release tag."
  fi
  want_commit=$(tag_commit "$want_version" < "$stage/tags") || die "$PITHAGORAS_REPO has no release $want_version (tag v$want_version)."
fi
[[ $want_commit =~ ^[0-9a-f]{40}$ ]] || die "Unexpected commit for Pithagoras $want_version: $want_commit"
release_name=$want_version-${want_commit:0:12}
release_dir=$RELEASES/$release_name
# app_current: the installed portal is the release this run wants.
app_current() { [[ $app_version == "$want_version" && $app_commit == "$want_commit" ]]; }

# --- unchanged and healthy: nothing to do ---------------------------------------
unit_sha256=$(cat "$source_dir/$UNIT" "$source_dir/$DIRECT_UNIT" "$source_dir/direct-dispatch.py" \
  "$source_dir/$API_UNIT" "$source_dir/openai-proxy.py" | sha256sum | cut -d' ' -f1)
providers_sha256=pending
# The chat endpoint's key is made once, in the CT; a rotated or missing one is a change.
api_key_sha256=''
if [[ $PITHAGORAS_API == true ]]; then
  api_key_sha256=missing
  [[ ! -s $API_KEY ]] || api_key_sha256=$(tr -d '\r\n' < "$API_KEY" | sha256sum | cut -d' ' -f1)
fi
if [[ -f $PT_ETC/settings ]] && app_current && uv_ok && command -v gh >/dev/null &&
   systemctl is-active --quiet "$DIRECT_UNIT" && direct_healthy; then
  build_providers "$stage/providers.json"
  providers_sha256=$(sha256sum "$stage/providers.json" | cut -d' ' -f1)
  if [[ $(< "$PT_ETC/settings") == "$(settings_record)" ]]; then
    if systemctl is-active --quiet "$UNIT" && server_healthy && api_state_ok; then
      rm -f -- "$ROUTER_API_KEY_FILE"
      note 'Pithagoras is healthy with these settings; nothing to do.'
      exit 0
    fi
    note "$UNIT or $API_UNIT is not running or not healthy; applying the settings again."
  fi
fi

# A password changed in the portal is not in the file this target signs in with.
# Told before anything changes.
if [[ -f $PT_DATA/portal.db && ! -s $PT_PASSWORD ]]; then
  die "$PT_PASSWORD is missing, but the portal has a database with a password of its own. Write that password into $PT_PASSWORD (root, 0600), then rerun. Nothing was changed."
fi
if systemctl is-active --quiet "$UNIT" 2>/dev/null && [[ -s $PT_PASSWORD ]]; then
  portal_port=$(env_file_get "$PT_ETC/settings" PITHAGORAS_PORT 2>/dev/null || true)
  portal_port=${portal_port:-$PITHAGORAS_PORT}
  if portal_up; then
    case $(portal_login) in
      401|403) die "The portal does not accept the password in $PT_PASSWORD (changed under Settings > Authentication?). Write the current one into that file (root, 0600), then rerun. Nothing was changed." ;;
      429) die "The portal refuses logins for now (too many failed ones). Wait 15 minutes, then rerun. Nothing was changed." ;;
    esac
  fi
fi

# --- packages, accounts and the Pithagoras release --------------------------------
export DEBIAN_FRONTEND=noninteractive
for file in "$NODESOURCE_KEYRING" "$NODESOURCE_LIST"; do
  # Left root-only by an interrupted run, apt could not read them.
  [[ ! -e $file ]] || chmod 0644 -- "$file"
done
apt-get update
apt-get install -y --no-install-recommends ca-certificates curl git openssh-client ripgrep fd-find file wget python3 \
  build-essential openssl util-linux iproute2 gh
if ! node_ok; then
  note 'Installing Node.js 24 from the NodeSource signed apt repository.'
  apt-get install -y --no-install-recommends gnupg
  nodesource_repo "$NODESOURCE_KEYRING" "$NODESOURCE_LIST"
  apt-get update
  apt-get install -y --no-install-recommends nodejs
fi
node_ok || die 'Pithagoras needs Node.js 24.24.0 (or 26.15.1) or newer here.'
command -v npm >/dev/null || die 'npm was not installed with Node.js.'
if ! uv_ok; then
  note "Installing uv $UV_VERSION."
  install -d -m 0755 "$UV_DIR"
  install_uv "$stage" || die "uv $UV_VERSION could not be installed (output above). It needs github.com. The running portal was not stopped or changed."
fi
if ! id "$PT_USER" >/dev/null 2>&1; then
  useradd --create-home --home-dir "$PT_USER_HOME" --shell /bin/bash "$PT_USER"
fi
[[ $(getent passwd "$PT_USER" | cut -d: -f6) == "$PT_USER_HOME" ]] ||
  die "Existing $PT_USER account has a different home."
for account in "$BUILD_USER" "$DIRECT_USER"; do
  id "$account" >/dev/null 2>&1 ||
    useradd --system --user-group --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin "$account"
done
if [[ $PITHAGORAS_API == true ]] && ! id "$API_USER" >/dev/null 2>&1; then
  useradd --system --user-group --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin "$API_USER"
fi
install -d -m 0700 -o "$PT_USER" -g "$PT_USER" "$PT_USER_HOME" "$PT_USER_HOME/.pi" "$PI_DIR" "$PT_DATA" \
  "$PT_USER_HOME/workspaces" "$PT_USER_HOME/bin"
install -d -m 0750 -o root -g "$DIRECT_USER" "$PT_ETC"
install -d -m 0755 -o root -g root "$OPT_DIR" "$RELEASES" "$(dirname -- "$BIN_LINK")"

# build_release DIR: Pithagoras's source at want_commit, built in DIR as
# BUILD_USER, with the packages it runs on and none it was only built with (as
# upstream's own image is made).
build_release() {
  local dir=$1 lock
  run_as_build git init -q "$dir" &&
    run_as_build git -C "$dir" fetch -q --depth 1 "$PITHAGORAS_REPO" "$want_commit" &&
    run_as_build git -C "$dir" -c advice.detachedHead=false checkout -q --detach FETCH_HEAD || return 1
  [[ $(run_as_build git -C "$dir" rev-parse HEAD) == "$want_commit" ]] || { note "The fetched source is not commit $want_commit."; return 1; }
  [[ $(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["version"])' "$dir/package.json") == "$want_version" ]] ||
    { note "Commit $want_commit does not say it is version $want_version."; return 1; }
  # Not a checkout any more: the portal must not offer to update itself.
  rm -rf -- "${dir:?}/.git"
  run_in "$dir" npm ci --no-audit --no-fund &&
    run_in "$dir" npm run build &&
    run_in "$dir" npm ci --omit=dev -w core/server --ignore-scripts --no-audit --no-fund || return 1
  for lock in "$dir"/extensions/*/package-lock.json; do
    [[ -f $lock ]] || continue
    run_in "$(dirname -- "$lock")" npm ci --omit=dev --ignore-scripts --no-audit --no-fund || return 1
  done
  # The database driver is a native module: prove it loads on this Node.js.
  run_in "$dir" node -e 'new (require("better-sqlite3"))(":memory:").close()' || return 1
  [[ -f $dir/core/server/dist/index.js && -f $dir/core/web/dist/index.html ]]
}
new_release=0
if ! app_current && [[ $(source_field "$release_dir" COMMIT) != "$want_commit" ]]; then
  build_home=$(mktemp -d "$OPT_DIR/build.XXXXXX")
  chown "$BUILD_USER:$BUILD_USER" "$build_home"
  note "Building Pithagoras $want_version (commit $want_commit); this takes several minutes..."
  # npm inherits umask 077 otherwise, and the portal could not read its code.
  if ! (umask 022; build_release "$build_home/app"); then
    die "Pithagoras $want_version could not be built (output above). The running portal was not stopped or changed."
  fi
  # Root's from here on: the agent runs the code, and must not be able to edit it.
  chown -R root:root "$build_home/app"
  chmod -R a+rX,go-w "$build_home/app"
  chmod a+x "$build_home/app/node_modules/@earendil-works/pi-coding-agent/dist/cli.js"
  printf 'VERSION=%s\nCOMMIT=%s\nREPO=%s\n' "$want_version" "$want_commit" "$PITHAGORAS_REPO" > "$build_home/app/SOURCE"
  chmod 0644 "$build_home/app/SOURCE"
  rm -rf -- "${release_dir:?}"
  mv -- "$build_home/app" "$release_dir"
  rm -rf -- "${build_home:?}"
  new_release=1
fi

# --- configuration, with a rollback --------------------------------------------
# Everything this run changes is set aside first; a failure puts it back.
backup=$stage/backup
install -d -m 0700 "$backup"
owned_files=("$PI_DIR/models.json" "$PI_DIR/settings.json" "$PI_DIR/mcp.json" "$PI_DIR/AGENTS.md" "$SUBAGENT_CONFIG" "$PT_ENV" "$UNIT_DIR/$UNIT" "$UNIT_DIR/$DIRECT_UNIT" "$DIRECT_LIB"
  "$API_ENV" "$UNIT_DIR/$API_UNIT" "$API_LIB"
  "$PT_ETC/backend-keys" "$PT_ETC/router.env" "$PT_ETC/settings" "$PT_ETC/targets" "$PT_ETC/providers.json" "$PT_ETC/subagents"
  "$PT_PASSWORD")
[[ $honcho_key_owned == false ]] || owned_files+=("$HONCHO_API_KEY_FILE")
[[ $ot_key_owned == false ]] || owned_files+=("$OPEN_TERMINAL_KEY_FILE")
# backup_name FILE: its name in the backup (two owned files are settings.json).
backup_name() { printf '%s\n' "${1//\//_}.prev"; }
for file in "${owned_files[@]}"; do
  if [[ -f $file ]]; then cp -a -- "$file" "$backup/$(backup_name "$file")"; fi
done
# Set once the release is swapped: where the one before it went ("none": there
# was none), and the copy of its database.
swapped='' database_copy=''
# Set when the portal's first start makes its database in this run.
fresh_database=false
prev_bin_link=''
[[ ! -L $BIN_LINK ]] || prev_bin_link=$(readlink -- "$BIN_LINK")
server_was_active=0
if systemctl is-active --quiet "$UNIT" 2>/dev/null; then server_was_active=1; fi
direct_was_active=0
if systemctl is-active --quiet "$DIRECT_UNIT" 2>/dev/null; then direct_was_active=1; fi
api_was_active=0
if systemctl is-active --quiet "$API_UNIT" 2>/dev/null; then api_was_active=1; fi

restore() {
  local file name port model
  for file in "${owned_files[@]}"; do
    name=$(backup_name "$file")
    if [[ -f $backup/$name ]]; then cp -a -- "$backup/$name" "$file"; else rm -f -- "$file"; fi
  done
  # Stopped before its release or database is put back under it.
  systemctl stop "$UNIT" >/dev/null 2>&1 || true
  if [[ -n $swapped ]]; then
    [[ ! -d $APP || -e $release_dir ]] || mv -- "$APP" "$release_dir"
    [[ $swapped == none || -e $APP ]] || mv -- "$swapped" "$APP"
  fi
  if [[ $fresh_database == true ]]; then
    # Made by this run, with a password that is taken back too.
    rm -f -- "$PT_DATA"/portal.db "$PT_DATA"/portal.db-wal "$PT_DATA"/portal.db-shm
  elif [[ -n $database_copy ]]; then
    # A newer portal may have upgraded the database, which the older one refuses.
    rm -f -- "$PT_DATA"/portal.db "$PT_DATA"/portal.db-wal "$PT_DATA"/portal.db-shm
    cp -a -- "$database_copy"/portal.db* "$PT_DATA/"
    rm -rf -- "${database_copy:?}"
  fi
  if [[ -n $prev_bin_link ]]; then ln -sfn -- "$prev_bin_link" "$BIN_LINK"; else rm -f -- "$BIN_LINK"; fi
  # A release this run built and nothing uses.
  (( ! new_release )) || rm -rf -- "${release_dir:?}"
  systemctl daemon-reload || true
  if (( direct_was_active )); then systemctl restart "$DIRECT_UNIT" || true
  else systemctl disable --now "$DIRECT_UNIT" >/dev/null 2>&1 || true; fi
  if (( server_was_active )); then
    # Health-check the restored settings, not the ones that failed.
    port=$(env_file_get "$PT_ETC/settings" PITHAGORAS_PORT)
    model=$(env_file_get "$PT_ETC/settings" PITHAGORAS_MODEL)
    systemctl restart "$UNIT" || true
    if wait_server "${port:-4100}" "${model:-auto}"; then
      note "The previous Pithagoras release, database and configuration are restored and $UNIT is running again."
    else
      note "The previous Pithagoras release, database and configuration are restored, but $UNIT did not become healthy either. Check: journalctl -u $UNIT"
    fi
  else
    systemctl disable --now "$UNIT" >/dev/null 2>&1 || true
    note 'The previous Pithagoras configuration is restored.'
  fi
  # The chat endpoint follows the server (it requires it).
  if (( api_was_active && server_was_active )) && [[ -f $UNIT_DIR/$API_UNIT ]]; then
    systemctl enable "$API_UNIT" >/dev/null 2>&1 || true
    systemctl restart "$API_UNIT" || true
  else
    systemctl disable --now "$API_UNIT" >/dev/null 2>&1 || true
  fi
}
rollback() {
  trap - ERR
  restore
}
trap '[[ $BASHPID == "$$" ]] || exit 1; rollback; exit 1' ERR

# fail MESSAGE: undo this run and stop.
fail() {
  trap - ERR
  note "$1"
  restore
  exit 1
}

# 1. The dispatcher: its keys and settings, readable by its own account only.
if [[ -f $BACKEND_KEYS_FILE ]]; then
  install -m 0640 "$BACKEND_KEYS_FILE" "$PT_ETC/backend-keys"
  chown "root:$DIRECT_USER" "$PT_ETC/backend-keys"
fi
if [[ -f $TARGETS_FILE ]]; then
  install -m 0644 "$TARGETS_FILE" "$PT_ETC/targets"
fi
touch "$PT_ETC/router.env"
ENV_SET_ROUTER_API_KEY=$router_key env_file_update "$PT_ETC/router.env"
chown "root:$DIRECT_USER" "$PT_ETC/router.env"
chmod 0640 "$PT_ETC/router.env"
write_settings() {
  printf '%s\n' "$(settings_record)" > "$PT_ETC/settings.new"
  chmod 0640 "$PT_ETC/settings.new"
  chown "root:$DIRECT_USER" "$PT_ETC/settings.new"
  mv -f -- "$PT_ETC/settings.new" "$PT_ETC/settings"
}
providers_sha256=pending
write_settings
install -m 0644 "$source_dir/direct-dispatch.py" "$DIRECT_LIB"
install -m 0644 "$source_dir/$DIRECT_UNIT" "$UNIT_DIR/$DIRECT_UNIT"
systemctl daemon-reload
systemctl enable "$DIRECT_UNIT" >/dev/null
systemctl restart "$DIRECT_UNIT"
wait_direct ||
  fail "$DIRECT_UNIT did not answer /healthz and /v1/models within ${HEALTH_TIMEOUT}s. Check: journalctl -u $DIRECT_UNIT"
if [[ $PITHAGORAS_SKIP_CHAT_PROBE != true ]]; then
  chat_probe_body "$PITHAGORAS_MODEL" > "$stage/probe.json"
  status=$(api "$DIRECT_URL/v1/chat/completions" /dev/null "$stage/probe.json" "$CHAT_PROBE_TIMEOUT")
  [[ $status == 200 ]] ||
    fail "Direct model-server chat probe failed (HTTP $status): $(error_message < "$stage/response"). Check backend keys and that the model host admits the Pithagoras CT address."
fi

# 2. The providers the dispatcher lists.
build_providers "$stage/providers.json"
mapfile -t new_providers < <(provider_ids < "$stage/providers.json")
[[ " ${new_providers[*]} " == *" osr "* ]] || fail 'The local dispatcher lists no usable model for provider osr.'
provider_has "$stage/providers.json" "$PITHAGORAS_MODEL" ||
  fail "The local dispatcher does not offer PITHAGORAS_MODEL '$PITHAGORAS_MODEL' (no tool support or less than $(context_floor) tokens of context on every server)."
providers_sha256=$(sha256sum "$stage/providers.json" | cut -d' ' -f1)

# 3. The release. The portal is stopped while its files, database and
# configuration change.
systemctl stop "$UNIT" >/dev/null 2>&1 || true
if ! app_current; then
  if [[ -f $PT_DATA/portal.db ]]; then
    database_copy=$(mktemp -d "$OPT_DIR/database.XXXXXX")
    cp -a -- "$PT_DATA"/portal.db* "$database_copy/"
  fi
  if [[ -n $app_version ]]; then
    previous_dir=$RELEASES/$app_version-${app_commit:0:12}
    rm -rf -- "${previous_dir:?}"
    swapped=$previous_dir
    mv -- "$APP" "$previous_dir"
  else
    # Nothing, or what an interrupted run left.
    rm -rf -- "${APP:?}"
    swapped=none
  fi
  mv -- "$release_dir" "$APP"
fi
ln -sfn -- "$APP/node_modules/@earendil-works/pi-coding-agent/dist/cli.js" "$BIN_LINK"

# 4. The configuration. The keys live in a root-only environment file systemd
# reads; pi's files name the variables only.
first_start=false
if [[ ! -s $PT_PASSWORD ]]; then
  openssl rand -hex 24 > "$PT_PASSWORD.new"
  chmod 0600 "$PT_PASSWORD.new"
  mv -f -- "$PT_PASSWORD.new" "$PT_PASSWORD"
fi
if [[ ! -f $PT_DATA/portal.db ]]; then first_start=true; fresh_database=true; fi
touch "$PT_ENV"
chmod 0600 "$PT_ENV"
secret=$(env_file_get "$PT_ENV" PORTAL_SECRET)
# A model server may be silent while it reads a long prompt; Kindi for longest.
idle_ms=0
[[ -z $(kindi_target_names "$targets_source") ]] || idle_ms=$(( KINDI_READ_TIMEOUT_SECONDS * 2 * 1000 ))
wait_ms=$(( idle_ms > 1800000 ? idle_ms : 1800000 ))
ENV_SET_PORT=$PITHAGORAS_PORT ENV_SET_PORTAL_SECRET=${secret:-$(openssl rand -hex 32)} \
  ENV_SET_PORTAL_DEFAULT_EXTENSIONS=$PITHAGORAS_EXTENSIONS \
  ENV_SET_PORTAL_FETCH_HEADERS_TIMEOUT_MS=$wait_ms ENV_SET_PORTAL_FETCH_BODY_TIMEOUT_MS=$wait_ms \
  env_file_update "$PT_ENV"
if [[ $first_start == true ]]; then
  # The portal takes its first password from here (it keeps a hash), so its
  # setup screen, where whoever comes first chooses one, is never served.
  ENV_SET_PORTAL_PASSWORD=$(tr -d '\r\n' < "$PT_PASSWORD") env_file_update "$PT_ENV"
else
  ENV_UNSET_PORTAL_PASSWORD=1 env_file_update "$PT_ENV"
fi
if [[ -n $OPEN_TERMINAL_URL ]]; then
  ENV_SET_OSR_OPEN_TERMINAL_KEY=$ot_key env_file_update "$PT_ENV"
else
  ENV_UNSET_OSR_OPEN_TERMINAL_KEY=1 env_file_update "$PT_ENV"
fi
if [[ -n $HONCHO_URL ]]; then
  ENV_SET_OSR_HONCHO_KEY=$honcho_key env_file_update "$PT_ENV"
else
  ENV_UNSET_OSR_HONCHO_KEY=1 env_file_update "$PT_ENV"
fi
unset ot_key honcho_key secret
chown root:root "$PT_ENV"
chmod 0600 "$PT_ENV"
honcho_prev=0
if [[ -z $HONCHO_URL && -n $prev_honcho_url ]]; then
  honcho_prev=1
  [[ $honcho_key_owned == false ]] || rm -f -- "$HONCHO_API_KEY_FILE"
  note 'Honcho memory is disconnected from Pithagoras.'
fi
ot_prev=0
if [[ -z $OPEN_TERMINAL_URL && -n $prev_ot_url ]]; then
  ot_prev=1
  [[ $ot_key_owned == false ]] || rm -f -- "$OPEN_TERMINAL_KEY_FILE"
  note 'Open Terminal is disconnected from Pithagoras.'
fi
old_providers=-
[[ ! -s $PT_ETC/providers.json ]] || old_providers=$PT_ETC/providers.json
# Sub-tasks (the subagent extension): OSR's "subagent" sends each to the least busy
# capable server. $PT_ETC/subagents holds what this target last wrote.
subagent_model=$PITHAGORAS_SUBAGENT_MODEL
subagent_prev=$(env_file_get "$PT_ETC/subagents" MODEL 2>/dev/null || true)
if [[ $subagent_model != inherit ]] && ! provider_has "$stage/providers.json" "$subagent_model"; then
  [[ $subagent_model == subagent ]] ||
    fail "PITHAGORAS_SUBAGENT_MODEL '$subagent_model' is not a model the local dispatcher offers."
  note "The router does not offer 'subagent' yet (update it, or give it a tool-capable model): sub-tasks keep the parent's model. A rerun tries again."
  subagent_offered=false
  subagent_model=inherit
fi
[[ $subagent_model != inherit ]] || subagent_model=''
PT_OT_URL=$OPEN_TERMINAL_URL PT_OT_PREV=$ot_prev PT_HONCHO_MCP=$honcho_mcp PT_HONCHO_PREV=$honcho_prev \
  PT_HONCHO_WORKSPACE=$honcho_workspace PT_IDLE_TIMEOUT_MS=$idle_ms \
  pi_config "$PI_DIR" "$stage/providers.json" "$old_providers" "$PITHAGORAS_MODEL" ||
  fail "Could not write pi's configuration in $PI_DIR."
if [[ -n $HONCHO_URL ]]; then honcho_block "$PI_DIR/AGENTS.md" "$honcho_workspace"
elif (( honcho_prev )); then honcho_block "$PI_DIR/AGENTS.md"; fi
install -d -m 0700 -o "$PT_USER" -g "$PT_USER" "$PT_DATA/extension-data" "$(dirname -- "$SUBAGENT_CONFIG")"
subagent_config "$SUBAGENT_CONFIG" "${subagent_model:+osr/}${subagent_model:-auto}" "${subagent_prev:+osr/$subagent_prev}" > "$stage/kept" ||
  fail "Could not write $SUBAGENT_CONFIG."
if [[ -s $stage/kept ]]; then
  note "Kept the subagent model chosen in Pithagoras ($(< "$stage/kept")). To use OSR's: set it to Auto on the extension's settings page, then rerun."
elif [[ -n $subagent_model ]]; then printf 'MODEL=%s\n' "$subagent_model" > "$PT_ETC/subagents"
else rm -f -- "$PT_ETC/subagents"; fi
for file in "$PI_DIR/models.json" "$PI_DIR/settings.json" "$PI_DIR/mcp.json" "$PI_DIR/AGENTS.md" "$SUBAGENT_CONFIG"; do
  [[ ! -f $file ]] || chown "$PT_USER:$PT_USER" "$file"
done
install -m 0644 "$stage/providers.json" "$PT_ETC/providers.json"

# 5. The server.
install -m 0644 "$source_dir/$UNIT" "$UNIT_DIR/$UNIT"
systemctl daemon-reload
systemctl enable "$UNIT" >/dev/null
systemctl restart "$UNIT"
if [[ $first_start == true ]]; then
  # The password is in the portal's database now: out of its environment, which
  # the agent's commands inherit.
  wait_portal || fail "$UNIT did not answer on port $PITHAGORAS_PORT within ${HEALTH_TIMEOUT}s. Check: journalctl -u $UNIT"
  ENV_UNSET_PORTAL_PASSWORD=1 env_file_update "$PT_ENV"
  chmod 0600 "$PT_ENV"
  systemctl restart "$UNIT"
fi
wait_server ||
  fail "$UNIT did not answer on port $PITHAGORAS_PORT, take the password and offer default model osr/$PITHAGORAS_MODEL within ${HEALTH_TIMEOUT}s. Check: journalctl -u $UNIT"
[[ $(portal_request /api/settings) != 200 ]] || chosen=$(portal_default settings < "$stage/response")
[[ ${chosen:-osr/$PITHAGORAS_MODEL} == "osr/$PITHAGORAS_MODEL" ]] ||
  note "New chats use $chosen, chosen in the portal under Settings > Defaults; clear it there to use osr/$PITHAGORAS_MODEL."

# 6. The OpenAI-compatible chat endpoint for Open WebUI: its own account, which
# gets the portal password and its bearer key only through a root-only
# environment file systemd reads. The key is made once and kept, also while
# the endpoint is off, so Open WebUI's connection stays valid.
if [[ $PITHAGORAS_API == true ]]; then
  if [[ ! -s $API_KEY ]]; then
    openssl rand -hex 32 > "$API_KEY.new"
    chmod 0600 "$API_KEY.new"
    mv -f -- "$API_KEY.new" "$API_KEY"
  fi
  api_key_sha256=$(tr -d '\r\n' < "$API_KEY" | sha256sum | cut -d' ' -f1)
  touch "$API_ENV"
  chmod 0600 "$API_ENV"
  ENV_SET_PITHAGORAS_PASSWORD=$(tr -d '\r\n' < "$PT_PASSWORD") ENV_SET_PITHAGORAS_API_KEY=$(tr -d '\r\n' < "$API_KEY") \
    ENV_SET_PITHAGORAS_PORT=$PITHAGORAS_PORT ENV_SET_PITHAGORAS_API_PORT=$PITHAGORAS_API_PORT \
    ENV_SET_PITHAGORAS_API_PERMISSIONS=$PITHAGORAS_API_PERMISSIONS ENV_SET_PITHAGORAS_API_MODEL=$API_MODEL \
    env_file_update "$API_ENV"
  chown root:root "$API_ENV"
  chmod 0600 "$API_ENV"
  install -m 0644 "$source_dir/openai-proxy.py" "$API_LIB"
  install -m 0644 "$source_dir/$API_UNIT" "$UNIT_DIR/$API_UNIT"
  systemctl daemon-reload
  systemctl enable "$API_UNIT" >/dev/null
  systemctl restart "$API_UNIT"
  wait_api ||
    fail "$API_UNIT did not answer /healthz and /v1/models on port $PITHAGORAS_API_PORT within ${HEALTH_TIMEOUT}s. Check: journalctl -u $API_UNIT"
elif [[ -f $UNIT_DIR/$API_UNIT || -f $API_ENV ]]; then
  systemctl disable --now "$API_UNIT" >/dev/null 2>&1 || true
  rm -f -- "$UNIT_DIR/$API_UNIT" "$API_LIB" "$API_ENV"
  systemctl daemon-reload
  note "The OpenAI-compatible chat endpoint is off ($API_UNIT removed; Open WebUI's connection to it no longer answers)."
fi
write_settings

trap - ERR
# The key now lives in the dispatcher's own file.
rm -f -- "$ROUTER_API_KEY_FILE"
[[ -z $database_copy ]] || rm -rf -- "${database_copy:?}"
# Keep the release before the running one (for a manual switch back) and none older.
if [[ $swapped == "$RELEASES"/* ]]; then
  for dir in "$RELEASES"/*/; do
    dir=${dir%/}
    [[ ! -d $dir || $dir == "$swapped" ]] || rm -rf -- "$dir"
  done
fi
note "Pithagoras $want_version ($release_name) discovers via $ROUTER_URL and calls model servers directly with model osr/$PITHAGORAS_MODEL (context $(context_label))."
exact_version "$PITHAGORAS_VERSION" || note "Pin this release with PITHAGORAS_VERSION=$want_version."
note "Web UI: http://$(ip -4 -o addr show scope global 2>/dev/null | awk 'NR==1 {split($4,a,"/"); print a[1]}'):$PITHAGORAS_PORT/ (password in $PT_PASSWORD)."
if [[ $PITHAGORAS_API == true ]]; then
  note "Chat endpoint: http://<CT IPv4>:$PITHAGORAS_API_PORT/v1, model $API_MODEL (bearer key in $API_KEY; guard questions: $PITHAGORAS_API_PERMISSIONS)."
fi
[[ -z $HONCHO_URL ]] || note "Honcho memory: $honcho_mcp, workspace $honcho_workspace (tools mcp__honcho__*)."
