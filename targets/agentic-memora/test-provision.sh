#!/usr/bin/env bash
# The Agentic Memora provisioner: its plan and checks, its firewall rules, and create and
# reconfigure runs against a fake pct. No Proxmox host and no root needed.
set -Eeuo pipefail
exec </dev/null
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$here/../../tests/lib/assert.sh"
provision=$here/provision-lxc.sh
tmp=$(mktemp -d "${TMPDIR:-/tmp}/agentic-memora-provision-test.XXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
common=(CT_ID=289 ROUTER_CT_ID=280 ROUTER_IP=192.0.2.80 TEMPLATE=local:vztmpl/debian-13-standard_13.1-1_amd64.tar.zst
  STORAGE=local-lvm IP_CIDR=192.0.2.89/24 GATEWAY=192.0.2.1)
plan() { env "${common[@]}" "$@" bash "$provision" --dry-run 2>&1; }

describe agentic_memora_dry_run
out=$(plan AGENTIC_MEMORA_CLIENT_IPS='192.0.2.82 192.0.2.83')
assert_contains "a valid setup gets a plan" 'Would create Agentic Memora CT 289 at 192.0.2.89' "$out"
assert_contains "the CT embeds by itself" "Qwen3-Embedding-0.6B on the CT's CPU" "$out"
assert_contains "the chat model is a tier" 'Chat model                 small' "$out"
assert_contains "or the named one" 'qwen3:8b' "$(plan AGENTIC_MEMORA_MODEL=qwen3:8b)"
assert_contains "every Open WebUI user gets the tools" 'all users, each with a memory of their own' "$out"
assert_contains "or admins only when asked" 'admin-only until you grant it' "$(plan AGENTIC_MEMORA_WEBUI_ACCESS=keep)"
assert_contains "the router's firewall gets a rule" '192.0.2.89/32 -p tcp -dport <router port> -log nolog # osr-agentic-memora-access' "$out"
assert_not_contains "unless it is left alone" osr-agentic-memora-access "$(plan AGENTIC_MEMORA_ROUTER_FIREWALL=false)"
for missing in CT_ID ROUTER_CT_ID ROUTER_IP IP_CIDR GATEWAY TEMPLATE STORAGE; do
  assert_fail "a missing $missing is not guessed" plan "$missing="
done
assert_fail "the router's address is refused" plan IP_CIDR=192.0.2.80/24
assert_fail "an agent cannot have the Agentic Memora address" plan AGENTIC_MEMORA_CLIENT_IPS=192.0.2.89
assert_fail "agent addresses are checked" plan AGENTIC_MEMORA_CLIENT_IPS=192.0.2.300
assert_fail "Debian 12's Python does not fit the package lock" plan TEMPLATE=local:vztmpl/debian-12-standard_12.0-1_amd64.tar.zst
assert_fail "too little memory for the embedding model" plan MEMORY_MB=4096
assert_fail "a model name cannot carry shell text" plan "AGENTIC_MEMORA_MODEL=\$(id)"
assert_fail "access is all or keep" plan AGENTIC_MEMORA_WEBUI_ACCESS=yes
assert_fail "--rotate-keys needs an existing CT" env "${common[@]}" bash "$provision" --dry-run --rotate-keys
out=$(env "${common[@]}" bash "$provision" --dry-run --reconfigure --rotate-keys 2>&1)
assert_contains "a reconfigure can rotate the keys" "Would replace the server's internal key and Open WebUI's key" "$out"
assert_contains "and keeps the CT's model" 'kept from the CT' "$out"

describe agentic_memora_rules
# shellcheck disable=SC1090
source <(awk '/^# Agentic Memora firewall helpers$/{c=1;next} /^# End Agentic Memora firewall helpers\.$/{c=0} c' "$provision")
rules=$(agentic_memora_rules 192.0.2.80 '192.0.2.82 192.0.2.83')
assert_eq "one rule per admitted source" 3 "$(grep -c '^IN ACCEPT' <<< "$rules")"
assert_eq "all to the gateway's port" 3 "$(grep -c -- '-dport 8096 ' <<< "$rules")"
printf '[OPTIONS]\nenable: 1\n\n[RULES]\n%s\nIN ACCEPT -source 192.0.2.60/32 -p tcp -dport 8096 -log nolog # osr-monitoring-probe\n' "$rules" > "$tmp/fw"
assert_eq "agents are read back" '192.0.2.82 192.0.2.83' "$(agentic_memora_fw_sources "$tmp/fw" osr-agentic-memora-client)"
assert_eq "and the router" 192.0.2.80 "$(agentic_memora_fw_sources "$tmp/fw" osr-agentic-memora-router)"

describe agentic_memora_fw_update
swap=$here/../pve-firewall-swap.pl
own='osr-agentic-memora-(router|client)'
mkdir -p "$tmp/pve/firewall" "$tmp/stage"
live=$tmp/pve/firewall/289.fw
cp "$tmp/fw" "$live"
assert_ok "the owned rules are replaced" agentic_memora_fw_update "$live" "$own" "$(agentic_memora_rules 192.0.2.81 '')" "$tmp/stage" 289 "$tmp/pve" "$swap"
assert_eq "by the new ones alone" 1 "$(grep -c '# osr-agentic-memora-' "$live")"
assert_contains "other rules stay" 'osr-monitoring-probe' "$(cat "$live")"
cp "$tmp/fw" "$live"; touch "$tmp/edit"
status=0; OSR_FW_SWAP_TEST_EDIT_FILE=$tmp/edit agentic_memora_fw_update "$live" "$own" x "$tmp/stage" 289 "$tmp/pve" "$swap" 2>/dev/null || status=$?
assert_eq "an edit made meanwhile stops the update" 1 "$status"
assert_contains "and is kept" '# edited meanwhile' "$(cat "$live")"

# --- whole runs ----------------------------------------------------------------
bin=$tmp/bin; mkdir -p "$bin"
export FAKE=$tmp/fake; mkdir -p "$FAKE"
printf '#!/bin/sh\necho 0\n' > "$bin/id"
printf '#!/bin/sh\nexit 0\n' > "$bin/pvesh"
printf '#!/bin/sh\necho "$FAKE/template"\n' > "$bin/pvesm"
printf '#!/bin/sh\n' > "$bin/sleep"
# pct: logs each call and keeps the pushed files; $FAKE/<name> files change what
# it answers.
cat > "$bin/pct" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE/calls"
case $1 in
  status) [[ ! -e $FAKE/down-$2 ]] && echo 'status: running' ;;
  config) printf 'net0: name=eth0,bridge=vmbr0,gw=192.0.2.1,ip=192.0.2.89/24,type=veth\ntags: %s\n' "$(cat "$FAKE/tags" 2>/dev/null || echo 'ai;ai-tools;osr-target;agentic-memora')" ;;
  start) cp "$PVE_ETC/firewall/$2.fw" "$FAKE/fw-at-start" ;;
  push) cp "$3" "$FAKE/push-$2-$(basename "$4")" ;;
  exec)
    case "$*" in
      *'route get'*) echo '192.0.2.89 dev eth0 src 192.0.2.80 uid 0' ;;
      *ROUTER_PORT*) echo 8010 ;;
      *router.ini) echo 1800 ;;
      *ROUTER_API_KEY*) echo router-secret ;;
      *STRATA_API_KEY*) echo STRATA_API_KEY=backend-secret ;;
      *'cat /etc/agentic-memora-target/openwebui-key') echo gateway-key ;;
      *'/etc/agentic-memora-target/webui-access'*) [[ $4 != sed ]] || cat "$FAKE/access" 2>/dev/null ;;
      *install-target.sh) [[ ! -e $FAKE/fail-guest ]] ;;
      *webui-model-tools.py*) [[ ! -e $FAKE/no-models ]] ;;
      *integrate-webui.py*--check*) [[ ! -e $FAKE/fail-token ]] ;;
      *integrate-webui.py*) [[ ! -e $FAKE/fail-webui ]] ;;
    esac ;;
