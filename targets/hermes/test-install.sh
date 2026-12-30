#!/usr/bin/env bash
# Exercise install-target.sh: its helpers and dry runs, then whole runs against
# a temporary tree with stubbed apt, runuser, systemctl, the upstream installer
# and a fake router and Hermes API (curl). Nothing is downloaded, installed or
# started. End-to-end cases need root (like the other targets' install tests).
set -Eeuo pipefail
exec </dev/null
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
script=$here/install-target.sh
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
passed=0
pass() { passed=$((passed + 1)); printf 'PASS %s\n' "$1"; }

tmp_root=$(mktemp -d "${TMPDIR:-/tmp}/hermes-test.XXXXXX")
cleanup() {
  [[ $tmp_root == "${TMPDIR:-/tmp}"/hermes-test.* ]] || return
  rm -rf -- "$tmp_root"
}
trap cleanup EXIT

# --- syntax, dry runs and validation --------------------------------------------
bash -n "$script" || fail 'shell syntax'
out=$(ROUTER_URL=http://192.168.11.80:8000 bash "$script" --dry-run) || fail 'dry run'
[[ $out == *'provider=custom'* && $out == *'model=auto'* && $out == *'--non-interactive'* ]] ||
  fail "dry run omitted the installer or router configuration: $out"
[[ $out == *'api_key=<local placeholder>'* && $out == *'with the router API key'* ]] || fail 'dry run omitted credential separation'
[[ $out == *'--channel stable'* && $out == *'offering a tool'* ]] || fail 'dry run omitted the channel or chat probe'
[[ $out == *'no API server'* ]] || fail 'dry run without HERMES_API_SERVER'
out=$(ROUTER_URL=http://r:8000 HERMES_API_SERVER=true HERMES_COMMIT="$(printf 'a%.0s' {1..40})" \
  bash "$script" --dry-run) || fail 'dry run with the API server'
[[ $out == *'API server on 0.0.0.0:8642 as model hermes-agent'* && $out == *'--commit aaaa'* ]] ||
  fail "dry run omitted the API server or pin: $out"
[[ $out == *'build the Webapp bundle, set webapp.enabled/host 0.0.0.0/port 9119, serve it from hermes-gateway.service'* &&
   $out == *'older Hermes: enable hermes-dashboard.service on 0.0.0.0:9119'* ]] || fail "dry run omitted the web UI: $out"
out=$(ROUTER_URL=http://r:8000 HERMES_DASHBOARD=false bash "$script" --dry-run) || fail 'dry run without the web UI'
[[ $out == *'no web UI: set webapp.enabled false'* ]] || fail "dry run without the web UI: $out"
pass 'dry runs plan the official installer, the router key, the chat probe and the API server'

refused() { if env "$@" bash "$script" --dry-run >/dev/null 2>&1; then fail "accepted: $*"; fi; }
refused ROUTER_URL=http://bad-host:8000/v1
msg=$(env -u ROUTER_URL bash "$script" --dry-run 2>&1 || true)
[[ $msg == *'ROUTER_URL is unset'* && $msg == *'provision-lxc.sh --reconfigure'* ]] || fail "missing router URL gives no recovery path: $msg"
refused ROUTER_URL=http://router:8000 HERMES_MODEL='bad model'
refused ROUTER_URL=http://router:8000 HERMES_CONTEXT_LENGTH=32768
refused ROUTER_URL=http://router:8000 HERMES_CONTEXT_LENGTH=63999
refused ROUTER_URL=http://router:8000 HERMES_COMMIT=abc123
refused ROUTER_URL=http://router:8000 HERMES_INSTALLER_SHA256=xyz
refused ROUTER_URL=http://router:8000 HERMES_CHANNEL=nightly
refused ROUTER_URL=http://router:8000 HERMES_API_PORT=8645
refused ROUTER_URL=http://router:8000 HERMES_API_SERVER=yes
refused ROUTER_URL=http://router:8000 HERMES_DASHBOARD=yes
msg=$(ROUTER_URL=http://router:8000 HERMES_CONTEXT_LENGTH=8192 bash "$script" --dry-run 2>&1 || true)
[[ $msg == *'at least 64000'* ]] || fail "context refusal does not explain the minimum: $msg"
ROUTER_URL=http://router:8000 HERMES_CONTEXT_LENGTH=64000 bash "$script" --dry-run >/dev/null || fail '64000 refused'
refused ROUTER_URL=http://router:8000 HERMES_CONTEXT_LENGTH=Auto
msg=$(ROUTER_URL=http://router:8000 bash "$script" --dry-run 2>&1) || fail "auto (the default) refused: $msg"
[[ $msg == *"context_length=auto, each model's served window"* ]] || fail "dry run does not show auto: $msg"
pass 'invalid endpoint, model, context below 64K, pins, channel and reserved ports are refused'

# --- helpers in isolation ----------------------------------------------------------
# shellcheck disable=SC1090
source <(awk '/^# Install helpers/{c=1;next} /^# End install helpers\./{c=0} c' "$script")
for helper in settings_record env_file_update env_file_get models_has chat_probe_body error_message \
  dashboard_server_for gateway_needed webapp_serving; do
  declare -F "$helper" >/dev/null || fail "helper extraction failed: $helper"
done
declare -F dashboard_auth_hash >/dev/null || fail 'dashboard auth hash helper missing'
envf=$tmp_root/helper.env
printf '# keep me\nOPENAI_API_KEY=no-key\nOTHER=1\nAPI_SERVER_PORT=1\nAPI_SERVER_PORT=2\n' > "$envf"
ENV_SET_API_SERVER_PORT=8642 ENV_SET_NEW='a=b c' ENV_UNSET_OTHER=1 ENV_UNSET_IF_OPENAI_API_KEY=no-key \
  env_file_update "$envf"
[[ $(< "$envf") == $'# keep me\nAPI_SERVER_PORT=8642\nNEW=a=b c' ]] || fail "env_file_update: $(< "$envf")"
printf 'OPENAI_API_KEY=sk-real\n' > "$envf"
ENV_UNSET_IF_OPENAI_API_KEY=no-key env_file_update "$envf"
[[ $(< "$envf") == 'OPENAI_API_KEY=sk-real' ]] || fail 'a real OPENAI_API_KEY was removed'
[[ $(env_file_get "$envf" OPENAI_API_KEY) == sk-real && -z $(env_file_get "$envf" NONE) ]] || fail env_file_get
pass 'the .env editor sets, removes and keeps lines, and only drops the old no-key placeholder'
HERMES_HOME=$tmp_root/hash-home; mkdir -p "$HERMES_HOME"
HERMES_DASHBOARD=true
printf 'HERMES_DASHBOARD_BASIC_AUTH_USERNAME=admin\nHERMES_DASHBOARD_BASIC_AUTH_PASSWORD=first\n' > "$HERMES_HOME/.env"
first_hash=$(dashboard_auth_hash)
sed -i 's/PASSWORD=first/PASSWORD=second/' "$HERMES_HOME/.env"
[[ $(dashboard_auth_hash) != "$first_hash" ]] || fail 'dashboard password rotation was not detected'
HERMES_DASHBOARD=false
[[ $(dashboard_auth_hash) == none ]] || fail 'disabled dashboard still hashes its login'
pass 'dashboard login changes trigger reconfiguration without recording the password'

# settings_record reads these globals.
# shellcheck disable=SC2034
ROUTER_URL=http://r:8000 HERMES_MODEL=auto HERMES_CONTEXT_LENGTH=65536 HERMES_CHANNEL=stable HERMES_SUBAGENT_MODEL=subagent HERMES_COMMIT=
# shellcheck disable=SC2034
HERMES_API_SERVER=true HERMES_API_PORT=8642 HERMES_API_MODEL_NAME=hermes-agent HERMES_DASHBOARD=true unit_sha256=u dashboard_auth_sha256=none
# shellcheck disable=SC2034
dashboard_server=webapp
# shellcheck disable=SC2034
backend_keys_sha256=none targets_sha256=none honcho_workspace=none HONCHO_URL='' honcho_key_sha256=none
# shellcheck disable=SC2034
OPEN_TERMINAL_URL='' ot_key_sha256=none
router_key_sha256=$(printf 'sk-secret-key' | sha256sum | cut -d' ' -f1)
record=$(settings_record)
[[ $record == *"ROUTER_KEY_SHA256=$router_key_sha256"* && $record != *sk-secret-key* ]] ||
  fail 'the settings record must hold the key hash, never the key'
printf '{"data":[{"id":"auto"},{"id":"qwen3:32b"}]}' | models_has qwen3:32b || fail models_has
if printf '{"data":[{"id":"auto"}]}' | models_has qwen3:32b; then fail 'models_has matched a missing id'; fi
chat_probe_body auto | python3 -c 'import json,sys; b=json.load(sys.stdin); assert b["tools"] and b["model"]=="auto"' ||
  fail 'the chat probe must offer a tool'
[[ $(printf '{"error":{"message":"m does not support tools"}}' | error_message) == 'm does not support tools' ]] ||
  fail error_message
[[ $record == *$'\nDASHBOARD_SERVER=webapp\n'* ]] || fail 'the settings record must say what serves the web UI'
pass 'settings, model listing, the tool probe body and error parsing'

# What serves port 9119, and when the gateway runs.
[[ $(dashboard_server_for true) == webapp && $(dashboard_server_for false) == dashboard ]] || fail dashboard_server_for
HERMES_DASHBOARD=false
[[ $(dashboard_server_for true) == none ]] || fail 'HERMES_DASHBOARD=false still serves a web UI'
# shellcheck disable=SC2034  # read by the helpers
HERMES_DASHBOARD=true HERMES_API_SERVER=false dashboard_server=webapp
gateway_needed || fail 'the Webapp needs the gateway'
# shellcheck disable=SC2034
dashboard_server=dashboard
if gateway_needed; then fail 'the older dashboard does not need the gateway'; fi
# shellcheck disable=SC2034
HERMES_API_SERVER=true
gateway_needed || fail 'the API server needs the gateway'
printf 'Serving at http://0.0.0.0:9119\n' | webapp_serving || fail 'webapp_serving: serving'
if printf 'Unavailable: the Webapp bundle is not built\n' | webapp_serving; then fail 'webapp_serving: unavailable'; fi
pass 'the Webapp on a Hermes that has it, else the older dashboard; the gateway runs for either the API server or the Webapp'

unit=$here/hermes-gateway.service
grep -qx 'ExecStart=/home/hermes/.local/bin/hermes gateway run' "$unit" || fail 'unit ExecStart'
grep -qx 'User=hermes' "$unit" || fail 'unit runs as hermes'
grep -qx 'ProtectHome=read-only' "$unit" && grep -qx 'ReadWritePaths=/home/hermes' "$unit" || fail 'unit home access'
grep -q 'API_SERVER_KEY=' <(grep -v '^#' "$unit") && fail 'the API key must not be in the unit'
pass 'the gateway unit runs hardened as hermes and carries no secret'
dashboard_unit=$here/hermes-dashboard.service
grep -qx 'ExecStart=/home/hermes/.local/bin/hermes dashboard --no-open --host 0.0.0.0 --port 9119' "$dashboard_unit" || fail 'dashboard bind command'
grep -qx 'EnvironmentFile=/home/hermes/.hermes/.env' "$dashboard_unit" || fail 'dashboard does not load auth credentials'
grep -qx 'WantedBy=multi-user.target' "$dashboard_unit" || fail 'dashboard is not enabled at boot'
pass 'the dashboard unit binds all CT IPv4 addresses and loads its authentication settings'

# --- whole-script runs --------------------------------------------------------------
if (( EUID != 0 )); then
  printf 'SKIP end-to-end cases (install-target.sh needs root; helpers above were tested)\n'
  printf '%s install cases passed. No system files, packages or services were touched.\n' "$passed"
  exit 0
fi

bin=$tmp_root/bin; mkdir -p "$bin"
log=$tmp_root/calls.log
state=$tmp_root/state; mkdir -p "$state"
export FAKE_LOG=$log FAKE_STATE=$state
stub() { printf '#!/usr/bin/env bash\necho "%s $*" >> "%s"\n%s\n' "$1" "$log" "$2" > "$bin/$1"; chmod +x "$bin/$1"; }
for command_name in apt-get chown sleep; do stub "$command_name" 'exit 0'; done
stub useradd 'touch "$FAKE_STATE/user"; mkdir -p "$HERMES_USER_HOME"'
stub id '[[ -e $FAKE_STATE/user ]]'
stub getent '[[ $1 == passwd && -e $FAKE_STATE/user ]] && printf "hermes:x:1000:1000::%s:/bin/bash\n" "$HERMES_USER_HOME"'
# runuser -u USER -- CMD...: run CMD as the caller (no hermes account here).
stub runuser 'while [[ $1 != -- ]]; do shift; done; shift; exec "$@"'
# install: drop -o/-g (the hermes account does not exist here).
stub install 'a=(); while (( $# )); do case $1 in -o|-g) shift 2;; *) a+=("$1"); shift;; esac; done; exec /usr/bin/install "${a[@]}"'
# git: the checkout belongs to the hermes account, so root must name it safe
# (-c safe.directory=DIR), as real git requires; its commit is in DIR/.commit.
stub git '[[ $1 == -c && $2 == safe.directory=* && $3 == -C && $2 == "safe.directory=$4" && $5 == rev-parse ]] || exit 128
cat "$4/.commit" 2>/dev/null || exit 128'
stub systemctl 'unit=${*: -1}; file=$FAKE_STATE/active
[[ $unit != hermes-direct.service ]] || file=$FAKE_STATE/direct-active
[[ $unit != hermes-dashboard.service ]] || file=$FAKE_STATE/dashboard-active
case $1 in
  is-active) [[ -e $file ]]; exit ;;
  restart) touch "$file" ;;
  disable) [[ $2 != --now ]] || rm -f "$file" ;;
esac; exit 0'
# The upstream installer: logs its arguments, writes the launcher and a checkout.
cat > "$tmp_root/upstream-install.sh" <<'UP'
#!/usr/bin/env bash
echo "upstream-install $*" >> "$FAKE_LOG"
commit=cafe000000000000000000000000000000000000
while (( $# )); do [[ $1 == --commit ]] && commit=$2; shift; done
[[ -n ${FAKE_PIN_IGNORED:-} ]] && commit=$FAKE_PIN_IGNORED
mkdir -p "$HERMES_HOME/hermes-agent" "$HOME/.local/bin"
printf '%s\n' "$commit" > "$HERMES_HOME/hermes-agent/.commit"
cat > "$HOME/.local/bin/hermes" <<'HERMES'
#!/usr/bin/env bash
echo "hermes $*" >> "$FAKE_LOG"
case $1 in
  --version) echo 'Hermes Agent 0.0-test' ;;
  webapp)
    # FAKE_NO_WEBAPP: a Hermes from before the gateway's Webapp.
    [[ -z ${FAKE_NO_WEBAPP:-} ]] || { echo "hermes: invalid choice: 'webapp'" >&2; exit 2; }
    case $2 in
      --help) echo 'usage: hermes webapp' ;;
      --build-only)
        [[ -z ${FAKE_WEBAPP_BUILD_FAIL:-} ]] || { echo 'Browser-hosted Desktop build failed' >&2; exit 1; }
        touch "$HERMES_HOME/webapp-built"; echo 'Webapp bundle ready.' ;;
      --status)
        kv() { awk -v k="$1" -F= '$1==k {sub(/^[^=]*=/,""); print; exit}' "$HERMES_HOME/config.yaml" 2>/dev/null; }
        if [[ -e $FAKE_STATE/active && $(kv webapp.enabled) == true && -e $HERMES_HOME/webapp-built && -z ${FAKE_WEBAPP_UNAVAILABLE:-} ]]; then
          echo "Serving at http://$(kv webapp.host):$(kv webapp.port)"
        else
          echo 'Unavailable: the Webapp bundle is not built'
        fi ;;
      *) exit 2 ;;
    esac ;;
  config)
    if [[ $2 == get ]]; then
      value=$(sed -n "s|^$3=||p" "$HERMES_HOME/config.yaml" 2>/dev/null)
      case $3:$value in
        delegation.max_concurrent_children:) echo 10 ;;
        delegation.max_concurrent_children:*) echo "$value" ;;
        delegation.*) printf '"%s"\n' "$value" ;;
        *) echo null ;;
      esac
      exit 0
    fi
    if [[ $2 == unset ]]; then
      grep -v -e "^$3=" -e "^$3\." "$HERMES_HOME/config.yaml" > "$HERMES_HOME/config.yaml.new" || true
      mv "$HERMES_HOME/config.yaml.new" "$HERMES_HOME/config.yaml"; exit 0
    fi
    [[ $2 == set ]] || exit 2
    [[ ${FAKE_CONFIG_FAIL:-} != "$3" ]] || exit 1
    grep -v "^$3=" "$HERMES_HOME/config.yaml" > "$HERMES_HOME/config.yaml.new" 2>/dev/null || true
    printf '%s=%s\n' "$3" "$4" >> "$HERMES_HOME/config.yaml.new"
    mv "$HERMES_HOME/config.yaml.new" "$HERMES_HOME/config.yaml"
    touch "$HERMES_HOME/config.yaml" ;;
