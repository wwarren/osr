#!/usr/bin/env bash
# The RAG provisioner: its plan and checks, its firewall rules, and create and
# reconfigure runs against a fake pct. No Proxmox host and no root needed.
set -Eeuo pipefail
exec </dev/null
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$here/../../tests/lib/assert.sh"
provision=$here/provision-lxc.sh
tmp=$(mktemp -d "${TMPDIR:-/tmp}/rag-provision-test.XXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
common=(CT_ID=288 ROUTER_CT_ID=280 ROUTER_IP=192.0.2.80 TEMPLATE=local:vztmpl/debian-13-standard_13.1-1_amd64.tar.zst
  STORAGE=local-lvm IP_CIDR=192.0.2.88/24 GATEWAY=192.0.2.1)
plan() { env "${common[@]}" "$@" bash "$provision" --dry-run 2>&1; }

describe rag_dry_run
out=$(plan RAG_CLIENT_IPS='192.0.2.82 192.0.2.83' RAG_ADMIN_CIDRS=192.0.2.0/28)
assert_contains "a valid setup gets a plan" 'Would create RAG CT 288 at 192.0.2.88' "$out"
assert_contains "the CT embeds by itself" "Qwen3-Embedding-0.6B on the CT's CPU" "$out"
assert_contains "every Open WebUI user gets the tools" 'all users, each with a private collection' "$out"
assert_contains "or admins only when asked" 'admin-only until you grant it' "$(plan RAG_WEBUI_ACCESS=keep)"
assert_contains "a new CT's REST API admits its own network" 'REST API admitted (8090)   router, 192.0.2.0/24' "$(plan)"
assert_contains "a preset replaces it" 'REST API admitted (8090)   router, 198.51.100.0/24' "$(plan RAG_ADMIN_CIDRS=198.51.100.0/24)"
assert_not_contains "and an empty one admits the router only" '192.0.2.0/24' "$(plan RAG_ADMIN_CIDRS= IP_CIDR=192.0.2.88/24 | grep 'REST API admitted')"
assert_contains "a person is offered that network" '[192.0.2.0/24]' "$(plan PVE_INTERACTIVE=true PVE_CONFIRM=false <<< $'\n\n\n')"
assert_contains "and can refuse it" 'REST API admitted (8090)   router
' "$(plan PVE_INTERACTIVE=true PVE_CONFIRM=false RAG_CLIENT_IPS= <<< $'none\n')"
for missing in CT_ID ROUTER_CT_ID ROUTER_IP IP_CIDR GATEWAY TEMPLATE STORAGE; do
  assert_fail "a missing $missing is not guessed" plan "$missing="
done
assert_fail "the router's address is refused" plan IP_CIDR=192.0.2.80/24
assert_fail "an agent cannot have the RAG address" plan RAG_CLIENT_IPS=192.0.2.88
assert_fail "agent addresses are checked" plan RAG_CLIENT_IPS=192.0.2.300
assert_fail "administrator networks are checked" plan RAG_ADMIN_CIDRS=192.0.2.0
assert_fail "Debian 12 has no matching pgvector" plan TEMPLATE=local:vztmpl/debian-12-standard_12.0-1_amd64.tar.zst
assert_fail "too little memory for the embedding model" plan MEMORY_MB=4096
assert_ok "which another endpoint does not need" plan MEMORY_MB=4096 RAG_EMBEDDING_URL=http://192.0.2.90:8080/v1 RAG_EMBEDDING_MODEL=bge-m3
assert_fail "another model needs its endpoint" plan RAG_EMBEDDING_MODEL=bge-m3
assert_fail "an endpoint is a /v1 URL" plan RAG_EMBEDDING_URL=http://192.0.2.90:8080
assert_fail "a URL cannot carry shell text" plan "RAG_EMBEDDING_URL=http://h\$(id)/v1"
assert_fail "access is all or keep" plan RAG_WEBUI_ACCESS=yes
assert_not_contains "an embedding key is not printed" sekrit "$(plan RAG_EMBEDDING_URL=http://h:1/v1 RAG_EMBEDDING_API_KEY=sekritsekrit)"
assert_fail "--rotate-keys needs an existing CT" env "${common[@]}" bash "$provision" --dry-run --rotate-keys
out=$(env "${common[@]}" bash "$provision" --dry-run --reconfigure --rotate-keys 2>&1)
assert_contains "a reconfigure can rotate the keys" 'Would replace the administrator, Open WebUI and internal keys' "$out"
assert_contains "and keeps the CT's settings" 'kept from the CT' "$out"

describe rag_rules
# shellcheck disable=SC1090
source <(awk '/^# RAG firewall helpers$/{c=1;next} /^# End RAG firewall helpers\.$/{c=0} c' "$provision")
rules=$(rag_rules 192.0.2.80 '192.0.2.0/28 198.51.100.7/32' '192.0.2.82 192.0.2.83')
assert_eq "one rule per admitted source and port" 6 "$(grep -c '^IN ACCEPT' <<< "$rules")"
assert_contains "an agent reaches the gateway" '-source 192.0.2.82/32 -p tcp -dport 8091 -log nolog # osr-rag-client' "$rules"
assert_not_contains "and not the REST API" '192.0.2.82/32 -p tcp -dport 8090' "$rules"
assert_not_contains "the MCP server's port is never opened" 8092 "$rules"
assert_not_contains "nor PostgreSQL's" 5432 "$rules"
printf '[OPTIONS]\nenable: 1\n\n[RULES]\n%s\nIN ACCEPT -source 192.0.2.60/32 -p tcp -dport 8090 -log nolog # osr-monitoring-probe\n' "$rules" > "$tmp/fw"
assert_eq "agents are read back" '192.0.2.82 192.0.2.83' "$(rag_fw_sources "$tmp/fw" osr-rag-client)"
assert_eq "so are administrator networks" '192.0.2.0/28 198.51.100.7' "$(rag_fw_sources "$tmp/fw" osr-rag-admin)"
assert_eq "and the router" 192.0.2.80 "$(rag_fw_sources "$tmp/fw" osr-rag-router)"

assert_eq "a network is derived from an address" '192.0.2.0/24 10.1.0.0/16 198.51.100.64/26 192.0.2.9/32' \
  "$(for a in 192.0.2.88/24 10.1.200.3/16 198.51.100.100/26 192.0.2.9/32; do rag_network "$a"; done | paste -sd' ' -)"

describe rag_fw_update
swap=$here/../pve-firewall-swap.pl
mkdir -p "$tmp/pve/firewall" "$tmp/stage"
live=$tmp/pve/firewall/288.fw
cp "$tmp/fw" "$live"
assert_ok "the owned rules are replaced" rag_fw_update "$live" "$(rag_rules 192.0.2.81 '' '')" "$tmp/stage" 288 "$tmp/pve" "$swap"
assert_eq "by the new ones alone" 2 "$(grep -c '# osr-rag-' "$live")"
assert_contains "other rules stay" 'osr-monitoring-probe' "$(cat "$live")"
upload_rule() { printf 'IN ACCEPT -source %s/32 -p tcp -dport 8090 -log nolog # osr-rag-upload\n' "$1"; }
cp "$tmp/fw" "$live"; { upload_rule 192.0.2.8; upload_rule 192.0.2.82; upload_rule 192.0.2.83; } >> "$live"
assert_ok "with an agent withdrawn" rag_fw_update "$live" "$(rag_rules 192.0.2.80 '' '192.0.2.82')" "$tmp/stage" 288 "$tmp/pve" "$swap"
assert_eq "an admitted agent may still upload, and no other" "$(upload_rule 192.0.2.82)" "$(grep '# osr-rag-upload' "$live")"
cp "$tmp/fw" "$live"; touch "$tmp/edit"
status=0; OSR_FW_SWAP_TEST_EDIT_FILE=$tmp/edit rag_fw_update "$live" x "$tmp/stage" 288 "$tmp/pve" "$swap" 2>/dev/null || status=$?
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
  config) printf 'net0: name=eth0,bridge=vmbr0,gw=192.0.2.1,ip=192.0.2.88/24,type=veth\ntags: %s\n' "$(cat "$FAKE/tags" 2>/dev/null || echo 'ai;ai-tools;osr-target;rag-mcp')" ;;
  start) cp "$PVE_ETC/firewall/$2.fw" "$FAKE/fw-at-start" ;;
  push) cp "$3" "$FAKE/push-$2-$(basename "$4")" ;;
  exec)
    case "$*" in
      *'route get'*) echo '192.0.2.88 dev eth0 src 192.0.2.80 uid 0' ;;
      *'cat /etc/osr-rag/openwebui-key') echo gateway-key ;;
      *'/etc/osr-rag/webui-access'*) [[ $4 != sed ]] || cat "$FAKE/access" 2>/dev/null ;;
      *install-target.sh) [[ ! -e $FAKE/fail-guest ]] ;;
      *webui-model-tools.py*) [[ ! -e $FAKE/no-models ]] ;;
      *integrate-webui.py*--check*) [[ ! -e $FAKE/fail-token ]] ;;
      *integrate-webui.py*) [[ ! -e $FAKE/no-button ]] || exit 3; [[ ! -e $FAKE/fail-webui ]] ;;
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

