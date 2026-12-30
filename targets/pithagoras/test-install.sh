#!/usr/bin/env bash
# Exercise install-target.sh: its helpers and dry runs, then whole runs against
# a temporary tree with stubbed apt, runuser and systemctl, a fake git and npm
# (the source and its build), and a fake router, dispatcher, Honcho, Open
# Terminal, Pithagoras portal and chat endpoint (curl). Nothing is downloaded,
# built, installed or started. End-to-end cases need root (like the other
# targets' install tests; unshare -r is enough).
set -Eeuo pipefail
exec </dev/null
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
script=$here/install-target.sh
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
passed=0
pass() { passed=$((passed + 1)); printf 'PASS %s\n' "$1"; }

tmp_root=$(mktemp -d "${TMPDIR:-/tmp}/pithagoras-test.XXXXXX")
cleanup() {
  [[ $tmp_root == "${TMPDIR:-/tmp}"/pithagoras-test.* ]] || return
  rm -rf -- "$tmp_root"
}
trap cleanup EXIT

# --- syntax, dry runs and validation --------------------------------------------
bash -n "$script" || fail 'shell syntax'
deploy_dry=$tmp_root/dry; mkdir -p "$deploy_dry"
cp "$script" "$here/pithagoras.service" "$here/pithagoras-direct.service" "$here/pithagoras-api.service" \
  "$here/openai-proxy.py" "$deploy_dry/"