esac
HERMES
chmod +x "$HOME/.local/bin/hermes"
UP
# curl: the router, the upstream download and the Hermes API server.
cat > "$bin/curl" <<'CURL'
#!/usr/bin/env python3
import json, os, sys
args = sys.argv[1:]
log, state = os.environ["FAKE_LOG"], os.environ["FAKE_STATE"]
with open(log, "a") as f:
    f.write("curl " + " ".join(args) + "\n")
out = fmt = data = None
headers, url = [], None
i = 0
while i < len(args):
    a = args[i]
    if a in ("-o", "-w", "-H", "--data-binary", "--max-time"):
        v = args[i + 1]; i += 2
        if a == "-o": out = v
        elif a == "-w": fmt = v
        elif a == "-H": headers.append(open(v[1:]).read().strip() if v.startswith("@") else v)
        elif a == "--data-binary": data = open(v[1:]).read()
        continue
    if a.startswith("http"):
        url = a
    i += 1
auth = next((h.split(" ", 2)[2] for h in headers if h.lower().startswith("authorization: bearer ")), "")
def env_file(key):
    path = os.path.join(os.environ["HERMES_USER_HOME"], ".hermes/.env")
    try:
        for line in open(path):
            k, _, v = line.rstrip("\n").partition("=")
            if k == key: return v
    except FileNotFoundError:
        pass
    return ""
