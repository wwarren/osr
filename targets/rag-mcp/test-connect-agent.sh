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
mkdir -p "$tmp/bin" "$PVE_ETC/firewall" "$FAKE/rag"

cat > "$tmp/bin/pct" <<'PCT'
#!/usr/bin/env bash
# 280 is the RAG CT, anything else an agent CT.
verb=$1 ct=$2; shift 2
guest=$FAKE/ct$ct
mkdir -p "$guest"
if [[ $verb == push ]]; then
  printf 'push %s %s\n' "$ct" "$2" >> "$FAKE_LOG"
  [[ $2 != /etc/osr-rag-client/key ]] || cp "$1" "$guest/osr-rag-client/key"
  exit 0
fi
shift                                   # --
case "$*" in
  'test -x /usr/local/sbin/rag-clients') [[ $ct == 280 ]] ;;
  'hostname -I') echo '192.0.2.88 fd00::88 ' ;;
  'ip -4 route get '*) echo "$5 dev eth0 src $(cat "$FAKE/agent-ip" 2>/dev/null || echo 192.0.2.82) uid 0" ;;
  "sed -n s/^RAG_COLLECTION=//p /etc/osr-rag/settings") echo shared ;;
  '/usr/local/sbin/rag-clients has '*) [[ -f $FAKE/rag/$3 && $(cat "$FAKE/rag/$3") == "$4" ]] ;;
  '/usr/local/sbin/rag-clients issue '*)
    echo "issue $3" >> "$FAKE_LOG"
    key=key-$3-$(wc -l < "$FAKE_LOG" | tr -d ' ')
    printf '%s' "$key" | sha256sum | cut -d' ' -f1 > "$FAKE/rag/$3"
    echo "$key" ;;
  '/usr/local/sbin/rag-clients grant '*) echo "grant ${*:3}" >> "$FAKE_LOG" ;;
  '/usr/local/sbin/rag-clients revoke '*)
    echo "revoke ${*:3}" >> "$FAKE_LOG"
    [[ ! -e $FAKE/revoke-fails ]] || exit 74
    rm -f "$FAKE/rag/$3" ;;
  'python3 /root/osr-rag-connect.py '*) echo "guest $ct ${*:3}" >> "$FAKE_LOG"; [[ ! -e $FAKE/guest-fails ]] ;;
  'rm -f /root/osr-rag-connect.py') ;;
  'sh -c command -v python3'*) ;;
  'install -d '*) mkdir -p "$guest/osr-rag-client" ;;
  'sh -c '*|'rm -rf '*)
    args=()
    for arg in "$@"; do args+=("${arg//\/etc\/osr-rag-client/$guest/osr-rag-client}"); done
    "${args[@]}" ;;
  *) echo "fake pct: unexpected: $*" >&2; exit 97 ;;
esac
PCT
chmod +x "$tmp/bin/pct"
export PATH=$tmp/bin:$PATH

agent_fw=$PVE_ETC/firewall/281.fw
rag_fw=$PVE_ETC/firewall/280.fw
printf '[OPTIONS]\nenable: 1\npolicy_out: DROP\n\n[RULES]\nOUT ACCEPT -dest 192.0.2.80/32 -p tcp -dport 4000 # keep-me\n' > "$agent_fw"
printf '[OPTIONS]\nenable: 1\n\n[RULES]\nIN ACCEPT -source 192.0.2.80/32 -p tcp -dport 8091 -log nolog # osr-rag-router\n' > "$rag_fw"
connect() { out=$(bash "$here/connect-agent.sh" "$@" 2>&1); }
logged() { cat "$FAKE_LOG"; }
count() { grep -c -- "$1" "$2"; }

describe connect
: > "$FAKE_LOG"
assert_ok "an agent is connected" connect 280 hermes 281
assert_contains "with a key of its own" "issue hermes-281" "$(logged)"
assert_contains "that may read the shared collection, keeping a wider grant" "grant hermes-281 shared read --if-none" "$(logged)"
assert_contains "and its MCP client is configured at the RAG CT's address" "guest 281 hermes http://192.0.2.88:8091 hermes-281" "$(logged)"
assert_file_contains "the agent may reach the gateway" 'OUT ACCEPT -dest 192.0.2.88/32 -p tcp -dport 8091 -log nolog # osr-rag-mcp' "$agent_fw"
assert_file_contains "its other rules stay" '# keep-me' "$agent_fw"
assert_file_contains "and the RAG CT admits it" 'IN ACCEPT -source 192.0.2.82/32 -p tcp -dport 8091 -log nolog # osr-rag-client' "$rag_fw"
assert_eq "the RAG CT is recorded" 280 "$(cat "$FAKE/ct281/osr-rag-client/rag-ct")"

describe again
cp "$rag_fw" "$tmp/rag.before"; cp "$agent_fw" "$tmp/agent.before"
: > "$FAKE_LOG"
assert_ok "a second run" connect 280 hermes 281 http://192.0.2.88:8091
assert_not_contains "keeps the key" "issue " "$(logged)"
assert_not_contains "and whatever the key may reach" "grant " "$(logged)"
assert_ok "and leaves both firewalls as they are" cmp -s "$tmp/rag.before" "$rag_fw"
assert_ok "both" cmp -s "$tmp/agent.before" "$agent_fw"

describe moved
echo 192.0.2.83 > "$FAKE/agent-ip"
assert_ok "a new agent address" connect 280 hermes 281
assert_eq "replaces the old rule" 1 "$(count '# osr-rag-client' "$rag_fw")"
assert_file_contains "with the new one" '-source 192.0.2.83/32' "$rag_fw"

