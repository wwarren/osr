#!/usr/bin/env bash
# The Memora provisioner: its plan and checks, its firewall rules, and create and
# reconfigure runs against a fake pct. No Proxmox host and no root needed.
set -Eeuo pipefail
exec </dev/null
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$here/../../tests/lib/assert.sh"
provision=$here/provision-lxc.sh
tmp=$(mktemp -d "${TMPDIR:-/tmp}/memora-provision-test.XXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
common=(CT_ID=289 ROUTER_CT_ID=280 ROUTER_IP=192.0.2.80 TEMPLATE=local:vztmpl/debian-13-standard_13.1-1_amd64.tar.zst
  STORAGE=local-lvm IP_CIDR=192.0.2.89/24 GATEWAY=192.0.2.1)
plan() { env "${common[@]}" "$@" bash "$provision" --dry-run 2>&1; }

describe memora_dry_run
out=$(plan MEMORA_CLIENT_IPS='192.0.2.82 192.0.2.83')
assert_contains "a valid setup gets a plan" 'Would create Memora CT 289 at 192.0.2.89' "$out"
assert_contains "with a tier as its chat model" 'Chat model                 small' "$out"
assert_contains "or the one named" 'Chat model                 qwen3:8b' "$(plan MEMORA_MODEL=qwen3:8b)"
assert_contains "the CT embeds by itself" "Qwen3-Embedding-0.6B on the CT's CPU" "$out"
assert_contains "every Open WebUI user gets the tools" 'all users, each with a memory of their own' "$out"
assert_contains "or admins only when asked" 'admin-only until you grant it' "$(plan MEMORA_WEBUI_ACCESS=keep)"
assert_contains "the router's firewall admits the CT" 'Would admit 192.0.2.89 to the router API' "$out"
assert_not_contains "unless that file is left alone" 'to the router API' "$(plan MEMORA_ROUTER_FIREWALL=false)"
for missing in CT_ID ROUTER_CT_ID ROUTER_IP IP_CIDR GATEWAY TEMPLATE STORAGE; do
  assert_fail "a missing $missing is not guessed" plan "$missing="
done
assert_fail "the router's address is refused" plan IP_CIDR=192.0.2.80/24
assert_fail "an agent cannot have the Memora address" plan MEMORA_CLIENT_IPS=192.0.2.89
assert_fail "agent addresses are checked" plan MEMORA_CLIENT_IPS=192.0.2.300
assert_fail "only Debian 13 is used" plan TEMPLATE=local:vztmpl/debian-12-standard_12.0-1_amd64.tar.zst
assert_fail "too little memory for the embedding model" plan MEMORY_MB=4096
assert_fail "a model name cannot carry shell text" plan "MEMORA_MODEL=m\$(id)"
assert_fail "a threshold is between 0 and 1" plan MEMORA_QUERY_THRESHOLD=4
assert_fail "the output mode is one of two" plan MEMORA_STRUCTURED_OUTPUT_MODE=xml
assert_fail "access is all or keep" plan MEMORA_WEBUI_ACCESS=yes
assert_fail "--rotate-keys needs an existing CT" env "${common[@]}" bash "$provision" --dry-run --rotate-keys
out=$(env "${common[@]}" bash "$provision" --dry-run --reconfigure --rotate-keys 2>&1)
assert_contains "a reconfigure can rotate the keys" 'Would replace the key of Open WebUI' "$out"
assert_contains "and keeps the CT's settings" 'kept from the CT' "$out"

describe memora_rules
# shellcheck disable=SC1090
source <(awk '/^# Memora firewall helpers$/{c=1;next} /^# End Memora firewall helpers\.$/{c=0} c' "$provision")
rules=$(memora_rules 192.0.2.80 '192.0.2.82 192.0.2.83')
assert_eq "one rule per admitted address" 3 "$(grep -c '^IN ACCEPT .* -dport 8095 ' <<< "$rules")"
assert_eq "and no other port" 3 "$(grep -c '^IN' <<< "$rules")"
printf '[OPTIONS]\nenable: 1\n\n[RULES]\n%s\nIN ACCEPT -source 192.0.2.60/32 -p tcp -dport 8095 -log nolog # osr-monitoring-probe\n' "$rules" > "$tmp/fw"
assert_eq "agents are read back" '192.0.2.82 192.0.2.83' "$(memora_fw_sources "$tmp/fw" osr-memora-client)"
assert_eq "and the router" 192.0.2.80 "$(memora_fw_sources "$tmp/fw" osr-memora-router)"

describe memora_fw_update
swap=$here/../pve-firewall-swap.pl
mkdir -p "$tmp/pve/firewall" "$tmp/stage"
live=$tmp/pve/firewall/289.fw
cp "$tmp/fw" "$live"
assert_ok "the owned rules are replaced" memora_fw_update "$live" "$(memora_rules 192.0.2.81 '')" "$tmp/stage" 289 "$tmp/pve" "$swap"
assert_eq "by the new one alone" 1 "$(grep -c '# osr-memora-' "$live")"
assert_contains "other rules stay" 'osr-monitoring-probe' "$(cat "$live")"
cp "$tmp/fw" "$live"; touch "$tmp/edit"
status=0; OSR_FW_SWAP_TEST_EDIT_FILE=$tmp/edit memora_fw_update "$live" x "$tmp/stage" 289 "$tmp/pve" "$swap" 2>/dev/null || status=$?
assert_eq "an edit made meanwhile stops the update" 1 "$status"
assert_contains "and is kept" '# edited meanwhile' "$(cat "$live")"

# --- whole runs ----------------------------------------------------------------
bin=$tmp/bin; mkdir -p "$bin"
export FAKE=$tmp/fake; mkdir -p "$FAKE"
cat > "$bin/id" <<'SH'
#!/bin/sh
echo 0
SH
cat > "$bin/pvesh" <<'SH'
#!/bin/sh
exit 0
SH
cat > "$bin/pvesm" <<'SH'
#!/bin/sh
echo "$FAKE/template"
SH
cat > "$bin/sleep" <<'SH'
#!/bin/sh
SH
# pct: logs each call and keeps the pushed files; $FAKE/<name> files change what
# it answers.
cat > "$bin/pct" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE/calls"
case $1 in
  status) [[ ! -e $FAKE/down-$2 ]] && echo 'status: running' ;;
  config) printf 'net0: name=eth0,bridge=vmbr0,gw=192.0.2.1,ip=192.0.2.89/24,type=veth\ntags: %s\n' "$(cat "$FAKE/tags" 2>/dev/null || echo 'ai;ai-tools;osr-target;memora')" ;;
  start) cp "$PVE_ETC/firewall/$2.fw" "$FAKE/fw-at-start" ;;
  push) cp "$3" "$FAKE/push-$2-$(basename "$4")" ;;
  exec)
    case "$*" in
      *'route get'*) echo '192.0.2.89 dev eth0 src 192.0.2.80 uid 0' ;;
      *ROUTER_PORT*) echo 8000 ;;
      *'/app/router/router.ini') echo 3600 ;;
      *ROUTER_API_KEY*secrets.env) echo router-secret-1 ;;
      *LMSTUDIO*secrets.env) echo STRATA_API_KEY=backend-secret-1 ;;
      *'MEMORA_MODEL=//p /etc/osr-memora/settings') cat "$FAKE/model" 2>/dev/null ;;
      *'cat /etc/osr-memora/openwebui-key') echo gateway-key ;;
      *'/etc/osr-memora/webui-access'*) [[ $4 != sed ]] || cat "$FAKE/access" 2>/dev/null ;;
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
  rc=0; out=$(env "PATH=$bin:$PATH" NONINTERACTIVE=true "${common[@]}" OPENWEBUI_ADMIN_TOKEN=admin-secret-1 "${vars[@]}" bash "$provision" "$@" 2>&1) || rc=$?
}
calls() { cat "$FAKE/calls"; }