def reply(status, body):
    if out:
        with open(out, "w") as f:
            f.write(body if isinstance(body, str) else json.dumps(body))
    if fmt:
        sys.stdout.write(str(status))
    sys.exit(0)
def refused():
    sys.stderr.write("curl: (7) Failed to connect\n")
    if fmt: sys.stdout.write("000")
    sys.exit(7)
router = os.environ.get("FAKE_ROUTER_URL", "http://192.168.11.80:8000")
terminal = os.environ.get("FAKE_OT_URL", "http://192.0.2.70:8000")
honcho = os.environ.get("FAKE_HONCHO_URL", "http://192.0.2.85:8000")
if url and url.startswith(honcho):
    if os.environ.get("FAKE_HONCHO_DOWN"): refused()
    if url.endswith("/osr/v1/whoami"):
        # OSR's Honcho gateway: this CT's own workspace; another Honcho has no such route.
        if os.environ.get("FAKE_HONCHO_NO_GATEWAY"): reply(404, {"detail": "Not Found"})
        if auth == os.environ.get("FAKE_HONCHO_BAD_KEY", "-"): reply(401, {"detail": "Invalid API key"})
        if os.environ.get("FAKE_HONCHO_PER_USER"):
            reply(200, {"client": "openwebui", "user": None, "workspace": None, "per_user": True})
        reply(200, {"client": "hermes-282", "user": None, "workspace": "hermes-282", "per_user": False})
if url.startswith(terminal):
    if os.environ.get("FAKE_OT_DOWN"): refused()
    if url.endswith("/osr/v1/whoami"):
        if auth != os.environ.get("FAKE_OT_KEY", "ot-key-0123456789abcdef"):
            reply(401, {"detail": "Invalid API key"})
        reply(200, {"client": "hermes-282", "user": "default", "workspace": "0123456789abcdef"})
if url == "https://hermes-agent.nousresearch.com/install.sh":
    with open(out, "w") as f:
        f.write(open(os.environ["FAKE_INSTALLER"]).read())
    sys.exit(0)
if url.startswith(router):
    if os.environ.get("FAKE_ROUTER_DOWN"): refused()
    if auth != os.environ.get("FAKE_ROUTER_KEY", ""):
        reply(401, {"error": {"message": "Invalid or missing API key", "code": "invalid_api_key"}})
    if url.endswith("/v1/models"):
        ids = os.environ.get("FAKE_MODELS", "auto,small,large,qwen3:32b").split(",")
        reply(200, {"object": "list", "data": [{"id": m} for m in ids]})
    if url.endswith("/v1/chat/completions"):
        with open(os.path.join(state, "probe.json"), "w") as f: f.write(data or "")
        status = int(os.environ.get("FAKE_CHAT_STATUS", "200"))
        if status != 200:
            reply(status, {"error": {"message": os.environ.get("FAKE_CHAT_ERROR", "boom")}})
        reply(200, {"choices": [{"message": {"role": "assistant", "content": "ready"}}]})
