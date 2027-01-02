#!/usr/bin/env bash
# Exercise install-target.sh: its helpers and dry runs, then whole runs against
# a temporary tree with stubbed apt, runuser and systemctl, a fake uv (which
# "installs" a stand-in Vibe that reads the configuration and speaks ACP), and a
# fake router, dispatcher, Honcho, Open Terminal and chat endpoint (curl).
# Nothing is downloaded, installed or started. End-to-end cases need root (like
# the other targets' install tests; unshare -r is enough).
set -Eeuo pipefail
exec </dev/null
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
script=$here/install-target.sh
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
passed=0
pass() { passed=$((passed + 1)); printf 'PASS %s\n' "$1"; }

tmp_root=$(mktemp -d "${TMPDIR:-/tmp}/vibe-test.XXXXXX")
cleanup() {
  [[ $tmp_root == "${TMPDIR:-/tmp}"/vibe-test.* ]] || return
  rm -rf -- "${tmp_root:?}"
}
trap cleanup EXIT
payload=(install-target.sh vibe-direct.service vibe-api.service vibe-acp.socket vibe-acp@.service openai-proxy.py requirements.lock)

# --- syntax, dry runs and validation --------------------------------------------
bash -n "$script" || fail 'shell syntax'
deploy_dry=$tmp_root/dry; mkdir -p "$deploy_dry"
for file in "${payload[@]}"; do cp "$here/$file" "$deploy_dry/"; done
cp "$here/../hermes/direct-dispatch.py" "$deploy_dry/"
dry() { env "$@" bash "$deploy_dry/install-target.sh" --dry-run; }
out=$(dry ROUTER_URL=http://192.168.11.80:8000) || fail 'dry run'
[[ $out == *'install mistral-vibe 3.2.10 from PyPI in /opt/vibe/releases/3.2.10, every file checked against requirements.lock'* ]] ||
  fail "dry run omitted the pinned release or its check: $out"
[[ $out == *'provider osr (api_base http://127.0.0.1:8765/v1, no key), model osr/auto'* ]] || fail 'dry run omitted the osr provider'
[[ $out == *'with the router API key'* && $out == *'offering a tool'* ]] || fail 'dry run omitted the router check or chat probe'
[[ $out == *'install uv and uvx 0.12.1 from its GitHub release in /usr/local/bin'* && $out == *' gh'* ]] || fail "dry run tools: $out"
[[ $out == *'no OpenAI-compatible endpoint'* ]] || fail 'the chat endpoint is off by default in a guest run'
out=$(dry ROUTER_URL=http://r:8000 VIBE_VERSION=latest \
  HONCHO_URL=http://192.0.2.85:8000 OPEN_TERMINAL_URL=http://192.0.2.70:8000) || fail 'dry run with integrations'
[[ $out == *'install mistral-vibe latest from PyPI'*'not covered by requirements.lock'* ]] || fail "latest plan: $out"
[[ $out == *'check http://192.0.2.85:3000/mcp with this CT'\''s key'* && $out == *'MCP server open-terminal at http://192.0.2.70:8000/mcp'* ]] ||
  fail "integration plan: $out"
out=$(dry ROUTER_URL=http://r:8000 VIBE_API=true VIBE_API_PORT=4200 VIBE_API_PERMISSIONS=reject) || fail 'dry run with the chat endpoint'
[[ $out == *'create unprivileged user vibe-api'* && $out == *'OpenAI-compatible endpoint http://<CT IPv4>:4200/v1, model vibe, tool permissions: reject'* &&
   $out == *'/healthz and /v1/models (with the key) on port 4200'* ]] || fail "chat endpoint plan: $out"
pass 'dry runs plan the pinned release and its hashes, the osr provider, Honcho, Open Terminal and the chat endpoint'

refused() { if dry "$@" >/dev/null 2>&1; then fail "accepted: $*"; fi; }
refused ROUTER_URL=http://bad-host:8000/v1
msg=$(env -u ROUTER_URL bash "$deploy_dry/install-target.sh" --dry-run 2>&1 || true)
[[ $msg == *'ROUTER_URL is unset'* && $msg == *'provision-lxc.sh --reconfigure'* ]] || fail "missing router URL gives no recovery path: $msg"
for bad in 'VIBE_MODEL=bad model' VIBE_CONTEXT_LENGTH=16384 VIBE_CONTEXT_LENGTH=Auto VIBE_MAX_TOKENS=20000 VIBE_MAX_TOKENS=64 \
           'VIBE_VERSION=latest; rm' VIBE_VERSION=beta VIBE_VERSION=v3.2.10 VIBE_VERSION=3.2 HONCHO_URL=http://honcho/ \
           VIBE_API=yes VIBE_API_PORT=8765 VIBE_API_PORT=99999 VIBE_API_PERMISSIONS=ask; do
  refused ROUTER_URL=http://router:8000 "$bad"
done
refused ROUTER_URL=http://router:8000 VIBE_CONTEXT_LENGTH=32768 VIBE_MAX_TOKENS=20000
msg=$(ROUTER_URL=http://router:8000 VIBE_CONTEXT_LENGTH=8192 bash "$deploy_dry/install-target.sh" --dry-run 2>&1 || true)
[[ $msg == *'at least 32768'* ]] || fail "context refusal does not explain the minimum: $msg"
for file in openai-proxy.py direct-dispatch.py requirements.lock vibe-acp@.service; do
  mv "$deploy_dry/$file" "$tmp_root/away"
  msg=$(dry ROUTER_URL=http://router:8000 2>&1 || true)
  [[ $msg == *"Missing $file next to this script"* ]] || fail "missing $file: $msg"
  mv "$tmp_root/away" "$deploy_dry/$file"
done
pass 'invalid endpoint, model, context, output budget, releases, chat endpoint settings and missing files are refused'

# --- helpers in isolation ----------------------------------------------------------
# shellcheck disable=SC1090
source <(awk '/^# Install helpers/{c=1;next} /^# End install helpers\./{c=0} c' "$script")
for helper in settings_record env_file_update env_file_get models_has chat_probe_body error_message exact_version pypi_version \
              release_version launcher_script uv_asset uv_ok install_uv providers_json provider_ids provider_has vibe_config \
              config_choice subagent_file md_block subagent_text honcho_text acp_models kindi_target_names; do
  declare -F "$helper" >/dev/null || fail "helper extraction failed: $helper"
done
envf=$tmp_root/helper.env
printf '# keep me\nOTHER=1\nOSR_HONCHO_KEY=1\nOSR_HONCHO_KEY=2\n' > "$envf"
ENV_SET_OSR_HONCHO_KEY=abc ENV_SET_NEW='a=b c' ENV_UNSET_OTHER=1 env_file_update "$envf"
[[ $(< "$envf") == $'# keep me\nOSR_HONCHO_KEY=abc\nNEW=a=b c' ]] || fail "env_file_update: $(< "$envf")"
[[ $(env_file_get "$envf" OSR_HONCHO_KEY) == abc && -z $(env_file_get "$envf" NONE) ]] || fail env_file_get
pass 'the environment-file editor sets, removes and keeps lines'

exact_version 3.2.10 && exact_version 4.0.0rc1 && exact_version 3.2.10.post1 || fail exact_version
if exact_version latest || exact_version 3.2 || exact_version v3.2.10; then fail 'exact_version accepted a tag or a short version'; fi
[[ $(pypi_version <<< '{"info":{"version":"3.3.0"}}') == 3.3.0 ]] || fail pypi_version
if pypi_version <<< '<html>' >/dev/null; then fail 'a page that is not JSON gave a version'; fi
mkdir -p "$tmp_root/rel/bin"; printf '#!/bin/sh\n' | tee "$tmp_root/rel/bin/vibe" > "$tmp_root/rel/bin/vibe-acp"; chmod +x "$tmp_root"/rel/bin/*
[[ -z $(release_version "$tmp_root/rel") ]] || fail 'an unfinished release has a version'
echo 3.2.10 > "$tmp_root/rel/VERSION"
[[ $(release_version "$tmp_root/rel") == 3.2.10 && -z $(release_version "$tmp_root/none") ]] || fail release_version
# shellcheck disable=SC1090
source <(grep -E '^(DEFAULT_VIBE_VERSION|UV_VERSION|UV_SHA256_[A-Z0-9_]+)=' "$script")
# The hashes are those of the default release, and every package has some.
grep -qE "^mistral-vibe==${DEFAULT_VIBE_VERSION//./\\.} " "$here/requirements.lock" || fail 'requirements.lock is for another release'
python3 - "$here/requirements.lock" <<'PY' || fail 'requirements.lock has a package without a hash, or from elsewhere than PyPI'
import re, sys
text = open(sys.argv[1], encoding="utf-8").read().replace("\\\n", " ")
lines = [line for line in text.splitlines() if line.strip() and not line.startswith("#")]
assert len(lines) > 50 and all(re.match(r"[A-Za-z0-9._\[\]-]+==\S+ .*--hash=sha256:[0-9a-f]{64}", line) for line in lines)
PY
grep -q "^DEFAULT_VIBE_VERSION=$DEFAULT_VIBE_VERSION\$" "$here/provision-lxc.sh" || fail 'the provisioner offers another release'
pass 'releases: exact versions, the newest on PyPI, only finished ones count, and the default one has a hash for every package'

for machine in x86_64 aarch64; do
  [[ $(uv_asset "$machine") =~ ^uv-$machine-unknown-linux-musl\.tar\.gz\ [0-9a-f]{64}$ ]] || fail "uv_asset $machine"
done
if uv_asset riscv64; then fail 'a machine without a recorded uv got one'; fi
UV_DIR=$tmp_root/uv-ok; mkdir -p "$UV_DIR"
fake_uv() { printf '#!/bin/sh\necho "%s"\n' "$1" > "$UV_DIR/uv"; chmod +x "$UV_DIR/uv"; cp "$UV_DIR/uv" "$UV_DIR/uvx"; }
if uv_ok; then fail 'uv_ok without uv'; fi
fake_uv "uv $UV_VERSION (x86_64-unknown-linux-musl)"; uv_ok || fail uv_ok
fake_uv "uv ${UV_VERSION}0"; if uv_ok; then fail 'uv_ok accepted another version'; fi
pass 'uv: a file and checksum for each machine, and only the pinned version counts'

printf '{"data":[{"id":"qwen3:32b"},{"id":"auto","context_length":131072},{"id":"small","context_length":32768},{"id":"tiny","context_length":12000}]}' > "$tmp_root/osr.json"
printf '{"data":[{"id":"tool-model","context_length":262144}]}' > "$tmp_root/strata.json"
printf '{"strata-down":[{"id":"kept","context":65536}],"gone":[]}' > "$tmp_root/prev.json"
providers_json auto 32768 "$tmp_root/prev.json" "osr=$tmp_root/osr.json" "strata-a=$tmp_root/strata.json" strata-down=- never-listed=- > "$tmp_root/new.json"
[[ $(< "$tmp_root/new.json") == '{"osr":[{"context":131072,"id":"auto"},{"context":65536,"id":"qwen3:32b"},{"context":32768,"id":"small"}],"strata-a":[{"context":262144,"id":"tool-model"}],"strata-down":[{"context":65536,"id":"kept"}]}' ]] ||
  fail "providers_json: $(< "$tmp_root/new.json")"
[[ $(providers_json 65536 32768 - "osr=$tmp_root/osr.json") == *'{"context":65536,"id":"tiny"}'* ]] || fail 'a fixed window'
printf '{"data":[]}' > "$tmp_root/empty.json"
[[ $(providers_json 65536 32768 - "osr=$tmp_root/empty.json") == '{}' ]] || fail 'a provider without models'
[[ $(provider_ids < "$tmp_root/new.json" | paste -sd' ') == 'osr strata-a strata-down' ]] || fail provider_ids
provider_has "$tmp_root/new.json" small || fail provider_has
if provider_has "$tmp_root/new.json" tiny; then fail 'provider_has found a model with too little context'; fi
printf 'strata-a=strata+http://10.0.0.9:8080\nkindi-k=kindi+http://10.0.0.14:8093\n' > "$tmp_root/targets"
[[ $(kindi_target_names "$tmp_root/targets") == kindi-k ]] || fail kindi_target_names
pass 'providers: osr lists auto first, models below the minimum are left out, a server that is down keeps its models; Kindi targets found'

VB_OT_URL=http://192.0.2.70:8000 VB_HONCHO_MCP=http://192.0.2.85:3000/mcp VB_HONCHO_WORKSPACE=vibe-284 \
  vibe_config "$tmp_root/new.json" http://127.0.0.1:8765 auto 8192 1800 > "$tmp_root/osr.toml" || fail vibe_config
python3 - "$tmp_root/osr.toml" <<'PY' || fail "configuration: $(cat "$tmp_root/osr.toml")"
import sys, tomllib
c = tomllib.load(open(sys.argv[1], "rb"))
assert c["active_model"] == "osr/auto" and c["agent_max_output_tokens"] == 8192 and c["api_timeout"] == 1800
for key in ("enable_builtin_models", "enable_model_catalog", "enable_connectors", "enable_telemetry", "enable_update_checks"):
    assert c[key] is False, key
assert c["utility_models"]["title"] == "osr/small"
assert {p["name"]: p["api_base"] for p in c["providers"]} == {
    "osr": "http://127.0.0.1:8765/v1", "strata-a": "http://127.0.0.1:8765/t/strata-a/v1",
    "strata-down": "http://127.0.0.1:8765/t/strata-down/v1"}
m = {x["alias"]: x for x in c["models"]}
assert list(m) == ["osr/auto", "osr/qwen3:32b", "osr/small", "strata-a/tool-model", "strata-down/kept"]
assert all(not x["supports_images"] for x in m.values())
for x in m.values():     # a reply and the summary always fit after the history is shortened
    assert x["max_output_tokens"] == 8192 and 0 < x["auto_compact_threshold"] <= x["max_context_length"] - 8192, x
assert m["osr/auto"]["auto_compact_threshold"] == 98304 and m["osr/small"]["auto_compact_threshold"] == 24576
s = {x["name"]: x for x in c["mcp_servers"]}
assert s["open-terminal"]["url"] == "http://192.0.2.70:8000/mcp" and s["open-terminal"]["tool_timeout_sec"] == 660
assert s["open-terminal"]["auth"] == {"type": "static", "api_key_env": "OSR_OPEN_TERMINAL_KEY"}
assert s["honcho"]["auth"] == {"type": "static", "api_key_env": "OSR_HONCHO_KEY",
                               "headers": {"X-Honcho-Workspace-ID": "vibe-284", "X-Honcho-Plugin": "osr-vibe"}}
PY
[[ $(config_choice <<< 'active_model = "mine"') == mine && -z $(config_choice <<< 'theme = "x"') && -z $(config_choice <<< '= broken') ]] || fail config_choice
subagent_file explore subagent > "$tmp_root/explore.toml"; subagent_file worker qwen3:32b > "$tmp_root/worker.toml"
python3 - "$tmp_root" <<'PY' || fail 'subagent files'
import sys, tomllib
e, w = (tomllib.load(open(f"{sys.argv[1]}/{n}.toml", "rb")) for n in ("explore", "worker"))
assert e["agent_type"] == w["agent_type"] == "subagent" and e["active_model"] == "osr/subagent" and w["active_model"] == "osr/qwen3:32b"
assert e["enabled_tools"] == ["grep", "read_file", "skill"] and "enabled_tools" not in w
PY
pass 'the configuration: providers, models with their windows, no key, nothing sent to Mistral; the subagent types and their model'

printf '# Mine\n\nBe brief.\n' > "$tmp_root/a.md"; : > "$tmp_root/none"
honcho_text ws-1 > "$tmp_root/h1"; honcho_text ws-2 > "$tmp_root/h2"
md_block osr-honcho "$tmp_root/a.md" "$tmp_root/h1" > "$tmp_root/b.md"; md_block osr-honcho "$tmp_root/b.md" "$tmp_root/h2" > "$tmp_root/c.md"
[[ $(head -n 3 "$tmp_root/c.md") == $'# Mine\n\nBe brief.' && $(grep -c 'osr-honcho:begin' "$tmp_root/c.md") == 1 ]] || fail "Honcho block: $(cat "$tmp_root/c.md")"
# shellcheck disable=SC2016  # literal backticks
grep -q 'Workspace: `ws-2`' "$tmp_root/c.md" && ! grep -q ws-1 "$tmp_root/c.md" || fail 'the workspace was not replaced'
printf '\nAfter.\n' >> "$tmp_root/c.md"
[[ $(md_block osr-honcho "$tmp_root/c.md" "$tmp_root/none") == $'# Mine\n\nBe brief.\n\nAfter.' ]] || fail 'Honcho block removed'
[[ -z $(md_block osr-honcho "$tmp_root/none" "$tmp_root/none") ]] || fail 'nothing became something'
pass 'AGENTS.md: managed blocks, replaced and removed; the rest is the user'"'"'s'

# settings_record reads these globals.
# shellcheck disable=SC2034
ROUTER_URL=http://r:8000 VIBE_MODEL=auto VIBE_CONTEXT_LENGTH=65536 VIBE_MAX_TOKENS=8192 VIBE_VERSION=latest want_version=3.3.0 VIBE_SUBAGENT_MODEL=subagent subagent_offered=true
# shellcheck disable=SC2034
backend_keys_sha256=none targets_sha256=none honcho_workspace=none providers_sha256=p config_sha256=c unit_sha256=u HONCHO_URL='' honcho_key_sha256=none
# shellcheck disable=SC2034
OPEN_TERMINAL_URL='' ot_key_sha256=none VIBE_API=true VIBE_API_PORT=4111 VIBE_API_PERMISSIONS=allow
api_key_sha256=$(printf 'api-secret' | sha256sum | cut -d' ' -f1)
router_key_sha256=$(printf 'sk-secret-key' | sha256sum | cut -d' ' -f1)
record=$(settings_record)
[[ $record == *"ROUTER_KEY_SHA256=$router_key_sha256"* && $record == *"API_KEY_SHA256=$api_key_sha256"* ]] || fail 'the settings record holds no key hash'
[[ $record == *$'\nVIBE_CONTEXT_LENGTH=65536\n'* && $record == *$'\nVIBE_VERSION=latest\nVIBE_RELEASE=3.3.0\n'* &&
   $record == *$'\nVIBE_API=true\nVIBE_API_PORT=4111\nVIBE_API_PERMISSIONS=allow\n'* ]] ||
  fail 'the dispatcher, the provisioner and upgrade-all read these from the record'
printf '{"data":[{"id":"auto"},{"id":"qwen3:32b"}]}' | models_has qwen3:32b || fail models_has
chat_probe_body auto | python3 -c 'import json,sys; b=json.load(sys.stdin); assert b["tools"] and b["model"]=="auto"' ||
  fail 'the chat probe must offer a tool'
[[ $(printf '{"error":{"message":"m does not support tools"}}' | error_message) == 'm does not support tools' ]] || fail error_message
VB_USER=vibe VB_HOME=/home/vibe OPT_DIR=/opt/vibe launcher_script > "$tmp_root/launcher"
sh -n "$tmp_root/launcher" && grep -q 'exec runuser -u vibe -- env -i -C /home/vibe/workspace HOME=/home/vibe ' "$tmp_root/launcher" &&
  grep -qx 'exec /opt/vibe/current/bin/vibe "$@"' "$tmp_root/launcher" || fail "launcher: $(cat "$tmp_root/launcher")"
pass 'settings, model listing, the tool probe body, error parsing and the launcher'

direct=$here/vibe-direct.service
grep -qx 'User=vibe-direct' "$direct" || fail 'the dispatcher runs as its own account'
grep -qx 'ExecStart=/usr/bin/python3 /usr/local/lib/vibe-direct.py' "$direct" || fail 'dispatcher ExecStart'
grep -qx 'Environment=DIRECT_ETC=/etc/vibe-target' "$direct" &&
  grep -qx 'Environment=DIRECT_SECRETS_FILE=/etc/vibe-target/router.env' "$direct" &&
  grep -qx 'Environment=DIRECT_CONTEXT_SETTING=VIBE_CONTEXT_LENGTH' "$direct" &&
  grep -qx 'Environment=DIRECT_AUTO_MIN_CONTEXT=32768' "$direct" || fail 'dispatcher files'
api_unit=$here/vibe-api.service
grep -qx 'User=vibe-api' "$api_unit" || fail 'the chat endpoint runs as its own account'
grep -qx 'ExecStart=/usr/bin/python3 /usr/local/lib/vibe-api.py' "$api_unit" || fail 'chat endpoint ExecStart'
grep -qx 'EnvironmentFile=/etc/vibe-target/api.env' "$api_unit" && grep -qx 'Requires=vibe-acp.socket' "$api_unit" &&
  grep -qx 'StateDirectory=vibe-api' "$api_unit" && grep -qx 'ProtectHome=true' "$api_unit" || fail 'chat endpoint files and sandbox'
grep -qi -e 'password=' -e 'api_key=' <(grep -v '^#' "$api_unit") && fail 'a secret is in the chat endpoint unit'
socket=$here/vibe-acp.socket acp=$here/vibe-acp@.service
grep -qx 'SocketGroup=vibe-api' "$socket" && grep -qx 'SocketMode=0660' "$socket" && grep -qx 'Accept=yes' "$socket" || fail 'who may reach the agent'
grep -qx 'User=vibe' "$acp" && grep -qx 'ProtectHome=read-only' "$acp" && grep -qx 'ReadWritePaths=/home/vibe' "$acp" &&
  grep -qx 'StandardInput=socket' "$acp" || fail 'the agent unit'
# Vibe takes input on a socket that is its stdout too for a closed connection.
grep -qx "ExecStart=/bin/bash -c 'exec /opt/vibe/current/bin/vibe-acp < <(exec cat) > >(exec cat)'" "$acp" || fail 'Vibe must get pipes, not the socket'
grep -q '^MemoryDenyWriteExecute' "$acp" && fail 'the JavaScript JIT needs writable executable memory'
pass 'the units run hardened, the dispatcher and chat endpoint apart from the agent, and carry no secret'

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
for command_name in chown sleep apt-get gh; do stub "$command_name" 'exit 0'; done
# sha256sum --check: the fake uv release passes for the recorded sum of this machine.
cat > "$bin/sha256sum" <<'SUM'
#!/usr/bin/env bash
[[ $1 == --check ]] || exec /usr/bin/sha256sum "$@"
read -r sum file
echo "sha256sum --check $sum" >> "$FAKE_LOG"
[[ -s $file && -z ${FAKE_UV_TAMPERED:-} ]]
SUM
chmod +x "$bin/sha256sum"
# uv: "installs" the stand-in Vibe below. install-target.sh runs it with an empty
# environment, so what it should do is in files of the state directory.
mkdir -p "$tmp_root/uv-release/uv-any"
cat > "$tmp_root/uv-release/uv-any/uv" <<UV
#!/usr/bin/env bash
state=$state log=$log fake=$tmp_root/fake-vibe
UV
cat >> "$tmp_root/uv-release/uv-any/uv" <<'UV'
[[ $1 != --version ]] || { echo 'uv 0.12.1 (test)'; exit 0; }
echo "uv $*" >> "$log"
env | grep -v -E '^(UV_|HOME=|PATH=|PWD=|SHLVL=|_=)' | sed 's/^/uv-env /' >> "$log"
case $1 in
  venv) dir=${*: -1}; mkdir -p "$dir/bin"; touch "$dir/bin/python" ;;
  pip)
    version=3.2.10
    while (( $# )); do
      case $1 in --python) dir=${2%/bin/python} ;; mistral-vibe==*) version=${1#*==} ;; esac
      shift
    done
    if [[ -e $state/uv-fails ]]; then echo 'error: hash mismatch' >&2; exit 1; fi
    printf '#!/bin/sh\necho "vibe %s"\n' "$version" > "$dir/bin/vibe"
    if [[ -e $state/broken-$version ]]; then printf '#!/bin/sh\necho "cannot start" >&2\nexit 1\n' > "$dir/bin/vibe-acp"
    else cp "$fake" "$dir/bin/vibe-acp"; fi
    chmod +x "$dir"/bin/vibe* ;;
esac
UV
chmod +x "$tmp_root/uv-release/uv-any/uv"
cp "$tmp_root/uv-release/uv-any/uv" "$tmp_root/uv-release/uv-any/uvx"
tar -czf "$tmp_root/uv.tar.gz" -C "$tmp_root/uv-release" uv-any
export FAKE_UV_FILE=$tmp_root/uv.tar.gz
# The stand-in Vibe: its models are those of config.d, the user's config.toml wins.
cat > "$tmp_root/fake-vibe" <<'VIBE'
#!/usr/bin/env python3
import glob, json, os, sys, tomllib
home = os.environ["HOME"] + "/.vibe"
if any(k.startswith("VIBE_") for k in os.environ): sys.exit("the installer's settings reached Vibe")
config = {"models": []}
for path in sorted(glob.glob(home + "/config.d/*.toml")) + [home + "/config.toml"]:
    if os.path.exists(path):
        try: part = tomllib.load(open(path, "rb"))
        except ValueError as e: sys.exit(f"bad {path}: {e}")
        config["models"] += part.pop("models", [])
        config.update(part)
models = [m["alias"] for m in config["models"]]
for line in sys.stdin:
    m = json.loads(line)
    result = {"session/new": {"sessionId": "s1", "configOptions": [{"id": "model", "currentValue": config.get("active_model"),
              "options": [{"value": x} for x in models]}]}}.get(m["method"], {})
    print(json.dumps({"jsonrpc": "2.0", "id": m["id"], "result": result}), flush=True)
VIBE
chmod +x "$tmp_root/fake-vibe"
stub useradd 'name=${*: -1}; touch "$FAKE_STATE/user-$name"; [[ $* == *--system* ]] || mkdir -p "$VB_HOME"'
stub id 'name=${*: -1}; [[ -e $FAKE_STATE/user-$name ]]'
stub getent '[[ $1 == passwd && -e $FAKE_STATE/user-vibe ]] && printf "vibe:x:1000:1000::%s:/bin/bash\n" "$VB_HOME"'
# runuser -u USER -- CMD: run CMD as the caller. What it was given is in the log.
stub runuser '[[ "$1 $2 $3 $4 $5" == "-u vibe -- env -i" ]] || exit 98; shift 3; exec "$@"'
# install: drop -o/-g (the accounts do not exist here).
stub install 'a=(); while (( $# )); do case $1 in -o|-g) shift 2;; *) a+=("$1"); shift;; esac; done; exec /usr/bin/install "${a[@]}"'
stub systemctl 'verb=$1; now=0; shift
for unit in "$@"; do
  case $unit in
    --now) now=1; continue ;; --*) continue ;;
    vibe-direct.service) file=$FAKE_STATE/direct-active ;;
    vibe-api.service) file=$FAKE_STATE/api-active ;;
    vibe-acp.socket) file=$FAKE_STATE/acp-active ;;
    *) continue ;;
  esac
  case $verb in
    is-active) [[ -e $file ]]; exit ;;
    stop) unlink "$file" 2>/dev/null ;;
    restart|start) touch "$file" ;;
    disable) (( ! now )) || unlink "$file" 2>/dev/null ;;
  esac
done; exit 0'
# curl: the router, the local dispatcher, PyPI, Honcho, Open Terminal and the chat endpoint.
cat > "$bin/curl" <<'CURL'
#!/usr/bin/env python3
import json, os, sys
args = sys.argv[1:]
log, state = os.environ["FAKE_LOG"], os.environ["FAKE_STATE"]
with open(log, "a") as f:
    f.write("curl " + " ".join(args) + "\n")
out = fmt = data = None
headers, url, fail_flag = [], None, False
i = 0
while i < len(args):
    a = args[i]
    if a in ("-o", "-w", "-H", "--data-binary", "--max-time", "--proto"):
        v = args[i + 1]; i += 2
        if a == "-o": out = v
        elif a == "-w": fmt = v
        elif a == "-H": headers.append(open(v[1:]).read().strip() if v.startswith("@") else v)
        elif a == "--data-binary": data = open(v[1:]).read()
        continue
    if a == "--fail": fail_flag = True
    if a.startswith("http"):
        url = a
    i += 1
def header(prefix):
    return next((h.split(" ", 2)[2] for h in headers if h.lower().startswith(prefix)), "")
bearer = header("authorization: bearer ")
etc = os.environ["VB_ETC"]
def kv(path, key):
    try:
        for line in open(path):
            k, _, v = line.rstrip("\n").partition("=")
            if k == key: return v
    except FileNotFoundError:
        pass
    return ""
def reply(status, body):
    if fail_flag and status >= 400:
        sys.stderr.write(f"curl: (22) The requested URL returned error: {status}\n")
        sys.exit(22)
    if out:
        with open(out, "wb") as f:
            f.write(body if isinstance(body, bytes) else (body if isinstance(body, str) else json.dumps(body)).encode())
    if fmt:
        sys.stdout.write(str(status))
    sys.exit(0)
def refused():
    sys.stderr.write("curl: (7) Failed to connect\n")
    if fmt: sys.stdout.write("000")
    sys.exit(7)
if url == "https://pypi.org/pypi/mistral-vibe/json":
    if os.environ.get("FAKE_PYPI_DOWN"): refused()
    reply(200, {"info": {"version": os.environ.get("FAKE_PYPI_VERSION", "3.3.0")}})
if url.startswith("https://github.com/astral-sh/uv/releases/download/"):
    if os.environ.get("FAKE_UV_DOWN"): refused()
    reply(200, open(os.environ["FAKE_UV_FILE"], "rb").read())
router = os.environ.get("FAKE_ROUTER_URL", "http://192.168.11.80:8000")
terminal = os.environ.get("FAKE_OT_URL", "http://192.0.2.70:8000")
honcho = "http://192.0.2.85:3000"
if url.startswith(honcho):
    if os.environ.get("FAKE_HONCHO_DOWN"): refused()
    if url.endswith("/osr/v1/whoami"):
        if os.environ.get("FAKE_HONCHO_NO_GATEWAY"): reply(404, {"detail": "Not Found"})
        if bearer == os.environ.get("FAKE_HONCHO_BAD_KEY", "-"): reply(401, {"detail": "Invalid API key"})
        reply(200, {"client": "vibe-284", "user": None, "workspace": "vibe-284", "per_user": False})
    if url.endswith("/mcp"):
        if json.loads(data)["method"] != "initialize" or not any(h.startswith("Authorization") for h in headers): reply(400, {})
        reply(200, 'event: message\ndata: {"result":{"protocolVersion":"2025-06-18"}}\n\n')
if url.startswith(terminal):
    if os.environ.get("FAKE_OT_DOWN"): refused()
    if url.endswith("/osr/v1/whoami"):
        if bearer != os.environ.get("FAKE_OT_KEY", "ot-key-0123456789abcdef"):
            reply(401, {"detail": "Invalid API key"})
        reply(200, {"client": "vibe-284", "user": "default", "workspace": "0123456789abcdef"})
if url.startswith(router):
    if os.environ.get("FAKE_ROUTER_DOWN"): refused()
    if bearer != os.environ.get("FAKE_ROUTER_KEY", ""):
        reply(401, {"error": {"message": "Invalid or missing API key", "code": "invalid_api_key"}})
    if url.endswith("/v1/models"):
        ids = os.environ.get("FAKE_MODELS", "auto,small,large,qwen3:32b").split(",")
        reply(200, {"object": "list", "data": [{"id": m} for m in ids]})
if url.startswith("http://127.0.0.1:8765"):
    if not os.path.exists(os.path.join(state, "direct-active")): refused()
    path = url[len("http://127.0.0.1:8765"):]
    if path == "/healthz": reply(200, {"status": "ok"})
    if path == "/v1/models":
        ids = os.environ.get("FAKE_DIRECT_MODELS", "auto,small,qwen3:32b,subagent").split(",")
        reply(200, {"object": "list", "data": [{"id": m} for m in ids]})
    if path.startswith("/t/") and path.endswith("/v1/models"):
        name = path.split("/")[2]
        if name in os.environ.get("FAKE_TARGET_DOWN", "").split(","):
            reply(502, {"error": {"message": f"Direct target {name} did not list its models"}})
        reply(200, {"object": "list", "data": [{"id": f"{name}-model", "owned_by": name}]})
    if path == "/v1/chat/completions":
        with open(os.path.join(state, "probe.json"), "w") as f: f.write(data or "")
        status = int(os.environ.get("FAKE_CHAT_STATUS", "200"))
        if status != 200:
            reply(status, {"error": {"message": os.environ.get("FAKE_CHAT_ERROR", "boom")}})
        reply(200, {"choices": [{"message": {"role": "assistant", "content": "ready"}}]})
api_env = os.path.join(etc, "api.env")
if url.startswith("http://127.0.0.1:") and os.path.exists(api_env) and \
        url.split(":")[2].split("/")[0] == kv(api_env, "VIBE_API_PORT"):
    # The chat endpoint: runs while its unit is active, healthy with the agent's socket, with
    # the key of its environment file.
    if not os.path.exists(os.path.join(state, "api-active")) or os.environ.get("FAKE_API_DOWN"): refused()
    path = "/" + url.split("/", 3)[3]
    if path == "/healthz":
        reply(200 if os.path.exists(os.path.join(state, "acp-active")) else 503, {"status": "ok"})
    if bearer != kv(api_env, "VIBE_API_KEY") or not bearer:
        reply(401, {"error": {"message": "Invalid API key"}})
    if path == "/v1/models":
        reply(200, {"object": "list", "data": [{"id": kv(api_env, "VIBE_API_MODEL") or "vibe"}]})
sys.stderr.write(f"fake curl: unexpected {url}\n")
sys.exit(22)
CURL
chmod +x "$bin/curl"
if ! command -v openssl >/dev/null; then
  stub openssl 'python3 -c "import secrets; print(secrets.token_hex(32))"'
fi

deploy=$tmp_root/deploy
home=$tmp_root/home/vibe
etc=$tmp_root/etc/vibe-target
opt=$tmp_root/opt/vibe
units=$tmp_root/systemd
reset_tree() {
  rm -rf -- "${deploy:?}" "${tmp_root:?}/home" "${tmp_root:?}/etc" "${tmp_root:?}/opt" "${tmp_root:?}/usr" "${units:?}" "${state:?}"/* "${log:?}"
  mkdir -p "$deploy" "$units" "$tmp_root/etc"
  local file
  for file in "${payload[@]}"; do cp "$here/$file" "$deploy/"; done
  cp "$here/../hermes/direct-dispatch.py" "$deploy/"
  : > "$log"
}
router_key=sk-router-0123456789abcdef
push_key() { printf '%s\n' "$router_key" > "$deploy/router-api-key"; chmod 0600 "$deploy/router-api-key"; }
# guest [VAR=value ...]: run the deployed installer in the fake tree.
guest() {
  env PATH="$bin:$PATH" VB_HOME="$home" VB_ETC="$etc" OPT_DIR="$opt" BIN_FILE="$tmp_root/usr/local/bin/vibe" UV_DIR="$tmp_root/usr/local/bin" \
    UNIT_DIR="$units" DIRECT_LIB="$tmp_root/vibe-direct.py" API_LIB="$tmp_root/vibe-api.py" \
    LOCK_FILE="$tmp_root/etc/vibe-target.lock" HEALTH_TIMEOUT=2 \
    FAKE_ROUTER_KEY="$router_key" \
    ROUTER_URL=http://192.168.11.80:8000 "$@" \
    bash "$deploy/install-target.sh" 2>&1
}
kv() { awk -v k="$1" -F= '$1==k {sub(/^[^=]*=/,""); print; exit}' "$2"; }
# toml FILE EXPRESSION: EXPRESSION over the parsed FILE (c; its models m and MCP servers s by name).
toml() { python3 -c 'import json, sys, tomllib
c = tomllib.load(open(sys.argv[1], "rb"))
m = {x["alias"]: x for x in c.get("models", [])}; s = {x["name"]: x for x in c.get("mcp_servers", [])}
v = eval(sys.argv[2]); print(v if isinstance(v, str) else json.dumps(v))' "$1" "$2"; }
vibe=$home/.vibe
config=$vibe/config.d/osr.toml
running() { basename -- "$(readlink "$opt/current")"; }

# 1. A uv or packages that do not match their checksums change nothing.
reset_tree; push_key
out=$(guest FAKE_UV_TAMPERED=1) && fail 'a uv with another checksum was installed'
[[ $out == *'does not have the recorded SHA-256'*'uv 0.12.1 could not be installed'*'was not changed'* ]] || fail "uv checksum message: $out"
[[ ! -e $tmp_root/usr/local/bin/uv && ! -e $opt/current ]] || fail 'a refused uv was installed'
out=$(guest FAKE_UV_DOWN=1) && fail 'the install went on without uv'
[[ $out == *'uv 0.12.1 could not be installed'* ]] || fail "uv download message: $out"
touch "$state/uv-fails"
out=$(guest) && fail 'packages that do not match were installed'
[[ $out == *'hash mismatch'*'could not be installed'*'was not changed'* ]] || fail "hash message: $out"
[[ ! -e $opt/current && -z $(ls -A "$opt/releases") && ! -e $units/vibe-direct.service ]] || fail 'a refused release left files behind'
pass 'a uv or packages with another checksum, or no download, stop the run before anything is configured'

# 2. A fresh install.
reset_tree; push_key
out=$(guest) || fail "fresh install: $out"
grep -q '^apt-get install .* gh$' "$log" || fail 'the GitHub CLI was not installed'
grep -q "^curl .*/uv/releases/download/0.12.1/uv-$(uname -m)-unknown-linux-musl.tar.gz\$" "$log" &&
  grep -qx "sha256sum --check $(uv_asset "$(uname -m)" | cut -d' ' -f2)" "$log" || fail 'uv was not checked against its recorded checksum'
grep -q '^uv pip install .*--only-binary :all: .*--require-hashes -r .*/requirements.lock$' "$log" || fail 'the packages were not checked against the recorded hashes'
grep '^uv-env ' "$log" && fail 'this script'"'"'s environment reached uv'
[[ $(running) == 3.2.10 && $(release_version "$opt/current") == 3.2.10 && -z $(find "$opt" -perm /022 ! -type l) ]] || fail 'the release, or it is writable'
[[ $(stat -c %a "$tmp_root/usr/local/bin/vibe") == 755 ]] && grep -q "$opt/current/bin/vibe" "$tmp_root/usr/local/bin/vibe" || fail 'the launcher'
[[ $(toml "$config" 'c["active_model"]') == osr/auto && $(toml "$config" 'list(m)') == '["osr/auto", "osr/qwen3:32b", "osr/small", "osr/subagent"]' &&
   $(toml "$config" 'c["api_timeout"]') == 1800 && $(toml "$config" 'list(s)') == '[]' ]] || fail "config: $(cat "$config")"
[[ $(stat -c %a "$config") == 600 && $(stat -c %a "$vibe/.env") == 600 && ! -e $vibe/config.toml ]] || fail 'modes, or the user'"'"'s file was made'
[[ $(toml "$vibe/agents/worker.toml" 'c["active_model"]') == osr/subagent ]] && grep -q 'osr-subagents:begin' "$vibe/AGENTS.md" || fail 'subagents'
[[ $(kv ROUTER_API_KEY "$etc/router.env") == "$router_key" && $(stat -c %a "$etc/router.env") == 640 ]] || fail 'ROUTER_API_KEY not kept for the dispatcher'
grep -q 'chown root:vibe-direct .*/router.env' "$log" || fail 'the router key is not owned by the dispatcher account'
grep -rq "$router_key" "$home" "$etc/settings" && fail 'the router key is where the agent or the record can show it'
[[ ! -e $deploy/router-api-key ]] || fail 'the pushed router key was not removed'
[[ -f $units/vibe-direct.service && -e $state/direct-active && ! -e $units/vibe-api.service ]] || fail 'dispatcher not started, or a chat endpoint nobody asked for'
cmp -s "$tmp_root/vibe-direct.py" "$here/../hermes/direct-dispatch.py" || fail "the Hermes target's dispatcher was not installed"
grep -q '^VIBE_CONTEXT_LENGTH=auto$' "$etc/settings" && grep -q '^VIBE_RELEASE=3.2.10$' "$etc/settings" || fail 'the settings record'
grep -q '=pending$' "$etc/settings" && fail 'the final settings record was not written'
grep '^curl ' "$log" | grep -q -e "$router_key" && fail 'a secret was passed to curl in argv'
python3 -c 'import json,sys; b=json.load(open(sys.argv[1])); assert b["tools"]' "$state/probe.json" || fail 'the chat probe did not offer a tool'
[[ $out == *'In this CT: vibe'* ]] || fail "summary: $out"
pass 'fresh install: the pinned release by its hashes, providers and default model, subagents, the router key kept apart'

# 3. Unchanged: nothing to do. Changed by hand, or a missing uv: put right.
: > "$log"
out=$(guest) || fail "rerun: $out"
[[ $out == *'nothing to do'* ]] || fail "unchanged rerun did work: $out"
grep -qE '^(apt-get|uv|systemctl (restart|stop))' "$log" && fail 'unchanged rerun touched packages or the units'
echo '# broken' > "$config"
out=$(guest) || fail "changed by hand: $out"
[[ $out != *'nothing to do'* && $(toml "$config" 'c["active_model"]') == osr/auto ]] || fail "a changed osr.toml was left alone: $out"
unlink "$tmp_root/usr/local/bin/uvx"; : > "$log"
out=$(guest) || fail "uv added: $out"
[[ $out != *'nothing to do'* && -x $tmp_root/usr/local/bin/uvx ]] || fail "an installation without uv was left alone: $out"
grep -q '^uv pip' "$log" && fail 'adding uv installed Vibe again'
pass 'an unchanged, healthy installation is left alone; a changed osr.toml or a missing uv is put right'

# 4. A new pool model, then a rotated router key: applied without an install.
: > "$log"
out=$(guest FAKE_DIRECT_MODELS=auto,small,qwen3:32b,gemma4:27b,subagent) || fail "new model: $out"
[[ $(toml "$config" '"osr/gemma4:27b" in m') == true ]] || fail 'the new model is not in provider osr'
router_key=sk-router-rotated-999999
push_key
out=$(guest FAKE_DIRECT_MODELS=auto,small,qwen3:32b,gemma4:27b,subagent) || fail "rotation: $out"
[[ $(kv ROUTER_API_KEY "$etc/router.env") == "$router_key" ]] || fail 'the rotated key was not applied'
grep -q '^uv pip' "$log" && fail 'a model change or key rotation installed Vibe again'
pass 'a pool model and a rotated router key are applied on rerun, keeping the release'

# 5. The router rejects the key; a router that needs a key gets none.
before=$(cat "$config" "$etc/router.env")
out=$(guest FAKE_ROUTER_KEY=sk-router-something-else) && fail 'a rejected key was accepted'
[[ $out == *'rejected the API key'*'--reconfigure'* ]] || fail "rejected key message: $out"
[[ $(cat "$config" "$etc/router.env") == "$before" ]] || fail 'a rejected key changed the configuration'
reset_tree
out=$(guest) && fail 'a missing key was accepted'
[[ $out == *'requires its API key'* ]] || fail "missing key message: $out"
grep -q '^apt-get install' "$log" && fail 'packages installed before the probe'
pass 'a key the router rejects, or no key at all, stops the run before anything changes'

# 6. The direct tool probe fails: rolled back; it can be skipped.
reset_tree; push_key
out=$(guest FAKE_CHAT_STATUS=400 FAKE_CHAT_ERROR='gemma3:12b does not support tools') && fail 'a failed tool probe was accepted'
[[ $out == *'Direct model-server chat probe failed'*'does not support tools'* ]] || fail "probe message: $out"
[[ ! -e $etc/settings && ! -e $state/direct-active && ! -e $opt/current && ! -d $opt/releases/3.2.10 && ! -e $config ]] ||
  fail 'settings, dispatcher or the new release kept after a failed probe'
[[ -e $deploy/router-api-key ]] || fail 'the key file must stay for a retry'
unlink "$state/probe.json"
out=$(guest FAKE_CHAT_STATUS=400 VIBE_SKIP_CHAT_PROBE=true) || fail "skip probe: $out"
[[ ! -e $state/probe.json ]] || fail 'VIBE_SKIP_CHAT_PROBE still sent a chat request'
pass 'a failed direct tool-call probe rolls back the settings and the new release; it can be skipped explicitly'

# 7. Unknown model, unreachable router or PyPI, a model the dispatcher cannot use.
reset_tree; push_key
out=$(guest VIBE_MODEL=nope:1b) && fail 'an unadvertised model was accepted'
[[ $out == *"does not advertise model 'nope:1b'"* ]] || fail "model message: $out"
out=$(guest FAKE_ROUTER_DOWN=1) && fail 'an unreachable router was accepted'
[[ $out == *'unreachable'* ]] || fail "unreachable message: $out"
out=$(guest VIBE_MODEL=large) && fail 'a model without tools or context was accepted'
[[ $out == *"does not offer VIBE_MODEL 'large'"* ]] || fail "unusable model message: $out"
out=$(guest FAKE_PYPI_DOWN=1 VIBE_VERSION=latest) && fail 'an unreachable PyPI was accepted'
[[ $out == *'Could not read the newest Mistral Vibe release'* ]] || fail "PyPI message: $out"
pass 'an unadvertised model, an unreachable router or PyPI, or a model the dispatcher refuses is reported'

# 8. Releases: an upgrade swaps the running one and keeps the one before; one
# that does not start is rolled back.
reset_tree; push_key
guest >/dev/null || fail 'setup for the upgrade'
out=$(guest VIBE_VERSION=3.2.11) || fail "upgrade: $out"
[[ $(running) == 3.2.11 && -d $opt/releases/3.2.10 ]] || fail 'the upgrade did not switch to 3.2.11 and keep 3.2.10'
grep -q '^uv pip install .*mistral-vibe==3.2.11$' "$log" || fail 'the named release was not installed'
prev=$(cat "$config" "$etc/settings" "$vibe/.env" "$vibe/AGENTS.md"); touch "$state/broken-3.3.0"
out=$(guest VIBE_VERSION=3.3.0 VIBE_MAX_TOKENS=4096) && fail 'a release that does not start was accepted'
[[ $out == *'Vibe does not start with this configuration'*'restored and running again'* ]] || fail "upgrade rollback message: $out"
[[ $(running) == 3.2.11 && ! -e $opt/releases/3.3.0 && $(cat "$config" "$etc/settings" "$vibe/.env" "$vibe/AGENTS.md") == "$prev" && -e $state/direct-active ]] ||
  fail 'the rollback did not put the release, configuration and dispatcher back'
out=$(guest VIBE_VERSION=3.2.12) || fail "second upgrade: $out"
[[ $(running) == 3.2.12 && -d $opt/releases/3.2.11 && ! -e $opt/releases/3.2.10 ]] || fail 'only the running and the previous release are kept'
# What an interrupted install left is not taken for a release.
unlink "$opt/releases/3.2.11/VERSION"; touch "$opt/releases/3.2.11/leftover"
out=$(guest VIBE_VERSION=3.2.11) || fail "after an interrupted install: $out"
[[ $(running) == 3.2.11 && ! -e $opt/releases/3.2.11/leftover ]] || fail 'an unfinished release was used'
pass 'an upgrade swaps in the new release; one that does not start is rolled back; two releases are kept; an unfinished one is made again'

# 9. latest is resolved, recorded exactly and followed.
reset_tree; push_key
out=$(guest VIBE_VERSION=latest FAKE_PYPI_VERSION=3.3.1) || fail "latest: $out"
[[ $(running) == 3.3.1 && $out == *'Pin this release with VIBE_VERSION=3.3.1'* ]] || fail "latest: $out"
grep -q '^VIBE_VERSION=latest$' "$etc/settings" && grep -q '^VIBE_RELEASE=3.3.1$' "$etc/settings" || fail 'latest is not recorded with its exact release'
out=$(guest VIBE_VERSION=latest FAKE_PYPI_VERSION=3.3.1) || fail "latest rerun: $out"
[[ $out == *'nothing to do'* ]] || fail 'an unchanged latest did work'
out=$(guest VIBE_VERSION=latest FAKE_PYPI_VERSION=3.3.2) || fail "latest moved: $out"
[[ $(running) == 3.3.2 ]] || fail 'a moved latest was not followed'
pass 'latest is recorded as its exact release and followed'

# 10. The user's own files: config.toml wins and is never written, AGENTS.md and
# .env lines stay, an own subagent file is kept. A broken config.toml is named.
reset_tree; push_key
mkdir -p "$vibe/agents"
printf 'active_model = "osr/small"\ntheme = "mine"\n' > "$vibe/config.toml"
printf '# Be brief.\n' > "$vibe/AGENTS.md"; printf 'MY_KEY=1\n' > "$vibe/.env"
printf 'agent_type = "subagent"\nactive_model = "osr/small"\n' > "$vibe/agents/worker.toml"
mine=$(cat "$vibe/config.toml" "$vibe/agents/worker.toml")
out=$(guest) || fail "own files: $out"
[[ $out == *'New chats use osr/small, chosen in Vibe'* && $out == *"Kept your own $vibe/agents/worker.toml"* ]] || fail "own choices are not named: $out"
[[ $(cat "$vibe/config.toml" "$vibe/agents/worker.toml") == "$mine" && $(head -n 1 "$vibe/AGENTS.md") == '# Be brief.' && $(kv MY_KEY "$vibe/.env") == 1 ]] ||
  fail 'a file of the user'"'"'s was changed'
out=$(guest) || fail "own files rerun: $out"
[[ $out == *'nothing to do'* ]] || fail "own files made the rerun do work: $out"
printf 'oops = [\n' > "$vibe/config.toml"
out=$(guest VIBE_MAX_TOKENS=4096) && fail 'a broken config.toml was accepted'
[[ $out == *'Vibe does not start with this configuration'*'config.toml'* ]] || fail "broken config.toml message: $out"
pass 'the user'"'"'s config.toml, AGENTS.md, .env lines and subagent files stay; a broken config.toml is named'

# 11. Direct targets: one provider each; a removed one goes; one that is down keeps its models.
reset_tree; push_key
printf 'strata-192-168-11-154-8080=strata+http://192.168.11.154:8080\nollama-192-168-11-153-11434=http://192.168.11.153:11434\n' > "$deploy/targets"
out=$(guest) || fail "install with targets: $out"
[[ $(toml "$config" '{p["name"]: p["api_base"] for p in c["providers"]}["strata-192-168-11-154-8080"]') == http://127.0.0.1:8765/t/strata-192-168-11-154-8080/v1 &&
   $(toml "$config" '"ollama-192-168-11-153-11434/ollama-192-168-11-153-11434-model" in m') == true ]] || fail 'direct providers'
cmp -s "$deploy/targets" "$etc/targets" || fail 'the targets file was not installed for the dispatcher'
out=$(guest FAKE_TARGET_DOWN=strata-192-168-11-154-8080) || fail "a target down: $out"
[[ $out == *'Could not list the models of strata-192-168-11-154-8080'* &&
   $(toml "$config" '"strata-192-168-11-154-8080/strata-192-168-11-154-8080-model" in m') == true ]] || fail 'a target that is down lost its provider, or is not reported'
printf 'kindi-192-168-11-14-8093=kindi+http://192.168.11.14:8093\n' > "$deploy/targets"
out=$(guest KINDI_READ_TIMEOUT_SECONDS=5400) || fail "a Kindi target: $out"
[[ $(toml "$config" 'len(c["providers"])') == 2 && $(toml "$config" 'c["api_timeout"]') == 10800 ]] || fail 'a stale provider, or the wait for a Kindi server'
printf 'Bad Name=http://x:1\n' > "$deploy/targets"
out=$(guest) && fail "an invalid targets file was accepted: $out"
[[ $out == *'invalid line'* ]] || fail "invalid targets message: $out"
unlink "$deploy/targets"
pass 'direct targets: a provider per model server, kept through an outage, removed with the server; a Kindi server gets twice the router'"'"'s read budget'

# 12. One run at a time.
exec {held}>>"$tmp_root/etc/vibe-target.lock"
flock "$held"
out=$(guest) && fail 'a second concurrent run was accepted'
[[ $out == *'Another install-target.sh run holds'* ]] || fail "lock message: $out"
exec {held}>&-
pass 'a second concurrent run is refused'

# 13. Honcho memory: MCP server and instructions with this CT's workspace; a
# failed run restores them; HONCHO_URL= removes them.
reset_tree; push_key
printf 'honcho-key-A-0123456789\n' > "$deploy/honcho-api-key"
out=$(guest HONCHO_URL=http://192.0.2.85:8000/) || fail "Honcho on: $out"
[[ $(toml "$config" 's["honcho"]["url"]') == http://192.0.2.85:3000/mcp &&
   $(toml "$config" 's["honcho"]["auth"]["headers"]["X-Honcho-Workspace-ID"]') == vibe-284 ]] || fail "Honcho entry: $(cat "$config")"
# shellcheck disable=SC2016
grep -q 'Workspace: `vibe-284`' "$vibe/AGENTS.md" || fail 'no Honcho instructions'
grep -q honcho-key-A "$config" "$log" && fail 'the Honcho key is in osr.toml or on a command line'
[[ $(kv OSR_HONCHO_KEY "$vibe/.env") == honcho-key-A-0123456789 && $(kv HONCHO_WORKSPACE "$etc/settings") == vibe-284 ]] || fail 'the Honcho key or workspace'
printf 'honcho-key-B-0123456789\n' > "$deploy/honcho-api-key"
out=$(guest HONCHO_URL=http://192.0.2.85:8000 FAKE_CHAT_STATUS=400) && fail 'a failed probe was accepted'
[[ $(kv OSR_HONCHO_KEY "$vibe/.env") == honcho-key-A-0123456789 ]] || fail 'a failed run did not put the previous key back'
out=$(guest HONCHO_URL=http://192.0.2.85:8000 FAKE_HONCHO_DOWN=1) && fail 'an unreachable Honcho was accepted'
[[ $out == *'http://192.0.2.85:3000/mcp is unreachable'* ]] || fail "Honcho down: $out"
out=$(guest HONCHO_URL=) || fail "Honcho off: $out"
[[ $(toml "$config" 'list(s)') == '[]' && ! -e $deploy/honcho-api-key ]] && ! grep -q Honcho "$vibe/AGENTS.md" || fail 'HONCHO_URL= left the server, instructions or key behind'
[[ -s $vibe/.env ]] && ! grep -q '^OSR_HONCHO_KEY=' "$vibe/.env" || fail 'HONCHO_URL= left the key in .env, or removed the file the connectors need'
external_honcho_key=$tmp_root/external-honcho-key
printf 'external-honcho-key\n' > "$external_honcho_key"
out=$(guest HONCHO_URL=http://192.0.2.85:8000 HONCHO_API_KEY_FILE="$external_honcho_key" FAKE_HONCHO_NO_GATEWAY=1) || fail "external Honcho on: $out"
[[ $(toml "$config" 's["honcho"]["auth"]["headers"]["X-Honcho-Workspace-ID"]') == osr ]] || fail 'a Honcho without OSR'"'"'s gateway did not get the osr workspace'
out=$(guest HONCHO_URL=http://192.0.2.85:8000 HONCHO_API_KEY_FILE="$external_honcho_key" FAKE_HONCHO_BAD_KEY=external-honcho-key) && fail 'a rejected Honcho key was accepted'
[[ $out == *"rejected this CT's key"* ]] || fail "no rejected-key error: $out"
out=$(guest HONCHO_URL= HONCHO_API_KEY_FILE="$external_honcho_key") || fail "external Honcho off: $out"
[[ $(< "$external_honcho_key") == external-honcho-key ]] || fail 'disabling Honcho deleted a caller-supplied key file'
pass 'Honcho: its MCP server and instructions with the workspace the gateway names; a failed run restores them; HONCHO_URL= removes them'

# 14. Open Terminal: Vibe's own workspace as MCP server open-terminal.
reset_tree; push_key
ot_key=ot-key-0123456789abcdef
printf '%s\n' "$ot_key" > "$deploy/open-terminal-key"
out=$(guest OPEN_TERMINAL_URL=http://192.0.2.70:8000/) || fail "Open Terminal on: $out"
[[ $(toml "$config" 's["open-terminal"]["url"]') == http://192.0.2.70:8000/mcp && $(kv OSR_OPEN_TERMINAL_KEY "$vibe/.env") == "$ot_key" ]] || fail "MCP entry: $(cat "$config")"
grep -q -- "$ot_key" "$config" "$log" && fail 'the Open Terminal key is in osr.toml or appeared in a command line'
out=$(guest OPEN_TERMINAL_URL=http://192.0.2.70:8000 FAKE_OT_KEY=another-key-0123456789) && fail 'a rejected key was accepted'
[[ $out == *'rejected this CT'* ]] || fail "rejected key message: $out"
out=$(guest OPEN_TERMINAL_URL=http://192.0.2.70:8000 FAKE_OT_DOWN=1) && fail 'an unreachable terminal was accepted'
[[ $out == *'unreachable from this CT'* ]] || fail "unreachable message: $out"
out=$(guest OPEN_TERMINAL_URL=) || fail "Open Terminal off: $out"
[[ $(toml "$config" 'list(s)') == '[]' && ! -e $deploy/open-terminal-key ]] && ! grep -q '^OSR_OPEN_TERMINAL_KEY=' "$vibe/.env" || fail 'OPEN_TERMINAL_URL= left the MCP server or a key'
pass 'Open Terminal: MCP server with the key only in .env, checked from the CT; OPEN_TERMINAL_URL= removes it'

# 15. The chat endpoint for Open WebUI: its own key and account, a root-only
# environment, health-checked; a failure rolls back; off removes it, keeps the key.
reset_tree; push_key
out=$(guest VIBE_API=true) || fail "chat endpoint on: $out"
api_env=$etc/api.env
api_key=$(< "$etc/api-key")
[[ ${#api_key} -ge 64 && $(stat -c %a "$etc/api-key") == 600 ]] || fail 'the bearer key'
[[ $(kv VIBE_API_KEY "$api_env") == "$api_key" && $(kv VIBE_API_PORT "$api_env") == 4111 &&
   $(kv VIBE_API_PERMISSIONS "$api_env") == allow && $(kv VIBE_API_MODEL "$api_env") == vibe ]] || fail "chat endpoint environment: $(sed 's/=.*/=.../' "$api_env")"
[[ $(stat -c %a "$api_env") == 600 ]] && grep -q "chown root:root $api_env" "$log" || fail 'the chat endpoint environment is not root-only'
[[ -e $state/user-vibe-api && -e $state/api-active && -e $state/acp-active && -f $units/vibe-api.service && -f $units/vibe-acp.socket && -f $units/vibe-acp@.service ]] ||
  fail 'account, units or start'
cmp -s "$tmp_root/vibe-api.py" "$here/openai-proxy.py" || fail 'the chat endpoint was not installed'
grep -q "^API_KEY_SHA256=$(printf '%s' "$api_key" | sha256sum | cut -d' ' -f1)\$" "$etc/settings" || fail 'the chat endpoint is not recorded'
grep -rq -- "$api_key" "$etc/settings" "$home" && fail 'the bearer key is somewhere besides api-key and api.env'
grep '^curl ' "$log" | grep -q -- "$api_key" && fail 'the bearer key was passed to curl in argv'
grep -q '^curl .*http://127.0.0.1:4111/v1/models' "$log" || fail 'the chat endpoint was not health-checked with the key'
[[ $out == *'Chat endpoint: http://<CT IPv4>:4111/v1, model vibe'* ]] || fail "chat endpoint summary: $out"
out=$(guest VIBE_API=true) || fail "chat endpoint rerun: $out"
[[ $out == *'nothing to do'* ]] || fail "an unchanged chat endpoint did work: $out"
unlink "$state/api-active"
out=$(guest VIBE_API=true) || fail "stopped chat endpoint: $out"
[[ -e $state/api-active && $(< "$etc/api-key") == "$api_key" ]] || fail 'a stopped chat endpoint was not started again with the same key'
# Open agent processes keep the old configuration, so a change ends them.
: > "$log"
out=$(guest VIBE_API=true VIBE_MAX_TOKENS=4096) || fail "a changed setting: $out"
grep -q '^systemctl stop .*vibe-acp@\*.service' "$log" || fail 'running agents kept the old configuration'
prev_api_env=$(< "$api_env"); prev_settings=$(< "$etc/settings"); : > "$log"
out=$(guest VIBE_API=true VIBE_API_PORT=4200 FAKE_API_DOWN=1) && fail 'a chat endpoint that does not answer was accepted'
[[ $out == *'vibe-api.service did not answer /healthz and /v1/models on port 4200'*'restored, but vibe-api.service did not become healthy either'* ]] ||
  fail "chat endpoint failure: $out"
[[ $(< "$api_env") == "$prev_api_env" && $(< "$etc/settings") == "$prev_settings" && -e $state/api-active && -e $state/acp-active ]] ||
  fail 'the chat endpoint failure was not rolled back'
out=$(guest VIBE_API=true VIBE_API_PORT=4200 VIBE_API_PERMISSIONS=reject) || fail "chat endpoint port: $out"
[[ $(kv VIBE_API_PORT "$api_env") == 4200 && $(kv VIBE_API_PERMISSIONS "$api_env") == reject ]] || fail 'port or permissions not applied'
out=$(guest VIBE_API=false) || fail "chat endpoint off: $out"
[[ ! -e $state/api-active && ! -e $state/acp-active && ! -e $api_env && ! -e $tmp_root/vibe-api.py && $(ls "$units") == vibe-direct.service ]] ||
  fail 'VIBE_API=false left the chat endpoint behind'
[[ $(< "$etc/api-key") == "$api_key" && $out == *'chat endpoint is off'* ]] || fail 'turning the chat endpoint off dropped its key, or says nothing'
out=$(guest VIBE_API=false) || fail "chat endpoint off rerun: $out"
[[ $out == *'nothing to do'* ]] || fail 'an unchanged installation without the chat endpoint did work'
out=$(guest VIBE_API=true) || fail "chat endpoint on again: $out"
[[ $(kv VIBE_API_KEY "$api_env") == "$api_key" ]] || fail 'the chat endpoint came back with another key'
pass 'the chat endpoint: its own key, account and root-only environment, health-checked; rolled back on failure; off removes it but keeps the key'

# 16. Sub-tasks: OSR's "subagent", a named model, the parent's, or an older router.
worker=$vibe/agents/worker.toml
out=$(guest VIBE_SUBAGENT_MODEL=qwen3:32b) || fail "a named sub-task model: $out"
[[ $(toml "$worker" 'c["active_model"]') == osr/qwen3:32b ]] || fail 'the named sub-task model is not set'
out=$(guest VIBE_SUBAGENT_MODEL=no-such-model) && fail 'an unknown sub-task model was accepted'
[[ $(toml "$worker" 'c["active_model"]') == osr/qwen3:32b ]] || fail 'a refused sub-task model was not rolled back'
out=$(guest VIBE_SUBAGENT_MODEL=inherit) || fail "inherit: $out"
[[ ! -e $worker && ! -e $vibe/agents/explore.toml && ! -e $vibe/AGENTS.md ]] || fail 'inherit left a sub-task setting'
out=$(guest FAKE_DIRECT_MODELS=auto,small,qwen3:32b) || fail "a router without the alias: $out"
[[ $out == *"does not offer 'subagent' yet"* && ! -e $worker ]] || fail "a missing alias: $out"
out=$(guest) || fail "after the router update: $out"
[[ $(toml "$worker" 'c["active_model"]') == osr/subagent ]] || fail 'the alias was not picked up once offered'
pass 'sub-tasks: "subagent" by default; a name, inherit and an older router'

printf '%s install cases passed. No system files, packages or services were touched.\n' "$passed"