describe memora_create
rm -f "$live"; router_fw=$PVE_ETC/firewall/280.fw
printf '[RULES]\nIN ACCEPT -p tcp -dport 22\n' > "$router_fw"
run MEMORA_CLIENT_IPS=192.0.2.82 MEMORA_QUERY_THRESHOLD=0.5 --
assert_eq "a create run succeeds" 0 "$rc"
assert_contains "the CT is unprivileged" '--unprivileged 1' "$(calls)"
assert_contains "and tagged" '--tags ai;ai-tools;osr-target;memora' "$(calls)"
assert_contains "the firewall drops the rest" 'policy_in: DROP' "$(cat "$FAKE/fw-at-start")"
assert_contains "before the CT first starts" '# osr-memora-client' "$(cat "$FAKE/fw-at-start")"
assert_contains "the guest gets the settings" 'MEMORA_QUERY_THRESHOLD=0.5 MEMORA_MODEL=small' "$(calls)"
assert_contains "the router's address" 'ROUTER_URL=http://192.0.2.80:8000 KINDI_READ_TIMEOUT_SECONDS=3600' "$(calls)"
assert_not_contains "no key is on a command line" secret-1 "$(calls)"
assert_not_contains "nor in the output" secret "$out"
assert_eq "the proxy's keys go in files" 'router-secret-1 STRATA_API_KEY=backend-secret-1' \
  "$(cat "$FAKE/push-289-router-api-key" "$FAKE/push-289-backend-keys" | paste -sd' ' -)"