describe rag_create
rm -f "$live"
run RAG_CLIENT_IPS=192.0.2.82 RAG_EMBEDDING_URL=http://192.0.2.90:8080/v1 RAG_EMBEDDING_API_KEY=embed-secret-1 --
assert_eq "a create run succeeds" 0 "$rc"
assert_contains "the CT is unprivileged" '--unprivileged 1' "$(calls)"
assert_contains "and tagged" '--tags ai;ai-tools;osr-target;rag-mcp' "$(calls)"
assert_contains "the firewall drops the rest" 'policy_in: DROP' "$(cat "$FAKE/fw-at-start")"
assert_contains "before the CT first starts" '# osr-rag-client' "$(cat "$FAKE/fw-at-start")"
assert_contains "the guest gets the settings" 'RAG_EMBEDDING_URL=http://192.0.2.90:8080/v1' "$(calls)"
assert_not_contains "no key is on a command line" secret "$(calls)"
assert_eq "the embedding key goes in a file" embed-secret-1 "$(cat "$FAKE/push-288-embedding-key")"
assert_not_contains "nor in the output" secret "$out"
assert_contains "the application goes in one archive" osr_rag/api.py "$(tar -tf "$FAKE/push-288-app.tar")"
assert_not_contains "without compiled files" pycache "$(tar -tf "$FAKE/push-288-app.tar")"
assert_ok "the router's staging directory is removed" grep -q '^exec 280 -- rm -rf -- /root/rag-integration-' "$FAKE/calls"
check=$(grep -n -- '--check' "$FAKE/calls" | head -n1 | cut -d: -f1); made=$(grep -n '^create' "$FAKE/calls" | cut -d: -f1)
assert_ok "Open WebUI's key is checked before a CT exists" test "$check" -lt "$made"
assert_contains "the tools are for all users" '--access=all' "$(calls)"
assert_contains "the CT's network reaches the REST API" '-source 192.0.2.0/24 -p tcp -dport 8090' "$(cat "$FAKE/fw-at-start")"
record=$(grep -n 'webui-access' "$FAKE/calls" | head -n1 | cut -d: -f1); registered=$(grep -n -- '--access=' "$FAKE/calls" | head -n1 | cut -d: -f1)
assert_ok "the choice is recorded before Open WebUI is touched" test "$record" -lt "$registered"
assert_ok "the router gets the button's code" cmp -s "$here/webui-save-action.py" "$FAKE/push-280-webui-save-action.py"
assert_contains "the tools are switched on for the models" 'webui-model-tools.py http://127.0.0.1:8080' "$(grep '^exec 280 .*osr-rag$' "$FAKE/calls")"
first=$(sha256sum < "$FAKE/push-288-app.tar"); rm -f "$live"; touch "$FAKE/fail-token"
run --
assert_ne "a refused admin key stops the run" 0 "$rc"
assert_not_contains "before a CT is created" '
create' "$(calls)"
rm "$FAKE/fail-token"
run -- ; assert_eq "the same files make the same archive" "$first" "$(sha256sum < "$FAKE/push-288-app.tar")"
run -- ; assert_contains "an existing firewall file is not replaced" 'Refusing to replace' "$out"

