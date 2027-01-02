#!/usr/bin/env bash
# Run as root in the dedicated Vibe LXC (provision-lxc.sh pushes this file, the
# units, the dispatcher, the chat endpoint, the lock file and the router's API
# key). Vibe discovers models through the router but sends inference to model
# servers through a local loopback dispatcher (the Hermes target's
# direct-dispatch.py). With VIBE_API=true an OpenAI-compatible chat endpoint
# (openai-proxy.py, its own account) puts Vibe in Open WebUI.
#
# Mistral Vibe is a terminal coding agent on PyPI. Each release gets a Python
# environment of its own in /opt/vibe/releases, which root owns and
# /opt/vibe/current names. The pinned release installs exactly the files whose
# SHA-256 requirements.lock lists; only ready-built wheels are used, so nothing
# a package brings runs as root. The release before the running one is kept, so
# a failed run can switch back.
#
#   bash install-target.sh            install, or apply changed settings
#   bash install-target.sh --dry-run  print the plan; change nothing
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
umask 077

# Paths are overridable for tests only; the units use the defaults.
VB_USER=${VB_USER:-vibe}
VB_HOME=${VB_HOME:-/home/vibe}
DIRECT_USER=${DIRECT_USER:-vibe-direct}
API_USER=${API_USER:-vibe-api}
VB_ETC=${VB_ETC:-/etc/vibe-target}
OPT_DIR=${OPT_DIR:-/opt/vibe}
# The `vibe` command: a launcher that never runs the agent as root.
BIN_FILE=${BIN_FILE:-/usr/local/bin/vibe}
# uv and uvx, for this script and for the agent.
UV_DIR=${UV_DIR:-/usr/local/bin}
UNIT_DIR=${UNIT_DIR:-/etc/systemd/system}
DIRECT_LIB=${DIRECT_LIB:-/usr/local/lib/vibe-direct.py}
API_LIB=${API_LIB:-/usr/local/lib/vibe-api.py}
LOCK_FILE=${LOCK_FILE:-/etc/vibe-target.lock}
HEALTH_TIMEOUT=${HEALTH_TIMEOUT:-180}
# One real direct chat request with a tool, to prove auth and inference.
CHAT_PROBE_TIMEOUT=${CHAT_PROBE_TIMEOUT:-300}
# Vibe's system prompt, tool schemas and history need room. Below 32K a coding
# turn does not fit.
MIN_CONTEXT=32768
# The release this target was checked against (its configuration layers, MCP
# servers, subagents and ACP server) on 2027-01-01, and requirements.lock's.
DEFAULT_VIBE_VERSION=3.2.10
PYPI_JSON=https://pypi.org/pypi/mistral-vibe/json
# Vibe needs Python 3.12 or newer. Debian 13 has 3.13; on Debian 12 uv downloads it.
PYTHON_VERSION=3.13
# uv, which installs Vibe and brings the agent Python packages and MCP servers
# (uvx): a fixed version, with the SHA-256 of its release files.
UV_VERSION=0.12.1
UV_SHA256_X86_64=47823f814693bab8623308341369190de30b5c621eec5b1ee20352eae8c7982c
UV_SHA256_AARCH64=ce218dad9eb48a39dd86160bec6291fac7275f20a9cabcc4bc10dd2c757208f8

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
note() { printf '%s\n' "$*" >&2; }
usage() {
  cat <<'USAGE'
Usage: bash install-target.sh [--dry-run]

Inside an existing Vibe CT, a direct interactive run asks for the router base
URL when ROUTER_URL is unset. An unattended run must set ROUTER_URL.
CT ID and CT IP are chosen by provision-lxc.sh on the Proxmox host.

Installs Mistral Vibe from PyPI at a pinned release and points it at a local
direct dispatcher, as its provider "osr". The dispatcher uses the router's
inventory and ranking, then calls model servers itself. Each model server in the
targets file is also a provider, <target>/<model>, that the dispatcher reaches
without the router. Rerun to change settings; an unchanged, healthy
installation is left alone.

Environment:
  ROUTER_URL                   router base URL (host and port, no /v1)
  ROUTER_API_KEY_FILE          file holding the router's ROUTER_API_KEY
                               (default: router-api-key next to this script;
                               absent: keep the key already configured)
  VIBE_MODEL=auto              default model: an ID from the router's /v1/models
  VIBE_SUBAGENT_MODEL=subagent the model of sub-tasks: subagent (OSR sends each
                               to the least busy capable server), inherit (the
                               parent's model), or a model ID
  VIBE_CONTEXT_LENGTH=auto     auto: each model's window as its server serves it,
                               from the dispatcher's /v1/models (65536 for a
                               server that does not say; applied on every install
                               and --reconfigure). A number (>=32768) pins that
                               window for every model; the hosts must serve it
  VIBE_MAX_TOKENS=8192         output tokens per reply Vibe may ask for
  VIBE_VERSION=3.2.10          exact Mistral Vibe release, or latest
  VIBE_API=false               true: an OpenAI-compatible chat endpoint (model
                               "vibe", bearer key in api-key) for Open WebUI
  VIBE_API_PORT=4111           its port
  VIBE_API_PERMISSIONS=allow   what it answers when Vibe asks to run a tool
                               (nobody is there to ask): allow or reject
  HONCHO_URL                   Honcho API (http://IP:port): long-term memory
                               through Honcho's MCP server on port 3000 of the
                               same host; empty after a run that set it turns it off
  HONCHO_API_KEY_FILE          this CT's Honcho key (default: honcho-api-key
                               next to this script)
  OPEN_TERMINAL_URL            Open Terminal gateway (http://IP:port): Vibe's
                               own workspace there, as MCP server open-terminal;
                               empty after a run that set it disconnects it
  OPEN_TERMINAL_KEY_FILE       this CT's client key (default: open-terminal-key
                               next to this script, pushed by provision-lxc.sh)
  VIBE_SKIP_CHAT_PROBE=false   true: skip the test chat request
USAGE
}

# Install helpers (sourced by test-install.sh) -------------------------------

# context_label: the context setting as a person reads it.
context_label() {
  if [[ $VIBE_CONTEXT_LENGTH == auto ]]; then echo "auto, each model's served window"
  else echo "$VIBE_CONTEXT_LENGTH"; fi
}
# context_floor: the least context a model must serve to be used.
context_floor() {
  if [[ $VIBE_CONTEXT_LENGTH == auto ]]; then echo "$MIN_CONTEXT"; else echo "$VIBE_CONTEXT_LENGTH"; fi
}