assert_ok "with Honcho's dispatcher" cmp -s "$here/../honcho/direct_dispatch.py" "$FAKE/push-289-direct_dispatch.py"
assert_contains "the router CT admits this CT" '-source 192.0.2.89/32 -p tcp -dport 8000 -log nolog # osr-memora-router' "$(cat "$router_fw")"
assert_contains "beside its other rules" 'dport 22' "$(cat "$router_fw")"
assert_contains "the application goes in one archive" osr_memora/server.py "$(tar -tf "$FAKE/push-289-app.tar")"
assert_not_contains "without compiled files" pycache "$(tar -tf "$FAKE/push-289-app.tar")"
assert_ok "the router's staging directory is removed" grep -q '^exec 280 -- rm -rf -- /root/memora-integration-' "$FAKE/calls"
check=$(grep -n -- '--check' "$FAKE/calls" | head -n1 | cut -d: -f1); made=$(grep -n '^create' "$FAKE/calls" | cut -d: -f1)
assert_ok "Open WebUI's key is checked before a CT exists" test "$check" -lt "$made"
assert_contains "the tools are for all users" '--access=all' "$(calls)"
record=$(grep -n 'webui-access' "$FAKE/calls" | head -n1 | cut -d: -f1); registered=$(grep -n -- '--access=' "$FAKE/calls" | head -n1 | cut -d: -f1)
assert_ok "the choice is recorded before Open WebUI is touched" test "$record" -lt "$registered"
assert_contains "the tools are switched on for the models" 'webui-model-tools.py http://127.0.0.1:8080' "$(grep '^exec 280 .*osr-memora$' "$FAKE/calls")"
first=$(sha256sum < "$FAKE/push-289-app.tar"); rm -f "$live"; touch "$FAKE/fail-token"
run --
assert_ne "a refused admin key stops the run" 0 "$rc"
assert_not_contains "before a CT is created" '
create' "$(calls)"
rm "$FAKE/fail-token"
run -- ; assert_eq "the same files make the same archive" "$first" "$(sha256sum < "$FAKE/push-289-app.tar")"
run -- ; assert_contains "an existing firewall file is not replaced" 'Refusing to replace' "$out"

describe memora_agent_scan
nodes=$tmp/nodes; mkdir -p "$nodes/pve1/lxc" "$nodes/pve2/lxc"
printf 'net0: name=eth0,ip=192.0.2.82/24\ntags: osr-target;hermes\n' > "$nodes/pve1/lxc/210.conf"
printf 'net0: name=eth0,ip=192.0.2.83/24\ntags: osr-target;openclaw\n' > "$nodes/pve2/lxc/220.conf"
assert_contains "auto admits every agent CT in the cluster" 'Agents admitted (8095)     192.0.2.82 192.0.2.83' \
  "$(plan PVE_NODES_DIR="$nodes" MEMORA_CLIENT_IPS=auto)"
out=$(plan PVE_NODES_DIR="$nodes" PVE_INTERACTIVE=true PVE_CONFIRM=false <<< $'\n\n')
assert_contains "a person is offered them, from every node" '[192.0.2.82 192.0.2.83]' "$out"
assert_contains "and told where they are" 'Found openclaw: CT 220 on pve2, 192.0.2.83' "$out"
assert_contains "Enter admits them" 'Agents admitted (8095)     192.0.2.82 192.0.2.83' "$out"
assert_contains "an unattended run admits none by itself" 'Agents admitted (8095)     none' "$(plan PVE_NODES_DIR="$nodes" NONINTERACTIVE=true)"
printf 'IN ACCEPT -source 192.0.2.60/32 -p tcp -dport 8095 -log nolog # osr-memora-client\n' > "$tmp/pve/firewall/289.fw.scan"
mv "$live" "$tmp/live.saved"; printf '[RULES]\n' > "$live"; cat "$tmp/pve/firewall/289.fw.scan" >> "$live"
again() { env "${common[@]}" PVE_NODES_DIR="$nodes" "$@" bash "$provision" --dry-run --reconfigure 2>&1; }
out=$(again PVE_INTERACTIVE=true PVE_CONFIRM=false <<< $'\n\n\n')
assert_contains "a reconfigure marks the new agents" 'Found hermes: CT 210 on pve1, 192.0.2.82 - not admitted yet' "$out"
assert_contains "and Enter adds them" 'Agents admitted (8095)     192.0.2.60 192.0.2.82 192.0.2.83' "$out"
assert_contains "an unattended one keeps the list" 'Agents admitted (8095)     192.0.2.60' "$(again NONINTERACTIVE=true)"
assert_not_contains "as it was" 192.0.2.82 "$(again NONINTERACTIVE=true)"
assert_contains "auto adds to it without asking" 'Agents admitted (8095)     192.0.2.60 192.0.2.82 192.0.2.83' \
  "$(again NONINTERACTIVE=true MEMORA_CLIENT_IPS=auto)"