describe rag_agent_scan
nodes=$tmp/nodes; mkdir -p "$nodes/pve1/lxc" "$nodes/pve2/lxc"
printf 'net0: name=eth0,ip=192.0.2.82/24\ntags: osr-target;hermes\n' > "$nodes/pve1/lxc/210.conf"
printf 'net0: name=eth0,ip=192.0.2.83/24\ntags: osr-target;openclaw\n' > "$nodes/pve2/lxc/220.conf"
assert_contains "auto admits every agent CT in the cluster" 'Agents admitted (8091)     192.0.2.82 192.0.2.83' \
  "$(plan PVE_NODES_DIR="$nodes" RAG_CLIENT_IPS=auto)"
out=$(plan PVE_NODES_DIR="$nodes" PVE_INTERACTIVE=true PVE_CONFIRM=false <<< $'\n\n')
assert_contains "a person is offered them, from every node" '[192.0.2.82 192.0.2.83]' "$out"
assert_contains "and told where they are" 'Found openclaw: CT 220 on pve2, 192.0.2.83' "$out"
assert_contains "Enter admits them" 'Agents admitted (8091)     192.0.2.82 192.0.2.83' "$out"
assert_contains "an unattended run admits none by itself" 'Agents admitted (8091)     none' "$(plan PVE_NODES_DIR="$nodes" NONINTERACTIVE=true)"
printf 'IN ACCEPT -source 192.0.2.60/32 -p tcp -dport 8091 -log nolog # osr-rag-client\n' > "$tmp/pve/firewall/288.fw.scan"
mv "$live" "$tmp/live.saved"; printf '[RULES]\n' > "$live"; cat "$tmp/pve/firewall/288.fw.scan" >> "$live"
again() { env "${common[@]}" PVE_NODES_DIR="$nodes" "$@" bash "$provision" --dry-run --reconfigure 2>&1; }
out=$(again PVE_INTERACTIVE=true PVE_CONFIRM=false <<< $'\n\n\n')
assert_contains "a reconfigure marks the new agents" 'Found hermes: CT 210 on pve1, 192.0.2.82 - not admitted yet' "$out"
assert_contains "and Enter adds them" 'Agents admitted (8091)     192.0.2.60 192.0.2.82 192.0.2.83' "$out"
assert_contains "an unattended one keeps the list" 'Agents admitted (8091)     192.0.2.60' "$(again NONINTERACTIVE=true)"
assert_not_contains "as it was" 192.0.2.82 "$(again NONINTERACTIVE=true)"
assert_contains "auto adds to it without asking" 'Agents admitted (8091)     192.0.2.60 192.0.2.82 192.0.2.83' \
  "$(again NONINTERACTIVE=true RAG_CLIENT_IPS=auto)"