if url.startswith("http://127.0.0.1:"):
    port = url.split(":")[2].split("/")[0]
    if port == "9119":
        def config_kv(key):
            try:
                for line in open(os.path.join(os.environ["HERMES_USER_HOME"], ".hermes/config.yaml")):
                    k, _, v = line.rstrip("\n").partition("=")
                    if k == key: return v
            except FileNotFoundError:
                pass
            return ""
        dashboard = os.path.exists(os.path.join(state, "dashboard-active"))
        webapp = (os.path.exists(os.path.join(state, "active")) and config_kv("webapp.enabled") == "true"
                  and config_kv("webapp.host") == "0.0.0.0" and config_kv("webapp.port") == "9119")
        # Both on 9119: whichever bound second failed; a test treats it as broken.
        if dashboard == webapp: refused()
        if url.endswith("/api/status"):
            if not env_file("HERMES_DASHBOARD_BASIC_AUTH_USERNAME") or not (env_file("HERMES_DASHBOARD_BASIC_AUTH_PASSWORD") or env_file("HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH")):
                reply(200, {"auth_required": False, "auth_providers": []})
            reply(200, {"auth_required": True, "auth_providers": ["basic"]})
    if port == "8765":
        if not os.path.exists(os.path.join(state, "direct-active")): refused()
        if url.endswith("/healthz"): reply(200, {"status": "ok"})
        if url.endswith("/v1/models"):
            ids = os.environ.get("FAKE_DIRECT_MODELS", "auto,subagent,qwen3:32b").split(",")
            reply(200, {"object": "list", "data": [dict({"id": m}, **({"slots": 3} if m == "subagent" else {})) for m in ids]})
        if url.endswith("/v1/chat/completions"):
            with open(os.path.join(state, "probe.json"), "w") as f: f.write(data or "")
            status = int(os.environ.get("FAKE_CHAT_STATUS", "200"))
            if status != 200:
                reply(status, {"error": {"message": os.environ.get("FAKE_CHAT_ERROR", "boom")}})
            reply(200, {"choices": [{"message": {"role": "assistant", "content": "ready"}}]})
    if not os.path.exists(os.path.join(state, "active")): refused()
    if port != env_file("API_SERVER_PORT") or port == os.environ.get("FAKE_BAD_PORT"): refused()
    if url.endswith("/health"):
        reply(200, {"status": "ok"})
    if url.endswith("/v1/models"):
        if not auth or auth != env_file("API_SERVER_KEY"):
            reply(401, {"error": {"message": "Invalid API key"}})
        reply(200, {"object": "list", "data": [{"id": env_file("API_SERVER_MODEL_NAME") or "hermes-agent"}]})
sys.stderr.write(f"fake curl: unexpected {url}\n")
sys.exit(22)
CURL
chmod +x "$bin/curl"
if ! command -v openssl >/dev/null; then
  stub openssl 'python3 -c "import secrets; print(secrets.token_hex(32))"'
fi

