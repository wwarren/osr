#!/usr/bin/env bash
# connect-agent.sh and client-lib.sh against a fake Proxmox host: pct keeps each
# CT as a directory, and the firewall files are fixtures under PVE_ETC.
set -uo pipefail
exec </dev/null
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$here/../../tests/lib/assert.sh"

tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
export FAKE=$tmp/fake PVE_ETC=$tmp/pve FAKE_LOG=$tmp/log
mkdir -p "$tmp/bin" "$PVE_ETC/firewall" "$PVE_ETC/nodes/pve1/lxc" "$PVE_ETC/nodes/pve2/lxc" "$FAKE/memora"
# Nothing of a real cluster this may run on is read.
export OSR_LOCAL_NODE=pve1 OSR_PVE_NODES_DIR=$PVE_ETC/nodes OSR_PVE_MEMBERS=$tmp/members OSR_REMOTE_PCT=$tmp/bin/pct

cat > "$tmp/bin/pct" <<'PCT'
#!/usr/bin/env bash
# 280 is the Memora CT, anything else an agent CT.
verb=$1 ct=$2; shift 2
if [[ $verb == config ]]; then cat "$PVE_ETC"/nodes/*/lxc/"$ct.conf"; exit; fi
if [[ $verb == status ]]; then
  [[ -e $FAKE/stopped-$ct ]] && echo 'status: stopped' || echo 'status: running'
  exit 0
fi
guest=$FAKE/ct$ct
mkdir -p "$guest"
if [[ $verb == push ]]; then
  printf 'push %s %s\n' "$ct" "$2" >> "$FAKE_LOG"
  [[ $2 != /etc/osr-memora-client/key ]] || cp "$1" "$guest/osr-memora-client/key"
  exit 0
fi
shift                                   # --
case "$*" in
  'test -x /usr/local/sbin/memora-clients') [[ $ct == 280 ]] ;;
  'hostname -I') echo '192.0.2.88 fd00::88 ' ;;
  'ip -4 route get '*) echo "$5 dev eth0 src $(cat "$FAKE/agent-ip" 2>/dev/null || echo 192.0.2.82) uid 0" ;;
  'python3 -c '*)
    [[ -d $guest/openwebui ]] || exit 1
    args=(); for arg in "$@"; do args+=("${arg//\/app\/openwebui/$guest/openwebui}"); done
    "${args[@]}" ;;
  '/usr/local/sbin/memora-clients has '*) [[ -f $FAKE/memora/$3 && $(cat "$FAKE/memora/$3") == "$4" ]] ;;
  '/usr/local/sbin/memora-clients issue '*)
    echo "issue $3" >> "$FAKE_LOG"
    key=key-$3-$(wc -l < "$FAKE_LOG" | tr -d ' ')
    printf '%s' "$key" | sha256sum | cut -d' ' -f1 > "$FAKE/memora/$3"
    echo "$key" ;;
  '/usr/local/sbin/memora-clients revoke '*)
    echo "revoke ${*:3}" >> "$FAKE_LOG"
    [[ ! -e $FAKE/revoke-fails ]] || exit 74
    rm -f "$FAKE/memora/$3" ;;
  'python3 /root/osr-memora-connect.py '*) echo "guest $ct ${*:3}" >> "$FAKE_LOG"; [[ ! -e $FAKE/guest-fails ]] ;;
  'rm -f /root/osr-memora-connect.py') ;;
  'sh -c command -v python3'*) ;;
  'install -d '*) mkdir -p "$guest/osr-memora-client" ;;
  'sh -c '*|'rm -rf '*)
    args=()
    for arg in "$@"; do args+=("${arg//\/etc\/osr-memora-client/$guest/osr-memora-client}"); done
    "${args[@]}" ;;
  *) echo "fake pct: unexpected: $*" >&2; exit 97 ;;
esac
PCT
# ssh: runs the command here, and notes the node it was sent to.
cat > "$tmp/bin/ssh" <<'SSH'
#!/usr/bin/env bash
for arg in "$@"; do case $arg in root@*) node=${arg#root@} ;; -fN|-O) exit 0 ;; esac; done
[[ ! -e $FAKE/offline-$node ]] || exit 255
echo "ssh $node" >> "$FAKE/ssh"
exec bash -c "${!#}"
SSH
chmod +x "$tmp/bin/pct" "$tmp/bin/ssh"
export PATH=$tmp/bin:$PATH

agent_fw=$PVE_ETC/firewall/281.fw
memora_fw=$PVE_ETC/firewall/280.fw
printf '[OPTIONS]\nenable: 1\npolicy_out: DROP\n\n[RULES]\nOUT ACCEPT -dest 192.0.2.80/32 -p tcp -dport 4000 # keep-me\n' > "$agent_fw"
printf '[OPTIONS]\nenable: 1\n\n[RULES]\nIN ACCEPT -source 192.0.2.80/32 -p tcp -dport 8095 -log nolog # osr-memora-router\n' > "$memora_fw"
connect() { out=$(bash "$here/connect-agent.sh" "$@" 2>&1); }
logged() { cat "$FAKE_LOG"; }
count() { grep -c -- "$1" "$2"; }

describe connect
: > "$FAKE_LOG"
assert_ok "an agent is connected" connect 280 hermes 281
assert_contains "with a key of its own" "issue hermes-281" "$(logged)"
assert_contains "and its MCP client is configured at the Memora CT's address" "guest 281 hermes http://192.0.2.88:8095 hermes-281" "$(logged)"
assert_file_contains "the agent may reach the service" 'OUT ACCEPT -dest 192.0.2.88/32 -p tcp -dport 8095 -log nolog # osr-memora-mcp' "$agent_fw"
assert_file_contains "its other rules stay" '# keep-me' "$agent_fw"
assert_file_contains "and the Memora CT admits it" 'IN ACCEPT -source 192.0.2.82/32 -p tcp -dport 8095 -log nolog # osr-memora-client' "$memora_fw"
assert_eq "the Memora CT is recorded" 280 "$(cat "$FAKE/ct281/osr-memora-client/memora-ct")"

describe again
cp "$memora_fw" "$tmp/memora.before"; cp "$agent_fw" "$tmp/agent.before"
: > "$FAKE_LOG"
assert_ok "a second run" connect 280 hermes 281 http://192.0.2.88:8095
assert_not_contains "keeps the key" "issue " "$(logged)"
assert_ok "and leaves both firewalls as they are" cmp -s "$tmp/memora.before" "$memora_fw"
assert_ok "both" cmp -s "$tmp/agent.before" "$agent_fw"

describe moved
echo 192.0.2.83 > "$FAKE/agent-ip"
assert_ok "a new agent address" connect 280 hermes 281
assert_eq "replaces the old rule" 1 "$(count '# osr-memora-client' "$memora_fw")"
assert_file_contains "with the new one" '-source 192.0.2.83/32' "$memora_fw"

describe disconnect
: > "$FAKE_LOG"
touch "$FAKE/revoke-fails"
status=0
connect --disconnect 280 hermes 281 || status=$?
assert_eq "a failed revocation fails the disconnect" 1 "$status"
assert_contains "and reports the key was not revoked" 'Could not revoke hermes-281' "$out"
assert_ok "the key remains accepted for a retry" test -f "$FAKE/memora/hermes-281"
assert_ok "the agent keeps its key for the retry" test -s "$FAKE/ct281/osr-memora-client/key"
assert_file_contains "its Memora CT is still recorded" '280' "$FAKE/ct281/osr-memora-client/memora-ct"
assert_file_contains "its egress rule is still present" '# osr-memora-mcp' "$agent_fw"
assert_file_contains "its admission is still present" '# osr-memora-client' "$memora_fw"
assert_not_contains "the agent configuration was not removed" 'guest 281 remove hermes' "$(logged)"
rm -f "$FAKE/revoke-fails"
: > "$FAKE_LOG"
assert_ok "an agent is disconnected" connect --disconnect 280 hermes 281
assert_contains "and its memories stay until they are deleted" "pct exec 280 -- memora-clients forget hermes-281" "$out"
assert_contains "its key is revoked" "revoke hermes-281 --missing-ok" "$(logged)"
assert_contains "its configuration removed" "guest 281 remove hermes" "$(logged)"
assert_fail "no egress rule is left" grep -q osr-memora-mcp "$agent_fw"
assert_fail "nor an admission" grep -q osr-memora-client "$memora_fw"
assert_file_contains "the router stays admitted" '# osr-memora-router' "$memora_fw"
assert_ok "and the key is gone from the agent" test ! -e "$FAKE/ct281/osr-memora-client"

describe arguments
assert_status "another port is refused" 2 bash "$here/connect-agent.sh" 280 hermes 281 http://192.0.2.88:80
assert_status "an unknown agent too" 2 bash "$here/connect-agent.sh" 280 other 281
: > "$FAKE_LOG"
assert_ok "a dry run" connect --dry-run 280 opencode 282
assert_eq "changes nothing" "" "$(logged)"

# --- no agent named: the cluster is searched -----------------------------------
ct_conf() { printf 'net0: name=eth0,ip=%s/24\ntags: osr-target;%s\n' "$3" "$4" > "$PVE_ETC/nodes/$1/lxc/$2.conf"; }
rm -rf "$FAKE"/ct* "$FAKE"/rag/* "$FAKE/agent-ip" "$FAKE/ssh"
ct_conf pve1 280 192.0.2.88 memora
ct_conf pve1 281 192.0.2.81 hermes
ct_conf pve2 282 192.0.2.82 openclaw
ct_conf pve1 283 192.0.2.83 opencode
printf 'net0: name=eth0,ip=192.0.2.70/24\ntags: honcho\n[snap]\ntags: memora;hermes\n' > "$PVE_ETC/nodes/pve1/lxc/270.conf"
touch "$FAKE/stopped-283"
ask() { local answer=$1; shift; out=$(printf '%b' "$answer" | PVE_INTERACTIVE=true bash "$here/connect-agent.sh" "$@" 2>&1); }

describe discovery
: > "$FAKE_LOG"
status=0; connect || status=$?
assert_eq "without a terminal nothing is chosen" 2 "$status"
assert_eq "or changed" "" "$(logged)"
assert_contains "but the agents are listed" 'hermes: CT 281 on pve1, 192.0.2.81' "$out"
assert_ok "none declines" ask 'none\n'
assert_eq "changing nothing" "" "$(logged)"
assert_contains "the Memora CT is found by its tag" 'Agents for Memora CT 280' "$out"
assert_contains "running agents not connected are offered" 'Agent CT IDs to connect (none to skip) [281 282]' "$out"
assert_contains "a stopped one is named" 'stopped: start it, then run this again' "$out"
assert_not_contains "a tag in a snapshot does not count" 'CT 270' "$out"
status=0; ask '283\n' || status=$?
assert_eq "a stopped agent cannot be chosen" 1 "$status"
assert_contains "with the choices" 'Choose from: 281 282' "$out"
assert_ok "a dry run" ask '\n' --dry-run
assert_eq "changes nothing" "" "$(logged)"
assert_contains "and shows the plan" '+ keep or issue Memora client openclaw-282 in CT 280' "$out"
assert_ok "one agent is chosen" ask '282\n'
assert_contains "and connected as its own kind" 'guest 282 openclaw http://192.0.2.88:8095 openclaw-282' "$(logged)"
assert_not_contains "the other is left alone" 'hermes-281' "$(logged)"
assert_file_contains "through the node that holds it" 'ssh pve2' "$FAKE/ssh"
assert_ok "Enter takes what is offered" ask '\n'
assert_contains "now only the other agent" '[281]' "$out"
assert_contains "which is connected" 'guest 281 hermes' "$(logged)"
assert_ok "with all connected" ask ''
assert_contains "there is nothing to ask" 'Nothing to connect.' "$out"
assert_contains "and disconnecting is explained" 'run this again with --disconnect' "$out"

describe discovery-repair
rm "$FAKE/memora/hermes-281"
: > "$FAKE_LOG"
assert_ok "--all needs no terminal" connect --all
assert_contains "a key the Memora CT lost is noticed" 'the Memora CT does not know its key' "$out"
assert_contains "and replaced" 'issue hermes-281' "$(logged)"
assert_not_contains "connected agents are not touched" 282 "$(logged)"
echo 299 > "$FAKE/ct281/osr-memora-client/memora-ct"
assert_ok "an agent of a Memora CT that is gone" connect --all
assert_contains "is named" 'its Memora CT 299 is gone' "$out"
assert_eq "and connected here" 280 "$(cat "$FAKE/ct281/osr-memora-client/memora-ct")"
touch "$FAKE/guest-fails"; rm "$FAKE/memora/hermes-281" "$FAKE/memora/openclaw-282"
: > "$FAKE_LOG"; status=0; connect --all || status=$?
assert_eq "a failure is reported" 1 "$status"
assert_contains "after every agent was tried" 'Could not connect agent CT 281 282' "$out"
rm "$FAKE/guest-fails"; connect --all
touch "$FAKE/offline-pve2"
assert_ok "an offline node" connect --all
assert_contains "is said so" 'not reachable' "$out"
rm "$FAKE/offline-pve2"

describe discovery-several-memora-cts
ct_conf pve2 290 192.0.2.90 memora
status=0; connect --all || status=$?
assert_eq "two Memora CTs are not guessed between" 1 "$status"
assert_contains "both are named" '280 290' "$out"
assert_ok "a person is asked" ask '280\n'
assert_contains "and the answer used" 'Agents for Memora CT 280' "$out"
echo 290 > "$FAKE/ct281/osr-memora-client/memora-ct"
: > "$FAKE_LOG"
assert_ok "another Memora CT's agent" connect --all 280
assert_contains "is not taken over by --all" 'connected to Memora CT 290' "$out"
assert_eq "at all" "" "$(logged)"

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
rm "$PVE_ETC/nodes/pve2/lxc/290.conf"
ct_conf pve2 300 192.0.2.100 osr-router
describe memora_open_webui
webui_db 300 osr-memora '' ''
connect || true
assert_contains "Open WebUI is listed with its router CT" 'open-webui: router CT 300 on pve2' "$out"
assert_contains "not registered, it gets the command and the node" 'not connected: run on pve1: CT_ID=280 bash targets/memora/provision-lxc.sh --reconfigure' "$out"
webui_db 300 osr-memora http://192.0.2.88:8095/mcp web-key true '[{"principal_id": "*"}]' '["server:mcp:osr-memora"]'
connect || true
assert_contains "a key the CT does not know is said so" 'CT 280 does not know its key' "$out"
sha_of web-key > "$FAKE/memora/openwebui"
connect || true
assert_contains "a working connection too" 'connected, for all users; on in new chats with 1 model' "$out"
assert_not_contains "without its key" web-key "$out"
webui_db 300 osr-memora http://192.0.2.88:8095/mcp web-key
connect || true
assert_contains "so are a restricted one and one that no model starts with" 'connected, for administrators only; on for no model yet: bash tools/webui-model-tools.sh' "$out"
webui_db 300 osr-memora http://192.0.2.88:8095/mcp web-key false
connect || true
assert_contains "one that is switched off" 'connected, but Memora Memory is switched off' "$out"
webui_db 300 osr-memora http://192.0.2.99:8095/mcp web-key
connect || true
assert_contains "and one to another address" 'connected to another address, http://192.0.2.99:8095/mcp' "$out"
rm -r "$FAKE/ct300/openwebui"
connect || true
assert_contains "unreadable settings do not stop the list" 'not checked: its settings could not be read' "$out"
assert_contains "of agents" 'hermes: CT 281' "$out"
touch "$FAKE/stopped-300"
connect || true
assert_contains "nor does a stopped router" 'not checked: the CT is stopped' "$out"
rm "$FAKE/stopped-300"

describe discovery-disconnect
echo 280 > "$FAKE/ct281/osr-memora-client/memora-ct"
assert_ok "Enter disconnects none" ask '\n' --disconnect 280
assert_eq "of them" "" "$(logged)"
assert_not_contains "which needs no hint" 'run this again with --disconnect' "$out"
assert_ok "a named one" ask '281\n' --disconnect 280
assert_contains "is disconnected" 'revoke hermes-281 --missing-ok' "$(logged)"
assert_status "--all does not disconnect" 2 bash "$here/connect-agent.sh" --all --disconnect
assert_status "a kind without a CT is refused" 2 bash "$here/connect-agent.sh" 280 hermes
rm -rf "$FAKE"/ct* "$PVE_ETC"/nodes/*/lxc/*.conf
status=0; connect || status=$?
assert_eq "no Memora CT in the cluster" 1 "$status"
assert_contains "is said so" 'No CT tagged memora' "$out"

# --- client-lib.sh, as the provisioners use it --------------------------------
# run_lib MODE DRY_RUN [VAR=VALUE...]: memora_ask and memora_apply for agent CT 281.
cat > "$tmp/lib.sh" <<'LIB'
set -euo pipefail
die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
note() { printf '%s\n' "$*" >&2; }
source "$HERE/pve-select.sh"
source "$HERE/client-lib.sh"
dry_run=$2
MEMORA_CONNECTOR=$STUB
memora_ask "$1" 281
printf 'label %s\n' "$(memora_label "$1")"
memora_apply hermes 281 "$1"
LIB
printf 'echo "connector $*" >> "$FAKE_LOG"; [[ ! -e $FAKE/connector-fails ]]\n' > "$tmp/stub.sh"
mkdir -p "$tmp/lxc"
printf 'tags: ai;memora\n' > "$tmp/lxc/280.conf"
run_lib() {
  local mode=$1 dry=$2
  shift 2
  : > "$FAKE_LOG"
  out=$(env HERE="$here" STUB="$tmp/stub.sh" PVE_LXC_DIR="$tmp/lxc" PVE_INTERACTIVE=false "$@" bash "$tmp/lib.sh" "$mode" "$dry" 2>&1)
}
record() { mkdir -p "$FAKE/ct281/osr-memora-client"; echo "$1" > "$FAKE/ct281/osr-memora-client/memora-ct"; }

describe client-lib
assert_ok "an unattended create without MEMORA_CT_ID" run_lib create 0
assert_eq "connects nothing, though a Memora CT is on the host" "" "$(logged)"
assert_ok "with MEMORA_CT_ID" run_lib create 0 MEMORA_CT_ID=280
assert_contains "it connects" "connector 280 hermes 281" "$(logged)"
record 280
assert_ok "a plain reconfigure" run_lib reconfigure 0
assert_contains "keeps the recorded Memora CT" "connector 280 hermes 281" "$(logged)"
assert_not_contains "without disconnecting" "--disconnect" "$(logged)"
assert_ok "MEMORA_CT_ID= on a reconfigure" run_lib reconfigure 0 MEMORA_CT_ID=
assert_eq "disconnects" "connector --disconnect 280 hermes 281" "$(logged)"
assert_ok "none does too" run_lib reconfigure 0 MEMORA_CT_ID=none
assert_eq "the same" "connector --disconnect 280 hermes 281" "$(logged)"
assert_ok "a dry run" run_lib create 1 MEMORA_CT_ID=280
assert_contains "only plans" "connector --dry-run 280 hermes 281" "$(logged)"
assert_fail "a CT that is not a Memora CT is refused before anything" run_lib create 0 MEMORA_CT_ID=299
assert_fail "so is the agent itself" run_lib create 0 MEMORA_CT_ID=281
assert_fail "and a non-number" run_lib create 0 MEMORA_CT_ID=rag
rm -rf "$FAKE/ct281/osr-memora-client"
assert_ok "an interactive create offers the Memora CT on the host" run_lib create 0 PVE_INTERACTIVE=true <<< ''
assert_contains "and Enter takes it" "connector 280 hermes 281" "$(logged)"
assert_ok "none declines it" run_lib create 0 PVE_INTERACTIVE=true <<< 'none'
assert_eq "connecting nothing" "" "$(logged)"
touch "$FAKE/connector-fails"
status=0
run_lib create 0 MEMORA_CT_ID=280 || status=$?
assert_eq "a failed connection fails the run" 1 "$status"
assert_contains "and says how to finish it" "MEMORA_CT_ID=280 bash targets/hermes/provision-lxc.sh --reconfigure" "$out"

summary