esac
SH
chmod +x "$bin"/*
touch "$FAKE/template"
export PVE_ETC=$tmp/pve
run() { # run [NAME=VALUE...] -- [FLAG...]: sets $out and $rc
  local -a vars=()
  while [[ $1 != -- ]]; do vars+=("$1"); shift; done; shift
  rm -f "$FAKE/calls"
  rc=0; out=$(env "PATH=$bin:$PATH" NONINTERACTIVE=true "${common[@]}" OPENWEBUI_ADMIN_TOKEN=admin-secret "${vars[@]}" bash "$provision" "$@" 2>&1) || rc=$?
}
calls() { cat "$FAKE/calls"; }
line() { grep -n -- "$1" "$FAKE/calls" | head -n1 | cut -d: -f1; }

describe agentic_memora_create
rm -f "$live"
router_fw=$tmp/pve/firewall/280.fw
printf '[OPTIONS]\nenable: 1\n\n[RULES]\nIN ACCEPT -source 192.0.2.0/28 -p tcp -dport 8010\n' > "$router_fw"
run AGENTIC_MEMORA_CLIENT_IPS=192.0.2.82 AGENTIC_MEMORA_MODEL=medium --
assert_eq "a create run succeeds" 0 "$rc"
assert_contains "the CT is unprivileged" '--unprivileged 1' "$(calls)"
assert_contains "and tagged" '--tags ai;ai-tools;osr-target;agentic-memora' "$(calls)"
assert_contains "the firewall drops the rest" 'policy_in: DROP' "$(cat "$FAKE/fw-at-start")"
assert_contains "before the CT first starts" '# osr-agentic-memora-client' "$(cat "$FAKE/fw-at-start")"
assert_contains "the router admits the CT to its API" '192.0.2.89/32 -p tcp -dport 8010 -log nolog # osr-agentic-memora-access' "$(cat "$router_fw")"
assert_contains "beside whom it admitted" '192.0.2.0/28' "$(cat "$router_fw")"
assert_contains "the guest gets the router, its timeout and the model" \
  'env ROUTER_URL=http://192.0.2.80:8010 KINDI_READ_TIMEOUT_SECONDS=1800 AGENTIC_MEMORA_SKIP_CHAT_PROBE=false AGENTIC_MEMORA_ROTATE_KEYS=false AGENTIC_MEMORA_MODEL=medium bash' "$(calls)"
assert_not_contains "no key is on a command line" -secret "$(calls)"
assert_not_contains "nor in the output" -secret "$out"
assert_eq "the router key goes in a file" router-secret "$(cat "$FAKE/push-289-router-api-key")"
assert_eq "so do the model servers'" STRATA_API_KEY=backend-secret "$(cat "$FAKE/push-289-backend-keys")"
for file in requirements.lock agentic-memora-gateway.py agentic-memora-server.service; do
  assert_ok "the guest gets $file" cmp -s "$here/$file" "$FAKE/push-289-$file"
done
assert_ok "the router's staging directory is removed" grep -q '^exec 280 -- rm -rf -- /root/agentic-memora-integration-' "$FAKE/calls"
assert_ok "Open WebUI's key is checked before a CT exists" test "$(line --check)" -lt "$(line '^create')"
assert_contains "the tools are for all users" '--access=all' "$(calls)"
assert_ok "the choice is recorded before Open WebUI is touched" test "$(line webui-access)" -lt "$(line --access=)"
assert_contains "the tools are switched on for the models" 'webui-model-tools.py http://127.0.0.1:8080' "$(grep '^exec 280 .*agentic-memora$' "$FAKE/calls")"
assert_contains "an unattended install names the command for agents" 'Connect agents to it: bash targets/agentic-memora/connect-agent.sh' "$out"
run -- ; assert_contains "an existing firewall file is not replaced" 'Refusing to replace' "$out"
rm -f "$live"; touch "$FAKE/fail-token"; run --; rm "$FAKE/fail-token"
assert_ne "a refused admin key stops the run" 0 "$rc"
assert_not_contains "before a CT is created" '
create' "$(calls)"

describe agentic_memora_agent_scan
nodes=$tmp/nodes; mkdir -p "$nodes/pve1/lxc" "$nodes/pve2/lxc"
printf 'net0: name=eth0,ip=192.0.2.82/24\ntags: osr-target;hermes\n' > "$nodes/pve1/lxc/210.conf"
printf 'net0: name=eth0,ip=192.0.2.83/24\ntags: osr-target;openclaw\n' > "$nodes/pve2/lxc/220.conf"
admitted='Agents admitted (8096)    '
assert_contains "auto admits every agent CT in the cluster" "$admitted 192.0.2.82 192.0.2.83" "$(plan PVE_NODES_DIR="$nodes" AGENTIC_MEMORA_CLIENT_IPS=auto)"
out=$(plan PVE_NODES_DIR="$nodes" PVE_INTERACTIVE=true PVE_CONFIRM=false <<< $'\n\n\n')
assert_contains "a person is asked for the model" 'Chat model or tier [small]' "$out"
assert_contains "and offered the agents, from every node" '[192.0.2.82 192.0.2.83]' "$out"
assert_contains "Enter admits them" "$admitted 192.0.2.82 192.0.2.83" "$out"
assert_contains "an unattended run admits none by itself" "$admitted none" "$(plan PVE_NODES_DIR="$nodes" NONINTERACTIVE=true)"
run PVE_NODES_DIR="$nodes" OSR_LOCAL_NODE=pve1 AGENTIC_MEMORA_MODEL=small AGENTIC_MEMORA_CLIENT_IPS=192.0.2.82 PVE_INTERACTIVE=true PVE_CONFIRM=false --
assert_eq "an install without an answer still succeeds" 0 "$rc"
assert_contains "a new CT offers the agents in the cluster" 'Agents for Agentic Memora CT 289' "$out"
assert_contains "and says when they were not connected" 'not every agent was connected' "$out"
assert_ok "with the admin key out of the router CT first" \
  test "$(line '^exec 280 -- rm -rf -- /root/agentic-memora-integration-')" -lt "$(line '^exec 289 -- test -x /usr/local/sbin/agentic-memora-clients')"

describe agentic_memora_reconfigure
printf 'all\n' > "$FAKE/access"
printf 'IN ACCEPT -p tcp -dport 22\n' >> "$live"
before=$(cat "$router_fw")
run ROUTER_IP= IP_CIDR= -- --reconfigure
assert_eq "a reconfigure succeeds" 0 "$rc"
assert_contains "agents stay admitted" '192.0.2.82/32 -p tcp -dport 8096' "$(cat "$live")"
assert_contains "so do rules of others" 'dport 22' "$(cat "$live")"
assert_eq "the router's firewall is left as it is" "$before" "$(cat "$router_fw")"
assert_contains "the recorded access is reused" '--access=all' "$(calls)"
assert_not_contains "an unset model is not forwarded" 'AGENTIC_MEMORA_MODEL=' "$(calls)"
run AGENTIC_MEMORA_CLIENT_IPS= AGENTIC_MEMORA_MODEL= -- --reconfigure
assert_not_contains "an empty list withdraws the agents" osr-agentic-memora-client "$(cat "$live")"
assert_contains "an empty model returns to the default" 'AGENTIC_MEMORA_MODEL= bash' "$(calls)"
run -- --reconfigure --rotate-keys
assert_contains "keys are rotated in the guest" AGENTIC_MEMORA_ROTATE_KEYS=true "$(calls)"
touch "$FAKE/fail-webui"; run -- --reconfigure --rotate-keys; rm "$FAKE/fail-webui"
assert_ne "a failed registration fails the run" 0 "$rc"
assert_contains "and says how to recover" 'Until then Open WebUI holds a key that no longer works' "$out"
touch "$FAKE/no-models"; run -- --reconfigure; rm "$FAKE/no-models"
assert_eq "models the tools are not switched on for do not" 0 "$rc"
assert_contains "which is said with the retry" 'Retry: bash tools/webui-model-tools.sh' "$out"
touch "$FAKE/fail-guest"; run -- --reconfigure; rm "$FAKE/fail-guest"
assert_ne "a failed guest fails the run" 0 "$rc"
assert_not_contains "without touching Open WebUI" '--access=' "$(calls)"
echo 'osr-target;honcho' > "$FAKE/tags"; run -- --reconfigure; rm "$FAKE/tags"
assert_contains "another target's CT is refused" 'has no agentic-memora tag' "$out"
touch "$FAKE/down-280"; run -- --reconfigure; rm "$FAKE/down-280"
assert_contains "a stopped router stops the run" 'Router CT 280 is not running' "$out"
run OPENWEBUI_ADMIN_TOKEN= -- --reconfigure
assert_contains "an unattended run needs the admin key" 'Set OPENWEBUI_ADMIN_TOKEN' "$out"

summary