deploy=$tmp_root/deploy
home=$tmp_root/home/hermes
etc=$tmp_root/etc/hermes-target
units=$tmp_root/systemd
reset_tree() {
  rm -rf -- "${deploy:?}" "${tmp_root:?}/home" "${tmp_root:?}/etc" "${units:?}" "${state:?}"/* "${log:?}"
  mkdir -p "$deploy" "$units" "$tmp_root/etc"
  cp "$script" "$here/hermes-gateway.service" "$here/hermes-dashboard.service" "$deploy/"
  cp "$here/direct-dispatch.py" "$here/hermes-direct.service" "$deploy/"
  : > "$log"
}
router_key=sk-router-0123456789abcdef
push_key() { printf '%s\n' "${1:-$router_key}" > "$deploy/router-api-key"; chmod 0600 "$deploy/router-api-key"; }
# guest [VAR=value ...]: run the deployed installer in the fake tree.
guest() {
  env PATH="$bin:$PATH" HERMES_USER_HOME="$home" HERMES_ETC="$etc" UNIT_DIR="$units" \
    DIRECT_LIB="$tmp_root/hermes-direct.py" \
    LOCK_FILE="$tmp_root/etc/hermes-target.lock" HEALTH_TIMEOUT=2 \
    FAKE_INSTALLER="$tmp_root/upstream-install.sh" FAKE_ROUTER_KEY="$router_key" \
    ROUTER_URL=http://192.168.11.80:8000 HERMES_API_SERVER=true "$@" \
    bash "$deploy/install-target.sh" 2>&1
}
kv() { awk -v k="$1" -F= '$1==k {sub(/^[^=]*=/,""); print; exit}' "$2"; }

# 1. A fresh install with the API server.
reset_tree; push_key
out=$(guest) || fail "fresh install: $out"
grep -q 'upstream-install --non-interactive --skip-browser --skip-computer-use --channel stable' "$log" ||
  fail 'upstream installer flags'
config=$home/.hermes/config.yaml
[[ $(kv model.provider "$config") == custom:osr && $(kv model.base_url "$config") == http://127.0.0.1:8765/v1 ]] ||
  fail "provider config: $(cat "$config")"
[[ $(kv providers.osr.api "$config") == http://127.0.0.1:8765/v1 && $(kv providers.osr.api_key "$config") == no-key &&
   $(kv providers.osr.transport "$config") == chat_completions && $(kv providers.osr.default_model "$config") == auto ]] ||
  fail "named osr provider: $(cat "$config")"
# HERMES_CONTEXT_LENGTH=auto (the default) pins no window: Hermes reads each
# model's served context from the dispatcher's /v1/models.
grep -q 'context_length=' "$config" && fail "auto pinned a context: $(cat "$config")"
grep -q '^HERMES_CONTEXT_LENGTH=auto$' "$etc/settings" || fail 'auto not recorded'
[[ $(kv model.api_key "$config") == no-key ]] || fail 'model.api_key is not the local placeholder'
[[ $(kv model.default "$config") == auto ]] || fail 'model default'
env_file=$home/.hermes/.env
[[ $(kv ROUTER_API_KEY "$env_file") == "$router_key" ]] || fail 'ROUTER_API_KEY not kept for reruns'
[[ $(kv API_SERVER_ENABLED "$env_file") == true && $(kv API_SERVER_HOST "$env_file") == 0.0.0.0 ]] || fail 'API server env'
[[ $(kv API_SERVER_PORT "$env_file") == 8642 && $(kv API_SERVER_MODEL_NAME "$env_file") == hermes-agent ]] || fail 'API port/name'
[[ $(kv API_SERVER_KEY "$env_file") == "$(< "$etc/api-key")" && $(wc -c < "$etc/api-key") -ge 64 ]] || fail 'API key'
[[ $(kv HERMES_DASHBOARD_BASIC_AUTH_USERNAME "$env_file") == admin ]] || fail 'dashboard login name'
dashboard_password=$(kv HERMES_DASHBOARD_BASIC_AUTH_PASSWORD "$env_file")
dashboard_secret=$(kv HERMES_DASHBOARD_BASIC_AUTH_SECRET "$env_file")
[[ ${#dashboard_password} -ge 40 && ${#dashboard_secret} -ge 40 ]] || fail 'dashboard login secret was not generated'
[[ $(stat -c %a "$env_file") == 600 && $(stat -c %a "$etc/api-key") == 600 ]] || fail 'secret file modes'
[[ ! -e $deploy/router-api-key ]] || fail 'the pushed router key was not removed'
[[ -f $units/hermes-gateway.service && -e $state/active && -e $state/direct-active ]] || fail 'gateway or direct unit not started'
# The web UI is the gateway's Webapp on 9119, behind the generated login.
[[ ! -e $units/hermes-dashboard.service && ! -e $state/dashboard-active ]] || fail 'the deprecated dashboard was installed'
[[ $(kv webapp.enabled "$config") == true && $(kv webapp.host "$config") == 0.0.0.0 && $(kv webapp.port "$config") == 9119 ]] ||
  fail "Webapp settings: $(cat "$config")"
grep -q '^hermes webapp --build-only$' "$log" || fail 'the Webapp bundle was not built'
grep -qx 'DASHBOARD_SERVER=webapp' "$etc/settings" || fail 'the settings record does not name the Webapp'
[[ $out == *'Hermes Webapp (served by hermes-gateway.service): http://<CT-IP>:9119/'* ]] || fail "Webapp address not reported: $out"
grep -q "ROUTER_KEY_SHA256=$(printf '%s' "$router_key" | sha256sum | cut -d' ' -f1)" "$etc/settings" || fail 'settings key hash'
grep -q "$router_key" "$etc/settings" && fail 'the settings record holds the router key'
grep '^curl ' "$log" | grep -q "$router_key" && fail 'the router key was passed to curl in argv'
python3 -c 'import json,sys; b=json.load(open(sys.argv[1])); assert b["tools"]' "$state/probe.json" ||
  fail 'the chat probe did not offer a tool'
[[ $out == *'Pin this version with HERMES_COMMIT=cafe'* ]] || fail 'the installed commit is not reported'
pass 'fresh install: local provider, separate router key, API server, Webapp, direct unit, key file removed'

# 2. Unchanged: nothing to do.
: > "$log"
out=$(guest) || fail "rerun: $out"
[[ $out == *'nothing to do'* ]] || fail "unchanged rerun did work: $out"
grep -qE '^(apt-get|upstream-install|systemctl restart)' "$log" && fail 'unchanged rerun touched packages or the unit'
pass 'an unchanged, healthy installation is left alone'

# 2b. A number pins the window for every provider; auto removes the pin again.
out=$(guest HERMES_CONTEXT_LENGTH=131072) || fail "pinned context: $out"
[[ $(kv model.context_length "$config") == 131072 && $(kv providers.osr.context_length "$config") == 131072 ]] ||
  fail "context not pinned: $(cat "$config")"
out=$(guest HERMES_CONTEXT_LENGTH=auto) || fail "back to auto: $out"
grep -q 'context_length=' "$config" && fail "auto kept a pinned context: $(cat "$config")"
pass 'a numeric HERMES_CONTEXT_LENGTH pins every provider and auto removes the pin'

# 3. The router key was rotated: a new key file is applied.
old_api_key=$(< "$etc/api-key")
router_key=sk-router-rotated-999999
push_key
out=$(guest) || fail "rotation: $out"
[[ $(kv model.api_key "$config") == no-key && $(kv ROUTER_API_KEY "$env_file") == "$router_key" ]] ||
  fail 'the rotated key was not applied'
[[ $(< "$etc/api-key") == "$old_api_key" ]] || fail 'the API server key changed on a router key rotation'
grep -q '^upstream-install' "$log" && fail 'a key rotation reinstalled Hermes'
pass 'a rotated router key is applied on rerun, keeping the API server key and the checkout'

# 4. The router rejects the configured key (rotated on the router, not pushed).
before=$(cat "$config" "$env_file")
out=$(guest FAKE_ROUTER_KEY=sk-router-something-else) && fail 'a rejected key was accepted'
[[ $out == *'rejected the API key'*'--reconfigure'* ]] || fail "rejected key message: $out"
[[ $(cat "$config" "$env_file") == "$before" ]] || fail 'a rejected key changed the configuration'
pass 'a key the router rejects stops the run before anything changes, and says how to fix it'

# 5. No key at all against a router that requires one.
reset_tree
out=$(guest) && fail 'a missing key was accepted'
[[ $out == *'requires its API key'* ]] || fail "missing key message: $out"
grep -q '^apt-get install -y --no-install-recommends ca-certificates curl git' "$log" && fail 'packages installed before the probe'
pass 'a router that needs a key and gets none is reported before anything is installed'

# 6. The direct tool probe fails: configuration is rolled back.
reset_tree; push_key
out=$(guest FAKE_CHAT_STATUS=400 FAKE_CHAT_ERROR='registry.ollama.ai/library/gemma3:12b does not support tools') &&
  fail 'a failed tool probe was accepted'
[[ $out == *'Direct model-server chat probe failed'*'does not support tools'* ]] || fail "probe message: $out"
[[ ! -e $etc/settings ]] || fail 'settings kept after a failed probe'
[[ -e $deploy/router-api-key ]] || fail 'the key file must stay for a retry'
rm -f "$state/probe.json"
out=$(guest FAKE_CHAT_STATUS=400 HERMES_SKIP_CHAT_PROBE=true) || fail "skip probe: $out"
[[ ! -e $state/probe.json ]] || fail 'HERMES_SKIP_CHAT_PROBE still sent a chat request'
pass 'a failed direct tool-call probe rolls back the settings; it can be skipped explicitly'

# 7. Unknown model, unreachable router.
reset_tree; push_key
out=$(guest HERMES_MODEL=nope:1b) && fail 'an unadvertised model was accepted'
[[ $out == *"does not advertise model 'nope:1b'"* ]] || fail "model message: $out"
out=$(guest FAKE_ROUTER_DOWN=1) && fail 'an unreachable router was accepted'
[[ $out == *'unreachable'* ]] || fail "unreachable message: $out"
pass 'an unadvertised model or an unreachable router is reported before anything changes'

# 8. A gateway that does not come up after a change: the previous one is back.
reset_tree; push_key
guest >/dev/null || fail 'setup for the gateway rollback'
prev_env=$(< "$env_file"); prev_settings=$(< "$etc/settings")
out=$(guest HERMES_API_PORT=8650 FAKE_BAD_PORT=8650) && fail 'an unhealthy gateway was accepted'
[[ $out == *'did not answer'*'running again'* ]] || fail "gateway rollback message: $out"
[[ $(< "$env_file") == "$prev_env" && $(< "$etc/settings") == "$prev_settings" ]] || fail 'rollback did not restore .env and settings'
[[ -e $state/active ]] || fail 'the previous gateway is not running'
pass 'a gateway that fails its health check after a change is rolled back and running again'

# 9. The previous gateway fails too: every loopback call is refused.
mv "$bin/curl" "$bin/curl.real"
cat > "$bin/curl" <<WRAP
#!/usr/bin/env bash
for a in "\$@"; do
  if [[ \$a == http://127.0.0.1:* ]]; then
    [[ " \$* " == *" -w "* ]] && printf 000
    exit 7
  fi
done
exec "$bin/curl.real" "\$@"
WRAP
chmod +x "$bin/curl"
out=$(guest HERMES_API_PORT=8650) && fail 'a double failure was accepted'
mv -f "$bin/curl.real" "$bin/curl"
[[ $out == *'did not become healthy either'* ]] || fail "double failure message: $out"
pass 'a rollback whose previous gateway does not come back either is reported as failed too'

# 10. A configuration command fails: the files are restored by the ERR trap.
reset_tree; push_key
guest HERMES_CONTEXT_LENGTH=65536 >/dev/null || fail 'setup for the config failure'
prev_config=$(< "$config"); prev_env=$(< "$env_file")
out=$(guest HERMES_CONTEXT_LENGTH=131072 FAKE_CONFIG_FAIL=model.context_length) && fail "a failed config set was accepted: $out"
[[ $out == *'running again'* ]] || fail "config rollback message: $out"
[[ $(< "$env_file") == "$prev_env" ]] || fail '.env not restored'
grep -q '^model.context_length=65536$' "$config" || fail "config not restored: $(cat "$config")"
[[ $(grep -c . <<< "$prev_config") -ge 5 ]] || fail 'setup config incomplete'
pass 'a failing configuration command restores config.yaml, .env and the unit'

# 11. Switching the API server off removes the API settings; the gateway stays
# for the Webapp until the web UI is switched off too.
out=$(guest HERMES_API_SERVER=false) || fail "API server off: $out"
[[ -f $units/hermes-gateway.service && -e $state/active && -e $state/direct-active ]] || fail 'the gateway stopped although the Webapp needs it'
grep -q '^API_SERVER_' "$env_file" && fail 'API server settings left in .env'
[[ $(kv ROUTER_API_KEY "$env_file") == "$router_key" ]] || fail 'ROUTER_API_KEY lost'
: > "$log"
out=$(guest HERMES_API_SERVER=false) || fail "Webapp-only rerun: $out"
[[ $out == *'nothing to do'* ]] || fail "an unchanged Webapp-only install did work: $out"
pass 'HERMES_API_SERVER=false removes the API settings and keeps the gateway for the Webapp'

dashboard_password=$(kv HERMES_DASHBOARD_BASIC_AUTH_PASSWORD "$env_file")
out=$(guest HERMES_API_SERVER=false HERMES_DASHBOARD=false) || fail "web UI off: $out"
[[ ! -e $units/hermes-gateway.service && ! -e $state/active && -e $state/direct-active ]] || fail 'the gateway remained without API server or Webapp'
[[ $(kv webapp.enabled "$config") == false ]] || fail 'HERMES_DASHBOARD=false left the Webapp on'
out=$(guest HERMES_API_SERVER=false) || fail "web UI on: $out"
[[ -e $units/hermes-gateway.service && -e $state/active && $(kv webapp.enabled "$config") == true ]] || fail 'the Webapp did not come back'
[[ $(kv HERMES_DASHBOARD_BASIC_AUTH_PASSWORD "$env_file") == "$dashboard_password" ]] || fail 'the login changed on reconfigure'
pass 'the web UI can be disabled and reenabled without rotating its login'

# 11b. A Hermes without the Webapp (a pinned older release) keeps the dashboard.
reset_tree; push_key
out=$(guest FAKE_NO_WEBAPP=1) || fail "older Hermes: $out"
[[ -f $units/hermes-dashboard.service && -e $state/dashboard-active ]] || fail 'the older Hermes got no dashboard'
grep -q '^webapp' "$config" && fail "an older Hermes got Webapp settings: $(cat "$config")"
grep -q '^hermes webapp --build-only' "$log" && fail 'an older Hermes built a Webapp'
grep -qx 'DASHBOARD_SERVER=dashboard' "$etc/settings" || fail 'the settings record does not name the dashboard'
out=$(guest FAKE_NO_WEBAPP=1 HERMES_API_SERVER=false) || fail "older Hermes without the API server: $out"
[[ ! -e $units/hermes-gateway.service && -e $state/dashboard-active ]] || fail 'the older dashboard needs no gateway'
pass 'a Hermes without hermes webapp keeps hermes-dashboard.service and needs no gateway for it'

# 11c. Hermes moves to a release with the Webapp: the dashboard is replaced.
login=$(grep '^HERMES_DASHBOARD_' "$env_file")
: > "$log"
out=$(guest) || fail "move to the Webapp: $out"
[[ $out != *'nothing to do'* ]] || fail 'a Hermes with the Webapp was left on the deprecated dashboard'
[[ ! -e $units/hermes-dashboard.service && ! -e $state/dashboard-active ]] || fail 'the deprecated dashboard was not removed'
[[ $out == *'the gateway'"'"'s Webapp replaces the deprecated hermes dashboard on port 9119'* ]] || fail "replacement not reported: $out"
[[ -e $state/active && $(kv webapp.port "$config") == 9119 ]] || fail 'the gateway does not serve the Webapp on 9119'
[[ $(grep '^HERMES_DASHBOARD_' "$env_file") == "$login" ]] || fail 'the move changed the login'
# The dashboard is stopped before the gateway restarts, so 9119 is free for it.
awk '/systemctl disable --now hermes-dashboard.service/{d=NR} /systemctl restart hermes-gateway.service/{g=NR} END{exit !(d && g && d < g)}' "$log" ||
  fail 'the gateway restarted before the dashboard released 9119'
: > "$log"
out=$(guest) || fail "Webapp rerun: $out"
[[ $out == *'nothing to do'* ]] || fail "an unchanged Webapp install did work: $out"
# A dashboard unit back on disk (an older run restored by hand) is not healthy.
cp "$here/hermes-dashboard.service" "$units/"
out=$(guest) || fail "stray dashboard unit: $out"
[[ $out != *'nothing to do'* && ! -e $units/hermes-dashboard.service ]] || fail 'a stray dashboard unit was left in place'
pass 'a Hermes that gains hermes webapp moves from the dashboard to the Webapp on the same port and login'

# 11d. A Webapp that fails: the dashboard and the previous settings come back.
reset_tree; push_key
guest FAKE_NO_WEBAPP=1 >/dev/null || fail 'setup for the Webapp failures'
prev_config=$(< "$config"); prev_settings=$(< "$etc/settings")
out=$(guest FAKE_WEBAPP_BUILD_FAIL=1) && fail 'a failed Webapp build was accepted'
[[ $out == *'Building the Hermes Webapp failed'*'Nothing was changed'* ]] || fail "build failure message: $out"
[[ $(< "$config") == "$prev_config" && $(< "$etc/settings") == "$prev_settings" && -e $state/dashboard-active ]] ||
  fail 'a failed build changed something'
out=$(guest FAKE_WEBAPP_UNAVAILABLE=1) && fail 'a Webapp that is not served was accepted'
[[ $out == *'did not serve the Webapp on port 9119'*'running again'* ]] || fail "Webapp rollback message: $out"
[[ $(< "$config") == "$prev_config" && $(< "$etc/settings") == "$prev_settings" ]] || fail 'the rollback did not restore config.yaml and settings'
[[ -f $units/hermes-dashboard.service && -e $state/dashboard-active && -e $state/active ]] || fail 'the dashboard or gateway did not come back'
grep -q '^webapp.enabled=true' "$config" && fail 'the rollback left the Webapp on'
# The gateway restarts with the restored config.yaml before the dashboard does.
awk '/systemctl restart hermes-gateway.service/{g=NR} /systemctl restart hermes-dashboard.service/{d=NR} END{exit !(g && d && g < d)}' "$log" ||
  fail 'the dashboard restarted while the gateway still held 9119'
pass 'a failed Webapp build changes nothing; a Webapp that is not served rolls back to the dashboard'

# 12. An install made by the first version of this target is migrated.
reset_tree; push_key
guest HERMES_API_SERVER=false >/dev/null || fail 'setup for migration'
printf 'ROUTER_URL=http://192.168.11.80:8000\nHERMES_MODEL=auto\nHERMES_CONTEXT_LENGTH=65536\n' > "$etc/settings"
printf 'OPENAI_API_KEY=no-key\n' >> "$env_file"
push_key
out=$(guest HERMES_API_SERVER=false) || fail "migration: $out"
grep -q '^OPENAI_API_KEY=' "$env_file" && fail 'the old no-key placeholder was kept'
[[ $(kv model.api_key "$config") == no-key ]] || fail 'migration did not set local model.api_key'
pass 'an install from the first version uses the local dispatcher and removes the old placeholder'

# 13. Pins: the commit is passed, a changed pin re-runs the installer, and an
# installer whose SHA-256 differs is refused.
reset_tree; push_key
pin=$(printf 'b%.0s' {1..40})
out=$(guest HERMES_COMMIT="$pin") || fail "pinned install: $out"
grep -q -- "--commit $pin" "$log" || fail 'the pin was not passed to the installer'
: > "$log"
out=$(guest HERMES_COMMIT="$pin") || fail "pinned rerun: $out"
[[ $out == *'nothing to do'* ]] || fail 'an unchanged pinned install did work'
pin2=$(printf 'c%.0s' {1..40})
out=$(guest HERMES_COMMIT="$pin2") || fail "re-pin: $out"
grep -q -- "--commit $pin2" "$log" || fail 'a changed pin did not re-run the installer'
out=$(guest HERMES_COMMIT="$(printf 'd%.0s' {1..40})" FAKE_PIN_IGNORED="$pin2") && fail 'an unapplied pin was accepted'
[[ $out == *'not HERMES_COMMIT'* ]] || fail "pin mismatch message: $out"
reset_tree; push_key
out=$(guest HERMES_INSTALLER_SHA256="$(printf '0%.0s' {1..64})") && fail 'a mismatching installer was run'
[[ $out == *"not HERMES_INSTALLER_SHA256"* ]] || fail "installer checksum message: $out"
grep -q '^upstream-install' "$log" && fail 'the mismatching installer ran'
good=$(sha256sum "$tmp_root/upstream-install.sh" | cut -d' ' -f1)
out=$(guest HERMES_INSTALLER_SHA256="$good") || fail "matching installer checksum: $out"
pass 'commit and installer pins are applied, re-applied when changed, and enforced'

# 15. Direct targets: one provider each; a target the router dropped loses its own.
reset_tree; push_key
printf 'strata-192-168-11-154-8080=strata+http://192.168.11.154:8080\nollama-192-168-11-153-11434=http://192.168.11.153:11434\n' > "$deploy/targets"
out=$(guest) || fail "install with targets: $out"
for name in strata-192-168-11-154-8080 ollama-192-168-11-153-11434; do
  [[ $(kv "providers.$name.api" "$config") == "http://127.0.0.1:8765/t/$name/v1" &&
     $(kv "providers.$name.api_key" "$config") == no-key &&
     $(kv "providers.$name.transport" "$config") == chat_completions ]] || fail "direct provider $name: $(cat "$config")"
done
cmp -s "$deploy/targets" "$etc/targets" || fail 'the targets file was not installed for the dispatcher'
grep -q "^TARGETS_SHA256=$(sha256sum "$deploy/targets" | cut -d' ' -f1)$" "$etc/settings" || fail 'targets not in the settings record'
: > "$log"
out=$(guest) || fail "unchanged targets rerun: $out"
[[ $out == *'nothing to do'* ]] || fail "unchanged targets rerun did work: $out"
printf 'strata-192-168-11-154-8080=strata+http://192.168.11.154:8080\n' > "$deploy/targets"
out=$(guest) || fail "rerun with a target removed: $out"
grep -q '^hermes config unset providers.ollama-192-168-11-153-11434$' "$log" || fail 'the stale provider was not unset'
grep -q '^providers.ollama-192-168-11-153-11434\.' "$config" && fail "the stale provider is still configured: $(cat "$config")"
[[ $(kv providers.strata-192-168-11-154-8080.api "$config") == */t/strata-192-168-11-154-8080/v1 ]] || fail 'the kept target lost its provider'
printf 'strata-192-168-11-154-8080=strata+http://192.168.11.154:8080/a=b\n' > "$deploy/targets"
out=$(guest) || fail "target URL with = was rejected: $out"
cmp -s "$deploy/targets" "$etc/targets" || fail 'target URL with = was not installed'
printf 'Bad Name=http://x:1\n' > "$deploy/targets"
out=$(guest) && fail "an invalid targets file was accepted: $out"
[[ $out == *'invalid line'* ]] || fail "invalid targets message: $out"
rm -f "$deploy/targets"
pass 'direct targets: a provider per model server, kept in sync with the router inventory'