cp "$here/../hermes/direct-dispatch.py" "$deploy_dry/"
dry() { env "$@" bash "$deploy_dry/install-target.sh" --dry-run; }
out=$(dry ROUTER_URL=http://192.168.11.80:8000) || fail 'dry run'
[[ $out == *'fetch https://github.com/thecodacus/pithagoras.git v0.3.0, which must be commit fd4678692c209de5e736255e240350fe9d3132d4'* ]] ||
  fail "dry run omitted the pinned release or its commit: $out"
[[ $out == *'provider osr (baseUrl http://127.0.0.1:8765/v1, apiKey <local placeholder>), model osr/auto'* ]] || fail 'dry run omitted the osr provider'
[[ $out == *'with the router API key'* && $out == *'offering a tool'* ]] || fail 'dry run omitted the router check or chat probe'
[[ $out == *'web UI on http://<CT IPv4 addresses>:4100/ (generated password in '* ]] || fail "dry run web UI: $out"
[[ $out == *'Node.js 24 from the NodeSource signed apt repository'* && $out == *'build it as pithagoras-build'* ]] || fail "dry run build plan: $out"
[[ $out == *' iproute2 gh'* && $out == *'install uv and uvx 0.12.1 from its GitHub release in /usr/local/bin'* ]] || fail "dry run agent tools: $out"
out=$(dry ROUTER_URL=http://r:8000 PITHAGORAS_VERSION=latest \
  HONCHO_URL=http://192.0.2.85:8000 OPEN_TERMINAL_URL=http://192.0.2.70:8000) || fail 'dry run with integrations'
[[ $out == *'resolve release latest of https://github.com/thecodacus/pithagoras.git'* ]] || fail 'latest plan'
[[ $out == *'check http://192.0.2.85:3000/mcp with this CT'\''s key'* && $out == *'MCP server open-terminal at http://192.0.2.70:8000/mcp'* ]] ||
  fail "integration plan: $out"
[[ $out == *'no OpenAI-compatible endpoint'* ]] || fail 'the chat endpoint is off by default in a guest run'
out=$(dry ROUTER_URL=http://r:8000 PITHAGORAS_API=true PITHAGORAS_API_PORT=4200 PITHAGORAS_API_PERMISSIONS=reject) || fail 'dry run with the chat endpoint'
[[ $out == *'create unprivileged user pithagoras-api'* && $out == *'OpenAI-compatible endpoint http://<CT IPv4>:4200/v1, model pithagoras, guard questions: reject'* &&
   $out == *'/healthz and /v1/models (with the key) on port 4200'* ]] || fail "chat endpoint plan: $out"
pass 'dry runs plan the pinned release by its commit, Node.js, the build, the osr provider, the portal, Honcho, Open Terminal and the chat endpoint'

refused() { if dry "$@" >/dev/null 2>&1; then fail "accepted: $*"; fi; }
refused ROUTER_URL=http://bad-host:8000/v1
msg=$(env -u ROUTER_URL bash "$deploy_dry/install-target.sh" --dry-run 2>&1 || true)
[[ $msg == *'ROUTER_URL is unset'* && $msg == *'provision-lxc.sh --reconfigure'* ]] || fail "missing router URL gives no recovery path: $msg"
refused ROUTER_URL=http://router:8000 PITHAGORAS_MODEL='bad model'
refused ROUTER_URL=http://router:8000 PITHAGORAS_CONTEXT_LENGTH=16384
refused ROUTER_URL=http://router:8000 PITHAGORAS_CONTEXT_LENGTH=Auto
refused ROUTER_URL=http://router:8000 PITHAGORAS_CONTEXT_LENGTH=auto PITHAGORAS_MAX_TOKENS=20000
refused ROUTER_URL=http://router:8000 PITHAGORAS_MAX_TOKENS=64
refused ROUTER_URL=http://router:8000 PITHAGORAS_CONTEXT_LENGTH=32768 PITHAGORAS_MAX_TOKENS=20000
refused ROUTER_URL=http://router:8000 PITHAGORAS_VERSION='latest; rm'
refused ROUTER_URL=http://router:8000 PITHAGORAS_VERSION=beta
refused ROUTER_URL=http://router:8000 PITHAGORAS_VERSION=v0.3.0
refused ROUTER_URL=http://router:8000 PITHAGORAS_VERSION=0.3
refused ROUTER_URL=http://router:8000 PITHAGORAS_EXTENSIONS='files, git'
refused ROUTER_URL=http://router:8000 PITHAGORAS_EXTENSIONS=../files
refused ROUTER_URL=http://router:8000 PITHAGORAS_PORT=8765
refused ROUTER_URL=http://router:8000 PITHAGORAS_PORT=70000
refused ROUTER_URL=http://router:8000 HONCHO_URL=http://honcho/
refused ROUTER_URL=http://router:8000 PITHAGORAS_API=yes
refused ROUTER_URL=http://router:8000 PITHAGORAS_API=true PITHAGORAS_API_PORT=4100
refused ROUTER_URL=http://router:8000 PITHAGORAS_API=true PITHAGORAS_API_PORT=8765
refused ROUTER_URL=http://router:8000 PITHAGORAS_API=true PITHAGORAS_API_PORT=99999
refused ROUTER_URL=http://router:8000 PITHAGORAS_API=true PITHAGORAS_API_PERMISSIONS=ask
msg=$(ROUTER_URL=http://router:8000 PITHAGORAS_CONTEXT_LENGTH=8192 bash "$deploy_dry/install-target.sh" --dry-run 2>&1 || true)
[[ $msg == *'at least 32768'* ]] || fail "context refusal does not explain the minimum: $msg"
rm "$deploy_dry/openai-proxy.py"
msg=$(dry ROUTER_URL=http://router:8000 2>&1 || true)
[[ $msg == *'Missing the Pithagoras units, direct dispatcher or chat endpoint'* ]] || fail "missing chat endpoint: $msg"
cp "$here/openai-proxy.py" "$deploy_dry/"
rm "$deploy_dry/direct-dispatch.py"
msg=$(dry ROUTER_URL=http://router:8000 2>&1 || true)
[[ $msg == *'Missing the Pithagoras units, direct dispatcher or chat endpoint'* ]] || fail "missing dispatcher: $msg"
pass 'invalid endpoint, model, context, output budget, releases, extensions, ports, chat endpoint settings and missing files are refused'

# --- helpers in isolation ----------------------------------------------------------
# shellcheck disable=SC1090
source <(awk '/^# Install helpers/{c=1;next} /^# End install helpers\./{c=0} c' "$script")
for helper in settings_record env_file_update env_file_get models_has chat_probe_body error_message exact_version \
              tag_commit newest_version source_field node_ok nodesource_repo uv_asset uv_ok install_uv providers_json provider_ids provider_has \
              pi_config honcho_block subagent_config portal_offers portal_default kindi_target_names; do
  declare -F "$helper" >/dev/null || fail "helper extraction failed: $helper"
done
envf=$tmp_root/helper.env
printf '# keep me\nOTHER=1\nPITHAGORAS_PASSWORD=1\nPITHAGORAS_PASSWORD=2\n' > "$envf"
ENV_SET_PITHAGORAS_PASSWORD=abc ENV_SET_NEW='a=b c' ENV_UNSET_OTHER=1 env_file_update "$envf"
[[ $(< "$envf") == $'# keep me\nPITHAGORAS_PASSWORD=abc\nNEW=a=b c' ]] || fail "env_file_update: $(< "$envf")"
[[ $(env_file_get "$envf" PITHAGORAS_PASSWORD) == abc && -z $(env_file_get "$envf" NONE) ]] || fail env_file_get
pass 'the environment-file editor sets, removes and keeps lines'

exact_version 0.3.0 && exact_version 0.4.0-beta.1 || fail exact_version
if exact_version latest || exact_version 0.3 || exact_version v0.3.0; then fail 'exact_version accepted a tag or a short version'; fi
sha_a=$(printf 'a%.0s' {1..40}) sha_b=$(printf 'b%.0s' {1..40}) sha_c=$(printf 'c%.0s' {1..40})
printf '%s\trefs/tags/v0.3.0\n%s\trefs/tags/v0.3.0^{}\n%s\trefs/tags/v0.10.0\n%s\trefs/tags/v0.11.0-rc1\n%s\trefs/tags/nightly\n' \
  "$sha_a" "$sha_b" "$sha_c" "$sha_a" "$sha_a" > "$tmp_root/tags"
[[ $(tag_commit 0.3.0 < "$tmp_root/tags") == "$sha_b" && $(tag_commit 0.10.0 < "$tmp_root/tags") == "$sha_c" ]] ||
  fail 'tag_commit: the commit of an annotated or a plain tag'
if tag_commit 9.9.9 < "$tmp_root/tags" >/dev/null; then fail 'a release without a tag got a commit'; fi
[[ $(newest_version < "$tmp_root/tags") == 0.10.0 ]] || fail 'newest_version: highest release, no pre-release'
if printf 'x\trefs/heads/main\n' | newest_version >/dev/null; then fail 'a repository without release tags has no newest one'; fi
mkdir -p "$tmp_root/rel/core/server/dist" "$tmp_root/rel/core/web/dist"
touch "$tmp_root/rel/core/server/dist/index.js" "$tmp_root/rel/core/web/dist/index.html"
[[ -z $(source_field "$tmp_root/rel" VERSION) ]] || fail 'an unfinished release has no version'
printf 'VERSION=0.3.0\nCOMMIT=%s\n' "$sha_b" > "$tmp_root/rel/SOURCE"
[[ $(source_field "$tmp_root/rel" COMMIT) == "$sha_b" && -z $(source_field "$tmp_root/none" COMMIT) ]] || fail source_field
pass 'releases: exact versions, a tag'"'"'s commit, the newest release, and only finished builds count'

# shellcheck disable=SC1090
source <(grep -E '^UV_(VERSION|SHA256_[A-Z0-9_]+)=' "$script")
for machine in x86_64 aarch64; do
  [[ $(uv_asset "$machine") =~ ^uv-$machine-unknown-linux-musl\.tar\.gz\ [0-9a-f]{64}$ ]] || fail "uv_asset $machine"
done
[[ $(uv_asset x86_64) != "$(uv_asset aarch64 | sed s/aarch64/x86_64/)" ]] || fail 'both machines have one uv checksum'
if uv_asset riscv64; then fail 'a machine without a recorded uv got one'; fi
UV_DIR=$tmp_root/uv-ok; mkdir -p "$UV_DIR"
fake_uv() { printf '#!/bin/sh\necho "%s"\n' "$1" > "$UV_DIR/uv"; chmod +x "$UV_DIR/uv"; cp "$UV_DIR/uv" "$UV_DIR/uvx"; }
if uv_ok; then fail 'uv_ok without uv'; fi
fake_uv "uv $UV_VERSION (x86_64-unknown-linux-musl)"; uv_ok || fail uv_ok
fake_uv "uv $UV_VERSION"; uv_ok || fail 'uv_ok: a bare version'
fake_uv "uv ${UV_VERSION}0"; if uv_ok; then fail 'uv_ok accepted another version'; fi
pass 'uv: a file and checksum for each machine, and only the pinned version counts'

printf '{"object":"list","data":[{"id":"qwen3:32b"},{"id":"auto"},{"id":"small"}]}' > "$tmp_root/osr.json"
printf '{"data":[{"id":"tool-model","owned_by":"strata-a"}]}' > "$tmp_root/strata.json"
printf '{"strata-down":{"baseUrl":"x","models":[{"id":"kept"}]},"gone":{"baseUrl":"y"}}' > "$tmp_root/prev.json"
providers=$(providers_json 65536 8192 http://127.0.0.1:8765 "$tmp_root/prev.json" \
  "osr=$tmp_root/osr.json" "strata-a=$tmp_root/strata.json" strata-down=- never-listed=-)
python3 - "$providers" <<'PY' || fail "providers_json: $providers"
import json, sys
p = json.loads(sys.argv[1])
assert sorted(p) == ["osr", "strata-a", "strata-down"], sorted(p)
osr = p["osr"]
assert osr["baseUrl"] == "http://127.0.0.1:8765/v1" and osr["api"] == "openai-completions" and osr["apiKey"] == "no-key"
assert osr["compat"] == {"maxTokensField": "max_tokens", "supportsDeveloperRole": False,
                         "supportsReasoningEffort": False, "supportsStore": False}
assert [m["id"] for m in osr["models"]] == ["auto", "qwen3:32b", "small"]
assert osr["models"][0] == {"id": "auto", "name": "auto", "input": ["text"], "reasoning": False,
                            "contextWindow": 65536, "maxTokens": 8192}
assert p["strata-a"]["baseUrl"] == "http://127.0.0.1:8765/t/strata-a/v1"
assert p["strata-down"] == {"baseUrl": "x", "models": [{"id": "kept"}]}
PY
[[ $(provider_ids <<< "$providers" | paste -sd' ') == 'osr strata-a strata-down' ]] || fail provider_ids
# CONTEXT auto: each model's context_length from the dispatcher's listing
# (what its servers serve), 65536 where it gives none; replies at most half.
printf '{"data":[{"id":"auto","context_length":131072},{"id":"big","context_length":262144},{"id":"quiet"},{"id":"small","context_length":12000}]}' > "$tmp_root/served.json"
providers=$(providers_json auto 8192 http://127.0.0.1:8765 - "osr=$tmp_root/served.json")
python3 - "$providers" <<'PY' || fail "providers_json auto: $providers"
import json, sys
models = {m["id"]: m for m in json.loads(sys.argv[1])["osr"]["models"]}
assert {i: (m["contextWindow"], m["maxTokens"]) for i, m in models.items()} == {
    "auto": (131072, 8192), "big": (262144, 8192), "quiet": (65536, 8192), "small": (12000, 6000)}, models
PY
printf '{"data":[]}' > "$tmp_root/empty.json"
[[ $(providers_json 65536 8192 http://127.0.0.1:8765 - "osr=$tmp_root/empty.json") == '{}' ]] || fail 'a provider without models'
printf 'strata-a=strata+http://10.0.0.9:8080\nkindi-k=kindi+http://10.0.0.14:8093\n' > "$tmp_root/targets"
[[ $(kindi_target_names "$tmp_root/targets") == kindi-k ]] || fail kindi_target_names
pass 'providers: osr lists auto first, each target its own server, text only, a server that is down keeps its models; Kindi targets found'

# pi_config: this target's keys, the operator's kept.
pi=$tmp_root/pi; mkdir -p "$pi"
cat > "$pi/models.json" <<'JSON'
{"note": 1, "providers": {"mine": {"name": "Mine"}, "gone-target": {}}}
JSON
echo '{"theme": "mine", "defaultProvider": "anthropic", "defaultModel": "x", "enableAnalytics": true}' > "$pi/settings.json"
echo '{"mcpServers": {"context7": {"url": "https://mcp.context7.com/mcp"}}}' > "$pi/mcp.json"
printf '{"osr":{"baseUrl":"b","models":[{"id":"small"}]},"t1":{}}' > "$tmp_root/new.json"
printf '{"osr":{},"gone-target":{}}' > "$tmp_root/old.json"
PT_OT_URL=http://192.0.2.70:8000 PT_HONCHO_MCP=http://192.0.2.85:3000/mcp PT_HONCHO_WORKSPACE=pithagoras-284 \
  pi_config "$pi" "$tmp_root/new.json" "$tmp_root/old.json" small || fail 'pi_config'
python3 - "$pi" <<'PY' || fail "merged config: $(cat "$pi"/*.json)"
import json, os, sys
models, settings, mcp = (json.load(open(os.path.join(sys.argv[1], n + ".json"))) for n in ("models", "settings", "mcp"))
assert models["note"] == 1 and sorted(models["providers"]) == ["mine", "osr", "t1"], models
assert settings == {"theme": "mine", "defaultProvider": "osr", "defaultModel": "small",
                    "enableAnalytics": True, "enableInstallTelemetry": False}, settings
s = mcp["mcpServers"]
assert sorted(s) == ["context7", "honcho", "open-terminal"]
assert s["open-terminal"]["url"] == "http://192.0.2.70:8000/mcp" and s["open-terminal"]["timeout"] == 660
assert s["open-terminal"]["headers"] == {"Authorization": "Bearer ${OSR_OPEN_TERMINAL_KEY}"}
assert s["honcho"]["url"] == "http://192.0.2.85:3000/mcp"
assert s["honcho"]["headers"] == {"Authorization": "Bearer ${OSR_HONCHO_KEY}", "X-Honcho-Plugin": "osr-pithagoras",
                                  "X-Honcho-Workspace-ID": "pithagoras-284"}
PY
[[ $(stat -c %a "$pi/models.json") == 600 && $(stat -c %a "$pi/mcp.json") == 600 ]] || fail 'pi files are not private'
idle() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("httpIdleTimeoutMs"))' "$pi/settings.json"; }
PT_IDLE_TIMEOUT_MS=7200000 PT_OT_PREV=1 PT_HONCHO_PREV=1 pi_config "$pi" "$tmp_root/new.json" "$tmp_root/new.json" auto || fail 'pi_config off'
[[ $(idle) == 7200000 ]] || fail 'the wait for a silent model server'
python3 -c 'import json,sys; assert list(json.load(open(sys.argv[1]))["mcpServers"]) == ["context7"]' "$pi/mcp.json" || fail 'integrations off'
printf '{"httpIdleTimeoutMs": 0}' > "$pi/settings.json"
PT_IDLE_TIMEOUT_MS=7200000 pi_config "$pi" "$tmp_root/new.json" - auto || fail 'pi_config without a limit'
[[ $(idle) == 0 ]] || fail 'an operator who set no limit got one'
printf '{\n  // my comment\n  "providers": {}\n}\n' > "$pi/models.json"
cp "$pi/models.json" "$tmp_root/jsonc.expected"
msg=$(pi_config "$pi" "$tmp_root/new.json" - auto 2>&1) && fail 'a models.json with comments was rewritten'
[[ $msg == *'not plain JSON'*'comments'* ]] && cmp -s "$pi/models.json" "$tmp_root/jsonc.expected" ||
  fail "comments: no reason given, or the file changed: $msg"
provider_has "$tmp_root/new.json" small || fail provider_has
if provider_has "$tmp_root/new.json" slow; then fail 'provider_has found a missing model'; fi
pass 'pi config: provider, default model and MCP servers set; the operator'"'"'s own entries kept; no key written; comments refused'

agents=$tmp_root/AGENTS.md
printf '# Mine\n\nBe brief.\n' > "$agents"
honcho_block "$agents" ws-1; honcho_block "$agents" ws-2
[[ $(head -n 3 "$agents") == $'# Mine\n\nBe brief.' && $(grep -c 'osr-honcho:begin' "$agents") == 1 ]] || fail "Honcho block: $(cat "$agents")"
grep -q 'Workspace: `ws-2`' "$agents" && ! grep -q 'ws-1' "$agents" || fail 'the workspace was not replaced'
printf '\nAfter.\n' >> "$agents"
honcho_block "$agents"
[[ $(< "$agents") == $'# Mine\n\nBe brief.\n\nAfter.' ]] || fail "Honcho block removed: $(cat "$agents")"
honcho_block "$tmp_root/only.md" ws-1; honcho_block "$tmp_root/only.md"
[[ ! -e $tmp_root/only.md ]] || fail 'an AGENTS.md with nothing else in it was left behind'
pass 'the Honcho instructions: one managed block in AGENTS.md, replaced and removed; the rest is the operator'"'"'s'

sub=$tmp_root/subagent.json
[[ -z $(subagent_config "$sub" osr/subagent '') && $(< "$sub") == *'"model": "osr/subagent"'* ]] || fail 'subagent model'
printf '{"model": "osr/subagent", "maxParallel": 3}' > "$sub"
[[ -z $(subagent_config "$sub" auto osr/subagent) && $(tr -d ' \n' < "$sub") == '{"maxParallel":3}' ]] || fail 'subagent model taken back'
printf '{"model": "cloud/own"}' > "$sub"
[[ $(subagent_config "$sub" osr/subagent osr/subagent) == cloud/own && $(< "$sub") == '{"model": "cloud/own"}' ]] || fail "the operator's subagent model"
pass 'the subagent model is set and taken back; one the operator chose stays'

# settings_record reads these globals.
# shellcheck disable=SC2034
ROUTER_URL=http://r:8000 PITHAGORAS_MODEL=auto PITHAGORAS_CONTEXT_LENGTH=65536 PITHAGORAS_MAX_TOKENS=8192 PITHAGORAS_VERSION=0.3.0 PITHAGORAS_SUBAGENT_MODEL=subagent subagent_offered=true
# shellcheck disable=SC2034
release_name=0.3.0-fd4678692c20 PITHAGORAS_PORT=4100 PITHAGORAS_EXTENSIONS=files
# shellcheck disable=SC2034
backend_keys_sha256=none targets_sha256=none honcho_workspace=none providers_sha256=p unit_sha256=u HONCHO_URL='' honcho_key_sha256=none
# shellcheck disable=SC2034
OPEN_TERMINAL_URL='' ot_key_sha256=none
# shellcheck disable=SC2034
PITHAGORAS_API=true PITHAGORAS_API_PORT=4101 PITHAGORAS_API_PERMISSIONS=allow api_key_sha256=$(printf 'api-secret' | sha256sum | cut -d' ' -f1)
router_key_sha256=$(printf 'sk-secret-key' | sha256sum | cut -d' ' -f1)
record=$(settings_record)
[[ $record == *"ROUTER_KEY_SHA256=$router_key_sha256"* && $record != *sk-secret-key* ]] ||
  fail 'the settings record must hold the key hash, never the key'
[[ $record == *$'\nPITHAGORAS_CONTEXT_LENGTH=65536\n'* && $record == *$'\nPITHAGORAS_RELEASE=0.3.0-fd4678692c20\n'* ]] ||
  fail 'the dispatcher and provisioner read these from the record'
[[ $record == *$'\nPITHAGORAS_API=true\nPITHAGORAS_API_PORT=4101\nPITHAGORAS_API_PERMISSIONS=allow\n'* &&
   $record == *"API_KEY_SHA256=$api_key_sha256"* && $record != *api-secret* ]] ||
  fail 'the chat endpoint settings (and only its key hash) are recorded'
printf '{"data":[{"id":"auto"},{"id":"qwen3:32b"}]}' | models_has qwen3:32b || fail models_has
chat_probe_body auto | python3 -c 'import json,sys; b=json.load(sys.stdin); assert b["tools"] and b["model"]=="auto"' ||
  fail 'the chat probe must offer a tool'
[[ $(printf '{"error":{"message":"m does not support tools"}}' | error_message) == 'm does not support tools' ]] ||
  fail error_message
listing='{"models":[{"provider":"x","id":"auto"},{"provider":"osr","id":"small"}]}'
portal_offers small <<< "$listing" || fail portal_offers
if portal_offers auto <<< "$listing" || portal_offers small <<< 'oops'; then fail 'portal_offers accepted another provider or no JSON'; fi
prefs='{"settings":{"provider":"cloud","model":"m"},"defaults":{"provider":"osr","model":"auto"}}'
[[ $(portal_default defaults <<< "$prefs") == osr/auto && $(portal_default settings <<< "$prefs") == cloud/m ]] || fail portal_default
pass 'settings, model listing, the tool probe body, error parsing and the portal checks'

unit=$here/pithagoras.service
grep -qx 'ExecStart=/usr/bin/node core/server/dist/index.js' "$unit" && grep -qx 'WorkingDirectory=/opt/pithagoras/app' "$unit" ||
  fail 'unit ExecStart'
grep -qx 'User=pithagoras' "$unit" && grep -qx 'Environment=DATA_DIR=/home/pithagoras/portal' "$unit" &&
  grep -qx 'Environment=PI_CODING_AGENT_DIR=/home/pithagoras/.pi/agent' "$unit" || fail 'unit account and data'
grep -qx 'ProtectHome=read-only' "$unit" && grep -qx 'ReadWritePaths=/home/pithagoras' "$unit" || fail 'unit home access'
grep -qx 'EnvironmentFile=/etc/pithagoras-target/pithagoras.env' "$unit" || fail 'unit does not load the password'
grep -qx 'Environment=PORTAL_UPDATE_CHECK=off' "$unit" || fail 'the portal must not update itself'
grep -qx 'Restart=always' "$unit" || fail 'the portal exits to be restarted'
grep -q '^MemoryDenyWriteExecute' "$unit" && fail 'the JavaScript JIT needs writable executable memory'
grep -qi 'password=' <(grep -v '^#' "$unit") && fail 'the password must not be in the unit'
direct=$here/pithagoras-direct.service
grep -qx 'User=pithagoras-direct' "$direct" || fail 'the dispatcher runs as its own account'
grep -qx 'ExecStart=/usr/bin/python3 /usr/local/lib/pithagoras-direct.py' "$direct" || fail 'dispatcher ExecStart'
grep -qx 'Environment=DIRECT_ETC=/etc/pithagoras-target' "$direct" &&
  grep -qx 'Environment=DIRECT_SECRETS_FILE=/etc/pithagoras-target/router.env' "$direct" &&
  grep -qx 'Environment=DIRECT_CONTEXT_SETTING=PITHAGORAS_CONTEXT_LENGTH' "$direct" &&
  grep -qx 'Environment=DIRECT_AUTO_MIN_CONTEXT=32768' "$direct" || fail 'dispatcher files'
api_unit=$here/pithagoras-api.service
grep -qx 'User=pithagoras-api' "$api_unit" || fail 'the chat endpoint runs as its own account'
grep -qx 'ExecStart=/usr/bin/python3 /usr/local/lib/pithagoras-api.py' "$api_unit" || fail 'chat endpoint ExecStart'
grep -qx 'EnvironmentFile=/etc/pithagoras-target/api.env' "$api_unit" && grep -qx 'Requires=pithagoras.service' "$api_unit" &&
  grep -qx 'StateDirectory=pithagoras-api' "$api_unit" && grep -qx 'ProtectHome=true' "$api_unit" || fail 'chat endpoint files and sandbox'
grep -qi -e 'password=' -e 'api_key=' <(grep -v '^#' "$api_unit") && fail 'a secret is in the chat endpoint unit'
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
for command_name in chown sleep; do stub "$command_name" 'exit 0'; done
stub apt-get '[[ $* != *" nodejs"* ]] || rm -f "$FAKE_STATE/old-node"; exit 0'
stub gh 'exit 0'
# sha256sum --check: the fake uv release passes for the recorded sum of this machine.
cat > "$bin/sha256sum" <<'SUM'
#!/usr/bin/env bash
[[ $1 == --check ]] || exec /usr/bin/sha256sum "$@"
read -r sum file
echo "sha256sum --check $sum" >> "$FAKE_LOG"
[[ -s $file && -z ${FAKE_UV_TAMPERED:-} ]]
SUM
chmod +x "$bin/sha256sum"
mkdir -p "$tmp_root/uv-release/uv-any"
printf '#!/bin/sh\necho "uv %s (test)"\n' "$UV_VERSION" > "$tmp_root/uv-release/uv-any/uv"
cp "$tmp_root/uv-release/uv-any/uv" "$tmp_root/uv-release/uv-any/uvx"
tar -czf "$tmp_root/uv.tar.gz" -C "$tmp_root/uv-release" uv-any
export FAKE_UV_FILE=$tmp_root/uv.tar.gz
stub gpg 'while (( $# )); do [[ $1 != -o ]] || out=$2; shift; done; cat > "$out"'
stub node '[[ $* != *process.versions* || ! -e $FAKE_STATE/old-node ]]'
# git: the upstream repository. Release X has commit sha1(X), but for the pinned one.
cat > "$bin/git" <<'GIT'
#!/usr/bin/env bash
echo "git $*" >> "$FAKE_LOG"
commit_of() { if [[ $1 == 0.3.0 ]]; then echo fd4678692c209de5e736255e240350fe9d3132d4; else printf '%s' "$1" | sha1sum | cut -c1-40; fi; }
tags=${FAKE_TAGS:-0.2.9 0.3.0 0.3.1 0.3.2}
[[ -z ${FAKE_GITHUB_DOWN:-} ]] || { echo 'fatal: unable to access github.com' >&2; exit 128; }
dir=
while [[ $1 == -* ]]; do [[ $1 != -C ]] || dir=$2; shift 2; done
case $1 in
  ls-remote) for v in $tags; do printf '%s\trefs/tags/v%s\n' "$(commit_of "$v")" "$v"; done ;;
  init) mkdir -p "${*: -1}/.git" ;;
  fetch) echo "${*: -1}" > "$dir/.git/head"
    for v in $tags; do [[ $(commit_of "$v") != "${*: -1}" ]] || printf '{"version":"%s"}' "$v" > "$dir/package.json"; done ;;
  checkout) ;;
  rev-parse) if [[ -n ${FAKE_OTHER_COMMIT:-} ]]; then echo 0000; else cat "$dir/.git/head"; fi ;;
  *) exit 2 ;;
esac
GIT
cat > "$bin/npm" <<'NPM'
#!/usr/bin/env bash
echo "npm $* (in ${PWD##*/})" >> "$FAKE_LOG"
case "$1 $2" in
  'ci '*) mkdir -p node_modules/@earendil-works/pi-coding-agent/dist extensions/files
    touch node_modules/@earendil-works/pi-coding-agent/dist/cli.js extensions/files/package-lock.json ;;
  'run build') [[ -z ${FAKE_BUILD_FAILS:-} ]] || { echo 'tsc: error' >&2; exit 2; }
    mkdir -p core/server/dist core/web/dist; touch core/server/dist/index.js core/web/dist/index.html ;;
esac
NPM
chmod +x "$bin/git" "$bin/npm"
stub useradd 'name=${*: -1}; touch "$FAKE_STATE/user-$name"; [[ $* == *--system* ]] || mkdir -p "$PT_USER_HOME"'
stub id 'name=${*: -1}; [[ -e $FAKE_STATE/user-$name ]]'
stub getent '[[ $1 == passwd && -e $FAKE_STATE/user-pithagoras ]] && printf "pithagoras:x:1000:1000::%s:/bin/bash\n" "$PT_USER_HOME"'
# runuser -u USER -- env -i -C DIR NAME=VALUE... CMD: run CMD as the caller, with the
# stubs still on its path. What it was given is checked in the log.
stub runuser 'while [[ $1 != -- ]]; do shift; done; shift
[[ "$1 $2 $3" == "env -i -C" && $4 == "$OPT_DIR"/build.* ]] || exit 98
cd "$4"; shift 4; while [[ $1 == *=* ]]; do shift; done; exec "$@"'
# install: drop -o/-g (the accounts do not exist here).
stub install 'a=(); while (( $# )); do case $1 in -o|-g) shift 2;; *) a+=("$1"); shift;; esac; done; exec /usr/bin/install "${a[@]}"'
stub ip 'printf "2: eth0    inet 192.0.2.84/24 brd 192.0.2.255 scope global eth0\n"'
stub systemctl 'unit=${*: -1}; file=$FAKE_STATE/active
[[ $unit != pithagoras-direct.service ]] || file=$FAKE_STATE/direct-active
[[ $unit != pithagoras-api.service ]] || file=$FAKE_STATE/api-active
case $1 in
  is-active) [[ -e $file ]]; exit ;;
  stop) rm -f "$file" ;;
  restart) touch "$file"; [[ $unit != pithagoras.service ]] || exec fake-portal-start ;;
  disable) [[ $2 != --now ]] || rm -f "$file" ;;
