#!/usr/bin/env bash
# connect-agent.sh against a fake two-node cluster: pct keeps each CT as a
# directory, and the agents' provisioners are stand-ins that record what they
# were given and store the settings and key a real run leaves.
set -uo pipefail
exec </dev/null
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$here/../../tests/lib/assert.sh"
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
repo=$tmp/repo
export FAKE=$tmp/fake PVE_ETC=$tmp/pve FAKE_LOG=$tmp/log
export OSR_LOCAL_NODE=pve1 OSR_PVE_NODES_DIR=$PVE_ETC/nodes OSR_PVE_MEMBERS=$tmp/members OSR_REMOTE_PCT=$tmp/bin/pct
unset PVE_LXC_DIR PVE_NODES_DIR OPENWEBUI_ADMIN_TOKEN
mkdir -p "$tmp/bin" "$FAKE/keys" "$PVE_ETC/firewall" "$PVE_ETC/nodes/pve1/lxc" "$PVE_ETC/nodes/pve2/lxc" "$repo/targets/honcho" "$repo/tools"
cp "$here"/{connect-agent.sh,client-lib.sh,pve-select.sh} "$repo/targets/honcho/"
cp "$here/../pve-firewall-swap.pl" "$here/../webui-status.sh" "$repo/targets/"
cp "$here/../../tools/pct-cluster.sh" "$repo/tools/"

