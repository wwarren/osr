#!/usr/bin/env bash
# Run inside the dedicated DeepSeek Harness LXC after provision-lxc.sh pushes
# the keys and this target's files. Installs or reconfigures DeepSeek; on an
# installed CT a failed run puts the previous release and configuration back.
set -Eeuo pipefail
umask 077

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
note() { printf '%s\n' "$*" >&2; }
usage() {
  cat <<'USAGE'
Usage: bash install-target.sh [--dry-run]
Install or reconfigure DeepSeek Harness as an unprivileged systemd service.
Keys: router-api-key (empty for a keyless OSR), with Honcho honcho-api-key,
  with Open Terminal open-terminal-key (this CT's client key), next to this
  script or already in /etc/deepseek-harness.
Environment: DSH_ROUTER_URL, DSH_BIND_IP, DSH_MODEL=auto (the default model;
  the Web UI also lists every other tool-capable OSR model, as OSR lists them
  on this run: rerun after OSR's models change),
  DSH_CONTEXT_WINDOW=auto (what DSH_MODEL's servers serve, from the router's
  inventory, read on every run; or a number of tokens), DSH_MAX_TOKENS=8192,
  DSH_SUBAGENT_MODEL=subagent (the model of sub-tasks: OSR sends each to the
  least busy capable server; inherit: the parent's model; or a model ID),
  DSH_PORT=3080,
  DSH_VERSION=0.3.0-rc.4 (an exact npm release, or latest),
  DSH_HONCHO_MCP_URL (Honcho memory through its MCP server; empty = off),
  DSH_OPEN_TERMINAL_URL (this agent's own Open Terminal workspace, the
  gateway as http://IP:port, as MCP tools; empty = off),
  DSH_API=false (true: an OpenAI-compatible chat endpoint, model
  "deepseek-harness", bearer key in api-key, for Open WebUI), DSH_API_PORT=3081,
  DSH_API_PERMISSIONS=allow (its answer to Harness's permission requests).
An unchanged rerun does nothing. A failed upgrade or reconfigure restores the
previous release, configuration and unit and restarts them.
USAGE
}

# The release this target was tested with (dsh --dump-config, a headless chat
# through the OSR provider and the Honcho MCP connection). DeepSeek is a
# developer preview with breaking changes; move the pin after testing.
DEFAULT_VERSION=0.3.0-rc.4

dry_run=0
while (( $# )); do
  case $1 in
    --dry-run) dry_run=1 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
  shift
done

ROUTER_URL=${DSH_ROUTER_URL:-}
BIND_IP=${DSH_BIND_IP:-}
MODEL=${DSH_MODEL:-auto}
CONTEXT_WINDOW=${DSH_CONTEXT_WINDOW:-auto}
MAX_TOKENS=${DSH_MAX_TOKENS:-8192}
SUBAGENT_MODEL=${DSH_SUBAGENT_MODEL:-subagent}
# "fast" is what the small tier was called before.
[[ $MODEL != fast ]] || MODEL=small
[[ $SUBAGENT_MODEL != fast ]] || SUBAGENT_MODEL=small
PORT=${DSH_PORT:-3080}
VERSION=${DSH_VERSION:-$DEFAULT_VERSION}
HONCHO_MCP_URL=${DSH_HONCHO_MCP_URL:-}
OPEN_TERMINAL_URL=${DSH_OPEN_TERMINAL_URL:-}
API=${DSH_API:-false}
API_PORT=${DSH_API_PORT:-3081}
API_PERMISSIONS=${DSH_API_PERMISSIONS:-allow}
ETC_DIR=${DSH_ETC_DIR:-/etc/deepseek-harness}
OPT_DIR=${DSH_OPT_DIR:-/opt/deepseek-harness}
STATE_DIR=${DSH_STATE_DIR:-/var/lib/deepseek-harness}
ROLLBACK_DIR=${DSH_ROLLBACK_DIR:-/var/lib/deepseek-harness-target/rollback}
UNIT_DIR=${DSH_UNIT_DIR:-/etc/systemd/system}
SERVICE_USER=${DSH_SERVICE_USER:-deepseek-harness}
SOURCE_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
DSH_HOME_DIR=$STATE_DIR/home
UNIT=$UNIT_DIR/deepseek-harness.service
PACKAGE=@deepseek-ai/dsh
# The OpenAI-compatible endpoint: its account, program and units, and the ACP
# server systemd starts per connection to its socket.
API_USER=${DSH_API_USER:-deepseek-harness-api}
API_LIB=${DSH_API_LIB:-/usr/local/lib/deepseek-harness-api.py}
API_UNIT=deepseek-harness-api.service
ACP_SOCKET=deepseek-harness-acp.socket
ACP_UNIT=deepseek-harness-acp@.service
API_ENV=$ETC_DIR/api.env
API_KEY_FILE=$ETC_DIR/api-key
ACP_PATCH=$ETC_DIR/acp.patch.yml
API_MODEL=deepseek-harness

[[ $ROUTER_URL =~ ^https?://[A-Za-z0-9][A-Za-z0-9._-]*(:[0-9]{1,5})?$ ]] || die 'DSH_ROUTER_URL must be an HTTP(S) origin.'
[[ $BIND_IP =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die 'DSH_BIND_IP must be the CT IPv4 address.'
[[ $CONTEXT_WINDOW == auto || $CONTEXT_WINDOW =~ ^[1-9][0-9]{0,7}$ ]] ||
  die 'DSH_CONTEXT_WINDOW must be auto or a positive integer.'
for value in "$MAX_TOKENS" "$PORT"; do
  [[ $value =~ ^[1-9][0-9]{0,7}$ ]] || die 'Context, max tokens and port must be positive integers.'
done
(( PORT <= 65535 )) && { [[ $CONTEXT_WINDOW == auto ]] || (( MAX_TOKENS < CONTEXT_WINDOW )); } ||
  die 'Invalid context, max tokens or port.'
[[ $VERSION =~ ^(latest|[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9.-]+)?)$ ]] || die 'DSH_VERSION must be latest or an exact npm version.'
[[ $MODEL =~ ^[A-Za-z0-9][A-Za-z0-9._:/+-]*$ ]] || die 'Invalid DSH_MODEL.'
if [[ -n $HONCHO_MCP_URL ]]; then
  [[ $HONCHO_MCP_URL =~ ^https?://[A-Za-z0-9][A-Za-z0-9._-]*(:[0-9]{1,5})?(/[A-Za-z0-9._~/-]*)?$ ]] ||
    die 'DSH_HONCHO_MCP_URL must be an HTTP(S) URL such as http://<honcho-ip>:3000/mcp.'
  [[ $CONTEXT_WINDOW == auto ]] || (( CONTEXT_WINDOW >= 32768 )) ||
    die 'Honcho memory adds about 40 tool definitions; it needs DSH_CONTEXT_WINDOW of 32768 or more.'
fi
[[ -z $OPEN_TERMINAL_URL || $OPEN_TERMINAL_URL =~ ^https?://[A-Za-z0-9][A-Za-z0-9._-]*:[0-9]{1,5}/?$ ]] ||
  die 'DSH_OPEN_TERMINAL_URL must be the Open Terminal gateway, such as http://<terminal-ip>:8000.'
OPEN_TERMINAL_URL=${OPEN_TERMINAL_URL%/}
[[ $API =~ ^(true|false)$ ]] || die 'DSH_API must be true or false.'
# While the endpoint is off its port is only recorded, so it may equal DSH_PORT.
[[ $API_PORT =~ ^[1-9][0-9]{0,4}$ ]] && (( API_PORT <= 65535 )) && [[ $API == false || $API_PORT != "$PORT" ]] ||
  die 'DSH_API_PORT must be a port other than DSH_PORT.'
[[ $API_PERMISSIONS =~ ^(allow|reject)$ ]] || die 'DSH_API_PERMISSIONS must be allow or reject.'
for path in "$ETC_DIR" "$OPT_DIR" "$STATE_DIR" "$ROLLBACK_DIR" "$UNIT_DIR" "$API_LIB"; do
  [[ $path == /* && $path != *..* ]] || die "Invalid path: $path"
done
for file in configure.mjs deepseek-harness.service openai-proxy.py "$API_UNIT" "$ACP_SOCKET" "$ACP_UNIT"; do
  [[ -r $SOURCE_DIR/$file ]] || die "Missing $file next to this script."
done

# Install helpers
# record_get FILE KEY: KEY's value in a KEY=VALUE record; the record is
# parsed, never sourced.
record_get() {
  [[ -r $1 ]] || return 1
  awk -v key="$2" 'index($0, key "=") == 1 { print substr($0, length(key) + 2); found=1; exit } END { exit !found }' "$1"
}
# settings_record VERSION ROUTER_KEY_SHA HONCHO_KEY_SHA FILES_SHA: what one
# completed run installed. Rerunning with the same record changes nothing.
settings_record() {
  printf 'DSH_VERSION=%s\nDSH_MODEL=%s\nDSH_CONTEXT_WINDOW=%s\nDSH_MAX_TOKENS=%s\nDSH_PORT=%s\n' \
    "$1" "$MODEL" "$CONTEXT_WINDOW" "$MAX_TOKENS" "$PORT"
  printf 'DSH_SUBAGENT_MODEL=%s\n' "$SUBAGENT_MODEL"
  printf 'DSH_ROUTER_URL=%s\nDSH_BIND_IP=%s\nDSH_HONCHO_MCP_URL=%s\n' "$ROUTER_URL" "$BIND_IP" "$HONCHO_MCP_URL"
  printf 'ROUTER_KEY_SHA256=%s\nHONCHO_KEY_SHA256=%s\nFILES_SHA256=%s\n' "$2" "$3" "$4"
  printf 'DSH_OPEN_TERMINAL_URL=%s\nOPEN_TERMINAL_KEY_SHA256=%s\n' "$OPEN_TERMINAL_URL" "${ot_key_sha:-none}"
  # auto: the window it resolved to, so a server that now serves another one
  # is a change.
  [[ $CONTEXT_WINDOW != auto ]] || printf 'DSH_SERVED_CONTEXT=%s\n' "${window:-unknown}"
  # The Web UI's model list, so a model OSR added or dropped is a change.
  printf 'DSH_MODELS_SHA256=%s\n' "${models_sha:-unknown}"
  printf 'DSH_API=%s\nDSH_API_PORT=%s\nDSH_API_PERMISSIONS=%s\nAPI_KEY_SHA256=%s\n' \
    "$API" "$API_PORT" "$API_PERMISSIONS" "${api_key_sha:-none}"
}
# release_version DIR: the dsh version installed in a release directory.
release_version() {
  [[ -f $1/node_modules/@deepseek-ai/dsh/package.json && -f $1/node_modules/@deepseek-ai/dsh/lib/bin.js ]] || return 1
  node -e 'process.stdout.write(JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")).version)' \
    "$1/node_modules/@deepseek-ai/dsh/package.json"
}
# current_release: the release the service runs (the current link to
# releases/<version>_<time>_<pid>), or the
# single-directory layout of the first version of this target.
current_release() {
  if [[ -L $OPT_DIR/current ]]; then readlink -f -- "$OPT_DIR/current"
  elif [[ -d $OPT_DIR/node_modules ]]; then printf '%s\n' "$OPT_DIR"
  else return 1; fi
}
# healthy: the unit is active and the Web UI answers normally. The unauthenticated
# root request returns 401; 200 is possible when a local session is accepted.
healthy() {
  local code
  systemctl is-active --quiet deepseek-harness.service || return 1
  code=$(curl --silent --max-time 2 --output /dev/null --write-out '%{http_code}' "http://$BIND_IP:$PORT/" 2>/dev/null) || true
  [[ $code == 200 || $code == 401 ]]
}
wait_healthy() {
  local attempt
  for (( attempt=0; attempt<45; attempt++ )); do
    healthy && return 0
    sleep 2
  done
  return 1
}
# api_healthy: the chat endpoint answers /healthz (it has reached Harness's
# ACP server) and lists its model to the bearer key, which stays out of argv.
api_healthy() {
  local code key
  [[ -s $API_KEY_FILE ]] || return 1
  code=$(curl --silent --max-time 10 --output /dev/null --write-out '%{http_code}' "http://$BIND_IP:$API_PORT/healthz" 2>/dev/null) || true
  [[ $code == 200 ]] || return 1
  key=$(tr -d '\r\n' < "$API_KEY_FILE")
  curl --silent --max-time 10 --header @<(printf 'Authorization: Bearer %s\n' "$key") \
    "http://$BIND_IP:$API_PORT/v1/models" 2>/dev/null | grep -q "\"id\": \"$API_MODEL\""
}
wait_api() {
  local attempt
  for (( attempt=0; attempt<45; attempt++ )); do
    api_healthy && return 0
    sleep 2
  done
  return 1
}
# api_state_ok: the endpoint is as this run wants it: running and healthy, or
# not running.
api_state_ok() {
  if [[ $API == true ]]; then
    systemctl is-active --quiet "$API_UNIT" && api_healthy
  else
    ! systemctl is-active --quiet "$API_UNIT"
  fi
}
node_ok() {
  # dsh 0.3 runs on 24.22.3; below 24.24.0 / 26.15.1 Node.js lacks the December
  # 2026 security fixes.
  command -v node >/dev/null 2>&1 &&
    node -e 'const [a,b,c]=process.versions.node.split(".").map(Number); process.exit(a>26 || a===26 && (b>15 || b===15 && c>=1) || a===24 && b>=24 ? 0 : 1)'
}
# nodesource_repo KEYRING LIST: NodeSource's signing key and apt source, both
# world-readable. This script runs under umask 077, and apt on Debian 13 checks
# signatures as its unprivileged _apt user (sqv): a root-only keyring makes
# "Permission denied" and an unsigned repository. Rewriting the files also
# repairs ones left root-only by an earlier run.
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
# nodesource_readable KEYRING LIST: make a keyring and source list left by an
# earlier run readable before apt runs at all. Otherwise the first apt-get
# update (for curl and gnupg) already fails on the root-only keyring, before
# nodesource_repo could rewrite it.
nodesource_readable() {
  local file
  for file in "$@"; do
    [[ ! -e $file || -n $(find "$file" -maxdepth 0 -perm -0444) ]] || chmod 0644 -- "$file"
  done
}
# End install helpers.

if (( dry_run )); then
  printf '+ install Node.js 24 and %s@%s in %s/releases\n' "$PACKAGE" "$VERSION" "$OPT_DIR"
  printf '+ validate %s against %s and write the OSR provider overlay\n' "$MODEL" "$ROUTER_URL"
  if [[ -n $HONCHO_MCP_URL ]]; then
    printf '+ connect Honcho memory at %s (its own workspace, peers user and deepseek-harness)\n' "$HONCHO_MCP_URL"
  else
    printf '+ no Honcho memory\n'
  fi
  if [[ -n $OPEN_TERMINAL_URL ]]; then
    printf '+ connect this agent'\''s Open Terminal workspace at %s/mcp (MCP initialize with this CT'\''s key)\n' "$OPEN_TERMINAL_URL"
  fi
  printf '+ install and start deepseek-harness.service on %s:%s; roll back on failure\n' "$BIND_IP" "$PORT"
  if [[ $API == true ]]; then
    printf '+ OpenAI-compatible endpoint: %s and %s (account %s) on %s:%s, model %s, permissions %s; %s starts Harness'\''s ACP server per connection\n' \
      "$API_UNIT" "$API_LIB" "$API_USER" "$BIND_IP" "$API_PORT" "$API_MODEL" "$API_PERMISSIONS" "$ACP_SOCKET"
  else
    printf '+ no OpenAI-compatible endpoint (%s is removed if present; its key is kept)\n' "$API_UNIT"
  fi
  exit 0
fi

[[ $(id -u) == 0 ]] || die 'Run as root inside the DeepSeek CT.'
install -d -m 0750 "$ETC_DIR"
exec {lock_fd}> "$ETC_DIR/.install.lock"
flock -n "$lock_fd" || die 'Another install-target.sh run holds the lock.'
# The pushed copies are one-shot inputs: gone after this run, whatever happens,
# also when the snapshot check below refuses it. Set after the lock, so a run
# refused by the lock cannot remove keys a running install is about to read.
trap 'rm -f -- "$SOURCE_DIR/router-api-key" "$SOURCE_DIR/honcho-api-key" "$SOURCE_DIR/open-terminal-key"' EXIT
# A signal (Ctrl-C, a closed SSH session, kill) must reach the EXIT trap as a
# failure so it rolls back: after a signal bash runs it with $? = 0. After a
# hangup the output goes to OSR_INTERRUPT_LOG, so writes to the closed
# terminal cannot fail the rollback.
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exec >>"${OSR_INTERRUPT_LOG:-/var/log/osr-install-interrupted.log}" 2>&1 || exec >/dev/null 2>&1; exit 129' HUP
# A failed rollback snapshot takes precedence over the unchanged shortcut.
# Even a service that became healthy later must not hide manual recovery work.
[[ ! -e $ROLLBACK_DIR ]] ||
  die "A snapshot from a failed rollback is kept in $ROLLBACK_DIR; see targets/deepseek-harness/README.md before rerunning."

# Keys: a fresh copy pushed next to this script wins; otherwise the one this
# target installed before (a reconfigure that did not fetch it again).
key_source() {
  if [[ -f $SOURCE_DIR/$1 ]]; then printf '%s\n' "$SOURCE_DIR/$1"
  elif [[ -f $ETC_DIR/$1 ]]; then printf '%s\n' "$ETC_DIR/$1"
  else return 1; fi
}
router_key_file=$(key_source router-api-key) || die 'Missing router-api-key (an empty file means a keyless OSR).'
router_key=$(tr -d '\r\n' < "$router_key_file")
[[ -z $router_key || $router_key =~ ^[A-Za-z0-9._~+/=-]+$ ]] || die 'Router key has unsupported characters.'
service_router_key=${router_key:-osr-keyless-placeholder}
# resolve_window: DSH_CONTEXT_WINDOW, or with auto what DSH_MODEL's servers
# serve, asked of the router's inventory (configure.mjs --print-context).
resolve_window() {
  if [[ $CONTEXT_WINDOW != auto ]]; then echo "$CONTEXT_WINDOW"; return 0; fi
  OSR_API_KEY="$service_router_key" node "$SOURCE_DIR/configure.mjs" --router-url "$ROUTER_URL" \
    --model "$MODEL" --context-window auto --print-context
}
# model_list WINDOW: the overlay's model list (configure.mjs --print-models),
# DSH_MODEL first with WINDOW.
model_list() {
  local args=(--router-url "$ROUTER_URL" --model "$MODEL" --context-window "$1" --max-tokens "$MAX_TOKENS")
  [[ -z $HONCHO_MCP_URL ]] || args+=(--honcho-mcp-url "$HONCHO_MCP_URL")
  OSR_API_KEY="$service_router_key" node "$SOURCE_DIR/configure.mjs" "${args[@]}" --print-models
}
# models_sha_of TEXT: the hash recorded for a model list.
models_sha_of() { printf '%s\n' "$1" | sha256sum | cut -d' ' -f1; }
# overlay_models FILE: the model list an overlay holds, as model_list prints it.
overlay_models() {
  awk '/^- id: agent-default-model$/ { exit } listing { print } /^        models:$/ { listing = 1 }' "$1"
}
honcho_key='' honcho_key_file=''
if [[ -n $HONCHO_MCP_URL ]]; then
  honcho_key_file=$(key_source honcho-api-key) || die 'DSH_HONCHO_MCP_URL needs honcho-api-key.'
  honcho_key=$(tr -d '\r\n' < "$honcho_key_file")
  [[ $honcho_key =~ ^[A-Za-z0-9._~+/=-]+$ ]] || die 'The Honcho key is empty or has unsupported characters.'
fi
ot_key=''
if [[ -n $OPEN_TERMINAL_URL ]]; then
  ot_key_file=$(key_source open-terminal-key) || die 'DSH_OPEN_TERMINAL_URL needs open-terminal-key (provision-lxc.sh pushes it).'
  ot_key=$(tr -d '\r\n\t ' < "$ot_key_file")
  [[ $ot_key =~ ^[A-Za-z0-9._~+/=-]{16,512}$ ]] || die 'The Open Terminal key is empty or has unsupported characters.'
fi
key_sha() { if [[ -n $1 ]]; then printf '%s' "$1" | sha256sum | cut -d' ' -f1; else echo none; fi; }
router_key_sha=$(key_sha "$router_key")
honcho_key_sha=$(key_sha "$honcho_key")
ot_key_sha=$(key_sha "$ot_key")
files_sha=$(cd "$SOURCE_DIR" && cat configure.mjs deepseek-harness.service openai-proxy.py "$API_UNIT" "$ACP_SOCKET" "$ACP_UNIT" |
  sha256sum | cut -d' ' -f1)
# The endpoint's key is made once, in the CT; a missing or replaced one is a change.
api_key_sha=none
if [[ $API == true ]]; then
  api_key_sha=missing
  [[ ! -s $API_KEY_FILE ]] || api_key_sha=$(key_sha "$(tr -d '\r\n' < "$API_KEY_FILE")")
fi

# With auto the window is read now, so a changed one is not "nothing to do".
window=$CONTEXT_WINDOW
if [[ $CONTEXT_WINDOW == auto ]]; then
  window=unknown
  if node_ok; then window=$(resolve_window 2>/dev/null) || window=unknown; fi
fi
# The model list too, so a changed one is not "nothing to do" either.
models_sha=unknown
if [[ $window != unknown ]] && node_ok && listed=$(model_list "$window" 2>/dev/null); then
  models_sha=$(models_sha_of "$listed")
fi
previous_record=''
[[ ! -r $ETC_DIR/settings ]] || previous_record=$(< "$ETC_DIR/settings")
previous_release=$(current_release 2>/dev/null || true)
previous_version=''
[[ -z $previous_release ]] || previous_version=$(release_version "$previous_release" 2>/dev/null || true)
installed=false
[[ ! -f $UNIT ]] || installed=true

# unchanged VERSION: true (and says so) when a completed run installed this
# exact record and the service is healthy, so there is nothing to do.
node_replaced=false
unchanged() {
  # The service must be restarted on another Node, so that is never "nothing to do".
  if $node_replaced || ! node_ok; then return 1; fi
  [[ -n $previous_record && $previous_version == "$1" ]] || return 1
  [[ $(settings_record "$1" "$router_key_sha" "$honcho_key_sha" "$files_sha") == "$previous_record" ]] || return 1
  healthy && api_state_ok || return 1
  note "DeepSeek Harness $1 is installed with these settings and running: nothing to do."
}
if [[ $VERSION != latest ]] && unchanged "$VERSION"; then exit 0; fi

export DEBIAN_FRONTEND=noninteractive
# Overridable for the tests only.
nodesource_key=${DSH_NODESOURCE_KEYRING:-/usr/share/keyrings/nodesource.gpg}
nodesource_list=${DSH_NODESOURCE_LIST:-/etc/apt/sources.list.d/nodesource.list}
nodesource_readable "$nodesource_key" "$nodesource_list"
if ! node_ok || ! command -v curl >/dev/null 2>&1; then
  apt-get update
  apt-get install -y --no-install-recommends ca-certificates curl gnupg
fi
if ! node_ok; then
  node_replaced=true
  note 'Installing Node.js 24 from the NodeSource signed apt repository.'
  nodesource_repo "$nodesource_key" "$nodesource_list"
  apt-get update
  apt-get install -y --no-install-recommends nodejs
fi
node_ok || die 'DeepSeek Harness requires Node.js 24.24.0 (or 26.15.1) or newer.'
command -v npm >/dev/null || die 'npm was not installed with Node.js.'
if [[ $API == true ]] && ! command -v python3 >/dev/null 2>&1; then
  apt-get update
  apt-get install -y --no-install-recommends python3
fi

id "$SERVICE_USER" >/dev/null 2>&1 ||
  useradd --system --create-home --home-dir "$STATE_DIR" --shell /bin/bash "$SERVICE_USER"
install -d -m 0750 -o "$SERVICE_USER" -g "$SERVICE_USER" "$STATE_DIR" "$DSH_HOME_DIR" "$STATE_DIR/workspace" "$STATE_DIR/npm-cache"
if [[ $API == true ]] && ! id "$API_USER" >/dev/null 2>&1; then
  useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin "$API_USER"
fi
install -d -m 0755 "$OPT_DIR" "$OPT_DIR/releases"
install -d -m 0700 "$(dirname -- "$ROLLBACK_DIR")"
chown "root:$SERVICE_USER" "$ETC_DIR"
as_service() {
  ( cd -- "$STATE_DIR/workspace" && runuser -u "$SERVICE_USER" -- env HOME="$STATE_DIR" \
      DSH_HOME="$DSH_HOME_DIR" npm_config_cache="$STATE_DIR/npm-cache" "$@" )
}

if [[ $VERSION == latest ]]; then
  resolved=$(as_service npm view "$PACKAGE@latest" version 2>/dev/null | tail -n1) ||
    die "npm could not resolve $PACKAGE@latest. DeepSeek Harness was not stopped or changed."
  [[ $resolved =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9.-]+)?$ ]] ||
    die "npm returned an unexpected version for $PACKAGE@latest: $resolved"
  note "$PACKAGE@latest is $resolved."
  if unchanged "$resolved"; then exit 0; fi
else
  resolved=$VERSION
fi

# --- the new release, built beside the running one -----------------------
new_release=''
if [[ $previous_version == "$resolved" && $previous_release == "$OPT_DIR/releases/"* ]]; then
  release=$previous_release
  note "Keeping the installed $PACKAGE@$resolved."
else
  release=$OPT_DIR/releases/${resolved}_$(date +%Y%m%d%H%M%S)_$$
  new_release=$release
  install -d -m 0755 -o "$SERVICE_USER" -g "$SERVICE_USER" "$release"
  note "Installing $PACKAGE@$resolved as $SERVICE_USER."
  # npm inherits this script's umask 077: without 022 the release would be
  # owner-only, and unreadable by the service once it is handed to root below.
  if ! (umask 022; as_service npm install --prefix "$release" --no-audit --no-fund --save-exact "$PACKAGE@$resolved") ||
     [[ $(release_version "$release" 2>/dev/null || true) != "$resolved" ]]; then
    rm -rf -- "$release"
    die "npm could not install $PACKAGE@$resolved. DeepSeek Harness was not stopped or changed."
  fi
  # The agent runs as the service user; it must not be able to edit its code.
  chown -R root:root "$release"
fi
# It must read it, as "other" (the release belongs to root). Also repairs a
# reused release installed owner-only by an earlier run.
chmod -R a+rX,go-w -- "$release"

# --- snapshot, then change -------------------------------------------------
# Everything below is put back on failure when a previous install exists.
snapshot_files=("$ETC_DIR/osr.patch.yml" "$ETC_DIR/service.env" "$ETC_DIR/settings"
  "$ETC_DIR/router-api-key" "$ETC_DIR/honcho-api-key" "$UNIT" "$DSH_HOME_DIR/AGENTS.md"
  "$ETC_DIR/open-terminal-key" "$ACP_PATCH" "$API_ENV" "$API_KEY_FILE" "$API_LIB"
  "$UNIT_DIR/$API_UNIT" "$UNIT_DIR/$ACP_SOCKET" "$UNIT_DIR/$ACP_UNIT")
# Whether the endpoint ran before this run: a rollback puts it back that way.
api_was_active=false
if systemctl is-active --quiet "$API_UNIT" 2>/dev/null; then api_was_active=true; fi
take_snapshot() {
  local file i=0
  install -d -m 0700 "$ROLLBACK_DIR"
  for file in "${snapshot_files[@]}"; do
    if [[ -e $file ]]; then cp -a -- "$file" "$ROLLBACK_DIR/file.$i"; else : > "$ROLLBACK_DIR/absent.$i"; fi
    i=$((i + 1))
  done
  if [[ -d $DSH_HOME_DIR/profiles ]]; then tar -C "$DSH_HOME_DIR" -cf "$ROLLBACK_DIR/profiles.tar" profiles; fi
  printf '%s\n' "$previous_release" > "$ROLLBACK_DIR/release"
}
restore_snapshot() {
  local file i=0
  for file in "${snapshot_files[@]}"; do
    if [[ -e $ROLLBACK_DIR/file.$i ]]; then cp -a -- "$ROLLBACK_DIR/file.$i" "$file" || return 1
    else rm -f -- "$file" || return 1; fi
    i=$((i + 1))
  done
  if [[ -f $ROLLBACK_DIR/profiles.tar ]]; then
    rm -rf -- "$DSH_HOME_DIR/profiles" && tar -C "$DSH_HOME_DIR" -xpf "$ROLLBACK_DIR/profiles.tar" || return 1
  fi
  if [[ $previous_release == "$OPT_DIR/releases/"* ]]; then
    ln -sfn -- "$previous_release" "$OPT_DIR/current" || return 1
  else
    rm -f -- "$OPT_DIR/current" || return 1
  fi
  systemctl daemon-reload
}
clear_snapshot() { rm -rf -- "$ROLLBACK_DIR"; }
# api_quiesce: before a rollback puts the files back, stop and disable the
# endpoint while its units still exist (a unit file removed first would leave
# its enablement links behind). api_restore: once Harness runs again, start
# the endpoint again if it ran before this run.
api_quiesce() {
  systemctl disable --now "$API_UNIT" "$ACP_SOCKET" >/dev/null 2>&1 || true
  systemctl stop 'deepseek-harness-acp@*.service' >/dev/null 2>&1 || true
}
api_restore() {
  $api_was_active && [[ -f $UNIT_DIR/$API_UNIT ]] || return 0
  systemctl enable "$ACP_SOCKET" "$API_UNIT" >/dev/null 2>&1 &&
    systemctl restart "$ACP_SOCKET" "$API_UNIT" && wait_api && return 0
  note "The chat endpoint did not come back; check: journalctl -u $API_UNIT"
  return 1
}

phase=prepare restarted=false
on_exit() {
  local status=$1
  trap - EXIT
  trap '' INT TERM HUP  # the rollback below must finish
  rm -f -- "$SOURCE_DIR/router-api-key" "$SOURCE_DIR/honcho-api-key" "$SOURCE_DIR/open-terminal-key"
  if (( status == 0 )); then return 0; fi
  # A failed upgrade goes back to the previous release; a failed first
  # install keeps its release for inspection (a rerun reuses it).
  [[ -z $new_release || $installed == false || $phase == finished ]] || rm -rf -- "$new_release"
  # The endpoint is only changed after Harness restarted.
  if [[ $phase == restart && $installed == true ]]; then api_quiesce; fi
  if [[ $phase == finished ]]; then
    note 'DeepSeek Harness is installed and running; only removing old releases failed.'
  elif [[ $phase == prepare ]]; then
    note 'DeepSeek Harness was not stopped or changed.'
  elif [[ $installed == false ]]; then
    note 'The first install failed; the CT keeps its files for inspection. Rerun with --reconfigure after fixing the cause.'
    clear_snapshot
  elif ! restore_snapshot; then
    note "Restoring the previous configuration failed; the snapshot is kept in $ROLLBACK_DIR."
  elif [[ $restarted == false ]]; then
    note 'The previous configuration is back. DeepSeek Harness was not stopped or changed.'
    clear_snapshot
  else
    note "Rolling back to ${previous_version:-the previous release}."
    if systemctl restart deepseek-harness.service && wait_healthy; then
      note "DeepSeek Harness ${previous_version:-(previous release)} is running again."
      api_restore || true
      clear_snapshot
    else
      journalctl -u deepseek-harness.service -n 40 --no-pager >&2 || true
      note "Rollback to ${previous_version:-the previous release} failed too: it did not become healthy either. The snapshot is kept in $ROLLBACK_DIR."
    fi
  fi
  exit "$status"
}
trap 'on_exit $?' EXIT

if $installed; then take_snapshot; fi
phase=configure
for name in router-api-key honcho-api-key open-terminal-key; do
  if [[ -f $SOURCE_DIR/$name ]]; then install -m 0600 "$SOURCE_DIR/$name" "$ETC_DIR/$name"; fi
done
[[ -n $HONCHO_MCP_URL ]] || rm -f -- "$ETC_DIR/honcho-api-key"
[[ -n $OPEN_TERMINAL_URL ]] || rm -f -- "$ETC_DIR/open-terminal-key"

if [[ $CONTEXT_WINDOW == auto ]]; then
  window=$(resolve_window) || die "Could not read the context $MODEL is served with from the router's inventory (above)."
  [[ $window =~ ^[1-9][0-9]{0,7}$ ]] || die "The router's inventory gave no usable context window for $MODEL."
  (( MAX_TOKENS < window )) ||
    die "$MODEL may be served with only $window tokens of context, not more than DSH_MAX_TOKENS ($MAX_TOKENS). Lower DSH_MAX_TOKENS, choose another DSH_MODEL, or set DSH_CONTEXT_WINDOW."
  [[ -z $HONCHO_MCP_URL ]] || (( window >= 32768 )) ||
    die "$MODEL may be served with only $window tokens of context; Honcho memory adds about 40 tool definitions and needs 32768 or more. Choose another DSH_MODEL, or set DSH_CONTEXT_WINDOW."
  note "Context window: $window tokens, what $MODEL is served with."
fi
overlay_tmp=$(mktemp "$ETC_DIR/osr.patch.yml.XXXXXX")
configure_args=(--router-url "$ROUTER_URL" --model "$MODEL" --context-window "$window"
  --subagent-model "$SUBAGENT_MODEL" --max-tokens "$MAX_TOKENS" --output "$overlay_tmp" --force --instructions "$DSH_HOME_DIR/AGENTS.md")
[[ -z $HONCHO_MCP_URL ]] || configure_args+=(--honcho-mcp-url "$HONCHO_MCP_URL")
[[ -z $OPEN_TERMINAL_URL ]] || configure_args+=(--open-terminal-url "$OPEN_TERMINAL_URL")
if ! OSR_API_KEY="$service_router_key" HONCHO_API_KEY="$honcho_key" OSR_OPEN_TERMINAL_KEY="$ot_key" \
    node "$SOURCE_DIR/configure.mjs" "${configure_args[@]}"; then
  rm -f -- "$overlay_tmp"
  die 'The OSR, Honcho or Open Terminal check failed (above).'
fi
models_sha=$(models_sha_of "$(overlay_models "$overlay_tmp")")
[[ ! -f $DSH_HOME_DIR/AGENTS.md ]] || { chown "$SERVICE_USER:$SERVICE_USER" "$DSH_HOME_DIR/AGENTS.md"; chmod 0640 "$DSH_HOME_DIR/AGENTS.md"; }
# The RAG, Memora, Mem0 and Agentic Memora MCP servers that their connect-agent.sh
# added on the host, and their keys below, outlast a reinstall.
if [[ -f $ETC_DIR/osr.patch.yml ]]; then
  sed -n '/^# BEGIN OSR RAG MCP$/,/^# END OSR RAG MCP$/p; /^# BEGIN OSR MEMORA MCP$/,/^# END OSR MEMORA MCP$/p; /^# BEGIN OSR MEM0 MCP$/,/^# END OSR MEM0 MCP$/p; /^# BEGIN OSR AGENTIC MEMORA MCP$/,/^# END OSR AGENTIC MEMORA MCP$/p' \
    "$ETC_DIR/osr.patch.yml" >> "$overlay_tmp"
fi
install -m 0640 -g "$SERVICE_USER" "$overlay_tmp" "$ETC_DIR/osr.patch.yml"
rm -f -- "$overlay_tmp"
# The ACP server (the endpoint's) gives every session the OSR model; it reads
# the same overlay first. MODEL was checked above, so it is safe in quotes.
if [[ $API == true ]]; then
  acp_tmp=$(mktemp "$ETC_DIR/acp.patch.yml.XXXXXX")
  printf '%s\n' '# Generated for DeepSeek Harness by OSR: ACP sessions (the OpenAI-compatible' \
    '# endpoint) use the OSR provider and model. No API key is stored here.' \
    '- id: acp' '  config:' '    provider: osr' "    model: \"$MODEL\"" > "$acp_tmp"
  # Sub-tasks: the acp profile takes their model from the delegation tool. A
  # patch replaces the entry's whole config, so provider and toolName are the
  # profile's own, repeated.
  subagent_route=$(awk '/^- id: / { entry = $3 } entry == "subagent-model-selection-settings" && $1 == "model:" { print $2 }' \
    "$ETC_DIR/osr.patch.yml")
  [[ -z $subagent_route ]] ||
    printf '%s\n' '- id: tool-subagent' '  config:' '    provider: spawn' '    toolName: subagent' \
      '    agentOptions:' '      provider: osr' "      model: $subagent_route" >> "$acp_tmp"
  install -m 0640 -g "$SERVICE_USER" "$acp_tmp" "$ACP_PATCH"
  rm -f -- "$acp_tmp"
else
  rm -f -- "$ACP_PATCH"
fi

# systemd reads this root-only file and sets the keys in the unprivileged
# process environment. They never reach argv, the unit or the patch.
rag_key='' memora_key='' mem0_key='' agentic_memora_key=''
[[ ! -f $ETC_DIR/service.env ]] || rag_key=$(sed -n 's/^OSR_RAG_KEY=//p' "$ETC_DIR/service.env" | tail -n 1)
[[ ! -f $ETC_DIR/service.env ]] || memora_key=$(sed -n 's/^OSR_MEMORA_KEY=//p' "$ETC_DIR/service.env" | tail -n 1)
[[ ! -f $ETC_DIR/service.env ]] || mem0_key=$(sed -n 's/^OSR_MEM0_KEY=//p' "$ETC_DIR/service.env" | tail -n 1)
[[ ! -f $ETC_DIR/service.env ]] || agentic_memora_key=$(sed -n 's/^OSR_AGENTIC_MEMORA_KEY=//p' "$ETC_DIR/service.env" | tail -n 1)
service_env=$(mktemp "$ETC_DIR/service.env.XXXXXX")
{
  printf 'OSR_API_KEY=%s\n' "$service_router_key"
  [[ -z $honcho_key ]] || printf 'HONCHO_API_KEY=%s\n' "$honcho_key"
  [[ -z $ot_key ]] || printf 'OSR_OPEN_TERMINAL_KEY=%s\n' "$ot_key"
  [[ -z $rag_key ]] || printf 'OSR_RAG_KEY=%s\n' "$rag_key"
  [[ -z $memora_key ]] || printf 'OSR_MEMORA_KEY=%s\n' "$memora_key"
  [[ -z $mem0_key ]] || printf 'OSR_MEM0_KEY=%s\n' "$mem0_key"
  [[ -z $agentic_memora_key ]] || printf 'OSR_AGENTIC_MEMORA_KEY=%s\n' "$agentic_memora_key"
  printf 'DSH_HOME=%s\nDSH_BIND_IP=%s\nDSH_PORT=%s\n' "$DSH_HOME_DIR" "$BIND_IP" "$PORT"
} > "$service_env"
chmod 0600 "$service_env"
mv -f -- "$service_env" "$ETC_DIR/service.env"

# A configuration dump with the new release validates DeepSeek's patch syntax
# without a model request. Keep the dump private: it shows the composition.
dump=$(mktemp)
profiles=("--profile web --patch $ETC_DIR/osr.patch.yml")
[[ $API != true ]] || profiles+=("--profile acp --patch $ETC_DIR/osr.patch.yml --patch $ACP_PATCH")
for profile in "${profiles[@]}"; do
  read -r -a args <<< "$profile"
  if ! as_service node "$release/node_modules/@deepseek-ai/dsh/lib/bin.js" \
      "${args[@]}" --dump-config > "$dump" 2>&1; then
    tail -n 40 "$dump" >&2
    rm -f -- "$dump"
    die "DeepSeek rejected the generated patch (${args[1]} profile)."
  fi
done
rm -f -- "$dump"

install -m 0644 "$SOURCE_DIR/deepseek-harness.service" "$UNIT"
ln -sfn -- "$release" "$OPT_DIR/current"
systemctl daemon-reload
systemctl enable deepseek-harness.service
phase=restart restarted=true
systemctl restart deepseek-harness.service
if ! wait_healthy; then
  journalctl -u deepseek-harness.service -n 60 --no-pager >&2 || true
  die "DeepSeek Harness $resolved did not become healthy within 90 seconds."
fi

# The OpenAI-compatible endpoint for Open WebUI: its own account gets its bearer
# key only through a root-only environment file systemd reads. The key is made
# once and kept, also while the endpoint is off, so Open WebUI's connection
# stays valid. Running ACP servers belong to the previous release or
# configuration: restarting the endpoint closes its connection, and a new one
# starts a new server.
if [[ $API == true ]]; then
  if [[ ! -s $API_KEY_FILE ]]; then
    od -An -N32 -tx1 /dev/urandom | tr -d ' \n' > "$API_KEY_FILE.new"
    chmod 0600 "$API_KEY_FILE.new"
    mv -f -- "$API_KEY_FILE.new" "$API_KEY_FILE"
  fi
  api_key_sha=$(key_sha "$(tr -d '\r\n' < "$API_KEY_FILE")")
  api_env=$(mktemp "$ETC_DIR/api.env.XXXXXX")
  printf 'DSH_API_KEY=%s\nDSH_API_BIND=%s\nDSH_API_PORT=%s\nDSH_API_PERMISSIONS=%s\nDSH_API_MODEL=%s\n' \
    "$(tr -d '\r\n' < "$API_KEY_FILE")" "$BIND_IP" "$API_PORT" "$API_PERMISSIONS" "$API_MODEL" > "$api_env"
  chmod 0600 "$api_env"
  mv -f -- "$api_env" "$API_ENV"
  install -d -m 0755 "$(dirname -- "$API_LIB")"
  install -m 0644 "$SOURCE_DIR/openai-proxy.py" "$API_LIB"
  for file in "$API_UNIT" "$ACP_SOCKET" "$ACP_UNIT"; do
    install -m 0644 "$SOURCE_DIR/$file" "$UNIT_DIR/$file"
  done
  systemctl daemon-reload
  systemctl enable "$ACP_SOCKET" "$API_UNIT" >/dev/null
  systemctl stop "$API_UNIT" 'deepseek-harness-acp@*.service' >/dev/null 2>&1 || true
  systemctl restart "$ACP_SOCKET" "$API_UNIT"
  if ! wait_api; then
    journalctl -u "$API_UNIT" -u 'deepseek-harness-acp@*' -n 60 --no-pager >&2 || true
    die "$API_UNIT did not answer /healthz and /v1/models on $BIND_IP:$API_PORT within 90 seconds."
  fi
elif [[ -f $UNIT_DIR/$API_UNIT || -f $API_ENV ]]; then
  systemctl disable --now "$API_UNIT" "$ACP_SOCKET" >/dev/null 2>&1 || true
  systemctl stop 'deepseek-harness-acp@*.service' >/dev/null 2>&1 || true
  rm -f -- "$UNIT_DIR/$API_UNIT" "$UNIT_DIR/$ACP_SOCKET" "$UNIT_DIR/$ACP_UNIT" "$API_LIB" "$API_ENV"
  systemctl daemon-reload
  note "The OpenAI-compatible chat endpoint is off ($API_UNIT removed; Open WebUI's connection to it no longer answers)."
fi

settings_record "$resolved" "$router_key_sha" "$honcho_key_sha" "$files_sha" > "$ETC_DIR/settings.new"
chmod 0640 "$ETC_DIR/settings.new"
mv -f -- "$ETC_DIR/settings.new" "$ETC_DIR/settings"
phase=finished
clear_snapshot
# Only the running release stays; the first layout of this target is removed.
for old in "$OPT_DIR"/releases/*; do
  [[ $old == "$release" || ! -d $old ]] || rm -rf -- "$old"
done
if [[ -d $OPT_DIR/node_modules ]]; then
  rm -rf -- "$OPT_DIR/node_modules" "$OPT_DIR/package.json" "$OPT_DIR/package-lock.json"
fi
note "DeepSeek Harness $resolved is serving on http://$BIND_IP:$PORT/ (open the tokenized URL from its journal)."
if [[ -n $HONCHO_MCP_URL ]]; then note "Honcho memory: $HONCHO_MCP_URL (its own workspace, peer user)."; fi
if [[ -n $OPEN_TERMINAL_URL ]]; then note "Open Terminal workspace: $OPEN_TERMINAL_URL (tools mcp__open_terminal__*)."; fi
if [[ $API == true ]]; then
  note "Chat endpoint: http://$BIND_IP:$API_PORT/v1, model $API_MODEL (bearer key in $API_KEY_FILE; tool permissions: $API_PERMISSIONS)."
fi