esac; exit 0'
# The portal's start: a new one takes PORTAL_PASSWORD into its database, a newer
# release upgrades the database, and an older one refuses it (state/refuses).
cat > "$bin/fake-portal-start" <<'START'
#!/usr/bin/env bash
db=$PT_USER_HOME/portal/portal.db env=$PT_ETC/pithagoras.env
version=$(sed -n 's/^VERSION=//p' "$OPT_DIR/app/SOURCE")
password=$(sed -n 's/^PORTAL_PASSWORD=//p' "$env")
rm -f "$FAKE_STATE/refuses"
if [[ ! -f $db ]]; then printf 'version=%s\npassword=%s\n' "$version" "$password" > "$db"
elif [[ $(printf '%s\n%s\n' "$version" "$(sed -n 's/^version=//p' "$db")" | sort -V | tail -n1) == "$version" ]]; then
  sed -i "s/^version=.*/version=$version/" "$db"
else touch "$FAKE_STATE/refuses"; fi
echo "portal $version started, PORTAL_PASSWORD=${password:+set}" >> "$FAKE_LOG"
START
chmod +x "$bin/fake-portal-start"
# curl: the router, the local dispatcher, Honcho, Open Terminal and the portal.
cat > "$bin/curl" <<'CURL'
#!/usr/bin/env python3
import json, os, sys
args = sys.argv[1:]
log, state = os.environ["FAKE_LOG"], os.environ["FAKE_STATE"]
with open(log, "a") as f:
    f.write("curl " + " ".join(args) + "\n")