cat > "$tmp/bin/pct" <<'PCT'
#!/usr/bin/env bash
# 285 and 290 are Honcho CTs, 280 the router, anything else an agent CT.
verb=$1 ct=$2; shift 2
if [[ $verb == config ]]; then cat "$PVE_ETC"/nodes/*/lxc/"$ct.conf"; exit; fi
if [[ $verb == status ]]; then
  [[ -e $FAKE/stopped-$ct ]] && echo 'status: stopped' || echo 'status: running'; exit 0
fi
guest=$FAKE/ct$ct; mkdir -p "$guest"; shift
case "$*" in
  'test -x /usr/local/sbin/honcho-clients') [[ $ct == 285 || $ct == 290 ]] ;;
  'ip -4 route get '*) echo "$5 dev eth0 src 192.0.2.${ct:1} uid 0" ;;
  '/usr/local/sbin/honcho-clients has openwebui '*) [[ $(cat "$FAKE/keys/openwebui" 2>/dev/null) == "$4" ]] ;;
  'python3 -c '*)
    [[ -d $guest/openwebui ]] || exit 1
    args=(); for arg in "$@"; do args+=("${arg//\/app\/openwebui/$guest/openwebui}"); done
    "${args[@]}" ;;
  '/usr/local/sbin/honcho-clients has '*) [[ $(cat "$FAKE/keys/$3" 2>/dev/null) == "$4" && $6 == "$3" ]] ;;
  'sh -c '*)
    args=()
    for arg in "$@"; do arg=${arg//\/etc\//$guest/etc/}; args+=("${arg//\/root\//$guest/root/}"); done
    "${args[@]}" ;;
  *) echo "fake pct: unexpected: $*" >&2; exit 97 ;;
esac
PCT
cat > "$tmp/bin/ssh" <<'SSH'
#!/usr/bin/env bash
for arg in "$@"; do case $arg in root@*) node=${arg#root@} ;; -fN|-O) exit 0 ;; esac; done
echo "ssh $node" >> "$FAKE/ssh"
exec bash -c "${!#}"
SSH
printf '#!/bin/sh\necho "sleep $1" >> "$FAKE_LOG"\n' > "$tmp/bin/sleep"
chmod +x "$tmp"/bin/*
cat > "$tmp/provision" <<'RUN'
kind=$(basename "$(dirname "$0")")
echo "$kind $CT_ID router=$ROUTER_CT_ID url=${HONCHO_URL-unset} honcho=${HONCHO_CT_ID:-} token=${OPENWEBUI_ADMIN_TOKEN:-} ni=$NONINTERACTIVE $*" >> "$FAKE_LOG"
[[ ! -e $FAKE/fail-$CT_ID ]] || { echo 'Error: the provisioner failed' >&2; exit 1; }
# The cluster's CTs are found by address, on whatever node they are.
[[ $(pct status "$CT_ID") == *running* && -e $PVE_LXC_DIR/285.conf ]] || exit 96
etc=$FAKE/ct$CT_ID/etc/$kind-target name=HONCHO_URL url=$HONCHO_URL key=$FAKE/ct$CT_ID/root/$kind-deploy/honcho-api-key
if [[ $kind == deepseek-harness ]]; then
  etc=$FAKE/ct$CT_ID/etc/deepseek-harness name=DSH_HONCHO_MCP_URL url=${url/:8000/:3000/mcp} key=$etc/honcho-api-key
fi
mkdir -p "$etc" "$(dirname "$key")"
sed -i "/^$name=/d" "$etc/settings"; echo "$name=$url" >> "$etc/settings"
if [[ -n $url ]]; then echo "key-$CT_ID" > "$key"; printf 'key-%s' "$CT_ID" | sha256sum | cut -d' ' -f1 > "$FAKE/keys/$kind-$CT_ID"
else rm -f "$key" "$FAKE/keys/$kind-$CT_ID"; fi
RUN
export PATH=$tmp/bin:$PATH

conf() { printf 'net0: name=eth0,ip=192.0.2.%s/24\ntags: osr-target;%s\n' "${2:1}" "$3" > "$PVE_ETC/nodes/$1/lxc/$2.conf"; }
agent() { # agent NODE CT KIND API_SETTING
  local dir=$3-target prefix=''
  [[ $3 != deepseek-harness ]] || dir=deepseek-harness prefix=DSH_
  conf "$1" "$2" "$3"
  mkdir -p "$FAKE/ct$2/etc/$dir" "$repo/targets/$3"
  printf '%sROUTER_URL=http://192.0.2.80:8000\n%s\n' "$prefix" "$4" > "$FAKE/ct$2/etc/$dir/settings"
  cp "$tmp/provision" "$repo/targets/$3/provision-lxc.sh"
}
conf pve2 280 osr-router; conf pve1 285 honcho
agent pve2 281 hermes HERMES_API_SERVER=true
agent pve1 282 openclaw OPENCLAW_API=false
agent pve2 283 deepseek-harness DSH_API=true
agent pve1 284 opencode OPENCODE_API=false
touch "$FAKE/stopped-284"
fw=$PVE_ETC/firewall/285.fw
printf '[OPTIONS]\nenable: 1\n\n[RULES]\nIN ACCEPT -source 192.0.2.80/32 -p tcp -dport 8000 -log nolog # osr-honcho-api\nIN ACCEPT -p tcp -dport 22 # keep-me\n' > "$fw"
script=$repo/targets/honcho/connect-agent.sh
connect() { : > "$FAKE_LOG"; out=$(bash "$script" "$@" 2>&1); }
ask() { local answer=$1; shift; : > "$FAKE_LOG"; out=$(printf '%b' "$answer" | PVE_INTERACTIVE=true OPENWEBUI_ADMIN_TOKEN=admin-secret bash "$script" "$@" 2>&1); }
logged() { grep -v '^sleep' "$FAKE_LOG" || true; }

describe honcho_agents_found
status=0; connect || status=$?
assert_eq "without a terminal nothing is chosen" 2 "$status"
assert_eq "or changed" "" "$(logged)"
assert_contains "Honcho is found by its tag" 'Agents for Honcho CT 285 (192.0.2.85)' "$out"
assert_contains "agents on every node are listed" 'deepseek-harness: CT 283 on pve2, 192.0.2.83' "$out"
assert_contains "a stopped one is named" 'stopped: start it' "$out"
assert_ok "none declines" ask 'none\n'
assert_contains "running agents are offered" 'Agent CT IDs to connect (none to skip) [281 282 283]' "$out"
assert_eq "changing nothing" "" "$(logged)"
assert_ok "a dry run" ask '\n' --dry-run
assert_contains "shows the plan" '+ reconfigure hermes CT 281 with that Honcho; keep or issue client hermes-281' "$out"
assert_eq "and changes nothing" "" "$(logged)"
assert_ok "nor the firewall" test "$(grep -c ACCEPT "$fw")" = 2

describe honcho_connect
assert_ok "one agent is connected" ask '281\n'
assert_eq "by its own provisioner, unattended, with its router and the cluster's Honcho" \
  'hermes 281 router=280 url=http://192.0.2.85:8000 honcho=285 token=admin-secret ni=true --reconfigure' "$(logged)"
assert_contains "and the key is checked" 'connected to Honcho CT 285 as hermes-281' "$out"
assert_not_contains "the admin key is not printed" admin-secret "$out"
assert_file_contains "Honcho's firewall admits it to the API" '-source 192.0.2.81/32 -p tcp -dport 8000 -log nolog # osr-honcho-api' "$fw"
assert_file_contains "and to MCP" '-source 192.0.2.81/32 -p tcp -dport 3000 -log nolog # osr-honcho-client-mcp' "$fw"
assert_file_contains "other rules stay" '# keep-me' "$fw"
assert_file_contains "Proxmox gets time to apply them" 'sleep 12' "$FAKE_LOG"
assert_file_contains "another node is reached over SSH" 'ssh pve2' "$FAKE/ssh"
status=0; connect --all || status=$?
assert_eq "an agent in Open WebUI needs the admin key" 1 "$status"
assert_contains "which is said" 'Set OPENWEBUI_ADMIN_TOKEN' "$out"
assert_eq "before anything is changed" "" "$(logged)"
touch "$FAKE/fail-282"; status=0
OPENWEBUI_ADMIN_TOKEN=admin-secret connect --all || status=$?
assert_eq "a failure is reported" 1 "$status"
assert_contains "naming the agent" 'Could not connect agent CT 282' "$out"
assert_contains "after the others were connected" 'deepseek-harness CT 283 is connected' "$out"
assert_not_contains "and connected ones left alone" 'hermes 281' "$(logged)"
rm "$FAKE/fail-282"
assert_ok "an agent that is not in Open WebUI needs no key" connect 285 openclaw 282
assert_eq "its rules are written once" 1 "$(grep -c '192.0.2.82/32 .*8000' "$fw")"
assert_ok "with all connected" ask ''
assert_contains "there is nothing to ask" 'Nothing to connect.' "$out"
assert_contains "and disconnecting is explained" 'run this again with --disconnect' "$out"

describe honcho_repair
rm "$FAKE/keys/openclaw-282"
assert_ok "a key Honcho lost" connect --all
assert_contains "is noticed" 'Honcho does not know its key' "$out"
assert_contains "and the agent connected again" 'openclaw 282' "$(logged)"
assert_not_contains "without waiting for an unchanged firewall" sleep "$(cat "$FAKE_LOG")"
sed -i 's/192.0.2.85/192.0.2.99/' "$FAKE/ct282/etc/openclaw-target/settings"
assert_ok "an agent of a Honcho that is gone" connect --all
assert_contains "is connected here" "no CT has its Honcho's address, 192.0.2.99" "$out"
conf pve2 290 honcho
status=0; connect --all || status=$?
assert_eq "two Honcho CTs are not guessed between" 1 "$status"
assert_contains "both are named" '285 290' "$out"
sed -i 's/192.0.2.85/192.0.2.90/' "$FAKE/ct282/etc/openclaw-target/settings"
assert_ok "an agent of the other one" connect --all 285
assert_contains "is not taken over by --all" 'connected to another Honcho, at 192.0.2.90' "$out"
assert_eq "at all" "" "$(logged)"
sed -i 's/192.0.2.90/192.0.2.85/' "$FAKE/ct282/etc/openclaw-target/settings"
rm "$PVE_ETC/nodes/pve2/lxc/290.conf"

describe honcho_disconnect
assert_ok "Enter disconnects none" ask '\n' --disconnect
assert_eq "of them" "" "$(logged)"
assert_ok "a named one" ask '283\n' --disconnect
assert_contains "is reconfigured without Honcho" 'deepseek-harness 283 router=280 url= honcho=' "$(logged)"
assert_fail "and no longer admitted" grep -q '192.0.2.83/32' "$fw"
assert_file_contains "unlike the others" '192.0.2.81/32' "$fw"
touch "$FAKE/fail-281"; status=0
ask '281\n' --disconnect || status=$?
assert_eq "a failed one is reported" 1 "$status"
assert_file_contains "and stays admitted" '192.0.2.81/32' "$fw"

# webui_db CT SERVER_ID URL KEY [ENABLE GRANTS_JSON TOOL_IDS_JSON]: the router
# CT's Open WebUI, with one tool connection (none for an empty URL) and one model.
webui_db() {
  mkdir -p "$FAKE/ct$1/openwebui/data"
  printf 'PORT=8080\nDATA_DIR=%s\n' "$FAKE/ct$1/openwebui/data" > "$FAKE/ct$1/openwebui/.env"
  rm -f "$FAKE/ct$1/openwebui/data/webui.db"
  python3 - "$FAKE/ct$1/openwebui/data/webui.db" "${@:2}" <<'PY'
import json, sqlite3, sys
path, server, url, key, enable, grants, tools = (sys.argv[1:] + ["true", "[]", "[]"][len(sys.argv) - 5:])[:7]
db = sqlite3.connect(path)
db.execute("create table config (key text, value text)")
db.execute("create table model (id text, meta text)")
db.execute("insert into model values ('auto', ?), ('bare', null)", (json.dumps({"toolIds": json.loads(tools)}),))
rows = [{"info": {"id": server}, "url": url, "key": key, "config": {"enable": enable == "true", "access_grants": json.loads(grants)}}]
db.execute("insert into config values ('tool_server.connections', ?)", (json.dumps(rows if url else []),))
db.commit()
PY
}
sha_of() { printf '%s' "$1" | sha256sum | cut -d' ' -f1; }
describe honcho_open_webui
webui_db 280 honcho '' ''
connect || true
assert_contains "Open WebUI is listed with its router CT" 'open-webui: router CT 280 on pve2' "$out"
assert_contains "not registered, it gets the command and the node" 'not connected: run on pve1: CT_ID=285 bash targets/honcho/provision-lxc.sh --reconfigure' "$out"
webui_db 280 honcho http://192.0.2.85:3000/mcp web-key true '[{"principal_id": "*"}]' '["server:mcp:honcho"]'
connect || true
assert_contains "a key the CT does not know is said so" 'CT 285 does not know its key' "$out"
sha_of web-key > "$FAKE/keys/openwebui"
connect || true
assert_contains "a working connection too" 'connected, for all users; on in new chats with 1 model' "$out"
assert_not_contains "without its key" web-key "$out"
webui_db 280 honcho http://192.0.2.85:3000/mcp web-key
connect || true
assert_contains "so are a restricted one and one that no model starts with" 'connected, for administrators only; on for no model yet: bash tools/webui-model-tools.sh' "$out"
webui_db 280 honcho http://192.0.2.85:3000/mcp web-key false
connect || true
assert_contains "one that is switched off" 'connected, but Honcho Memory is switched off' "$out"
webui_db 280 honcho http://192.0.2.99:3000/mcp web-key
connect || true
assert_contains "and one to another address" 'connected to another address, http://192.0.2.99:3000/mcp' "$out"
rm -r "$FAKE/ct280/openwebui"
connect || true
assert_contains "unreadable settings do not stop the list" 'not checked: its settings could not be read' "$out"
assert_contains "of agents" 'hermes: CT 281' "$out"
touch "$FAKE/stopped-280"
connect || true
assert_contains "nor does a stopped router" 'not checked: the CT is stopped' "$out"
rm "$FAKE/stopped-280"

describe honcho_connect_arguments
assert_status "--all does not disconnect" 2 bash "$script" --all --disconnect
assert_status "a kind without a CT is refused" 2 bash "$script" 285 hermes
assert_status "an unknown agent too" 2 bash "$script" 285 other 281
status=0; connect 280 hermes 281 || status=$?
assert_contains "a CT that is not Honcho is refused" 'not a running Honcho CT' "$out"
assert_eq "without a change" "" "$(logged)"

summary