mv "$tmp/live.saved" "$live"

# At a terminal the agents already in the cluster are offered at the end.
rm -f "$live"
printf 'net0: name=eth0,ip=192.0.2.82/24\ntags: osr-target;hermes\n' > "$nodes/pve1/lxc/210.conf"
run PVE_NODES_DIR="$nodes" OSR_LOCAL_NODE=pve1 RAG_CLIENT_IPS=192.0.2.82 RAG_ADMIN_CIDRS=192.0.2.0/24 PVE_INTERACTIVE=true PVE_CONFIRM=false --
assert_eq "an install without an answer still succeeds" 0 "$rc"
assert_contains "a new CT offers the agents in the cluster" 'Agents for RAG CT 288' "$out"
assert_contains "and says when they were not connected" 'not every agent was connected' "$out"
clean=$(grep -n '^exec 280 -- rm -rf -- /root/rag-integration-' "$FAKE/calls" | head -n1 | cut -d: -f1)
asked=$(grep -n '^exec 288 -- test -x /usr/local/sbin/rag-clients' "$FAKE/calls" | head -n1 | cut -d: -f1)
assert_ok "with the admin key out of the router CT first" test "$clean" -lt "$asked"
rm -f "$live"
run --
assert_contains "an unattended install names the command" 'Connect agents to it: bash targets/rag-mcp/connect-agent.sh' "$out"
assert_not_contains "and does not ask" 'Agents for RAG CT' "$out"