# settings_record: the settings this installation runs with. Keys are
# recorded only as hashes, so rotating one is a change.
settings_record() {
  printf 'ROUTER_URL=%s\n' "$ROUTER_URL"
  printf 'VIBE_MODEL=%s\n' "$VIBE_MODEL"
  printf 'VIBE_SUBAGENT_MODEL=%s\nSUBAGENT_OFFERED=%s\n' "$VIBE_SUBAGENT_MODEL" "$subagent_offered"
  printf 'VIBE_CONTEXT_LENGTH=%s\n' "$VIBE_CONTEXT_LENGTH"
  printf 'VIBE_MAX_TOKENS=%s\n' "$VIBE_MAX_TOKENS"
  printf 'KINDI_READ_TIMEOUT_SECONDS=%s\n' "${KINDI_READ_TIMEOUT_SECONDS:-3600}"
  printf 'VIBE_VERSION=%s\n' "$VIBE_VERSION"
  printf 'VIBE_RELEASE=%s\n' "$want_version"
  printf 'VIBE_API=%s\nVIBE_API_PORT=%s\nVIBE_API_PERMISSIONS=%s\nAPI_KEY_SHA256=%s\n' \
    "$VIBE_API" "$VIBE_API_PORT" "$VIBE_API_PERMISSIONS" "$api_key_sha256"
  printf 'HONCHO_URL=%s\nHONCHO_KEY_SHA256=%s\nHONCHO_WORKSPACE=%s\n' \
    "$HONCHO_URL" "$honcho_key_sha256" "$honcho_workspace"
  printf 'OPEN_TERMINAL_URL=%s\nOPEN_TERMINAL_KEY_SHA256=%s\n' "$OPEN_TERMINAL_URL" "$ot_key_sha256"
  printf 'ROUTER_KEY_SHA256=%s\n' "$router_key_sha256"
  printf 'BACKEND_KEYS_SHA256=%s\n' "$backend_keys_sha256"
  printf 'TARGETS_SHA256=%s\n' "$targets_sha256"
  printf 'PROVIDERS_SHA256=%s\n' "$providers_sha256"
  printf 'CONFIG_SHA256=%s\n' "$config_sha256"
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

# exact_version SPEC: is VIBE_VERSION an exact release (not "latest")?
exact_version() { [[ $1 =~ ^[0-9]+\.[0-9]+\.[0-9]+((a|b|rc|\.post)[0-9]+)?$ ]]; }

# pypi_version < PyPI's JSON: the newest release that is not a pre-release.
pypi_version() {
  python3 -c 'import json,sys
try: print(json.load(sys.stdin)["info"]["version"])
except (ValueError, KeyError, TypeError): sys.exit(1)'
}

# release_version DIR: the version of a complete release directory. VERSION is
# written last, so an interrupted install has none.
release_version() {
  [[ -s $1/VERSION && -x $1/bin/vibe && -x $1/bin/vibe-acp ]] || return 0
  head -n 1 "$1/VERSION"
}

# launcher_script: the `vibe` command. Root, as `pct exec CT -- vibe` is, becomes
# the agent's account, in its workspace.
launcher_script() {
  cat <<LAUNCHER
#!/bin/sh
# Written by Open Smart Router (targets/vibe/install-target.sh).
if [ "\$(id -u)" = 0 ]; then
  exec runuser -u $VB_USER -- env -i -C $VB_HOME/workspace HOME=$VB_HOME USER=$VB_USER LOGNAME=$VB_USER \\
    SHELL=/bin/bash LANG=C.UTF-8 TERM="\${TERM:-xterm-256color}" COLORTERM="\${COLORTERM:-}" \\
    PATH=/usr/local/bin:/usr/bin:/bin:$VB_HOME/.local/bin $OPT_DIR/current/bin/vibe "\$@"
fi
exec $OPT_DIR/current/bin/vibe "\$@"
LAUNCHER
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

# providers_json CONTEXT MIN_CONTEXT PREVIOUS NAME=MODELS_FILE...: what the
# dispatcher offers, as {provider: [{id, context}]}. "osr" is the router-ranked
# dispatcher; every other NAME is one model server. MODELS_FILE is that
# endpoint's /v1/models answer, or "-" when it could not be listed: then the
# entry in PREVIOUS (the last one written, or "-") is kept, so a model server
# that is down for a moment keeps its provider.
providers_json() {
  python3 - "$@" <<'PY'
import json, sys
# CONTEXT is a number for every model, or auto: each model's context_length
# from the dispatcher's /v1/models (what its servers serve), else 65536.
fixed = None if sys.argv[1] == "auto" else int(sys.argv[1])
least = int(sys.argv[2])
AUTO_ASSUMED_CONTEXT = 65536
previous = {}
if sys.argv[3] != "-":
    try:
        with open(sys.argv[3], encoding="utf-8") as f:
            previous = json.load(f)
    except (OSError, ValueError):
        previous = {}
out = {}
for item in sys.argv[4:]:
    name, _, path = item.partition("=")
    if path == "-":
        if isinstance(previous.get(name), list):
            out[name] = previous[name]
        continue
    with open(path, encoding="utf-8") as f:
        listed = json.load(f)
    served = {m["id"]: m.get("context_length") for m in listed.get("data") or []
              if isinstance(m, dict) and isinstance(m.get("id"), str) and m["id"]}

    def window(value):
        if fixed:
            return fixed
        return value if isinstance(value, int) and not isinstance(value, bool) and value > 0 else AUTO_ASSUMED_CONTEXT
    models = [{"id": i, "context": window(served[i])} for i in sorted(served, key=lambda i: (i != "auto", i))
              if window(served[i]) >= least]
    if models:
        out[name] = models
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
models = json.load(open(sys.argv[1], encoding="utf-8")).get("osr", [])
sys.exit(0 if any(m.get("id") == sys.argv[2] for m in models) else 1)' "$1" "$2"
}

# vibe_config PROVIDERS DIRECT_URL MODEL MAX_TOKENS TIMEOUT: this target's part
# of Vibe's configuration, a file of its own in ~/.vibe/config.d. Vibe reads it
# below the user's config.toml and never writes it. From the environment:
#   VB_OT_URL            the Open Terminal gateway (empty: none)
#   VB_HONCHO_MCP        Honcho's MCP endpoint (empty: none)
#   VB_HONCHO_WORKSPACE  this agent's workspace there
# No key is written: Vibe takes it from the variable api_key_env names, which
# it reads from ~/.vibe/.env.
vibe_config() {
  python3 - "$@" <<'PY'
import json, os, sys
with open(sys.argv[1], encoding="utf-8") as f:
    providers = json.load(f)
direct, model, max_tokens, timeout = sys.argv[2].rstrip("/"), sys.argv[3], int(sys.argv[4]), int(sys.argv[5])
text = lambda value: json.dumps(value, ensure_ascii=False)     # a JSON string is a TOML basic string
offered = {m["id"] for m in providers["osr"]}
lines = [
    "# Written by Open Smart Router (targets/vibe/install-target.sh), and again by",
    "# every --reconfigure. Put your own settings in ~/.vibe/config.toml, which wins.",
    f"active_model = {text('osr/' + model)}",
    f"agent_max_output_tokens = {max_tokens}",
    "# A model server may be silent while it reads a long prompt.",
    f"api_timeout = {timeout}",
    "api_stream_idle_timeout = 0",
    "# Only OSR's models, and nothing sent to Mistral.",
    "enable_builtin_models = false",
    "enable_model_catalog = false",
    "enable_connectors = false",
    "enable_telemetry = false",
    "# Releases are installed by install-target.sh (VIBE_VERSION).",
    "enable_update_checks = false",
    "",
    "[experiments]",
    "enable = false",
    "",
    "[utility_models]",
    f"title = {text('osr/small' if 'small' in offered else 'active')}",
]
for name in sorted(providers, key=lambda n: (n != "osr", n)):
    base = f"{direct}/v1" if name == "osr" else f"{direct}/t/{name}/v1"
    lines += ["", "[[providers]]", f"name = {text(name)}", f"api_base = {text(base)}",
              'api_style = "openai"', 'backend = "generic"']
    for entry in providers[name]:
        window = entry["context"]
        reply = min(max_tokens, window // 2)
        # Vibe shortens the history at this size; by default it does so at half
        # of a 64K window. Room for a reply and the summary stays free.
        compact = min(256000, window - max(-(-window // 4), reply))
        alias = f"{name}/{entry['id']}"
        lines += ["", "[[models]]", f"name = {text(entry['id'])}", f"provider = {text(name)}",
                  f"alias = {text(alias)}", f"display_name = {text(alias)}",
                  f"max_context_length = {window}", f"max_output_tokens = {reply}",
                  f"auto_compact_threshold = {compact}", "supports_images = false"]


def server(name, url, seconds, variable, prompt, headers=None):
    auth = f'type = "static", api_key_env = {text(variable)}'
    if headers:
        auth += ", headers = { " + ", ".join(f"{text(k)} = {text(v)}" for k, v in headers.items()) + " }"
    return ["", "[[mcp_servers]]", f"name = {text(name)}", 'transport = "streamable-http"', f"url = {text(url)}",
            f"tool_timeout_sec = {seconds}", f"prompt = {text(prompt)}", f"auth = {{ {auth} }}"]


if os.environ.get("VB_OT_URL"):
    lines += server("open-terminal", os.environ["VB_OT_URL"] + "/mcp", 660, "OSR_OPEN_TERMINAL_KEY",
                    "This agent's own Linux workspace in the Open Terminal container: run commands, read and "
                    "write files there.")
if os.environ.get("VB_HONCHO_MCP"):
    lines += server("honcho", os.environ["VB_HONCHO_MCP"], 300, "OSR_HONCHO_KEY",
                    "This agent's long-term memory: what it learned about the user, search it and record exchanges.",
                    {"X-Honcho-Workspace-ID": os.environ["VB_HONCHO_WORKSPACE"], "X-Honcho-Plugin": "osr-vibe"})
print("\n".join(lines))
PY
}

# config_choice < CONFIG.TOML: the model the user's own config.toml starts with
# (empty: none, or not readable), which wins over this target's.
config_choice() {
  python3 -c 'import sys, tomllib
try: value = tomllib.loads(sys.stdin.read()).get("active_model")
except ValueError: value = None
print(value if isinstance(value, str) else "")'
}

# AGENT_MARK starts each subagent file this target wrote; one without it is the
# user's own and is kept.
AGENT_MARK='# Written by Open Smart Router (targets/vibe/install-target.sh).'
# subagent_file NAME MODEL: the subagent type NAME (explore or worker) on MODEL.
# Vibe's own subagents run on the parent's model; only a type with a file of its
# own can have another one. explore replaces Vibe's, with the same tools.
subagent_file() {
  printf '%s\n' "$AGENT_MARK"
  if [[ $1 == explore ]]; then
    printf 'description = "Read-only subagent for codebase exploration"\nenabled_tools = ["grep", "read_file", "skill"]\nsystem_prompt_id = "explore"\n'
  else
    printf 'description = "General subagent for one self-contained sub-task: reads and writes files, runs commands"\n'
  fi
  printf 'agent_type = "subagent"\nactive_model = "osr/%s"\n' "$2"
}

# md_block NAME CURRENT_FILE BLOCK_FILE: CURRENT_FILE with BLOCK_FILE's text as
# this target's block NAME, or with that block removed when BLOCK_FILE is empty.
# Everything outside the markers is kept.
md_block() {
  python3 - "$@" <<'PY'
import sys
name, current, block = sys.argv[1], *(open(p, encoding="utf-8").read() for p in sys.argv[2:4])
BEGIN = f"<!-- {name}:begin (managed by Open Smart Router; edits inside are replaced) -->"
END = f"<!-- {name}:end -->"
start = current.find(BEGIN)
end = current.find(END, start) if start != -1 else -1
if end != -1:
    current = current[:start] + current[end + len(END):].lstrip("\n")
current = current.rstrip() + "\n" if current.strip() else ""
if block.strip():
    current += ("\n" if current else "") + f"{BEGIN}\n{block.strip()}\n{END}\n"
sys.stdout.write(current)
PY
}
# subagent_text: what Vibe is told about its subagent types.
subagent_text() {
  cat <<'TEXT'
## Sub-tasks

When you start a subagent (`agents.spawn`), set `config_name`: `explore` to read
and search code, `worker` for any other self-contained task. These run on a free
model server; a subagent without `config_name` waits for yours. Start several at
once when their work is independent.
TEXT
}
# honcho_text WORKSPACE: how Vibe uses its Honcho memory.
honcho_text() {
  cat <<TEXT
## Long-term memory (Honcho)

The \`mcp_honcho\` tools are this assistant's long-term memory, in a workspace of
its own, so use Honcho's memory-store mode, not recall only. Find them with
\`search_tool_functions\`.

- Workspace: \`$1\`. The person you work with is peer \`user\`; you are peer \`vibe\`.
- At the start of a task where earlier context may matter, call
  \`get_peer_context\` for \`user\`, or \`chat\` with \`peer_id: "vibe"\` and
  \`target_peer_id: "user"\` for a specific question.
- Once per conversation, \`create_session\` with a unique id such as
  \`vibe-<date>-<topic>\`, \`create_peer\` for \`user\` and \`vibe\` (both are
  get-or-create), and \`add_peers_to_session\` with \`user\` observed
  (\`observe_me: true\`) and \`vibe\` not observed (\`observe_me: false\`).
- Record each exchange with \`add_messages_to_session\` (the user's message as
  \`user\`, your reply as \`vibe\`). When the user asks you to remember
  something, record it right away.
- Never store secrets: API keys, passwords, tokens or private keys.
TEXT
}

# acp_models WORKSPACE COMMAND...: start Vibe's ACP server, open a session and
# print the model it starts with, then every model it offers, one a line. The
# session is deleted again. It sends nothing to a model.
acp_models() {
  python3 - "$@" <<'PY'
import json, subprocess, sys, threading
workspace, command = sys.argv[1], sys.argv[2:]
process = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
guard = threading.Timer(90, process.kill)
guard.start()


def request(ident, method, params):
    process.stdin.write((json.dumps({"jsonrpc": "2.0", "id": ident, "method": method, "params": params}) + "\n").encode())
    process.stdin.flush()
    for line in process.stdout:
        message = json.loads(line)
        if message.get("id") == ident and "method" not in message:
            if "error" in message:
                sys.exit(f"Vibe refused {method}: {message['error'].get('message')}")
            return message.get("result") or {}
    sys.exit(f"Vibe's ACP server stopped before it answered {method}.")


try:
    request(1, "initialize", {"protocolVersion": 1, "clientCapabilities": {}})
    session = request(2, "session/new", {"cwd": workspace, "mcpServers": []})
    option = next((o for o in session.get("configOptions") or [] if o.get("id") == "model"), None)
    if option is None:
        sys.exit("Vibe offers no model.")
    print("\n".join([option.get("currentValue") or "", *(o["value"] for o in option.get("options") or [])]))
    request(3, "session/close", {"sessionId": session["sessionId"]})
    request(4, "session/delete", {"sessionId": session["sessionId"]})
    process.stdin.close()
    process.wait(20)
finally:
    guard.cancel()
    process.kill()
PY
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
VIBE_MODEL=${VIBE_MODEL:-auto}
VIBE_CONTEXT_LENGTH=${VIBE_CONTEXT_LENGTH:-auto}
VIBE_MAX_TOKENS=${VIBE_MAX_TOKENS:-8192}
VIBE_SUBAGENT_MODEL=${VIBE_SUBAGENT_MODEL:-subagent}
# "fast" is what the small tier was called before.
[[ $VIBE_MODEL != fast ]] || VIBE_MODEL=small
[[ $VIBE_SUBAGENT_MODEL != fast ]] || VIBE_SUBAGENT_MODEL=small
subagent_offered=true
VIBE_VERSION=${VIBE_VERSION:-$DEFAULT_VIBE_VERSION}
VIBE_API=${VIBE_API:-false}
VIBE_API_PORT=${VIBE_API_PORT:-4111}
VIBE_API_PERMISSIONS=${VIBE_API_PERMISSIONS:-allow}
HONCHO_URL=${HONCHO_URL:-}
HONCHO_API_KEY_FILE=${HONCHO_API_KEY_FILE:-$source_dir/honcho-api-key}
honcho_key_owned=false
[[ $HONCHO_API_KEY_FILE != "$source_dir/honcho-api-key" ]] || honcho_key_owned=true
# Open Terminal: Vibe's own workspace in the terminal CT, reached as MCP
# tools (the gateway's /mcp) with this CT's client key.
OPEN_TERMINAL_URL=${OPEN_TERMINAL_URL:-}
OPEN_TERMINAL_KEY_FILE=${OPEN_TERMINAL_KEY_FILE:-$source_dir/open-terminal-key}
ot_key_owned=false
[[ $OPEN_TERMINAL_KEY_FILE != "$source_dir/open-terminal-key" ]] || ot_key_owned=true
VIBE_SKIP_CHAT_PROBE=${VIBE_SKIP_CHAT_PROBE:-false}
# Vibe's own folder: config.toml (the user's), config.d, agents, AGENTS.md, .env
# and its sessions.
VIBE_DIR=$VB_HOME/.vibe
WORKSPACE=$VB_HOME/workspace
CONFIG=$VIBE_DIR/config.d/osr.toml
AGENT_ENV=$VIBE_DIR/.env
RELEASES=$OPT_DIR/releases
CURRENT=$OPT_DIR/current
REQUIREMENTS=$source_dir/requirements.lock
DIRECT_UNIT=vibe-direct.service
API_UNIT=vibe-api.service
ACP_SOCKET=vibe-acp.socket
ACP_UNIT=vibe-acp@.service
# The running ACP servers, one per connection of the chat endpoint.
ACP_RUNNING='vibe-acp@*.service'
API_ENV=$VB_ETC/api.env
API_KEY=$VB_ETC/api-key
# The name Open WebUI shows (integrate-webui.py --model-name).
API_MODEL=vibe
DIRECT_URL=http://127.0.0.1:8765
BACKEND_KEYS_FILE=${BACKEND_KEYS_FILE:-$source_dir/backend-keys}
# NAME=SERVER per model server, from the router's inventory (provision-lxc.sh).
TARGETS_FILE=${TARGETS_FILE:-$source_dir/targets}
# target_names FILE: the direct target names in a targets file.
target_names() { [[ -f $1 ]] && cut -d= -f1 "$1" || true; }
# This run's targets: the pushed file, else the installed one.
targets_source=$TARGETS_FILE
[[ -f $targets_source ]] || targets_source=$VB_ETC/targets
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
[[ $VIBE_MODEL =~ ^[A-Za-z0-9][A-Za-z0-9._:/+-]*$ ]] || die 'Invalid VIBE_MODEL.'
[[ $VIBE_CONTEXT_LENGTH == auto ]] ||
  { [[ $VIBE_CONTEXT_LENGTH =~ ^[1-9][0-9]{4,6}$ ]] && (( VIBE_CONTEXT_LENGTH >= MIN_CONTEXT )); } ||
  die "VIBE_CONTEXT_LENGTH must be auto or at least $MIN_CONTEXT: Vibe's prompt, tools and history need it. The model's host must serve that much too."
[[ $VIBE_SUBAGENT_MODEL =~ ^[A-Za-z0-9][A-Za-z0-9._:/+-]*$ ]] || die 'Invalid VIBE_SUBAGENT_MODEL.'
[[ $VIBE_MAX_TOKENS =~ ^[1-9][0-9]{2,6}$ ]] && (( VIBE_MAX_TOKENS >= 256 && VIBE_MAX_TOKENS * 2 <= $(context_floor) )) ||
  die "VIBE_MAX_TOKENS must be at least 256 and at most half of VIBE_CONTEXT_LENGTH (of $MIN_CONTEXT with auto)."
[[ $VIBE_VERSION == latest ]] || exact_version "$VIBE_VERSION" ||
  die 'VIBE_VERSION must be latest or an exact Mistral Vibe release such as 3.2.10.'
[[ $VIBE_SKIP_CHAT_PROBE =~ ^(true|false)$ ]] || die 'VIBE_SKIP_CHAT_PROBE must be true or false.'
[[ $VIBE_API =~ ^(true|false)$ ]] || die 'VIBE_API must be true or false.'
[[ $VIBE_API_PORT =~ ^[1-9][0-9]{0,4}$ ]] && (( VIBE_API_PORT <= 65535 )) || die 'Invalid VIBE_API_PORT.'
(( VIBE_API_PORT != 8765 )) || die 'VIBE_API_PORT 8765 is the local dispatcher.'
[[ $VIBE_API_PERMISSIONS =~ ^(allow|reject)$ ]] || die 'VIBE_API_PERMISSIONS must be allow or reject.'
[[ $HEALTH_TIMEOUT =~ ^[1-9][0-9]{0,4}$ ]] || die 'Invalid HEALTH_TIMEOUT.'
[[ $CHAT_PROBE_TIMEOUT =~ ^[1-9][0-9]{0,4}$ ]] || die 'Invalid CHAT_PROBE_TIMEOUT.'
for path_var in VB_HOME VB_ETC OPT_DIR BIN_FILE UV_DIR UNIT_DIR LOCK_FILE DIRECT_LIB API_LIB; do
  [[ ${!path_var} =~ ^/[A-Za-z0-9._/-]+$ && ${!path_var} != *..* ]] || die "Invalid $path_var."
done
for user_var in VB_USER DIRECT_USER API_USER; do
  [[ ${!user_var} =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "Invalid $user_var."
done
for file in "$DIRECT_UNIT" direct-dispatch.py "$API_UNIT" "$ACP_SOCKET" "$ACP_UNIT" openai-proxy.py requirements.lock; do
  [[ -r $source_dir/$file ]] || die "Missing $file next to this script (provision-lxc.sh pushes it)."
done

if (( dry_run )); then
  printf '+ verify %s/v1/models (with the router API key) advertises %s\n' "$ROUTER_URL" "$VIBE_MODEL"
  printf '+ apt-get install ca-certificates curl git openssh-client ripgrep fd-find file wget python3 build-essential openssl util-linux iproute2 procps gh\n'
  printf '+ install uv and uvx %s from its GitHub release in %s, checked against the recorded SHA-256\n' "$UV_VERSION" "$UV_DIR"
  printf '+ create unprivileged users %s (agent) and %s (dispatcher)\n' "$VB_USER" "$DIRECT_USER"
  if [[ $VIBE_VERSION == "$DEFAULT_VIBE_VERSION" ]]; then
    printf '+ install mistral-vibe %s from PyPI in %s/%s, every file checked against requirements.lock\n' \
      "$VIBE_VERSION" "$RELEASES" "$VIBE_VERSION"
  else
    printf '+ install mistral-vibe %s from PyPI in %s/<version> (not covered by requirements.lock)\n' "$VIBE_VERSION" "$RELEASES"
  fi
  printf '+ point %s at it and install the launcher %s\n' "$CURRENT" "$BIN_FILE"
  printf '+ install %s, start %s; discover models via the router and dispatch inference directly\n' \
    "$DIRECT_LIB" "$DIRECT_UNIT"
  [[ $VIBE_SKIP_CHAT_PROBE == true ]] ||
    printf '+ send one chat request offering a tool through the local dispatcher to a model server (model %s)\n' "$VIBE_MODEL"
  printf '+ configure provider osr (api_base %s/v1, no key), model osr/%s, context %s in %s\n' \
    "$DIRECT_URL" "$VIBE_MODEL" "$(context_label)" "$CONFIG"
  printf '+ configure direct providers <target> (api_base %s/t/<target>/v1) for: %s\n' \
    "$DIRECT_URL" "$(target_names "$targets_source" | paste -sd' ' - | sed 's/^$/none/')"
  printf '+ sub-tasks: model %s, in %s/agents\n' "$VIBE_SUBAGENT_MODEL" "$VIBE_DIR"
  if [[ -n $HONCHO_URL ]]; then
    printf '+ check %s with this CT'\''s key; MCP server honcho there (key in %s), instructions in %s/AGENTS.md\n' \
      "$honcho_mcp" "$AGENT_ENV" "$VIBE_DIR"
  fi
  if [[ -n $OPEN_TERMINAL_URL ]]; then
    printf '+ check %s/osr/v1/whoami with this CT'\''s key; MCP server open-terminal at %s/mcp (key in %s)\n' \
      "$OPEN_TERMINAL_URL" "$OPEN_TERMINAL_URL" "$AGENT_ENV"
  fi
  printf '+ start vibe-acp once as %s and check that it offers the model osr/%s\n' "$VB_USER" "$VIBE_MODEL"
  if [[ $VIBE_API == true ]]; then
    printf '+ create unprivileged user %s; bearer key in %s and %s (root 0600)\n' "$API_USER" "$API_KEY" "$API_ENV"
    printf '+ install %s, %s and %s: each connection gets a vibe-acp as %s\n' "$UNIT_DIR/$ACP_SOCKET" "$ACP_UNIT" "$API_UNIT" "$VB_USER"
    printf '+ install %s: OpenAI-compatible endpoint http://<CT IPv4>:%s/v1, model %s, tool permissions: %s\n' \
      "$API_LIB" "$VIBE_API_PORT" "$API_MODEL" "$VIBE_API_PERMISSIONS"
    printf '+ wait for /healthz and /v1/models (with the key) on port %s\n' "$VIBE_API_PORT"
  else
    printf '+ no OpenAI-compatible endpoint (stop and remove %s if present)\n' "$API_UNIT"
  fi
  exit 0
fi

[[ $EUID -eq 0 ]] || die 'Run as root inside the Vibe CT.'
# A minimal Debian template may not have Python or curl, which the router
# probes need. Install only these before touching Vibe.
if ! command -v python3 >/dev/null || ! command -v curl >/dev/null || ! command -v flock >/dev/null; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y --no-install-recommends ca-certificates curl python3 util-linux
fi

# One run at a time. The lock is released when this shell exits.
exec {install_lock_fd}>>"$LOCK_FILE"
flock -n "$install_lock_fd" || die "Another install-target.sh run holds $LOCK_FILE."

stage=$(mktemp -d "${TMPDIR:-/tmp}/vibe-target.XXXXXX")
cleanup() { rm -rf -- "${stage:?}"; }
trap cleanup EXIT

# --- the router key: the pushed file, else the one already configured ----------
router_key=''
key_source='none'
if [[ -f $ROUTER_API_KEY_FILE ]]; then
  router_key=$(tr -d '\r\n' < "$ROUTER_API_KEY_FILE")
  key_source=$ROUTER_API_KEY_FILE
elif [[ -f $VB_ETC/router.env ]]; then
  router_key=$(env_file_get "$VB_ETC/router.env" ROUTER_API_KEY | tr -d '\r\n')
  [[ -z $router_key ]] || key_source="$VB_ETC/router.env"
fi
[[ -z $router_key || $router_key =~ ^[A-Za-z0-9._~+/=-]{8,512}$ ]] ||
  die "The router API key in ${ROUTER_API_KEY_FILE} has unexpected characters."
router_key_sha256=none
honcho_key_sha256=none
honcho_key=''
# The Honcho URL of the last completed run, read before this run rewrites the
# settings: an empty HONCHO_URL turns off only a Honcho this target set up.
prev_honcho_url=$(env_file_get "$VB_ETC/settings" HONCHO_URL 2>/dev/null || true)
if [[ -n $HONCHO_URL ]]; then
  [[ -s $HONCHO_API_KEY_FILE ]] || die "HONCHO_URL needs $HONCHO_API_KEY_FILE."
  honcho_key=$(tr -d '\r\n\t ' < "$HONCHO_API_KEY_FILE")
  [[ $honcho_key =~ ^[A-Za-z0-9._~+/=-]{16,512}$ ]] || die "$HONCHO_API_KEY_FILE does not hold a usable key."
  honcho_key_sha256=$(printf '%s' "$honcho_key" | sha256sum | cut -d' ' -f1)
fi
ot_key_sha256=none
ot_key=''
prev_ot_url=$(env_file_get "$VB_ETC/settings" OPEN_TERMINAL_URL 2>/dev/null || true)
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
elif [[ -f $VB_ETC/backend-keys ]]; then
  backend_keys_sha256=$(sha256sum "$VB_ETC/backend-keys" | cut -d' ' -f1)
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
models_has "$VIBE_MODEL" < "$stage/response" ||
  die "The router does not advertise model '$VIBE_MODEL'. Choose one from $ROUTER_URL/v1/models."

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
  # One MCP initialize, as Vibe will send it, so a wrong address fails here.
  printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"osr-vibe","version":"1"}}}' > "$stage/initialize.json"
  { cat "$stage/honcho-auth"
    printf 'X-Honcho-Workspace-ID: %s\nX-Honcho-Plugin: osr-vibe\nAccept: application/json, text/event-stream\n' "$honcho_workspace"
  } > "$stage/honcho-headers"
  status=$(api "$honcho_mcp" "$stage/honcho-headers" "$stage/initialize.json")
  [[ $status == 200 ]] && grep -q '"protocolVersion"' "$stage/response" ||
    die "Honcho's MCP server at $honcho_mcp did not answer an initialize request (HTTP $status): $(head -c 300 "$stage/response")"
fi

# --- the agent's files ------------------------------------------------------------
# as_vibe ARG...: a command as the agent's account, with nothing of this
# script's environment (Vibe reads every VIBE_ variable as a setting).
as_vibe() {
  runuser -u "$VB_USER" -- env -i HOME="$VB_HOME" USER="$VB_USER" LOGNAME="$VB_USER" LANG=C.UTF-8 \
    PATH="/usr/local/bin:/usr/bin:/bin:$VB_HOME/.local/bin" "$@"
}
# agent_get FILE: a file of the agent's (empty if none). The agent owns its home,
# so files there are read and written as its account, never as root: a link it
# made leads root nowhere.
# shellcheck disable=SC2016  # the inner shell expands them
agent_get() { as_vibe sh -c '[ ! -f "$1" ] || cat -- "$1"' sh "$1"; }
# agent_put FILE < CONTENT: replace it (0600); with no content, remove it.
# shellcheck disable=SC2016
agent_put() {
  as_vibe sh -c 'umask 077; new=${1:?}.osr-new; mkdir -p -- "$(dirname -- "$1")" && cat > "$new" &&
    if [ -s "$new" ]; then mv -f -- "$new" "$1"; else rm -f -- "${new:?}" "${1:?}"; fi' sh "$1"
}

# --- health checks ----------------------------------------------------------------
# vibe_offers MODEL: Vibe reads its configuration, starts a session and offers
# osr/MODEL. Its models are left in $stage/vibe-models: the one a session starts
# with, then all of them.
vibe_offers() {
  acp_models "$WORKSPACE" runuser -u "$VB_USER" -- env -i -C "$WORKSPACE" HOME="$VB_HOME" USER="$VB_USER" \
    LOGNAME="$VB_USER" LANG=C.UTF-8 PATH="/usr/local/bin:/usr/bin:/bin" "$CURRENT/bin/vibe-acp" \
    > "$stage/vibe-models" 2>"$stage/vibe-error" || return 1
  sed 1d "$stage/vibe-models" | grep -Fxq "osr/$1" ||
    { echo "Vibe does not offer osr/$1." > "$stage/vibe-error"; return 1; }
}
# api_healthy: the chat endpoint is up on this run's port, reaches Vibe,
# and lists its model to the bearer key.
api_healthy() {
  local port=$VIBE_API_PORT auth=$stage/api-auth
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
  if [[ $VIBE_API == true ]]; then
    systemctl is-active --quiet "$API_UNIT" && systemctl is-active --quiet "$ACP_SOCKET" && api_healthy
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
  [[ ! -s $VB_ETC/providers.json ]] || previous=$VB_ETC/providers.json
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
  providers_json "$VIBE_CONTEXT_LENGTH" "$MIN_CONTEXT" "$previous" "${lists[@]}" > "$out"
}
# choose_subagent PROVIDERS: sets subagent_model to what sub-tasks run on (empty:
# the parent's model); 1 when VIBE_SUBAGENT_MODEL is not offered.
choose_subagent() {
  subagent_offered=true
  subagent_model=$VIBE_SUBAGENT_MODEL
  [[ $subagent_model != inherit ]] || { subagent_model=''; return 0; }
  ! provider_has "$1" "$subagent_model" || return 0
  subagent_offered=false
  [[ $subagent_model == subagent ]] || return 1
  subagent_model=''
}
# build_config PROVIDERS: this run's configuration of Vibe in $stage/config, and
# its hash in config_sha256.
build_config() {
  local dir=$stage/config timeout=1800 kind
  install -d -m 0700 "$dir"
  # A model server may be silent while it reads a long prompt; Kindi for longest.
  if [[ -n $(kindi_target_names "$targets_source") ]] && (( KINDI_READ_TIMEOUT_SECONDS * 2 > timeout )); then
    timeout=$(( KINDI_READ_TIMEOUT_SECONDS * 2 ))
  fi
  VB_OT_URL=$OPEN_TERMINAL_URL VB_HONCHO_MCP=$honcho_mcp VB_HONCHO_WORKSPACE=$honcho_workspace \
    vibe_config "$1" "$DIRECT_URL" "$VIBE_MODEL" "$VIBE_MAX_TOKENS" "$timeout" > "$dir/osr.toml" || return 1
  for kind in explore worker; do
    if [[ -n $subagent_model ]]; then subagent_file "$kind" "$subagent_model"; fi > "$dir/$kind.toml"
  done
  if [[ -n $subagent_model ]]; then subagent_text; fi > "$dir/subagents.md"
  if [[ -n $HONCHO_URL ]]; then honcho_text "$honcho_workspace"; fi > "$dir/honcho.md"
  config_sha256=$(cat "$dir"/{osr,explore,worker}.toml "$dir"/{subagents,honcho}.md | sha256sum | cut -d' ' -f1)
}

# --- which release this run wants ------------------------------------------------
want_version=$VIBE_VERSION
if [[ $VIBE_VERSION == latest ]]; then
  [[ $(api "$PYPI_JSON" /dev/null '' 60) == 200 ]] && want_version=$(pypi_version < "$stage/response") &&
    exact_version "$want_version" || die "Could not read the newest Mistral Vibe release from $PYPI_JSON."
fi
release_dir=$RELEASES/$want_version
# release_current: the running release is the one this run wants.
release_current() { [[ $(readlink -- "$CURRENT" 2>/dev/null) == "$release_dir" && $(release_version "$release_dir") == "$want_version" ]]; }

# --- unchanged and healthy: nothing to do ---------------------------------------
unit_sha256=$(cat "$source_dir/$DIRECT_UNIT" "$source_dir/direct-dispatch.py" "$source_dir/$API_UNIT" "$source_dir/$ACP_SOCKET" \
  "$source_dir/$ACP_UNIT" "$source_dir/openai-proxy.py" "$REQUIREMENTS" <(launcher_script) | sha256sum | cut -d' ' -f1)
providers_sha256=pending config_sha256=pending subagent_model=''
# The chat endpoint's key is made once, in the CT; a rotated or missing one is a change.
api_key_sha256=''
if [[ $VIBE_API == true ]]; then
  api_key_sha256=missing
  [[ ! -s $API_KEY ]] || api_key_sha256=$(tr -d '\r\n' < "$API_KEY" | sha256sum | cut -d' ' -f1)
fi
if [[ -f $VB_ETC/settings ]] && release_current && uv_ok && command -v gh >/dev/null &&
   systemctl is-active --quiet "$DIRECT_UNIT" && direct_healthy; then
  build_providers "$stage/providers.json"
  providers_sha256=$(sha256sum "$stage/providers.json" | cut -d' ' -f1)
  if provider_has "$stage/providers.json" "$VIBE_MODEL" && choose_subagent "$stage/providers.json" &&
     build_config "$stage/providers.json" && [[ $(< "$VB_ETC/settings") == "$(settings_record)" ]]; then
    if agent_get "$CONFIG" | cmp -s - "$stage/config/osr.toml" && api_state_ok && vibe_offers "$VIBE_MODEL"; then
      rm -f -- "${ROUTER_API_KEY_FILE:?}"
      note 'Vibe is healthy with these settings; nothing to do.'
      exit 0
    fi
    note "Vibe's configuration or $API_UNIT is not as it should be; applying the settings again."
  fi
fi

# --- packages, accounts and the Vibe release ---------------------------------------
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends ca-certificates curl git openssh-client ripgrep fd-find file wget python3 \
  build-essential openssl util-linux iproute2 procps gh
if ! uv_ok; then
  note "Installing uv $UV_VERSION."
  install -d -m 0755 "$UV_DIR"
  install_uv "$stage" || die "uv $UV_VERSION could not be installed (output above). It needs github.com. The running Vibe was not changed."
fi
if ! id "$VB_USER" >/dev/null 2>&1; then
  useradd --create-home --home-dir "$VB_HOME" --shell /bin/bash "$VB_USER"
fi
[[ $(getent passwd "$VB_USER" | cut -d: -f6) == "$VB_HOME" ]] ||
  die "Existing $VB_USER account has a different home."
accounts=("$DIRECT_USER")
[[ $VIBE_API != true ]] || accounts+=("$API_USER")
for account in "${accounts[@]}"; do
  id "$account" >/dev/null 2>&1 ||
    useradd --system --user-group --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin "$account"
done
install -d -m 0700 -o "$VB_USER" -g "$VB_USER" "$VB_HOME"
as_vibe mkdir -p -m 0700 -- "$VIBE_DIR" "$VIBE_DIR/config.d" "$VIBE_DIR/agents" "$WORKSPACE"
install -d -m 0750 -o root -g "$DIRECT_USER" "$VB_ETC"
install -d -m 0755 -o root -g root "$OPT_DIR" "$RELEASES" "$(dirname -- "$BIN_FILE")"

# install_release DIR: Mistral Vibe want_version in a Python environment in DIR.
# Wheels only: building a package from source would run its code as root.
install_release() {
  local dir=$1
  local -a uv=(env -i HOME="$stage" PATH="$UV_DIR:/usr/local/bin:/usr/bin:/bin" UV_NO_CONFIG=1 UV_CACHE_DIR="$stage/uv-cache"
    UV_PYTHON_INSTALL_DIR="$OPT_DIR/python" UV_NO_PROGRESS=1 UV_LINK_MODE=copy "$UV_DIR/uv")
  local -a what=("mistral-vibe==$want_version")
  [[ $want_version != "$DEFAULT_VIBE_VERSION" ]] || what=(--require-hashes -r "$REQUIREMENTS")
  "${uv[@]}" venv --quiet --python "$PYTHON_VERSION" "$dir" &&
    "${uv[@]}" pip install --quiet --python "$dir/bin/python" --only-binary :all: --compile-bytecode "${what[@]}" &&
    chmod -R a+rX,go-w "$dir" || return 1
  if [[ -d $OPT_DIR/python ]]; then chmod -R a+rX,go-w "$OPT_DIR/python" || return 1; fi
  [[ $(as_vibe "$dir/bin/vibe" --version) == "vibe $want_version" ]] ||
    { note "The installed program does not answer as version $want_version."; return 1; }
  printf '%s\n' "$want_version" > "$dir/VERSION"
  chmod 0644 "$dir/VERSION"
}
new_release=0
if [[ $(release_version "$release_dir") != "$want_version" ]]; then
  note "Installing Mistral Vibe $want_version; this takes a few minutes..."
  # What an interrupted install left: nothing runs from a release without VERSION.
  rm -rf -- "${release_dir:?}"
  # Root's, and readable by the agent, which must not be able to edit it.
  if ! (umask 022; install_release "$release_dir"); then
    rm -rf -- "${release_dir:?}"
    die "Mistral Vibe $want_version could not be installed (output above). It needs pypi.org and files.pythonhosted.org. The running Vibe was not changed."
  fi
  new_release=1
fi

# --- configuration, with a rollback --------------------------------------------
# Everything this run changes is set aside first; a failure puts it back.
backup=$stage/backup
install -d -m 0700 "$backup"
agent_files=("$CONFIG" "$VIBE_DIR/agents/explore.toml" "$VIBE_DIR/agents/worker.toml" "$VIBE_DIR/AGENTS.md" "$AGENT_ENV")
owned_files=("$BIN_FILE" "$UNIT_DIR/$DIRECT_UNIT" "$DIRECT_LIB"
  "$API_ENV" "$UNIT_DIR/$API_UNIT" "$UNIT_DIR/$ACP_SOCKET" "$UNIT_DIR/$ACP_UNIT" "$API_LIB"
  "$VB_ETC/backend-keys" "$VB_ETC/router.env" "$VB_ETC/settings" "$VB_ETC/targets" "$VB_ETC/providers.json")
[[ $honcho_key_owned == false ]] || owned_files+=("$HONCHO_API_KEY_FILE")
[[ $ot_key_owned == false ]] || owned_files+=("$OPEN_TERMINAL_KEY_FILE")
backup_name() { printf '%s\n' "${1//\//_}.prev"; }
for file in "${owned_files[@]}"; do
  if [[ -f $file ]]; then cp -a -- "$file" "$backup/$(backup_name "$file")"; fi
done
for file in "${agent_files[@]}"; do agent_get "$file" > "$backup/$(backup_name "$file")"; done
prev_current=$(readlink -- "$CURRENT" 2>/dev/null || true)
direct_was_active=0
if systemctl is-active --quiet "$DIRECT_UNIT" 2>/dev/null; then direct_was_active=1; fi
api_was_active=0
if systemctl is-active --quiet "$API_UNIT" 2>/dev/null; then api_was_active=1; fi

restore() {
  local file name unit restored='The previous Vibe release and configuration are restored'
  local -a ill=()
  for file in "${owned_files[@]}"; do
    name=$(backup_name "$file")
    if [[ -f $backup/$name ]]; then cp -a -- "$backup/$name" "$file"; else rm -f -- "${file:?}"; fi
  done
  for file in "${agent_files[@]}"; do agent_put "$file" < "$backup/$(backup_name "$file")" || true; done
  if [[ -n $prev_current ]]; then ln -sfn -- "$prev_current" "$CURRENT"; else rm -f -- "${CURRENT:?}"; fi
  # A release this run installed and nothing uses.
  (( ! new_release )) || [[ $prev_current == "$release_dir" ]] || rm -rf -- "${release_dir:?}"
  systemctl daemon-reload || true
  if (( direct_was_active )); then systemctl restart "$DIRECT_UNIT" || true
  else systemctl disable --now "$DIRECT_UNIT" >/dev/null 2>&1 || true; fi
  systemctl stop "$ACP_RUNNING" >/dev/null 2>&1 || true
  if (( api_was_active )) && [[ -f $UNIT_DIR/$API_UNIT ]]; then
    systemctl enable "$ACP_SOCKET" "$API_UNIT" >/dev/null 2>&1 || true
    systemctl restart "$ACP_SOCKET" "$API_UNIT" || true
  else
    systemctl disable --now "$API_UNIT" "$ACP_SOCKET" >/dev/null 2>&1 || true
    api_was_active=0
  fi
  # Health-check what was put back, with its own settings.
  if (( ! direct_was_active )); then note "$restored."; return 0; fi
  wait_direct || ill+=("$DIRECT_UNIT")
  if (( api_was_active )); then
    VIBE_API_PORT=$(env_file_get "$API_ENV" VIBE_API_PORT)
    wait_api || ill+=("$API_UNIT")
  fi
  if (( ! ${#ill[@]} )); then
    note "$restored and running again."
  else
    note "$restored, but ${ill[*]} did not become healthy either. Check:$(for unit in "${ill[@]}"; do printf ' journalctl -u %s;' "$unit"; done)"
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
  install -m 0640 "$BACKEND_KEYS_FILE" "$VB_ETC/backend-keys"
  chown "root:$DIRECT_USER" "$VB_ETC/backend-keys"
fi
if [[ -f $TARGETS_FILE ]]; then
  install -m 0644 "$TARGETS_FILE" "$VB_ETC/targets"
fi
touch "$VB_ETC/router.env"
ENV_SET_ROUTER_API_KEY=$router_key env_file_update "$VB_ETC/router.env"
chown "root:$DIRECT_USER" "$VB_ETC/router.env"
chmod 0640 "$VB_ETC/router.env"
write_settings() {
  printf '%s\n' "$(settings_record)" > "$VB_ETC/settings.new"
  chmod 0640 "$VB_ETC/settings.new"
  chown "root:$DIRECT_USER" "$VB_ETC/settings.new"
  mv -f -- "$VB_ETC/settings.new" "$VB_ETC/settings"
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
if [[ $VIBE_SKIP_CHAT_PROBE != true ]]; then
  chat_probe_body "$VIBE_MODEL" > "$stage/probe.json"
  status=$(api "$DIRECT_URL/v1/chat/completions" /dev/null "$stage/probe.json" "$CHAT_PROBE_TIMEOUT")
  [[ $status == 200 ]] ||
    fail "Direct model-server chat probe failed (HTTP $status): $(error_message < "$stage/response"). Check backend keys and that the model host admits the Vibe CT address."
fi

# 2. The providers the dispatcher lists, and the configuration made of them.
build_providers "$stage/providers.json"
mapfile -t new_providers < <(provider_ids < "$stage/providers.json")
[[ " ${new_providers[*]} " == *" osr "* ]] || fail 'The local dispatcher lists no usable model for provider osr.'
provider_has "$stage/providers.json" "$VIBE_MODEL" ||
  fail "The local dispatcher does not offer VIBE_MODEL '$VIBE_MODEL' (no tool support or less than $(context_floor) tokens of context on every server)."
providers_sha256=$(sha256sum "$stage/providers.json" | cut -d' ' -f1)
choose_subagent "$stage/providers.json" ||
  fail "VIBE_SUBAGENT_MODEL '$VIBE_SUBAGENT_MODEL' is not a model the local dispatcher offers."
[[ $subagent_offered == true ]] ||
  note "The router does not offer 'subagent' yet (update it, or give it a tool-capable model): sub-tasks keep the parent's model. A rerun tries again."
build_config "$stage/providers.json" || fail "Could not make Vibe's configuration."

# 3. The release and its command.
ln -sfn -- "$release_dir" "$CURRENT"
launcher_script > "$stage/launcher"
install -m 0755 "$stage/launcher" "$BIN_FILE"

# 4. The agent's files. Its MCP keys are in ~/.vibe/.env, which Vibe reads; the
# configuration names the variables only. The connectors of the memory targets
# keep theirs there too.
agent_get "$AGENT_ENV" > "$stage/agent.env"
if [[ -n $OPEN_TERMINAL_URL ]]; then
  ENV_SET_OSR_OPEN_TERMINAL_KEY=$ot_key env_file_update "$stage/agent.env"
else
  ENV_UNSET_OSR_OPEN_TERMINAL_KEY=1 env_file_update "$stage/agent.env"
fi
if [[ -n $HONCHO_URL ]]; then
  ENV_SET_OSR_HONCHO_KEY=$honcho_key env_file_update "$stage/agent.env"
else
  ENV_UNSET_OSR_HONCHO_KEY=1 env_file_update "$stage/agent.env"
fi
unset ot_key honcho_key
# Never empty: the connectors expect the file.
[[ -s $stage/agent.env ]] || echo '# Keys of the MCP servers in config.d, written by Open Smart Router.' > "$stage/agent.env"
agent_put "$AGENT_ENV" < "$stage/agent.env"
if [[ -z $HONCHO_URL && -n $prev_honcho_url ]]; then
  [[ $honcho_key_owned == false ]] || rm -f -- "${HONCHO_API_KEY_FILE:?}"
  note 'Honcho memory is disconnected from Vibe.'
fi
if [[ -z $OPEN_TERMINAL_URL && -n $prev_ot_url ]]; then
  [[ $ot_key_owned == false ]] || rm -f -- "${OPEN_TERMINAL_KEY_FILE:?}"
  note 'Open Terminal is disconnected from Vibe.'
fi
agent_put "$CONFIG" < "$stage/config/osr.toml"
for kind in explore worker; do
  file=$VIBE_DIR/agents/$kind.toml
  agent_get "$file" > "$stage/subagent"
  if [[ -s $stage/subagent && $(head -n 1 "$stage/subagent") != "$AGENT_MARK" ]]; then
    note "Kept your own $file; its sub-tasks run on the model it names."
  else
    agent_put "$file" < "$stage/config/$kind.toml"
  fi
done
agent_get "$VIBE_DIR/AGENTS.md" > "$stage/agents.md"
md_block osr-subagents "$stage/agents.md" "$stage/config/subagents.md" > "$stage/agents.new"
md_block osr-honcho "$stage/agents.new" "$stage/config/honcho.md" > "$stage/agents.md"
agent_put "$VIBE_DIR/AGENTS.md" < "$stage/agents.md"
install -m 0644 "$stage/providers.json" "$VB_ETC/providers.json"
vibe_offers "$VIBE_MODEL" ||
  fail "Vibe does not start with this configuration: $(tail -c 600 "$stage/vibe-error")"
own_model=$(agent_get "$VIBE_DIR/config.toml" | config_choice)
[[ -z $own_model || $own_model == "osr/$VIBE_MODEL" ]] ||
  note "New chats use $own_model, chosen in Vibe (active_model in $VIBE_DIR/config.toml); remove that line to use osr/$VIBE_MODEL."

# 5. The OpenAI-compatible chat endpoint for Open WebUI: its own account, which
# gets its bearer key only through a root-only environment file systemd reads,
# and reaches Vibe through a socket that starts vibe-acp as the agent's account.
# The key is made once and kept, also while the endpoint is off, so Open WebUI's
# connection stays valid.
systemctl stop "$API_UNIT" "$ACP_RUNNING" >/dev/null 2>&1 || true
if [[ $VIBE_API == true ]]; then
  if [[ ! -s $API_KEY ]]; then
    openssl rand -hex 32 > "$API_KEY.new"
    chmod 0600 "$API_KEY.new"
    mv -f -- "$API_KEY.new" "$API_KEY"
  fi
  api_key_sha256=$(tr -d '\r\n' < "$API_KEY" | sha256sum | cut -d' ' -f1)
  touch "$API_ENV"
  chmod 0600 "$API_ENV"
  ENV_SET_VIBE_API_KEY=$(tr -d '\r\n' < "$API_KEY") ENV_SET_VIBE_API_PORT=$VIBE_API_PORT \
    ENV_SET_VIBE_API_PERMISSIONS=$VIBE_API_PERMISSIONS ENV_SET_VIBE_API_MODEL=$API_MODEL \
    env_file_update "$API_ENV"
  chown root:root "$API_ENV"
  chmod 0600 "$API_ENV"
  install -m 0644 "$source_dir/openai-proxy.py" "$API_LIB"
  for file in "$ACP_SOCKET" "$ACP_UNIT" "$API_UNIT"; do install -m 0644 "$source_dir/$file" "$UNIT_DIR/$file"; done
  systemctl daemon-reload
  systemctl enable "$ACP_SOCKET" "$API_UNIT" >/dev/null
  systemctl restart "$ACP_SOCKET" "$API_UNIT"
  wait_api ||
    fail "$API_UNIT did not answer /healthz and /v1/models on port $VIBE_API_PORT within ${HEALTH_TIMEOUT}s. Check: journalctl -u $API_UNIT -u 'vibe-acp@*'"
elif [[ -f $UNIT_DIR/$API_UNIT || -f $API_ENV ]]; then
  systemctl disable --now "$API_UNIT" "$ACP_SOCKET" >/dev/null 2>&1 || true
  for file in "$UNIT_DIR/$API_UNIT" "$UNIT_DIR/$ACP_SOCKET" "$UNIT_DIR/$ACP_UNIT" "$API_LIB" "$API_ENV"; do rm -f -- "${file:?}"; done
  systemctl daemon-reload
  note "The OpenAI-compatible chat endpoint is off ($API_UNIT removed; Open WebUI's connection to it no longer answers)."
fi
write_settings

trap - ERR
# The key now lives in the dispatcher's own file.
rm -f -- "${ROUTER_API_KEY_FILE:?}"
# Keep the release before the running one (for a manual switch back) and none older.
if [[ -n $prev_current && $prev_current != "$release_dir" ]]; then
  for dir in "$RELEASES"/*/; do
    dir=${dir%/}
    [[ ! -d $dir || $dir == "$prev_current" || $dir == "$release_dir" ]] || rm -rf -- "${dir:?}"
  done
fi
note "Mistral Vibe $want_version discovers via $ROUTER_URL and calls model servers directly with model osr/$VIBE_MODEL (context $(context_label))."
exact_version "$VIBE_VERSION" || note "Pin this release with VIBE_VERSION=$want_version."
note "In this CT: vibe (it runs as $VB_USER in $WORKSPACE)."
if [[ $VIBE_API == true ]]; then
  note "Chat endpoint: http://<CT IPv4>:$VIBE_API_PORT/v1, model $API_MODEL (bearer key in $API_KEY; tool permissions: $VIBE_API_PERMISSIONS)."
fi
[[ -z $HONCHO_URL ]] || note "Honcho memory: $honcho_mcp, workspace $honcho_workspace (MCP server honcho)."