out = fmt = data = None
headers, url, fail_flag, read_jar, write_jar = [], None, False, None, None
i = 0
while i < len(args):
    a = args[i]
    if a in ("-o", "-w", "-H", "--data-binary", "--max-time", "--proto", "-b", "-c"):
        v = args[i + 1]; i += 2
        if a == "-o": out = v
        elif a == "-b": read_jar = v
        elif a == "-c": write_jar = v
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
home, etc, opt = os.environ["PT_USER_HOME"], os.environ["PT_ETC"], os.environ["OPT_DIR"]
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
if url.startswith("https://deb.nodesource.com/"): print("KEY"); sys.exit(0)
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
        reply(200, {"client": "pithagoras-284", "user": None, "workspace": "pithagoras-284", "per_user": False})
    if url.endswith("/mcp"):
        if json.loads(data)["method"] != "initialize" or not any(h.startswith("Authorization") for h in headers): reply(400, {})
        reply(200, 'event: message\ndata: {"result":{"protocolVersion":"2025-06-18"}}\n\n')
if url.startswith(terminal):
    if os.environ.get("FAKE_OT_DOWN"): refused()
    if url.endswith("/osr/v1/whoami"):
        if bearer != os.environ.get("FAKE_OT_KEY", "ot-key-0123456789abcdef"):
            reply(401, {"detail": "Invalid API key"})
        reply(200, {"client": "pithagoras-284", "user": "default", "workspace": "0123456789abcdef"})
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
        url.split(":")[2].split("/")[0] == kv(api_env, "PITHAGORAS_API_PORT"):
    # The chat endpoint: runs while its unit and the server's are active, with
    # the key of its environment file.
    if not os.path.exists(os.path.join(state, "api-active")) or os.environ.get("FAKE_API_DOWN"): refused()
    path = "/" + url.split("/", 3)[3]
    if path == "/healthz":
        reply(200 if os.path.exists(os.path.join(state, "active")) else 503, {"status": "ok"})
    if bearer != kv(api_env, "PITHAGORAS_API_KEY") or not bearer:
        reply(401, {"error": {"message": "Invalid API key"}})
    if path == "/v1/models":
        reply(200, {"object": "list", "data": [{"id": kv(api_env, "PITHAGORAS_API_MODEL") or "pithagoras"}]})
if url.startswith("http://127.0.0.1:"):
    # The portal: runs while its unit is active, on the port of its environment
    # file, with the password in its database, from the release in "app".
    port = url.split(":")[2].split("/")[0]
    path = url.split(port, 1)[1]
    env = os.path.join(etc, "pithagoras.env")
    if not os.path.exists(os.path.join(state, "active")) or os.path.exists(os.path.join(state, "refuses")): refused()
    if port != kv(env, "PORT"): refused()
    version = kv(os.path.join(opt, "app", "SOURCE"), "VERSION")
    if version == os.environ.get("FAKE_BROKEN_RELEASE", "-"): refused()
    if path == "/api/health": reply(200, {"ok": True})
    password = kv(os.path.join(home, "portal", "portal.db"), "password")
    if path == "/api/auth/login":
        if os.environ.get("FAKE_LOGIN_LIMIT"): reply(429, {"error": "too many attempts"})
        if not password or json.loads(data).get("password") != password: reply(401, {"error": "Wrong password"})
        open(write_jar, "w").write("cookie for " + password)
        reply(200, {"ok": True})
    try:
        cookie = open(read_jar).read() if read_jar else ""
    except FileNotFoundError:
        cookie = ""
    if cookie != "cookie for " + password: reply(401, {"error": "Unauthorized"})
    def pi(name):
        try:
            return json.load(open(os.path.join(home, ".pi/agent", name)))
        except (OSError, ValueError):
            return {}
    if path == "/api/models":
        reply(200, {"models": [{"provider": p, "id": m["id"]} for p, d in pi("models.json").get("providers", {}).items()
                               for m in d.get("models", [])]})
    if path == "/api/settings":
        d = {"provider": pi("settings.json").get("defaultProvider"), "model": pi("settings.json").get("defaultModel")}
        own = os.environ.get("FAKE_PORTAL_CHOICE")
        reply(200, {"defaults": d, "settings": dict(zip(("provider", "model"), own.split("/", 1))) if own else d})
sys.stderr.write(f"fake curl: unexpected {url}\n")
sys.exit(22)
CURL
chmod +x "$bin/curl"
if ! command -v openssl >/dev/null; then
  stub openssl 'python3 -c "import secrets; print(secrets.token_hex(32))"'
fi