describe rag_reconfigure
printf 'all\n' > "$FAKE/access"
rag_fw_update "$live" "$(rag_rules 192.0.2.80 192.0.2.0/28 192.0.2.82)" "$tmp/stage" 288 "$tmp/pve" "$swap"
printf 'IN ACCEPT -p tcp -dport 22\n' >> "$live"
run ROUTER_IP= IP_CIDR= -- --reconfigure
assert_eq "a reconfigure succeeds" 0 "$rc"
assert_contains "agents stay admitted" '192.0.2.82/32 -p tcp -dport 8091' "$(cat "$live")"
assert_contains "so do administrators" '192.0.2.0/28 -p tcp -dport 8090' "$(cat "$live")"
assert_contains "and rules of others" 'dport 22' "$(cat "$live")"
assert_contains "the recorded access is reused" '--access=all' "$(calls)"
assert_not_contains "unset settings are not forwarded" 'RAG_COLLECTION=' "$(calls)"
run RAG_CLIENT_IPS= -- --reconfigure
assert_not_contains "an empty list withdraws the agents" osr-rag-client "$(cat "$live")"
run -- --reconfigure --rotate-keys
assert_contains "keys are rotated in the guest" RAG_ROTATE_KEYS=true "$(calls)"
touch "$FAKE/fail-webui"
run -- --reconfigure --rotate-keys
assert_ne "a failed registration fails the run" 0 "$rc"
assert_contains "and says how to recover" 'Until then Open WebUI holds a key that no longer works' "$out"
rm "$FAKE/fail-webui"; touch "$FAKE/no-button"
run -- --reconfigure --rotate-keys
assert_eq "a button that is not set up does not fail the run" 0 "$rc"
assert_contains "but is the last thing said" 'button is NOT set up' "$(tail -n 1 <<< "$out")"
assert_not_contains "without calling Open WebUI's key dead" 'no longer works' "$out"
assert_contains "and the run is still recorded" '/etc/osr-rag/provision' "$(calls)"
rm "$FAKE/no-button"; touch "$FAKE/no-models"
run -- --reconfigure
assert_eq "nor do models the tools are not switched on for" 0 "$rc"
assert_contains "which is said with the retry" 'Retry: bash tools/webui-model-tools.sh' "$out"
rm "$FAKE/no-models"; touch "$FAKE/fail-guest"
run -- --reconfigure
assert_ne "a failed guest fails the run" 0 "$rc"
assert_not_contains "without touching Open WebUI" '--access=' "$(calls)"
rm "$FAKE/fail-guest"; echo 'osr-target;honcho' > "$FAKE/tags"
run -- --reconfigure
assert_contains "another target's CT is refused" 'has no rag-mcp tag' "$out"
rm "$FAKE/tags"; touch "$FAKE/down-280"
run -- --reconfigure
assert_contains "a stopped router stops the run" 'Router CT 280 is not running' "$out"
rm "$FAKE/down-280"
run OPENWEBUI_ADMIN_TOKEN= -- --reconfigure
assert_contains "an unattended run needs the admin key" 'Set OPENWEBUI_ADMIN_TOKEN' "$out"

summary