# 15b. Kindi targets: Hermes waits for Kindi's silent prompt read and a reply.
reset_tree; push_key
printf 'strata-192-168-11-154-8080=strata+http://192.168.11.154:8080\nkindi-192-168-11-14-8093=kindi+http://192.168.11.14:8093\n' > "$deploy/targets"
out=$(guest KINDI_READ_TIMEOUT_SECONDS=5400) || fail "install with a Kindi target: $out"
want=$((5400 * 2 + 8192))
for name in osr kindi-192-168-11-14-8093; do
  [[ $(kv "providers.$name.request_timeout_seconds" "$config") == "$want" &&
     $(kv "providers.$name.stale_timeout_seconds" "$config") == "$want" ]] || fail "Kindi limits on $name: $(cat "$config")"
done
grep -q '^providers.strata-192-168-11-154-8080.\(request\|stale\)_timeout_seconds=' "$config" &&
  fail "a non-Kindi target got Kindi's limits: $(cat "$config")"
[[ $(kv HERMES_STREAM_READ_TIMEOUT "$env_file") == "$want" &&
   $(kv HERMES_LOCAL_STREAM_STALE_TIMEOUT "$env_file") == "$want" ]] || fail "Kindi stream limits: $(cat "$env_file")"
grep -qx 'KINDI_READ_TIMEOUT_SECONDS=5400' "$etc/settings" || fail 'the dispatcher budget is not in the settings record'
grep -qx 'EnvironmentFile=-/etc/hermes-target/settings' "$units/hermes-direct.service" || fail 'the dispatcher does not read its budget'
out=$(guest KINDI_READ_TIMEOUT_SECONDS=abc) && fail "an invalid Kindi budget was accepted: $out"
[[ $out == *'Invalid KINDI_READ_TIMEOUT_SECONDS'* ]] || fail "invalid budget message: $out"
printf 'strata-192-168-11-154-8080=strata+http://192.168.11.154:8080\n' > "$deploy/targets"
out=$(guest KINDI_READ_TIMEOUT_SECONDS=5400) || fail "rerun without Kindi: $out"
grep -q '^providers.osr.\(request\|stale\)_timeout_seconds=' "$config" && fail "osr kept Kindi's limits: $(cat "$config")"
grep -q '^HERMES_\(STREAM_READ\|LOCAL_STREAM_STALE\)_TIMEOUT=' "$env_file" && fail "Kindi stream limits kept: $(cat "$env_file")"
rm -f "$deploy/targets"
pass 'Kindi targets: osr and the Kindi provider wait for a silent read and a reply; removing Kindi restores the defaults'