deploy=$tmp_root/deploy
home=$tmp_root/home/pithagoras
etc=$tmp_root/etc/pithagoras-target
opt=$tmp_root/opt/pithagoras
units=$tmp_root/systemd
reset_tree() {
  rm -rf -- "${deploy:?}" "${tmp_root:?}/home" "${tmp_root:?}/etc" "${tmp_root:?}/opt" "${tmp_root:?}/usr" "${units:?}" "${state:?}"/* "${log:?}"
  mkdir -p "$deploy" "$units" "$tmp_root/etc"
  cp "$script" "$here/pithagoras.service" "$here/pithagoras-direct.service" "$here/pithagoras-api.service" \
    "$here/openai-proxy.py" "$deploy/"
  cp "$here/../hermes/direct-dispatch.py" "$deploy/"
  : > "$log"
}
router_key=sk-router-0123456789abcdef
push_key() { printf '%s\n' "$router_key" > "$deploy/router-api-key"; chmod 0600 "$deploy/router-api-key"; }
# guest [VAR=value ...]: run the deployed installer in the fake tree.
guest() {
  env PATH="$bin:$PATH" PT_USER_HOME="$home" PT_ETC="$etc" OPT_DIR="$opt" BIN_LINK="$tmp_root/usr/local/bin/pi" UV_DIR="$tmp_root/usr/local/bin" \
    UNIT_DIR="$units" DIRECT_LIB="$tmp_root/pithagoras-direct.py" API_LIB="$tmp_root/pithagoras-api.py" \
    NODESOURCE_KEYRING="$tmp_root/usr/nodesource.gpg" NODESOURCE_LIST="$tmp_root/etc/nodesource.list" \
    LOCK_FILE="$tmp_root/etc/pithagoras-target.lock" HEALTH_TIMEOUT=2 \
    FAKE_ROUTER_KEY="$router_key" \
    ROUTER_URL=http://192.168.11.80:8000 "$@" \
    bash "$deploy/install-target.sh" 2>&1
}
kv() { awk -v k="$1" -F= '$1==k {sub(/^[^=]*=/,""); print; exit}' "$2"; }
jq_() { python3 -c 'import json,sys
v = json.load(open(sys.argv[1]))
for k in sys.argv[2].split("."):
    if isinstance(v, list): v = next((m for m in v if m.get("id") == k), None)
    else: v = v[k] if isinstance(v, dict) and k in v else None
print(json.dumps(v, sort_keys=True, separators=(",", ":")) if not isinstance(v, str) else v)' "$1" "$2"; }
config=$home/.pi/agent/models.json
mcp=$home/.pi/agent/mcp.json
pinned=0.3.0-fd4678692c20
release_of() { if [[ $1 == 0.3.0 ]]; then echo "$pinned"; else echo "$1-$(printf '%s' "$1" | sha1sum | cut -c1-12)"; fi; }
running() { sed -n 's/^VERSION=//p' "$opt/app/SOURCE"; }
env_file=$etc/pithagoras.env

# 1. A source that is not the recorded commit, or does not build, changes nothing.
reset_tree; push_key
out=$(guest FAKE_OTHER_COMMIT=1) && fail 'a source with another commit was installed'
[[ $out == *'The fetched source is not commit fd4678692c209de5e736255e240350fe9d3132d4.'*'was not stopped or changed'* ]] || fail "commit message: $out"
grep -q '^npm ' "$log" && fail 'npm ran on an unexpected source'
out=$(guest FAKE_BUILD_FAILS=1) && fail 'a failed build was installed'
[[ $out == *'tsc: error'*'could not be built'* ]] || fail "build message: $out"
[[ ! -e $opt/app && -z $(ls -A "$opt/releases") && -z $(find "$opt" -name 'build.*') && ! -e $units/pithagoras.service ]] ||
  fail 'a refused release left files behind'
pass 'a source of another commit, or one that does not build, is refused before anything is installed'

reset_tree; push_key
out=$(guest FAKE_UV_TAMPERED=1) && fail 'a uv with another checksum was installed'
[[ $out == *'does not have the recorded SHA-256'*'uv 0.12.1 could not be installed'*'was not stopped or changed'* ]] || fail "uv checksum message: $out"
[[ ! -e $tmp_root/usr/local/bin/uv && ! -e $opt/app ]] || fail 'a refused uv was installed'
out=$(guest FAKE_UV_DOWN=1) && fail 'the install went on without uv'
[[ $out == *'uv 0.12.1 could not be installed'* && ! -e $opt/app ]] || fail "uv download message: $out"
pass 'a uv that cannot be downloaded or has another checksum stops the run before the build'

# 2. A fresh install.
reset_tree; push_key; touch "$state/old-node"
out=$(guest) || fail "fresh install: $out"
grep -q '^apt-get install .* nodejs$' "$log" && grep -q 'signed-by=.*node_24.x' "$tmp_root/etc/nodesource.list" || fail 'Node.js 24 was not installed'
grep -q '^apt-get install .* gh$' "$log" || fail 'the GitHub CLI was not installed'
[[ $("$tmp_root/usr/local/bin/uv" --version) == 'uv 0.12.1 (test)' && $(stat -c %a "$tmp_root/usr/local/bin/uvx") == 755 ]] || fail 'uv and uvx'
grep -q "^curl .*/uv/releases/download/0.12.1/uv-$(uname -m)-unknown-linux-musl.tar.gz\$" "$log" &&
  grep -qx "sha256sum --check $(uv_asset "$(uname -m)" | cut -d' ' -f2)" "$log" || fail 'uv was not checked against its recorded checksum'
grep -q '^git ls-remote' "$log" && fail 'the pinned release asked GitHub for its tags'
grep -q '^git .*fetch .*--depth 1 https://github.com/thecodacus/pithagoras.git fd4678692c209de5e736255e240350fe9d3132d4$' "$log" || fail 'the pinned commit was not fetched'
grep '^runuser ' "$log" | grep -qv '^runuser -u pithagoras-build -- env -i -C ' && fail 'something was built with this script'"'"'s environment or another account'
[[ $(grep -c '^npm ' "$log") == 4 && $(grep '^npm ' "$log" | tail -n1) == *'--omit=dev --ignore-scripts'*'(in files)' ]] || fail "the build: $(grep '^npm ' "$log")"
[[ $(running) == 0.3.0 && ! -e $opt/app/.git && $(readlink "$tmp_root/usr/local/bin/pi") == "$opt/app/node_modules/@earendil-works/pi-coding-agent/dist/cli.js" ]] ||
  fail 'the running release and the pi link'
[[ -z $(find "$opt/app" -perm /022) && $(stat -c %a "$opt/app/core/server/dist/index.js") == 644 ]] || fail 'the release is writable, or not readable by the portal'
grep -q "^chown -R root:root $opt/build" "$log" || fail 'the build was not handed to root'
[[ -z $(find "$opt" -maxdepth 1 \( -name 'build.*' -o -name 'database.*' \)) ]] || fail 'the build folder was left behind'
python3 - "$home/.pi/agent" <<'PY' || fail "config: $(cat "$home/.pi/agent"/*.json)"
import json, os, sys
models, settings, mcp = (json.load(open(os.path.join(sys.argv[1], n + ".json"))) for n in ("models", "settings", "mcp"))
osr = models["providers"]["osr"]
assert settings["defaultProvider"] == "osr" and settings["defaultModel"] == "auto" and "httpIdleTimeoutMs" not in settings
assert osr["baseUrl"] == "http://127.0.0.1:8765/v1" and mcp == {"mcpServers": {}}
assert [m["id"] for m in osr["models"]] == ["auto", "qwen3:32b", "small", "subagent"]
assert all((m["contextWindow"], m["maxTokens"]) == (65536, 8192) for m in osr["models"])
PY
password=$(< "$etc/password")
[[ ${#password} -ge 48 && $(kv password "$home/portal/portal.db") == "$password" ]] || fail 'the portal did not get the generated password'
grep -q "$password" "$env_file" "$config" && fail 'the password is still in the environment the agent inherits'
[[ $(grep '^portal ' "$log" | paste -sd'|') == 'portal 0.3.0 started, PORTAL_PASSWORD=set|portal 0.3.0 started, PORTAL_PASSWORD=' ]] || fail 'the restart without the password'
secret=$(kv PORTAL_SECRET "$env_file")
[[ ${#secret} -ge 64 && $(kv PORT "$env_file") == 4100 && $(kv PORTAL_DEFAULT_EXTENSIONS "$env_file") == terminal,files,themes,git,subagent ]] ||
  fail "portal environment: $(cat "$env_file")"
[[ $(kv ROUTER_API_KEY "$etc/router.env") == "$router_key" ]] || fail 'ROUTER_API_KEY not kept for the dispatcher'
[[ $(stat -c %a "$env_file") == 600 && $(stat -c %a "$etc/password") == 600 && $(stat -c %a "$etc/router.env") == 640 &&
   $(stat -c %a "$config") == 600 ]] || fail 'file modes'
grep -q 'chown root:pithagoras-direct .*/router.env' "$log" || fail 'the router key is not owned by the dispatcher account'
grep -q 'chown pithagoras:pithagoras .*/models.json' "$log" || fail 'the agent does not own its config'
[[ ! -e $deploy/router-api-key ]] || fail 'the pushed router key was not removed'
[[ -f $units/pithagoras.service && -f $units/pithagoras-direct.service && -e $state/active && -e $state/direct-active ]] ||
  fail 'server or dispatcher not started'
cmp -s "$tmp_root/pithagoras-direct.py" "$here/../hermes/direct-dispatch.py" || fail "the Hermes target's dispatcher was not installed"
grep -q '^PITHAGORAS_CONTEXT_LENGTH=auto$' "$etc/settings" && grep -q "^PITHAGORAS_RELEASE=$pinned\$" "$etc/settings" ||
  fail 'the settings record'
grep -q '^PROVIDERS_SHA256=pending$' "$etc/settings" && fail 'the final settings record was not written'
grep -q "$router_key" "$etc/settings" && fail 'the settings record holds the router key'
grep '^curl ' "$log" | grep -q -e "$router_key" -e "$password" && fail 'a secret was passed to curl in argv'
python3 -c 'import json,sys; b=json.load(open(sys.argv[1])); assert b["tools"]' "$state/probe.json" ||
  fail 'the chat probe did not offer a tool'
[[ $out == *'Web UI: http://192.0.2.84:4100/'* ]] || fail "summary: $out"
pass 'fresh install: the pinned commit built by its own account, providers and default model, the password only in its file, router key kept apart'

# 3. Unchanged: nothing to do, and no network for an installed exact release.
: > "$log"
out=$(guest) || fail "rerun: $out"
[[ $out == *'nothing to do'* ]] || fail "unchanged rerun did work: $out"
grep -qE '^(apt-get|git|npm|systemctl (restart|stop))' "$log" && fail 'unchanged rerun touched packages, the source or the units'
grep -q 'astral-sh/uv' "$log" && fail 'unchanged rerun downloaded uv again'
pass 'an unchanged, healthy installation is left alone, without asking GitHub'

# An installation from before uv was part of this target.
rm -f "$tmp_root/usr/local/bin/uv" "$tmp_root/usr/local/bin/uvx"
: > "$log"
push_key
out=$(guest) || fail "uv added: $out"
[[ $out != *'nothing to do'* && -x $tmp_root/usr/local/bin/uvx ]] || fail "an installation without uv was left alone: $out"
grep -qE '^(git|npm) ' "$log" && fail 'adding uv built Pithagoras again'
pass 'an installation without uv gets it on a rerun, without a build'

# 4. A new pool model, then a rotated router key: applied without a build.
: > "$log"
out=$(guest FAKE_DIRECT_MODELS=auto,small,qwen3:32b,gemma4:27b,subagent) || fail "new model: $out"
[[ $(jq_ "$config" providers.osr.models.gemma4:27b.id) == gemma4:27b ]] || fail 'the new model is not in provider osr'
old_password=$(< "$etc/password")
router_key=sk-router-rotated-999999
push_key
out=$(guest FAKE_DIRECT_MODELS=auto,small,qwen3:32b,gemma4:27b,subagent) || fail "rotation: $out"
[[ $(kv ROUTER_API_KEY "$etc/router.env") == "$router_key" && $(< "$etc/password") == "$old_password" ]] ||
  fail 'the rotated key was not applied, or the password changed'
grep -qE '^(git|npm) ' "$log" && fail 'a model change or key rotation built Pithagoras again'
[[ $(kv PORTAL_SECRET "$env_file") == "$secret" ]] || fail 'a rerun signed every browser out'
pass 'a pool model and a rotated router key are applied on rerun, keeping the password and the release'

# 5. The router rejects the key; a router that needs a key gets none.
before=$(cat "$config" "$env_file" "$etc/router.env")
out=$(guest FAKE_ROUTER_KEY=sk-router-something-else) && fail 'a rejected key was accepted'
[[ $out == *'rejected the API key'*'--reconfigure'* ]] || fail "rejected key message: $out"
[[ $(cat "$config" "$env_file" "$etc/router.env") == "$before" ]] || fail 'a rejected key changed the configuration'
reset_tree
out=$(guest) && fail 'a missing key was accepted'
[[ $out == *'requires its API key'* ]] || fail "missing key message: $out"
grep -q '^apt-get install' "$log" && fail 'packages installed before the probe'
pass 'a key the router rejects, or no key at all, stops the run before anything changes'

# 6. The direct tool probe fails: rolled back; it can be skipped.
reset_tree; push_key
out=$(guest FAKE_CHAT_STATUS=400 FAKE_CHAT_ERROR='gemma3:12b does not support tools') && fail 'a failed tool probe was accepted'
[[ $out == *'Direct model-server chat probe failed'*'does not support tools'* ]] || fail "probe message: $out"
[[ ! -e $etc/settings && ! -e $state/direct-active && ! -e $opt/app && ! -d $opt/releases/$pinned &&
   ! -e $etc/password ]] || fail 'settings, dispatcher or the new release kept after a failed probe'
[[ -e $deploy/router-api-key ]] || fail 'the key file must stay for a retry'
rm -f "$state/probe.json"
out=$(guest FAKE_CHAT_STATUS=400 PITHAGORAS_SKIP_CHAT_PROBE=true) || fail "skip probe: $out"
[[ ! -e $state/probe.json ]] || fail 'PITHAGORAS_SKIP_CHAT_PROBE still sent a chat request'
pass 'a failed direct tool-call probe rolls back the settings and the new release; it can be skipped explicitly'

# 7. Unknown model, unreachable router, a model the dispatcher cannot use.
reset_tree; push_key
out=$(guest PITHAGORAS_MODEL=nope:1b) && fail 'an unadvertised model was accepted'
[[ $out == *"does not advertise model 'nope:1b'"* ]] || fail "model message: $out"
out=$(guest FAKE_ROUTER_DOWN=1) && fail 'an unreachable router was accepted'
[[ $out == *'unreachable'* ]] || fail "unreachable message: $out"
out=$(guest PITHAGORAS_MODEL=large) && fail 'a model without tools or context was accepted'
[[ $out == *"does not offer PITHAGORAS_MODEL 'large'"* ]] || fail "unusable model message: $out"
out=$(guest FAKE_GITHUB_DOWN=1 PITHAGORAS_VERSION=latest) && fail 'an unreachable GitHub was accepted'
[[ $out == *'Could not list the releases of https://github.com/thecodacus/pithagoras.git'* ]] || fail "GitHub message: $out"
out=$(guest PITHAGORAS_VERSION=7.7.7) && fail 'a release that does not exist was accepted'
[[ $out == *'has no release 7.7.7'* ]] || fail "missing release message: $out"
pass 'an unadvertised model, an unreachable router or GitHub, an unknown release, or a model the dispatcher refuses is reported'

# 8. Releases: an upgrade swaps the running one and keeps the one before; a
# release that does not start is rolled back, with the database it upgraded.
reset_tree; push_key
guest >/dev/null || fail 'setup for the upgrade'
out=$(guest PITHAGORAS_VERSION=0.3.1) || fail "upgrade: $out"
[[ $(running) == 0.3.1 && -d $opt/releases/$pinned && ! -e $opt/releases/$(release_of 0.3.1) ]] ||
  fail 'the upgrade did not switch to 0.3.1 and keep 0.3.0'
grep -q "^PITHAGORAS_RELEASE=$(release_of 0.3.1)\$" "$etc/settings" || fail 'the new release is not recorded'
prev_config=$(< "$config"); prev_settings=$(< "$etc/settings"); prev_db=$(< "$home/portal/portal.db")
out=$(guest PITHAGORAS_VERSION=0.3.2 PITHAGORAS_MAX_TOKENS=4096 FAKE_BROKEN_RELEASE=0.3.2) && fail 'a release that does not start was accepted'
[[ $out == *'did not answer on port 4100'*'running again'* ]] || fail "upgrade rollback message: $out"
grep -q '^portal 0.3.2 started' "$log" || fail 'the broken release was never started'
[[ $(running) == 0.3.1 && ! -e $opt/releases/$(release_of 0.3.2) && $(< "$home/portal/portal.db") == "$prev_db" ]] ||
  fail 'the rollback did not switch back to 0.3.1 with its database and remove 0.3.2'
[[ $(< "$config") == "$prev_config" && $(< "$etc/settings") == "$prev_settings" ]] || fail 'rollback did not restore the config and settings'
[[ -z $(find "$opt" -maxdepth 1 -name 'database.*') ]] || fail 'the database copy was left behind'
out=$(guest PITHAGORAS_VERSION=0.3.2) || fail "second upgrade: $out"
[[ $(running) == 0.3.2 && -d $opt/releases/$(release_of 0.3.1) && ! -e $opt/releases/$pinned ]] ||
  fail 'only the running and the previous release are kept'
pass 'an upgrade swaps in the new release; one that does not start is rolled back with its database and running again; two releases are kept'

# 9. The previous portal fails too: every call to it is refused.
mv "$bin/curl" "$bin/curl.real"
cat > "$bin/curl" <<WRAP
#!/usr/bin/env bash
for a in "\$@"; do
  if [[ \$a == http://127.0.0.1:41* ]]; then
    [[ " \$* " == *" -w "* ]] && printf 000
    exit 7
  fi
done
exec "$bin/curl.real" "\$@"
WRAP
chmod +x "$bin/curl"
out=$(guest PITHAGORAS_VERSION=0.3.2 PITHAGORAS_MAX_TOKENS=4096) && fail 'a double failure was accepted'
mv -f "$bin/curl.real" "$bin/curl"
[[ $out == *'did not become healthy either'* ]] || fail "double failure message: $out"
pass 'a rollback whose previous portal does not come back either is reported as failed too'

# 10. latest is resolved, recorded exactly and followed.
reset_tree; push_key
out=$(guest PITHAGORAS_VERSION=latest FAKE_TAGS='0.3.0 0.3.1') || fail "latest: $out"
[[ $(running) == 0.3.1 ]] || fail 'latest is not the highest release'
grep -q '^PITHAGORAS_VERSION=latest$' "$etc/settings" && grep -q "^PITHAGORAS_RELEASE=$(release_of 0.3.1)\$" "$etc/settings" ||
  fail 'latest is not recorded with its exact release'
[[ $out == *'Pin this release with PITHAGORAS_VERSION=0.3.1'* ]] || fail "pin hint: $out"
out=$(guest PITHAGORAS_VERSION=latest FAKE_TAGS='0.3.0 0.3.1') || fail "latest rerun: $out"
[[ $out == *'nothing to do'* ]] || fail 'an unchanged latest did work'
out=$(guest PITHAGORAS_VERSION=latest) || fail "latest moved: $out"
[[ $(running) == 0.3.2 ]] || fail 'a moved latest was not followed'
pass 'latest is recorded as its exact release and followed'

# 11. A models.json with comments is refused, and everything is restored.
reset_tree; push_key
guest >/dev/null || fail 'setup for comments'
cp "$config" "$tmp_root/clean.json"
sed -i '1a\  // mine' "$config"
prev_env=$(< "$env_file")
out=$(guest PITHAGORAS_MAX_TOKENS=4096) && fail 'a models.json with comments was accepted'
[[ $out == *'not plain JSON'* ]] || fail "comments message: $out"
grep -q '// mine' "$config" && [[ $(< "$env_file") == "$prev_env" ]] || fail 'the file or the environment was not restored'
grep -q '^PITHAGORAS_MAX_TOKENS=8192$' "$etc/settings" || fail 'settings not restored'
cp "$tmp_root/clean.json" "$config"
pass 'a models.json with comments is not rewritten: the run is rolled back'

# 12. The password changed in the portal; another port; the portal's own model.
sed -i 's/^password=.*/password=changed-in-the-portal/' "$home/portal/portal.db"
: > "$log"
out=$(guest PITHAGORAS_PORT=4200) && fail 'a password the portal refuses was accepted'
[[ $out == *'does not accept the password in'*'Nothing was changed.'* ]] || fail "password message: $out"
grep -qE '^(apt-get|systemctl (stop|restart))' "$log" && fail 'the refused password still changed something'
[[ $(grep -c 'api/auth/login' "$log") -le 2 ]] || fail 'refused logins were repeated (the portal locks an address out after ten)'
out=$(guest PITHAGORAS_PORT=4200 FAKE_LOGIN_LIMIT=1) && fail 'a login limit was ignored'
[[ $out == *'Wait 15 minutes'* ]] || fail "login limit message: $out"
mv "$etc/password" "$etc/password.away"
out=$(guest PITHAGORAS_PORT=4200) && fail 'a missing password file was replaced'
[[ $out == *'has a database with a password of its own'* ]] || fail "missing password message: $out"
echo changed-in-the-portal > "$etc/password"; chmod 0600 "$etc/password"
out=$(guest PITHAGORAS_PORT=4200 FAKE_PORTAL_CHOICE=cloud/big) || fail "the new password: $out"
[[ $(kv PORT "$env_file") == 4200 && $out == *'New chats use cloud/big'* ]] || fail "port or model note: $out"
pass 'a password changed in the portal stops the run before anything changes; written to its file it works; the port follows PITHAGORAS_PORT'

# 13. Direct targets: one provider each; a removed one goes; one that is down keeps its models; the operator's stay.
reset_tree; push_key
printf 'strata-192-168-11-154-8080=strata+http://192.168.11.154:8080\nollama-192-168-11-153-11434=http://192.168.11.153:11434\n' > "$deploy/targets"
out=$(guest) || fail "install with targets: $out"
for name in strata-192-168-11-154-8080 ollama-192-168-11-153-11434; do
  [[ $(jq_ "$config" "providers.$name.baseUrl") == "http://127.0.0.1:8765/t/$name/v1" &&
     $(jq_ "$config" "providers.$name.models.$name-model.id") == "$name-model" ]] || fail "direct provider $name"
done
cmp -s "$deploy/targets" "$etc/targets" || fail 'the targets file was not installed for the dispatcher'
python3 - "$config" <<'PY'
import json, sys
c = json.load(open(sys.argv[1]))
c["providers"]["mine"] = {"name": "Mine"}
c["note"] = "mine"
json.dump(c, open(sys.argv[1], "w"))
PY
out=$(guest FAKE_TARGET_DOWN=strata-192-168-11-154-8080) || fail "a target down: $out"
[[ $out == *'Could not list the models of strata-192-168-11-154-8080'* ]] || fail 'a target that is down is not reported'
[[ $(jq_ "$config" providers.strata-192-168-11-154-8080.models) == *'strata-192-168-11-154-8080-model'* ]] || fail 'a target that is down lost its provider'
printf 'strata-192-168-11-154-8080=strata+http://192.168.11.154:8080\n' > "$deploy/targets"
out=$(guest) || fail "rerun with a target removed: $out"
[[ $(jq_ "$config" providers.ollama-192-168-11-153-11434) == null ]] || fail 'the stale provider is still configured'
[[ $(jq_ "$config" providers.mine.name) == Mine && $(jq_ "$config" note) == mine ]] || fail "the operator's settings were dropped"
printf 'Bad Name=http://x:1\n' > "$deploy/targets"
out=$(guest) && fail "an invalid targets file was accepted: $out"
[[ $out == *'invalid line'* ]] || fail "invalid targets message: $out"
printf 'osr=http://x:1\n' > "$deploy/targets"
out=$(guest) && fail 'a target named osr was accepted'
rm -f "$deploy/targets"
pass "direct targets: a provider per model server, kept through an outage, removed with the server; the operator's own settings stay"

# 13b. A Kindi target: pi and the portal wait twice the router's budget.
reset_tree; push_key
printf 'kindi-192-168-11-14-8093=kindi+http://192.168.11.14:8093\n' > "$deploy/targets"
out=$(guest KINDI_READ_TIMEOUT_SECONDS=5400) || fail "install with a Kindi target: $out"
[[ $(jq_ "$home/.pi/agent/settings.json" httpIdleTimeoutMs) == $((5400 * 2000)) &&
   $(kv PORTAL_FETCH_HEADERS_TIMEOUT_MS "$env_file") == $((5400 * 2000)) ]] || fail 'the wait for a Kindi server'
grep -qx 'KINDI_READ_TIMEOUT_SECONDS=5400' "$etc/settings" || fail 'the dispatcher budget is not in the settings record'
out=$(guest KINDI_READ_TIMEOUT_SECONDS=0) && fail "an invalid Kindi budget was accepted: $out"
rm -f "$deploy/targets"
pass 'a Kindi target: pi and the portal wait twice the router'"'"'s read budget'

# 14. One run at a time.
exec {held}>>"$tmp_root/etc/pithagoras-target.lock"
flock "$held"
out=$(guest) && fail 'a second concurrent run was accepted'
[[ $out == *'Another install-target.sh run holds'* ]] || fail "lock message: $out"
exec {held}>&-
pass 'a second concurrent run is refused'

# 15. Honcho memory: MCP server and instructions with this CT's workspace; a
# failed run restores them; HONCHO_URL= removes them.
reset_tree; push_key
printf 'honcho-key-A-0123456789\n' > "$deploy/honcho-api-key"
out=$(guest HONCHO_URL=http://192.0.2.85:8000/) || fail "Honcho on: $out"
[[ $(jq_ "$mcp" mcpServers.honcho.url) == http://192.0.2.85:3000/mcp &&
   $(jq_ "$mcp" mcpServers.honcho.headers.X-Honcho-Workspace-ID) == pithagoras-284 ]] || fail "Honcho entry: $(cat "$mcp")"
grep -q 'Workspace: `pithagoras-284`' "$home/.pi/agent/AGENTS.md" || fail 'no Honcho instructions'
grep -q honcho-key-A "$mcp" "$log" && fail 'the Honcho key is in mcp.json or on a command line'
[[ $(kv OSR_HONCHO_KEY "$env_file") == honcho-key-A-0123456789 ]] || fail 'the Honcho key is not in the environment'
grep -q '^HONCHO_WORKSPACE=pithagoras-284$' "$etc/settings" || fail 'the workspace is not recorded'
printf 'honcho-key-B-0123456789\n' > "$deploy/honcho-api-key"
out=$(guest HONCHO_URL=http://192.0.2.85:8000 FAKE_CHAT_STATUS=400) && fail 'a failed probe was accepted'
[[ $(kv OSR_HONCHO_KEY "$env_file") == honcho-key-A-0123456789 ]] || fail 'a failed run did not put the previous key back'
out=$(guest HONCHO_URL=http://192.0.2.85:8000 FAKE_HONCHO_DOWN=1) && fail 'an unreachable Honcho was accepted'
[[ $out == *'http://192.0.2.85:3000/mcp is unreachable'* ]] || fail "Honcho down: $out"
out=$(guest HONCHO_URL=) || fail "Honcho off: $out"
[[ $(jq_ "$mcp" mcpServers) == '{}' && ! -e $home/.pi/agent/AGENTS.md && ! -e $deploy/honcho-api-key ]] || fail 'HONCHO_URL= left the server, instructions or key behind'
grep -q '^OSR_HONCHO_KEY=' "$env_file" && fail 'HONCHO_URL= left the key in the environment'
external_honcho_key=$tmp_root/external-honcho-key
printf 'external-honcho-key\n' > "$external_honcho_key"
out=$(guest HONCHO_URL=http://192.0.2.85:8000 HONCHO_API_KEY_FILE="$external_honcho_key" FAKE_HONCHO_NO_GATEWAY=1) || fail "external Honcho on: $out"
[[ $(jq_ "$mcp" mcpServers.honcho.headers.X-Honcho-Workspace-ID) == osr ]] || fail 'a Honcho without OSR'"'"'s gateway did not get the osr workspace'
out=$(guest HONCHO_URL=http://192.0.2.85:8000 HONCHO_API_KEY_FILE="$external_honcho_key" FAKE_HONCHO_BAD_KEY=external-honcho-key) && fail 'a rejected Honcho key was accepted'
[[ $out == *"rejected this CT's key"* ]] || fail "no rejected-key error: $out"
out=$(guest HONCHO_URL= HONCHO_API_KEY_FILE="$external_honcho_key") || fail "external Honcho off: $out"
[[ $(<"$external_honcho_key") == external-honcho-key ]] || fail 'disabling Honcho deleted a caller-supplied key file'
pass 'Honcho: its MCP server and instructions with the workspace the gateway names; a failed run restores them; HONCHO_URL= removes them'

# 16. Open Terminal: Pithagoras's own workspace as MCP server open-terminal.
reset_tree; push_key
ot_key=ot-key-0123456789abcdef
printf '%s\n' "$ot_key" > "$deploy/open-terminal-key"
out=$(guest OPEN_TERMINAL_URL=http://192.0.2.70:8000/) || fail "Open Terminal on: $out"
[[ $(jq_ "$mcp" mcpServers.open-terminal.url) == http://192.0.2.70:8000/mcp &&
   $(jq_ "$mcp" mcpServers.open-terminal.headers) == '{"Authorization":"Bearer ${OSR_OPEN_TERMINAL_KEY}"}' ]] || fail "MCP entry: $(cat "$mcp")"
grep -q "$ot_key" "$mcp" && fail 'mcp.json holds the Open Terminal key'
[[ $(kv OSR_OPEN_TERMINAL_KEY "$env_file") == "$ot_key" ]] || fail 'the key is not in the server environment'
grep -q -- "$ot_key" "$log" && fail 'the Open Terminal key appeared in a command line'
out=$(guest OPEN_TERMINAL_URL=http://192.0.2.70:8000 FAKE_OT_KEY=another-key-0123456789) && fail 'a rejected key was accepted'
[[ $out == *'rejected this CT'* ]] || fail "rejected key message: $out"
out=$(guest OPEN_TERMINAL_URL=http://192.0.2.70:8000 FAKE_OT_DOWN=1) && fail 'an unreachable terminal was accepted'
[[ $out == *'unreachable from this CT'* ]] || fail "unreachable message: $out"
out=$(guest OPEN_TERMINAL_URL=) || fail "Open Terminal off: $out"
[[ $(jq_ "$mcp" mcpServers) == '{}' ]] || fail 'OPEN_TERMINAL_URL= left the MCP server'
grep -q '^OSR_OPEN_TERMINAL_KEY=' "$env_file" && fail 'OPEN_TERMINAL_URL= left the key in the environment'
[[ ! -e $deploy/open-terminal-key ]] || fail 'OPEN_TERMINAL_URL= left the pushed key'
pass 'Open Terminal: MCP server with the key only in the root-only environment, checked from the CT; OPEN_TERMINAL_URL= removes it'

# 17. The chat endpoint for Open WebUI: its own key and account, a root-only
# environment, health-checked; a failure rolls back; off removes it, keeps the key.
reset_tree; push_key
out=$(guest PITHAGORAS_API=true) || fail "chat endpoint on: $out"
api_env=$etc/api.env
[[ -s $etc/api-key && $(stat -c %a "$etc/api-key") == 600 && $(wc -c < "$etc/api-key") -ge 64 ]] || fail 'the bearer key'
api_key=$(< "$etc/api-key")
[[ $(kv PITHAGORAS_API_KEY "$api_env") == "$api_key" && $(kv PITHAGORAS_PASSWORD "$api_env") == "$(< "$etc/password")" &&
   $(kv PITHAGORAS_PORT "$api_env") == 4100 && $(kv PITHAGORAS_API_PORT "$api_env") == 4101 &&
   $(kv PITHAGORAS_API_PERMISSIONS "$api_env") == reject && $(kv PITHAGORAS_API_MODEL "$api_env") == pithagoras ]] ||
  fail "chat endpoint environment: $(sed 's/=.*/=.../' "$api_env")"
[[ $(stat -c %a "$api_env") == 600 ]] && grep -q "chown root:root $api_env" "$log" || fail 'the chat endpoint environment is not root-only'
[[ -e $state/user-pithagoras-api && -e $state/api-active && -f $units/pithagoras-api.service ]] || fail 'account, unit or start'
cmp -s "$tmp_root/pithagoras-api.py" "$here/openai-proxy.py" || fail 'the chat endpoint was not installed'
grep -q '^PITHAGORAS_API=true$' "$etc/settings" && grep -q "^API_KEY_SHA256=$(printf '%s' "$api_key" | sha256sum | cut -d' ' -f1)\$" "$etc/settings" ||
  fail 'the chat endpoint is not recorded'
grep -q -- "$api_key" "$etc/settings" "$config" "$env_file" && fail 'the bearer key is somewhere besides api-key and api.env'
grep '^curl ' "$log" | grep -q -- "$api_key" && fail 'the bearer key was passed to curl in argv'
grep -q '^curl .*http://127.0.0.1:4101/v1/models' "$log" || fail 'the chat endpoint was not health-checked with the key'
[[ $out == *'Chat endpoint: http://<CT IPv4>:4101/v1, model pithagoras'* ]] || fail "chat endpoint summary: $out"
: > "$log"
out=$(guest PITHAGORAS_API=true) || fail "chat endpoint rerun: $out"
[[ $out == *'nothing to do'* ]] || fail "an unchanged chat endpoint did work: $out"
rm -f "$state/api-active"
out=$(guest PITHAGORAS_API=true) || fail "stopped chat endpoint: $out"
[[ $out == *'not running or not healthy'* && -e $state/api-active && $(< "$etc/api-key") == "$api_key" ]] ||
  fail 'a stopped chat endpoint was not started again with the same key'
prev_api_env=$(< "$api_env"); prev_settings=$(< "$etc/settings")
: > "$log"
out=$(guest PITHAGORAS_API=true PITHAGORAS_API_PORT=4200 FAKE_API_DOWN=1) && fail 'a chat endpoint that does not answer was accepted'
[[ $out == *'pithagoras-api.service did not answer /healthz and /v1/models on port 4200'* && $out == *'running again'* ]] ||
  fail "chat endpoint failure: $out"
[[ $(< "$api_env") == "$prev_api_env" && $(< "$etc/settings") == "$prev_settings" ]] || fail 'the chat endpoint failure was not rolled back'
[[ -e $state/api-active && $(grep -c '^systemctl restart pithagoras-api.service$' "$log") == 2 ]] ||
  fail 'the rollback did not restart the previous chat endpoint (with its restored settings)'
out=$(guest PITHAGORAS_API=true PITHAGORAS_API_PORT=4200 PITHAGORAS_API_PERMISSIONS=allow) || fail "chat endpoint port: $out"
[[ $(kv PITHAGORAS_API_PORT "$api_env") == 4200 && $(kv PITHAGORAS_API_PERMISSIONS "$api_env") == allow ]] || fail 'port or permissions not applied'
out=$(guest PITHAGORAS_API=false) || fail "chat endpoint off: $out"
[[ ! -e $state/api-active && ! -e $units/pithagoras-api.service && ! -e $api_env && ! -e $tmp_root/pithagoras-api.py ]] ||
  fail 'PITHAGORAS_API=false left the chat endpoint behind'
[[ $(< "$etc/api-key") == "$api_key" ]] || fail 'turning the chat endpoint off dropped its key (Open WebUI'"'"'s connection uses it)'
[[ $out == *'chat endpoint is off'* ]] || fail "chat endpoint off message: $out"
out=$(guest PITHAGORAS_API=false) || fail "chat endpoint off rerun: $out"
[[ $out == *'nothing to do'* ]] || fail 'an unchanged installation without the chat endpoint did work'
out=$(guest PITHAGORAS_API=true) || fail "chat endpoint on again: $out"
[[ $(kv PITHAGORAS_API_KEY "$api_env") == "$api_key" ]] || fail 'the chat endpoint came back with another key'
pass 'the chat endpoint: its own key, account and root-only environment, health-checked; rolled back on failure; off removes it but keeps the key'

# 18. Sub-tasks: OSR's "subagent" for the subagent extension, unless the
# operator chose a model in Pithagoras.
sub=$home/portal/extension-data/pithagoras-subagent/settings.json
[[ $(jq_ "$sub" model) == osr/subagent ]] || fail "sub-tasks by default: $(cat "$sub")"
out=$(guest PITHAGORAS_SUBAGENT_MODEL=qwen3:32b) || fail "a named sub-task model: $out"
[[ $(jq_ "$sub" model) == osr/qwen3:32b ]] || fail 'the named sub-task model is not set'
out=$(guest PITHAGORAS_SUBAGENT_MODEL=no-such-model) && fail 'an unknown sub-task model was accepted'
[[ $(jq_ "$sub" model) == osr/qwen3:32b ]] || fail 'a refused sub-task model was not rolled back'
out=$(guest PITHAGORAS_SUBAGENT_MODEL=inherit) || fail "inherit: $out"
[[ $(jq_ "$sub" model) == null ]] || fail 'inherit left a sub-task setting'
out=$(guest FAKE_DIRECT_MODELS=auto,small,qwen3:32b) || fail "a router without the alias: $out"
[[ $out == *"does not offer 'subagent' yet"* && $(jq_ "$sub" model) == null ]] || fail "a missing alias: $out"
out=$(guest) || fail "after the router update: $out"
[[ $(jq_ "$sub" model) == osr/subagent ]] || fail 'the alias was not picked up once offered'
out=$(guest) || fail "sub-tasks unchanged: $out"
[[ $out == *'nothing to do'* ]] || fail 'an unchanged sub-task setting did work'
echo '{"model": "cloud/my-own", "maxParallel": 2}' > "$sub"
out=$(guest PITHAGORAS_SUBAGENT_MODEL=inherit) || fail "own sub-task model: $out"
[[ $out == *'Kept the subagent model chosen in Pithagoras (cloud/my-own)'* && $(jq_ "$sub" model) == cloud/my-own && $(jq_ "$sub" maxParallel) == 2 ]] ||
  fail "the operator's subagent settings were changed: $(cat "$sub")"
pass 'sub-tasks: "subagent" by default; a name, inherit, an older router and own settings'

printf '%s install cases passed. No system files, packages or services were touched.\n' "$passed"