describe disconnect
: > "$FAKE_LOG"
touch "$FAKE/revoke-fails"
status=0
connect --disconnect 280 hermes 281 || status=$?
assert_eq "a failed revocation fails the disconnect" 1 "$status"
assert_contains "and reports the key was not revoked" 'Could not revoke hermes-281' "$out"
assert_ok "the key remains accepted for a retry" test -f "$FAKE/rag/hermes-281"
assert_ok "the agent keeps its key for the retry" test -s "$FAKE/ct281/osr-rag-client/key"
assert_file_contains "its RAG CT is still recorded" '280' "$FAKE/ct281/osr-rag-client/rag-ct"
assert_file_contains "its egress rule is still present" '# osr-rag-mcp' "$agent_fw"
assert_file_contains "its admission is still present" '# osr-rag-client' "$rag_fw"
assert_not_contains "the agent configuration was not removed" 'guest 281 remove hermes' "$(logged)"
rm -f "$FAKE/revoke-fails"
: > "$FAKE_LOG"
assert_ok "an agent is disconnected" connect --disconnect 280 hermes 281
assert_contains "its key is revoked" "revoke hermes-281 --missing-ok" "$(logged)"
assert_contains "its configuration removed" "guest 281 remove hermes" "$(logged)"
assert_fail "no egress rule is left" grep -q osr-rag-mcp "$agent_fw"
assert_fail "nor an admission" grep -q osr-rag-client "$rag_fw"
assert_file_contains "the router stays admitted" '# osr-rag-router' "$rag_fw"
assert_ok "and the key is gone from the agent" test ! -e "$FAKE/ct281/osr-rag-client"

describe arguments
assert_status "another port is refused" 2 bash "$here/connect-agent.sh" 280 hermes 281 http://192.0.2.88:80
assert_status "an unknown agent too" 2 bash "$here/connect-agent.sh" 280 other 281
: > "$FAKE_LOG"
assert_ok "a dry run" connect --dry-run 280 opencode 282
assert_eq "changes nothing" "" "$(logged)"

# --- client-lib.sh, as the provisioners use it --------------------------------
# run_lib MODE DRY_RUN [VAR=VALUE...]: rag_ask and rag_apply for agent CT 281.
cat > "$tmp/lib.sh" <<'LIB'
set -euo pipefail
die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
note() { printf '%s\n' "$*" >&2; }
source "$HERE/pve-select.sh"
source "$HERE/client-lib.sh"
dry_run=$2
RAG_CONNECTOR=$STUB
rag_ask "$1" 281
printf 'label %s\n' "$(rag_label "$1")"
rag_apply hermes 281 "$1"
LIB
printf 'echo "connector $*" >> "$FAKE_LOG"; [[ ! -e $FAKE/connector-fails ]]\n' > "$tmp/stub.sh"
mkdir -p "$tmp/lxc"
printf 'tags: ai;rag-mcp\n' > "$tmp/lxc/280.conf"
run_lib() {
  local mode=$1 dry=$2
  shift 2
  : > "$FAKE_LOG"
  out=$(env HERE="$here" STUB="$tmp/stub.sh" PVE_LXC_DIR="$tmp/lxc" PVE_INTERACTIVE=false "$@" bash "$tmp/lib.sh" "$mode" "$dry" 2>&1)
}
record() { mkdir -p "$FAKE/ct281/osr-rag-client"; echo "$1" > "$FAKE/ct281/osr-rag-client/rag-ct"; }

describe client-lib
assert_ok "an unattended create without RAG_CT_ID" run_lib create 0
assert_eq "connects nothing, though a RAG CT is on the host" "" "$(logged)"
assert_ok "with RAG_CT_ID" run_lib create 0 RAG_CT_ID=280
assert_contains "it connects" "connector 280 hermes 281" "$(logged)"
record 280
assert_ok "a plain reconfigure" run_lib reconfigure 0
assert_contains "keeps the recorded RAG CT" "connector 280 hermes 281" "$(logged)"
assert_not_contains "without disconnecting" "--disconnect" "$(logged)"
assert_ok "RAG_CT_ID= on a reconfigure" run_lib reconfigure 0 RAG_CT_ID=
assert_eq "disconnects" "connector --disconnect 280 hermes 281" "$(logged)"
assert_ok "none does too" run_lib reconfigure 0 RAG_CT_ID=none
assert_eq "the same" "connector --disconnect 280 hermes 281" "$(logged)"
assert_ok "a dry run" run_lib create 1 RAG_CT_ID=280
assert_contains "only plans" "connector --dry-run 280 hermes 281" "$(logged)"
assert_fail "a CT that is not a RAG CT is refused before anything" run_lib create 0 RAG_CT_ID=299
assert_fail "so is the agent itself" run_lib create 0 RAG_CT_ID=281
assert_fail "and a non-number" run_lib create 0 RAG_CT_ID=rag
rm -rf "$FAKE/ct281/osr-rag-client"
assert_ok "an interactive create offers the RAG CT on the host" run_lib create 0 PVE_INTERACTIVE=true <<< ''
assert_contains "and Enter takes it" "connector 280 hermes 281" "$(logged)"
assert_ok "none declines it" run_lib create 0 PVE_INTERACTIVE=true <<< 'none'
assert_eq "connecting nothing" "" "$(logged)"
touch "$FAKE/connector-fails"
status=0
run_lib create 0 RAG_CT_ID=280 || status=$?
assert_eq "a failed connection fails the run" 1 "$status"
assert_contains "and says how to finish it" "RAG_CT_ID=280 bash targets/hermes/provision-lxc.sh --reconfigure" "$out"

summary