# 14. One run at a time.
exec {held}>>"$tmp_root/etc/hermes-target.lock"
flock "$held"
out=$(guest) && fail 'a second concurrent run was accepted'
[[ $out == *'Another install-target.sh run holds'* ]] || fail "lock message: $out"
exec {held}>&-
pass 'a second concurrent run is refused'

# Honcho memory: set up, kept by a failed run, turned off again.
reset_tree; push_key
printf 'honcho-key-A\n' > "$deploy/honcho-api-key"
out=$(guest HONCHO_URL=http://192.0.2.85:8000) || fail "Honcho on: $out"
grep -q '^hermes plugins install honcho --enable --yes-deps' "$log" || fail 'the Honcho plugin was not installed'
honcho_json=$home/.hermes/honcho.json
python3 - "$honcho_json" <<'PY' || fail "honcho.json: $(cat "$honcho_json")"
import json, sys
data = json.load(open(sys.argv[1]))
host = data["hosts"]["hermes"]
assert data["apiKey"] == "honcho-key-A" and data["baseUrl"] == "http://192.0.2.85:8000"
assert host["workspace"] == "hermes-282" and host["peerName"] == "user" and host["enabled"] is True
PY
[[ $(stat -c %a "$honcho_json") == 600 ]] || fail 'honcho.json is not private'
[[ $(kv memory.provider "$home/.hermes/config.yaml") == honcho ]] || fail 'Honcho is not the memory provider'
[[ $(kv HONCHO_URL "$etc/settings") == http://192.0.2.85:8000 ]] || fail 'the settings do not record HONCHO_URL'
[[ $(kv HONCHO_WORKSPACE "$etc/settings") == hermes-282 ]] || fail 'the settings do not record the workspace'
grep '^curl ' "$log" | grep -q honcho-key-A && fail 'the Honcho key was passed to curl in argv'
printf 'honcho-key-B\n' > "$deploy/honcho-api-key"
out=$(guest HONCHO_URL=http://192.0.2.85:8000 FAKE_CHAT_STATUS=400) && fail 'a failed probe was accepted'
grep -q honcho-key-A "$honcho_json" || fail 'a failed run did not put the previous honcho.json back'
out=$(guest HONCHO_URL=) || fail "Honcho off: $out"
[[ $(kv memory.provider "$home/.hermes/config.yaml") == builtin ]] || fail 'HONCHO_URL= did not restore built-in memory'
[[ ! -e $honcho_json && ! -e $deploy/honcho-api-key ]] || fail 'HONCHO_URL= left the Honcho config or key'
: > "$log"
out=$(guest) || fail "rerun without Honcho: $out"
grep -q 'memory.provider' "$log" && fail 'a run that never had Honcho changed the memory provider'
external_honcho_key=$tmp_root/external-honcho-key
printf 'external-honcho-key\n' > "$external_honcho_key"
out=$(guest HONCHO_URL=http://192.0.2.85:8000 HONCHO_API_KEY_FILE="$external_honcho_key" FAKE_HONCHO_NO_GATEWAY=1) || fail "external Honcho on: $out"
grep -q '"workspace": "osr"' "$honcho_json" || fail "a Honcho without OSR's gateway did not get the osr workspace: $(cat "$honcho_json")"
out=$(guest HONCHO_URL=http://192.0.2.85:8000 HONCHO_API_KEY_FILE="$external_honcho_key" FAKE_HONCHO_NO_GATEWAY=1 HONCHO_WORKSPACE=lab) || fail "external Honcho with a workspace: $out"
grep -q '"workspace": "lab"' "$honcho_json" || fail 'HONCHO_WORKSPACE was not used'
out=$(guest HONCHO_URL= HONCHO_API_KEY_FILE="$external_honcho_key") || fail "external Honcho off: $out"
[[ $(<"$external_honcho_key") == external-honcho-key ]] || fail 'disabling Honcho deleted a caller-supplied key file'
for case in FAKE_HONCHO_BAD_KEY=external-honcho-key FAKE_HONCHO_PER_USER=1 FAKE_HONCHO_DOWN=1; do
  out=$(guest HONCHO_URL=http://192.0.2.85:8000 HONCHO_API_KEY_FILE="$external_honcho_key" "$case") && fail "$case was accepted"
  [[ $out == *Honcho* ]] || fail "$case: no Honcho error: $out"
done
pass 'Honcho: plugin and config with the workspace the gateway names, as a private file; a failed run restores it; HONCHO_URL= turns it off'

# Open Terminal: Hermes's own workspace as MCP server open_terminal.
ot_key=ot-key-0123456789abcdef
printf '%s\n' "$ot_key" > "$deploy/open-terminal-key"
out=$(guest OPEN_TERMINAL_URL=http://192.0.2.70:8000/) || fail "Open Terminal on: $out"
config=$home/.hermes/config.yaml
[[ $(kv mcp_servers.open_terminal.url "$config") == http://192.0.2.70:8000/mcp ]] || fail "MCP url: $(cat "$config")"
# shellcheck disable=SC2016
[[ $(kv mcp_servers.open_terminal.headers.Authorization "$config") == 'Bearer ${OSR_OPEN_TERMINAL_KEY}' ]] ||
  fail 'the MCP header must reference the .env variable, not hold the key'
grep -q "$ot_key" "$config" && fail 'config.yaml holds the Open Terminal key'
[[ $(kv OSR_OPEN_TERMINAL_KEY "$home/.hermes/.env") == "$ot_key" ]] || fail 'the key is not in .env'
[[ $(kv OPEN_TERMINAL_URL "$etc/settings") == http://192.0.2.70:8000 ]] || fail 'settings do not record OPEN_TERMINAL_URL'
grep -q "$ot_key" "$etc/settings" && fail 'the settings hold the key itself'
grep '^curl ' "$log" | grep -q "$ot_key" && fail 'the Open Terminal key was passed to curl in argv'
out=$(guest OPEN_TERMINAL_URL=http://192.0.2.70:8000) || fail "Open Terminal rerun: $out"
[[ $out == *'nothing to do'* ]] || fail "an unchanged Open Terminal rerun changed something: $out"
out=$(guest OPEN_TERMINAL_URL=http://192.0.2.70:8000 FAKE_OT_KEY=another-key-0123456789) && fail 'a rejected key was accepted'
[[ $out == *'rejected this CT'*'OPEN_TERMINAL_CT_ID'* ]] || fail "rejected key message: $out"
out=$(guest OPEN_TERMINAL_URL=http://192.0.2.70:8000 FAKE_OT_DOWN=1) && fail 'an unreachable terminal was accepted'
[[ $out == *'unreachable from this CT'*'firewall'* ]] || fail "unreachable message: $out"
[[ $(kv mcp_servers.open_terminal.url "$config") == http://192.0.2.70:8000/mcp ]] || fail 'a refused run changed the MCP config'
out=$(guest OPEN_TERMINAL_URL=) || fail "Open Terminal off: $out"
grep -q '^mcp_servers.open_terminal' "$config" && fail 'OPEN_TERMINAL_URL= left the MCP server'
grep -q '^OSR_OPEN_TERMINAL_KEY=' "$home/.hermes/.env" && fail 'OPEN_TERMINAL_URL= left the key in .env'
[[ ! -e $deploy/open-terminal-key ]] || fail 'OPEN_TERMINAL_URL= left the pushed key'
# The previous run removed the server; this one has nothing to remove.
: > "$log"
out=$(guest) || fail "rerun without Open Terminal: $out"
grep -q 'mcp_servers.open_terminal' "$log" && fail 'a run that never had Open Terminal touched the MCP config'
pass 'Open Terminal: MCP server with the key only in .env, checked from the CT; OPEN_TERMINAL_URL= removes it'

# Sub-tasks: OSR's "subagent", unless the operator chose a model in Hermes.
[[ $(kv delegation.model "$config") == subagent && $(kv delegation.provider "$config") == custom:osr &&
   $(kv delegation.max_concurrent_children "$config") == 3 ]] || fail "sub-tasks by default: $(grep delegation "$config")"
out=$(guest HERMES_SUBAGENT_MODEL=qwen3:32b) || fail "a named sub-task model: $out"
[[ $(kv delegation.model "$config") == qwen3:32b ]] || fail 'the named sub-task model is not set'
grep -q '^delegation.max_concurrent_children=' "$config" && fail 'the limit of "subagent" outlived it'
out=$(guest HERMES_SUBAGENT_MODEL=no-such-model) && fail 'an unknown sub-task model was accepted'
[[ $(kv delegation.model "$config") == qwen3:32b ]] || fail 'a refused sub-task model was not rolled back'
out=$(guest HERMES_SUBAGENT_MODEL=inherit) || fail "inherit: $out"
grep -q '^delegation' "$config" && fail 'inherit left a sub-task setting'
out=$(guest FAKE_DIRECT_MODELS=auto,qwen3:32b) || fail "a router without the alias: $out"
[[ $out == *"does not offer 'subagent' yet"* ]] || fail "no word about the missing alias: $out"
grep -q '^delegation' "$config" && fail 'a missing alias was configured'
out=$(guest) || fail "after the router update: $out"
[[ $out != *'nothing to do'* && $(kv delegation.model "$config") == subagent ]] || fail 'the alias was not picked up once offered'
out=$(guest) || fail "sub-tasks unchanged: $out"
[[ $out == *'nothing to do'* ]] || fail 'an unchanged sub-task setting did work'
sed -i -e 's/^delegation.model=.*/delegation.model=my-own/' -e 's/^delegation.max_concurrent_children=.*/delegation.max_concurrent_children=7/' "$config"
out=$(guest HERMES_SUBAGENT_MODEL=inherit) || fail "own sub-task model: $out"
[[ $out == *"Kept Hermes's own delegation.model (my-own)"* && $(kv delegation.model "$config") == my-own &&
   $(kv delegation.max_concurrent_children "$config") == 7 ]] || fail "the operator's sub-task model was changed"
pass 'sub-tasks: "subagent" with a limit from the slots; a name, inherit, an older router and an own setting'

printf '%s install cases passed. No system files, packages or services were touched.\n' "$passed"