mv "$tmp/live.saved" "$live"

# At a terminal the agents already in the cluster are offered at the end.
rm -f "$live"
printf 'net0: name=eth0,ip=192.0.2.82/24\ntags: osr-target;hermes\n' > "$nodes/pve1/lxc/210.conf"
run PVE_NODES_DIR="$nodes" OSR_LOCAL_NODE=pve1 MEMORA_CLIENT_IPS=192.0.2.82 MEMORA_MODEL=small PVE_INTERACTIVE=true PVE_CONFIRM=false --
assert_eq "an install without an answer still succeeds" 0 "$rc"
assert_contains "a new CT offers the agents in the cluster" 'Agents for Memora CT 289' "$out"
assert_contains "and says when they were not connected" 'not every agent was connected' "$out"
clean=$(grep -n '^exec 280 -- rm -rf -- /root/memora-integration-' "$FAKE/calls" | head -n1 | cut -d: -f1)
asked=$(grep -n '^exec 289 -- test -x /usr/local/sbin/memora-clients' "$FAKE/calls" | head -n1 | cut -d: -f1)
assert_ok "with the admin key out of the router CT first" test "$clean" -lt "$asked"
rm -f "$live"
run --
assert_contains "an unattended install names the command" 'Connect agents to it: bash targets/memora/connect-agent.sh' "$out"
assert_not_contains "and does not ask" 'Agents for Memora CT' "$out"

describe memora_reconfigure
printf 'all\n' > "$FAKE/access"
memora_fw_update "$live" "$(memora_rules 192.0.2.80 192.0.2.82)" "$tmp/stage" 289 "$tmp/pve" "$swap"
printf 'IN ACCEPT -p tcp -dport 22\n' >> "$live"
echo qwen3:8b > "$FAKE/model"
run ROUTER_IP= IP_CIDR= -- --reconfigure
assert_eq "a reconfigure succeeds" 0 "$rc"
assert_contains "agents stay admitted" '192.0.2.82/32 -p tcp -dport 8095' "$(cat "$live")"
assert_contains "the CT's own model is kept" MEMORA_MODEL=qwen3:8b "$(calls)"
assert_contains "with a word about tiers" 'pinned to the model qwen3:8b' "$out"
assert_eq "the router's rule is there once" 1 "$(grep -c osr-memora-router "$router_fw")"
assert_contains "and rules of others" 'dport 22' "$(cat "$live")"
assert_contains "the recorded access is reused" '--access=all' "$(calls)"
assert_not_contains "unset settings are not forwarded" MEMORA_QUERY_THRESHOLD= "$(calls)"
run MEMORA_CLIENT_IPS= MEMORA_MODEL= -- --reconfigure
assert_contains "an empty model returns to the tier" MEMORA_MODEL=small "$(calls)"
assert_not_contains "an empty list withdraws the agents" osr-memora-client "$(cat "$live")"
run -- --reconfigure --rotate-keys
assert_contains "keys are rotated in the guest" MEMORA_ROTATE_KEYS=true "$(calls)"
touch "$FAKE/fail-webui"
run -- --reconfigure --rotate-keys
assert_ne "a failed registration fails the run" 0 "$rc"
assert_contains "and says how to recover" 'Until then Open WebUI holds a key that no longer works' "$out"
rm "$FAKE/fail-webui"; touch "$FAKE/no-models"
run -- --reconfigure
assert_eq "models the tools are not switched on for do not fail the run" 0 "$rc"
assert_contains "which is said with the retry" 'Retry: bash tools/webui-model-tools.sh' "$out"
rm "$FAKE/no-models"; touch "$FAKE/fail-guest"
run -- --reconfigure
assert_ne "a failed guest fails the run" 0 "$rc"
assert_not_contains "without touching Open WebUI" '--access=' "$(calls)"
rm "$FAKE/fail-guest"; echo 'osr-target;honcho' > "$FAKE/tags"
run -- --reconfigure
assert_contains "another target's CT is refused" 'has no memora tag' "$out"
rm "$FAKE/tags"; touch "$FAKE/down-280"
run -- --reconfigure
assert_contains "a stopped router stops the run" 'Router CT 280 is not running' "$out"
rm "$FAKE/down-280"
run OPENWEBUI_ADMIN_TOKEN= -- --reconfigure
assert_contains "an unattended run needs the admin key" 'Set OPENWEBUI_ADMIN_TOKEN' "$out"

summary
