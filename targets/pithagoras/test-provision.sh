#!/usr/bin/env bash
# provision-lxc.sh: helpers, dry-run plans and validation, then whole runs
# against stubbed pct/pvesh/pvesm/curl (a fake Proxmox host, router CT and
# Pithagoras CT). No Proxmox, CT, network or real router is touched.
set -Eeuo pipefail
exec </dev/null
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
provision=$here/provision-lxc.sh
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
passed=0
pass() { passed=$((passed + 1)); printf 'PASS %s\n' "$1"; }
common=(CT_ID=284 ROUTER_CT_ID=280 TEMPLATE=local:vztmpl/debian-13-standard_13.1-1_amd64.tar.zst
        STORAGE=local-lvm IP_CIDR=192.0.2.84/24 GATEWAY=192.0.2.1)

tmp_root=$(mktemp -d "${TMPDIR:-/tmp}/pithagoras-provision-test.XXXXXX")
cleanup() {
  [[ $tmp_root == "${TMPDIR:-/tmp}"/pithagoras-provision-test.* ]] || return
  rm -rf -- "$tmp_root"
}
trap cleanup EXIT

bash -n "$provision" || fail 'shell syntax'
cmp -s "$here/pve-select.sh" "$here/../pve-select.sh" || fail 'pve-select.sh is not the shared copy'

# --- helpers in isolation ----------------------------------------------------------
# shellcheck disable=SC1090
source <(awk '/^# Provision helpers/{c=1;next} /^# End provision helpers\./{c=0} c' "$provision")
[[ $(classify_router 280) == 'ct 280' && $(classify_router 192.0.2.80) == 'ssh 192.0.2.80' ]] || fail classify_router
if classify_router 99 >/dev/null; then fail 'classify_router accepted 99'; fi
[[ $(printf '192.0.2.84 dev eth0 src 192.0.2.80 uid 0\n' | route_src) == 192.0.2.80 ]] || fail route_src
[[ $(url_host http://router.lan:8000) == router.lan && $(url_port http://10.0.0.5:8001/) == 8001 ]] || fail 'url_host/url_port'
[[ $(cidr_network 192.0.2.84/24) == 192.0.2.0/24 && $(cidr_network 10.1.2.3/8) == 10.0.0.0/8 ]] || fail cidr_network
fw=$(firewall_config restricted 192.0.2.0/24 192.0.2.80 8000 4100)
[[ $fw == *$'policy_in: DROP\npolicy_out: DROP'* ]] || fail "restricted policies: $fw"
grep -qx 'IN ACCEPT -source 192.0.2.0/24 -p tcp -dport 4100 -log nolog # open-smart-router pithagoras-web' <<< "$fw" || fail 'inbound web rule'
[[ $(grep -c '^IN ' <<< "$fw") == 1 ]] || fail 'one inbound rule'
# Order matters (first match wins): router, DNS, private drops, then the web.
order=$(grep -n -E 'dport 8000|udp -dport 53|-dest 192.168.0.0/16|dport 443' <<< "$fw" | cut -d: -f1 | paste -sd' ')
read -r r d p w <<< "$order"
(( r < d && d < p && p < w )) || fail "rule order: $order"
for net in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10 169.254.0.0/16; do
  grep -qx "OUT DROP -dest $net -log nolog" <<< "$fw" || fail "no drop for $net"
done
fw=$(firewall_config open 192.0.2.0/24 192.0.2.80 8000 4100)
[[ $fw == *'policy_out: ACCEPT'* && $(grep -c '^IN ' <<< "$fw") == 1 && $fw != *'OUT '* ]] || fail "open egress: $fw"
printf '%s\n' "$(firewall_config restricted 10.9.0.0/16 192.0.2.80 8000 4100)" > "$tmp_root/access.fw"
[[ $(fw_access "$tmp_root/access.fw") == 10.9.0.0/16 ]] || fail fw_access
fw=$(firewall_config restricted 192.0.2.0/24 192.0.2.80 8000 4100 192.0.2.80 4101)
grep -qx 'IN ACCEPT -source 192.0.2.80/32 -p tcp -dport 4101 -log nolog # open-smart-router pithagoras-api' <<< "$fw" ||
  fail "the chat endpoint rule (the router only): $fw"
[[ $(grep -c '^IN ' <<< "$fw") == 2 ]] || fail 'web and chat endpoint rules'
printf '%s\n' "$fw" > "$tmp_root/access.fw"
[[ $(fw_access "$tmp_root/access.fw") == 192.0.2.0/24 ]] || fail 'fw_access took the chat endpoint rule for the web range'
pass 'helpers: router kind, route source, URL parts, networks, and firewall rules in first-match order'

inv=$tmp_root/inventory.json
printf '{"enabled":true,"servers":["http://plain.lan","maya+https://secure.lan/","strata+http://10.0.0.5:8080","http://10.0.0.5:8080"]}\n' > "$inv"
[[ $(inventory_endpoints "$inv") == $'plain.lan 80\nsecure.lan 443\n10.0.0.5 8080' ]] ||
  fail "inventory endpoints: $(inventory_endpoints "$inv" 2>&1)"
for bad in http://h:0 http://h:99999 ftp://h:21 http://user@h:80 'http://h:80?x=1'; do
  printf '{"enabled":true,"servers":["%s"]}\n' "$bad" > "$inv"
  if inventory_endpoints "$inv" >/dev/null 2>&1; then fail "inventory endpoint accepted: $bad"; fi
done
printf '{"enabled":true,"servers":["strata+http://192.168.11.154:8080","http://192.168.11.153:11434/","maya+https://GPU.lan","lmstudio+http://10.0.0.5:8080","kindi+http://10.0.0.14:8093"]}\n' > "$inv"
# The names match the Hermes and OpenClaw targets', so every agent calls a server the same.
# shellcheck disable=SC1090
hermes_targets=$(source <(awk '/^inventory_targets\(\)/,/^}/' "$here/../hermes/provision-lxc.sh"); inventory_targets "$inv")
[[ $(inventory_targets "$inv") == "$hermes_targets" && -n $hermes_targets ]] || fail 'direct target names differ from the Hermes target'
[[ $(inventory_targets "$inv") == *'kindi-10-0-0-14-8093=kindi+http://10.0.0.14:8093'* ]] || fail 'a Kindi server is not its own kind of target'
printf '{"enabled":false,"servers":[]}\n' > "$inv"
if inventory_targets "$inv" >/dev/null 2>&1; then fail 'targets read from a router with discovery off'; fi
pass "inventory: endpoints default to 80/443, bad URLs are refused, target names are Hermes's"

# Reconfigure rewrites only this target's rules, found by their comment, and
# keeps every other line.
fwfile=$tmp_root/owned.fw
upd() { pithagoras_fw_update "$fwfile" "$@" > "$fwfile.new" && mv -- "$fwfile.new" "$fwfile"; }
web81='IN ACCEPT -source 10.0.0.0/8 -p tcp -dport 4150 -log nolog # open-smart-router pithagoras-web'
out81='OUT ACCEPT -dest 192.0.2.81/32 -p tcp -dport 8000 -log nolog # open-smart-router pithagoras-router'
cat > "$fwfile" <<'FW'
[OPTIONS]
enable: 1
policy_in: DROP
policy_out: DROP

[RULES]
IN ACCEPT -source 203.0.113.9/32 -p tcp -dport 22 -log nolog
IN ACCEPT -source 192.0.2.0/24 -p tcp -dport 4100 -log nolog # open-smart-router pithagoras-web
OUT ACCEPT -dest 192.0.2.80/32 -p tcp -dport 8000 -log nolog # open-smart-router pithagoras-router
OUT ACCEPT -dest 192.0.2.71/32 -p tcp -dport 8080 -log nolog # open-smart-router pithagoras-model
OUT ACCEPT -dest 203.0.113.10/32 -p tcp -dport 5432 -log nolog
OUT ACCEPT -p udp -dport 53 -log nolog
# an operator's note
IN DROP -source 198.51.100.0/24 -log nolog
FW
# shellcheck disable=SC2034  # read by pithagoras_fw_rules
model_rules=('OUT ACCEPT -dest 192.0.2.72/32 -p tcp -dport 8080 -log nolog # open-smart-router pithagoras-model')
upd replace 10.0.0.0/8 4150 192.0.2.81 8000 || fail 'firewall update'
[[ $(awk '/^\[RULES\]$/ {getline; print; exit}' "$fwfile") == "$web81" ]] || fail "web rule not first: $(cat "$fwfile")"
grep -qxF "$out81" "$fwfile" || fail 'router rule'
grep -qx 'OUT ACCEPT -dest 192.0.2.72/32 -p tcp -dport 8080 -log nolog # open-smart-router pithagoras-model' "$fwfile" || fail 'model rule'
grep -q -e '192.0.2.80' -e '192.0.2.71' -e 'dport 4100' "$fwfile" && fail "old owned rules remain: $(cat "$fwfile")"
for keep in 'IN ACCEPT -source 203.0.113.9/32 -p tcp -dport 22 -log nolog' 'OUT ACCEPT -dest 203.0.113.10/32 -p tcp -dport 5432 -log nolog' \
            'OUT ACCEPT -p udp -dport 53 -log nolog' '# an operator'"'"'s note' 'IN DROP -source 198.51.100.0/24 -log nolog' 'policy_out: DROP'; do
  grep -qxF -- "$keep" "$fwfile" || fail "lost: $keep"
done
cp "$fwfile" "$fwfile.expected"
upd keep 10.0.0.0/8 4150 192.0.2.81 8000 || fail 'idempotent firewall check'
cmp -s "$fwfile" "$fwfile.expected" || fail "an unchanged reconfigure doubled the rules: $(cat "$fwfile")"
upd keep 10.0.0.0/8 4150 192.0.2.82 8000 || fail 'keeping the old rules'
grep -qxF "$out81" "$fwfile" && grep -q '192.0.2.82/32 -p tcp -dport 8000' "$fwfile" || fail 'new rules missing next to the old ones'
upd replace 10.0.0.0/8 4150 192.0.2.82 8000 192.0.2.82 4101 || fail 'opening the chat endpoint'
grep -qx 'IN ACCEPT -source 192.0.2.82/32 -p tcp -dport 4101 -log nolog # open-smart-router pithagoras-api' "$fwfile" || fail 'chat endpoint rule'
upd replace 10.0.0.0/8 4150 192.0.2.82 8000 192.0.2.90 4200 || fail 'moving the chat endpoint'
grep -q 'dport 4101' "$fwfile" && fail 'the old chat endpoint rule remains'
grep -q -- '-source 192.0.2.90/32 -p tcp -dport 4200 .*pithagoras-api$' "$fwfile" || fail 'moved chat endpoint rule'
upd replace 10.0.0.0/8 4150 192.0.2.82 8000 || fail 'closing the chat endpoint port'
grep -q 'pithagoras-api$' "$fwfile" && fail 'the chat endpoint port was left open'
grep -q '192.0.2.81' "$fwfile" && fail 'kept rules survived the final update'
printf '[RULES]\n[RULES]\n' > "$fwfile"; cp "$fwfile" "$fwfile.expected"
if pithagoras_fw_update "$fwfile" replace 10.0.0.0/8 4100 192.0.2.82 8000 > /dev/null 2> "$fwfile.err"; then fail 'two [RULES] sections accepted'; fi
grep -q 'inspect' "$fwfile.err" && cmp -s "$fwfile" "$fwfile.expected" || fail 'two [RULES] sections: no reason, or the file changed'
pass 'reconfigure replaces only the commented Pithagoras rules (web, chat endpoint, egress), wherever they are; keeps other lines; is idempotent; closes disabled ports'

# The CT description identifies a Pithagoras CT.
(
  # shellcheck disable=SC1091
  source "$here/pve-select.sh"
  pct() { [[ $1 == config ]] && printf 'hostname: x\ndescription: %s\n' "$FAKE_DESCRIPTION"; }
  for d in 'Pithagoras for Open Smart Router' 'Pithagoras%20for Open Smart Router%0Anotes'; do
    FAKE_DESCRIPTION=$d pve_ct_described 284 "$PITHAGORAS_CT_DESCRIPTION" || fail "description not recognised: $d"
  done
  for d in 'Pithagoras' 'OpenClaw for Open Smart Router' 'Pithagoras for Smart Router'; do
    if FAKE_DESCRIPTION=$d pve_ct_described 284 "$PITHAGORAS_CT_DESCRIPTION"; then fail "wrong description accepted: $d"; fi
  done
) || exit 1
pass 'a Pithagoras CT is recognised by its description'

# --- dry-run plans and validation ------------------------------------------------
has() { [[ $output == *"$1"* ]] || fail "missing: $1"$'\n'"$output"; }
lacks() { [[ $output != *"$1"* ]] || fail "unexpected: $1"$'\n'"$output"; }
split() {
  vars=(); flags=()
  local arg
  for arg in "$@"; do
    if [[ $arg == --* ]]; then flags+=("$arg"); else vars+=("$arg"); fi
  done
}
plan() {
  split "$@"
  output=$(env -i "PATH=$PATH" "${common[@]}" "${vars[@]}" bash "$provision" --dry-run "${flags[@]}" 2>&1) ||
    fail "plan: $output"
}
reject() {
  local reason=$1; shift
  split "$@"
  if output=$(env -i "PATH=$PATH" "${common[@]}" "${vars[@]}" bash "$provision" --dry-run "${flags[@]}" 2>&1); then
    fail "accepted: $*"
  fi
  has "$reason"; lacks '+ pct create '
}

plan
has '+ pct create 284 local:vztmpl/debian-13-standard_13.1-1_amd64.tar.zst'
has '--unprivileged 1'
has '--tags ai\;ai-tools\;osr-target\;pithagoras'
has '--features nesting=1'
has '--hostname pithagoras'
has 'read ROUTER_API_KEY from /app/router/secrets.env on router CT 280 into a 0600 file'
has 'IN ACCEPT -source 192.0.2.0/24 -p tcp -dport 4100 -log nolog # open-smart-router pithagoras-web'
has 'policy_out: DROP'
has '/root/pithagoras-deploy/router-api-key --perms 0600'
has '/hermes/direct-dispatch.py /root/pithagoras-deploy/direct-dispatch.py'
has 'PITHAGORAS_VERSION=0.3.0'
has 'PITHAGORAS_EXTENSIONS=terminal\,files\,themes\,git\,subagent'
has 'ROUTER_URL=http://\<router-source-ip\>:8000'
has 'IN ACCEPT -source <router-source-ip>/32 -p tcp -dport 4101 -log nolog # open-smart-router pithagoras-api'
has 'PITHAGORAS_API=true'; has 'PITHAGORAS_API_PORT=4101'; has 'PITHAGORAS_API_PERMISSIONS=reject'
has '/root/pithagoras-deploy/openai-proxy.py --perms 0644'; has '/root/pithagoras-deploy/pithagoras-api.service --perms 0644'
has '+ pct pull 284 /etc/pithagoras-target/api-key'
has 'integrate-webui.py --webui-url http://127.0.0.1:8080 --endpoint-url http://192.0.2.84:4101/v1'
has '--model-name pithagoras --task-model small'
has '+ resolve model server host names inside CT 284 and admit their addresses'
pass 'the default plan reads the router key, admits the CT network to the web UI, installs the pinned release and offers Pithagoras in Open WebUI'

plan OPENWEBUI=false
has 'dport 4100 -log nolog # open-smart-router pithagoras-web'; lacks '# open-smart-router pithagoras-api'; has 'PITHAGORAS_API=false'
lacks 'integrate-webui'; lacks 'pithagoras-api-key'
plan PITHAGORAS_API_PORT=4300 PITHAGORAS_API_PERMISSIONS=allow PITHAGORAS_EXTENSIONS=off TASK_MODEL= OPENWEBUI_PORT=3000
has '-dport 4300 -log nolog # open-smart-router pithagoras-api'; has 'PITHAGORAS_API_PERMISSIONS=allow'; has 'PITHAGORAS_EXTENSIONS=off'
has 'http://127.0.0.1:3000 --endpoint-url http://192.0.2.84:4300/v1'; has "--task-model ''"
plan EGRESS=open ROUTER_URL=http://10.1.2.3:8001 PITHAGORAS_PORT=4150 PITHAGORAS_ACCESS_CIDR=10.9.8.7/16 PITHAGORAS_VERSION=latest
has 'policy_out: ACCEPT'; lacks 'OUT DROP'; has 'ROUTER_URL=http://10.1.2.3:8001'
has 'IN ACCEPT -source 10.9.0.0/16 -p tcp -dport 4150'; has 'PITHAGORAS_VERSION=latest'; has 'PITHAGORAS_PORT=4150'
pass 'OPENWEBUI=false opens no port for the chat endpoint; its port, permissions, the extensions, task model, EGRESS=open, ROUTER_URL, the port, the access range and latest are honoured'

plan --reconfigure PITHAGORAS_ACCESS_CIDR=192.0.2.0/24
lacks '+ pct create'; lacks 'write /etc/pve/firewall'
has '+ check the Pithagoras rules in /etc/pve/firewall/284.fw'
has '+ sync Pithagoras rules in /etc/pve/firewall/284.fw'
has '/root/pithagoras-deploy/install-target.sh'
has 'PITHAGORAS_API=false'; lacks 'integrate-webui'
plan --integrate-only
lacks '+ pct create'; lacks 'install-target.sh'; lacks 'firewall'
has '+ pct pull 284 /etc/pithagoras-target/api-key'; has 'integrate-webui.py --webui-url http://127.0.0.1:8080'
pass '--reconfigure reruns the installer and syncs the owned firewall rules (Open WebUI off for a CT that records none); --integrate-only only registers'

reject 'CT_ID must be numeric' CT_ID=99
reject 'Set CT_ID for unattended provisioning' --reconfigure CT_ID=
reject 'Set TEMPLATE for unattended provisioning' TEMPLATE=
reject 'Set STORAGE for unattended provisioning' STORAGE=
reject 'Set IP_CIDR for unattended provisioning' IP_CIDR=
reject 'Set GATEWAY for unattended provisioning' GATEWAY=
reject 'Pithagoras and router CT IDs must differ' CT_ID=280
reject 'auto or at least 32768' PITHAGORAS_CONTEXT_LENGTH=16384
reject 'auto or at least 32768' PITHAGORAS_CONTEXT_LENGTH=automatic
reject 'PITHAGORAS_MAX_TOKENS must be' PITHAGORAS_MAX_TOKENS=40000
reject 'PITHAGORAS_VERSION must be' 'PITHAGORAS_VERSION=2.0;x'
reject 'PITHAGORAS_VERSION must be' PITHAGORAS_VERSION=v0.3.0
reject 'IP_CIDR' IP_CIDR=192.0.2.999/24
reject 'EGRESS must be' EGRESS=none
reject 'PITHAGORAS_EXTENSIONS must be' 'PITHAGORAS_EXTENSIONS=files git'
reject 'PITHAGORAS_ACCESS_CIDR must be' PITHAGORAS_ACCESS_CIDR=lan
reject 'not 8765' PITHAGORAS_PORT=8765
reject 'HONCHO_URL must be' HONCHO_URL=honcho:8000
reject 'no /v1' ROUTER_URL=http://r:8000/v1
reject 'Set only one of ROUTER' ROUTER=281
reject 'OPENWEBUI must be' OPENWEBUI=yes
reject 'PITHAGORAS_API_PORT must be' PITHAGORAS_API_PORT=4100
reject 'PITHAGORAS_API_PORT must be' PITHAGORAS_API_PORT=8765
reject 'PITHAGORAS_API_PERMISSIONS must be' PITHAGORAS_API_PERMISSIONS=ask
reject 'TASK_MODEL must be a router model' TASK_MODEL=pithagoras
reject 'Invalid TASK_MODEL' 'TASK_MODEL=a b'
reject 'OPENWEBUI_PORT must be' OPENWEBUI_PORT=70000
reject '--integrate-only needs OPENWEBUI=true' --integrate-only OPENWEBUI=false
reject 'Use only one of' --reconfigure --integrate-only
pass 'invalid CT, context, releases, network, ports, access range, Honcho and Open WebUI settings are refused before any Proxmox call'

# ask_tokens ANSWERS VAR=value...: an interactive plan that asks for the reply limit.
mkdir -p "$tmp_root/no-cts"
ask_tokens() {
  local answers=$1; shift
  output=$(env -i "PATH=$PATH" PVE_INTERACTIVE=true PVE_LXC_DIR="$tmp_root/no-cts" "${common[@]}" PITHAGORAS_MODEL=auto OPENWEBUI=false "$@" \
    bash "$provision" --dry-run 2>&1 <<< "$answers"$'\n\n\n\n\n\n\n\n\n\n\n\n') || fail "interactive plan: $output"
}
ask_tokens $'32768\n16384' PITHAGORAS_CONTEXT_LENGTH=auto
has 'Max reply tokens (256 to 16384) [8192]'; has 'Use 256 to 16384: at most half the context window'; has 'PITHAGORAS_MAX_TOKENS=16384'
ask_tokens $'100\n' PITHAGORAS_CONTEXT_LENGTH=auto
has 'Use 256 to 16384'; has 'PITHAGORAS_MAX_TOKENS=8192'
ask_tokens 32768 PITHAGORAS_CONTEXT_LENGTH=65536
has 'Max reply tokens (256 to 32768)'; lacks 'Use 256 to'; has 'PITHAGORAS_MAX_TOKENS=32768'
pass 'a reply limit that does not fit the context window is asked again, with the limit in the question'

# --- whole runs against a fake Proxmox host ----------------------------------------
bin=$tmp_root/bin; mkdir -p "$bin"
log=$tmp_root/calls.log
fake=$tmp_root/fake; mkdir -p "$fake/pve/nodes" "$fake/pve/firewall" "$fake/router"
export FAKE_LOG=$log FAKE_DIR=$fake
router_key=sk-router-0123456789abcdef
export FAKE_ROUTER_KEY=$router_key
# pct: the router CT (280), the Pithagoras CT (284), Honcho (285), Open Terminal (270).
cat > "$bin/pct" <<'PCT'
#!/usr/bin/env bash
printf 'pct' >> "$FAKE_LOG"; printf ' %q' "$@" >> "$FAKE_LOG"; printf '\n' >> "$FAKE_LOG"
cmd=$1 id=$2; shift 2
case $cmd in
  status) if [[ -e $FAKE_DIR/ct$id || $id == 280 ]]; then echo 'status: running'
    elif [[ -e $FAKE_DIR/stopped-$id ]]; then echo 'status: stopped'; else exit 2; fi ;;
  create) printf 'pct-create-umask %s\n' "$(umask)" >> "$FAKE_LOG"; mkdir -p "$FAKE_DIR/ct$id"
    printf 'description: Pithagoras for Open Smart Router\n' > "$FAKE_DIR/ct$id/description" ;;
  config) cat "$FAKE_DIR/ct$id/description" ;;
  set) : ;;
  start) : ;;
  pull) [[ $1 == /etc/pithagoras-target/api-key ]] && printf '%s\n' "$FAKE_API_KEY" > "$2" ;;
  push) cp "$1" "$FAKE_DIR/pushed-$id-$(basename "$2")"
    [[ $(basename "$2") != honcho-api-key ]] || cp "$1" "$FAKE_DIR/ct$id/honcho-key"
    [[ $(basename "$2") != open-terminal-key ]] || cp "$1" "$FAKE_DIR/ct$id/ot-key" ;;
  exec)
    [[ $1 == -- ]] && shift
    all="$*"
    if [[ $id == 270 ]]; then
      case $all in
        'test -x /usr/local/sbin/open-terminal-clients') exit 0 ;;
        sed\ -n\ *OPEN_TERMINAL_PORT*) echo 8000 ;;
        '/usr/local/sbin/open-terminal-clients has '*)
          [[ $(cat "$FAKE_DIR/ot-${3}.sha" 2>/dev/null) == "$4" ]] ;;
        '/usr/local/sbin/open-terminal-clients issue '*' --default-user default')
          n=$(( $(cat "$FAKE_DIR/ot-issued" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$FAKE_DIR/ot-issued"
          key="ot-client-key-$n-0123456789"
          printf '%s' "$key" | sha256sum | cut -d' ' -f1 > "$FAKE_DIR/ot-${3}.sha"
          printf '%s\n' "$key" ;;
        '/usr/local/sbin/open-terminal-clients revoke '*' --missing-ok') rm -f "$FAKE_DIR/ot-${3}.sha" ;;
        *) echo "unexpected terminal command: $all" >&2; exit 3 ;;
      esac
    elif [[ $id == 280 ]]; then
      case $all in
        'test -f /app/router/router.py') exit 0 ;;
        python3\ -c\ *router.ini) echo 5400 ;;
        awk*LMSTUDIO_API_TOKEN*secrets.env) printf 'STRATA_API_KEY=sk-backend-secret\n' ;;
        awk*secrets.env) [[ -n ${FAKE_NO_ROUTER_KEY:-} ]] || printf '%s\n' "$FAKE_ROUTER_KEY" ;;
        *ROUTER_PORT*) echo 8000 ;;
        'ip -4 route get '*) echo "$5 dev eth0 src 192.0.2.80 uid 0" ;;
        'systemctl is-active --quiet open-webui.service') [[ -z ${FAKE_NO_WEBUI:-} ]] ;;
        'sh -c command -v python3 >/dev/null') exit 0 ;;
        sh\ -c\ *openwebui/.env*) echo 8080 ;;
        python3\ -c\ *) echo 0.12.4 ;;
        'mktemp -d /root/pithagoras-integration.XXXXXX') echo /root/pithagoras-integration.Ab12Cd ;;
        'python3 /root/pithagoras-integration.Ab12Cd/integrate-webui.py '*)
          printf '%s\n' "$all" > "$FAKE_DIR/integrate-args"
          cp "$FAKE_DIR/pushed-280-admin-token" "$FAKE_DIR/integrate-admin-token"
          [[ ${FAKE_INTEGRATE_RC:-0} == 0 ]] || exit "$FAKE_INTEGRATE_RC" ;;
        'rm -rf -- /root/pithagoras-integration.Ab12Cd') rm -f "$FAKE_DIR"/pushed-280-*; touch "$FAKE_DIR/router-stage-removed" ;;
        *) echo "unexpected router command: $all" >&2; exit 3 ;;
      esac
    else
      case $all in
        'test -f /etc/pithagoras-target/settings') [[ -e $FAKE_DIR/ct$id/installed ]] ;;
        'cat /etc/pithagoras-target/services-off') cat "$FAKE_DIR/ct$id/services-off" 2>/dev/null || exit 1 ;;
        *'> /etc/pithagoras-target/services-off sh '*) printf '%s\n' "$5" > "$FAKE_DIR/ct$id/services-off" ;;
        'sh -c [ ! -r /etc/osr-'*-ct*) [[ ! -e $FAKE_DIR/ct$id/rag-ct || $all != *osr-rag-client* ]] || cat "$FAKE_DIR/ct$id/rag-ct" ;;
        'test -s /etc/osr-hcom/target') [[ -e $FAKE_DIR/ct$id/hcom ]] ;;
        'test -s /etc/mqtt-target/relay.json') [[ $id == 286 ]] ;;
        'test -x /usr/local/sbin/rag-clients') [[ $id == 291 ]] ;;
        'test -x /usr/local/sbin/memora-clients') [[ $id == 292 ]] ;;
        'test -x /usr/local/sbin/mem0-clients') [[ $id == 293 ]] ;;
        'test -x /usr/local/sbin/agentic-memora-clients') [[ $id == 294 ]] ;;
        'cat /etc/pithagoras-target/settings') cat "$FAKE_DIR/ct$id/settings" 2>/dev/null || exit 1 ;;
        sh\ -c\ *ip\ -4\ -o\ addr*) echo 192.0.2.84 ;;
        getent\ ahostsv4\ *)
          # The CT's own resolver: FAKE_CT_DNS='name=ip,ip;name=ip'.
          [[ -e $FAKE_DIR/ct$id ]] || exit 2
          name=${all#getent ahostsv4 }; found=2
          IFS=';' read -r -a pairs <<< "${FAKE_CT_DNS:-}"
          for pair in "${pairs[@]}"; do
            [[ ${pair%%=*} == "$name" ]] || continue
            IFS=',' read -r -a addrs <<< "${pair#*=}"
            for a in "${addrs[@]}"; do printf '%s STREAM %s\n%s DGRAM\n%s RAW\n' "$a" "$name" "$a" "$a"; done
            found=0
          done
          exit "$found" ;;
        sh\ -c\ test\ -d\ /run/systemd/system*) exit 0 ;;
        sh\ -c\ \[\ -s\ /root/pithagoras-deploy/open-terminal-key*)
          [[ -s $FAKE_DIR/ct$id/ot-key ]] && tr -d '\r\n\t ' < "$FAKE_DIR/ct$id/ot-key" | sha256sum | cut -d' ' -f1 ;;
        'test -s /root/pithagoras-deploy/honcho-api-key') [[ -s $FAKE_DIR/ct$id/honcho-key ]] ;;
        sh\ -c\ *pithagoras-deploy/honcho-api-key*)
          [[ -s $FAKE_DIR/ct$id/honcho-key ]] && tr -d '\r\n\t ' < "$FAKE_DIR/ct$id/honcho-key" | sha256sum | cut -d' ' -f1 ;;
        'test -x /usr/local/sbin/honcho-clients') [[ $id == 285 ]] ;;
        '/usr/local/sbin/honcho-clients has '*)
          [[ -s $FAKE_DIR/honcho-client-$3 ]] && [[ $(tr -d '\n' < "$FAKE_DIR/honcho-client-$3" | sha256sum | cut -d' ' -f1) == "$4" ]] ;;
        '/usr/local/sbin/honcho-clients issue '*)
          printf '%s\n' "$FAKE_HONCHO_KEY" | tee "$FAKE_DIR/honcho-client-$3" ;;
        '/usr/local/sbin/honcho-clients revoke '*) rm -f "$FAKE_DIR/honcho-client-$3" ;;
        'install -d -m 0700 /root/pithagoras-deploy') : ;;
        env\ *install-target.sh)
          printf '%s\n' "$all" > "$FAKE_DIR/guest-env"
          cp "$FAKE_DIR/pve/firewall/$id.fw" "$FAKE_DIR/fw-at-guest" 2>/dev/null || : > "$FAKE_DIR/fw-at-guest"
          [[ -z ${FAKE_FW_EDIT:-} ]] || printf '[RULES]\n' >> "$FAKE_DIR/pve/firewall/$id.fw"
          [[ -z ${FAKE_SWAP_EDIT_AT_GUEST:-} ]] || touch "$FAKE_DIR/swap-edit"
          [[ ${FAKE_GUEST_RC:-0} == 0 ]] || exit "$FAKE_GUEST_RC"
          touch "$FAKE_DIR/ct$id/installed"
          # The guest records its settings (the provisioner's defaults next time).
          : > "$FAKE_DIR/ct$id/settings"
          for word in $all; do
            case $word in ROUTER_URL=*|PITHAGORAS_*=*|HONCHO_URL=*|OPEN_TERMINAL_URL=*)
              printf '%s\n' "$word" >> "$FAKE_DIR/ct$id/settings" ;; esac
          done
          exit 0 ;;
        *) echo "unexpected CT command: $all" >&2; exit 3 ;;
      esac
    fi ;;
esac
PCT
chmod +x "$bin/pct"
cat > "$bin/pvesh" <<'EOF'
#!/usr/bin/env bash
echo "pvesh $*" >> "$FAKE_LOG"; [[ ! -e $FAKE_DIR/ct284 || -n ${FAKE_FREE_ID:-} ]]
EOF
cat > "$bin/pvesm" <<'EOF'
#!/usr/bin/env bash
echo "pvesm $*" >> "$FAKE_LOG"
case $1 in path) echo "$FAKE_DIR/template" ;; status) printf 'Name Type Status\nlocal-lvm lvmthin active\n' ;; esac
EOF
printf '#!/usr/bin/env bash\necho pve-manager/9\n' > "$bin/pveversion"
# The HOST's resolver gives other answers: model server names must not use it.
printf '#!/usr/bin/env bash\necho "getent $*" >> "$FAKE_LOG"\necho "198.51.100.99 STREAM $3"\n' > "$bin/getent"
# id: root unless FAKE_UID says otherwise, so these runs need no real root.
printf '#!/usr/bin/env bash\n[[ $1 == -u ]] && echo "${FAKE_UID:-0}"\n' > "$bin/id"
mkdir -p "$fake/net/lo"
# curl on the host: the router probe, which must carry the key in a header file.
cat > "$bin/curl" <<'EOF'
#!/usr/bin/env bash
echo "curl $*" >> "$FAKE_LOG"
hdr='' out='' url=''
while (( $# )); do
  if [[ $1 == -H && $2 == @* ]]; then hdr=$(cat "${2#@}"); shift 2
  elif [[ $1 == -o ]]; then out=$2; shift 2
  elif [[ $1 == http* ]]; then url=$1; shift
  else shift; fi
done
[[ -n ${FAKE_ROUTER_REJECTS:-} ]] && { printf 401; exit 0; }
if [[ $hdr == "Authorization: Bearer $FAKE_ROUTER_KEY" || -n ${FAKE_NO_ROUTER_KEY:-} ]]; then
  if [[ $url == */routing/inventory ]]; then
    servers=${FAKE_INVENTORY_SERVERS:-strata+http://${FAKE_MODEL_SERVER:-192.0.2.71}:8080}
    json=$(printf '"%s",' ${servers//,/ })
    printf '{"enabled":true,"servers":[%s],"models":[]}\n' "${json%,}" > "$out"
  fi
  printf 200
else printf 401; fi
EOF
chmod +x "$bin"/*
python_cmd=${PYTHON_FOR_TEST:-$(command -v python3)}
printf '#!/usr/bin/env bash\nset -o pipefail\n"%s" "$@" | tr -d "\\r"\n' "$python_cmd" > "$bin/python3"
chmod +x "$bin/python3"
touch "$fake/template"
lxc=$fake/lxc; mkdir -p "$lxc"
printf 'net0: name=eth0,bridge=vmbr0,ip=192.0.2.70/24,gw=192.0.2.1\n' > "$lxc/270.conf"
printf 'net0: name=eth0,bridge=vmbr0,ip=192.0.2.85/24,gw=192.0.2.1\n' > "$lxc/285.conf"

admin_token=owui-admin-token-0123456789
api_key=oc-api-key-0123456789abcdef
# The runs' staging directories, apart from any other run's on this machine.
stages=$tmp_root/stages; mkdir -p "$stages"
# real [VAR=value ...] [--flag]: a whole run; the admin token comes from the
# environment, as the OSR installer gives it (NO_TOKEN=1 leaves it out).
real() {
  split "$@"
  local -a token=("OPENWEBUI_ADMIN_TOKEN=$admin_token")
  [[ " ${vars[*]} " != *' NO_TOKEN=1 '* ]] || token=()
  env -i "PATH=$bin:$PATH" TMPDIR="$stages" PVE_ETC="$fake/pve" PVE_LXC_DIR="$lxc" SYS_NET_DIR="$fake/net" BRIDGE=lo FAKE_LOG="$log" FAKE_DIR="$fake" \
    FAKE_ROUTER_KEY="$router_key" FAKE_API_KEY="$api_key" "${token[@]}" "${common[@]}" "${vars[@]}" bash "$provision" "${flags[@]}" 2>&1
}
reset_fake() {
  rm -rf -- "${fake:?}/ct284" "$fake"/pushed-* "$fake"/fw-at-* "$fake/guest-env" "$fake/pve/firewall/284.fw" \
    "$fake/integrate-args" "$fake/integrate-admin-token" "$fake/router-stage-removed"
  : > "$log"
}
honcho_key=honcho-osr-key-0123456789
secrets_in_argv() { grep -E -- "$router_key|$honcho_key|ot-client-key-|sk-backend-secret|$admin_token|$api_key" "$log" || true; }
fwfile=$fake/pve/firewall/284.fw

reset_fake
out=$(real) || fail "full run: $out"
[[ $(cat "$fake/pushed-284-router-api-key") == "$router_key" ]] || fail 'the router key was not pushed to the CT'
[[ $(cat "$fake/pushed-284-backend-keys") == 'STRATA_API_KEY=sk-backend-secret' ]] || fail 'the backend key was not pushed to the CT'
[[ $(cat "$fake/pushed-284-targets") == 'strata-192-0-2-71-8080=strata+http://192.0.2.71:8080' ]] ||
  fail "the direct targets were not pushed: $(cat "$fake/pushed-284-targets" 2>&1)"
cmp -s "$fake/pushed-284-direct-dispatch.py" "$here/../hermes/direct-dispatch.py" || fail "the Hermes target's dispatcher was not pushed"
[[ -f $fake/pushed-284-pithagoras.service && -f $fake/pushed-284-pithagoras-direct.service ]] || fail 'units not pushed'
[[ -z $(secrets_in_argv) ]] || fail "a secret appeared in a command line: $(secrets_in_argv)"
guest_env=$(< "$fake/guest-env")
for want in ROUTER_URL=http://192.0.2.80:8000 PITHAGORAS_PORT=4100 KINDI_READ_TIMEOUT_SECONDS=5400 \
            PITHAGORAS_MODEL=auto PITHAGORAS_CONTEXT_LENGTH=auto PITHAGORAS_VERSION=0.3.0 HONCHO_URL= OPEN_TERMINAL_URL=; do
  [[ " $guest_env " == *" $want "* ]] || fail "guest installer not given $want: $guest_env"
done
grep -qx 'IN ACCEPT -source 192.0.2.0/24 -p tcp -dport 4100 -log nolog # open-smart-router pithagoras-web' "$fwfile" || fail "firewall: $(cat "$fwfile")"
grep -qx 'OUT ACCEPT -dest 192.0.2.80/32 -p tcp -dport 8000 -log nolog # open-smart-router pithagoras-router' "$fwfile" || fail 'router egress rule'
grep -qx 'OUT ACCEPT -dest 192.0.2.71/32 -p tcp -dport 8080 -log nolog # open-smart-router pithagoras-model' "$fwfile" || fail 'model egress rule'
grep -q 'pct create 284' "$log" || fail 'no CT created'
grep -qx 'pct-create-umask 0022' "$log" || fail 'pct create inherited a restrictive umask'
grep -q 'pct create 284.*--features nesting=1' "$log" || fail 'the Pithagoras CT was created without nesting'
grep -q 'registry.npmjs.org.*github.com' "$log" || fail 'the readiness check does not wait for the npm registry and GitHub'
[[ $out == *'Web UI: http://192.0.2.84:4100/'* && $out == *'cat /etc/pithagoras-target/password'* ]] || fail "summary: $out"
pass 'a full run pushes the keys as files, the shared dispatcher and units; admits the CT network to the web UI; no secret is in argv'

# The chat endpoint: pushed, admitted from the router only, registered in Open
# WebUI with the key the CT made; the admin token and the key travel as files.
[[ -f $fake/pushed-284-pithagoras-api.service ]] && cmp -s "$fake/pushed-284-openai-proxy.py" "$here/openai-proxy.py" ||
  fail 'the chat endpoint was not pushed'
for want in PITHAGORAS_API=true PITHAGORAS_API_PORT=4101 PITHAGORAS_API_PERMISSIONS=reject; do
  [[ " $guest_env " == *" $want "* ]] || fail "guest installer not given $want: $guest_env"
done
grep -qx 'IN ACCEPT -source 192.0.2.80/32 -p tcp -dport 4101 -log nolog # open-smart-router pithagoras-api' "$fwfile" ||
  fail "chat endpoint rule: $(cat "$fwfile")"
grep -qx 'IN ACCEPT -source 192.0.2.80/32 -p tcp -dport 4101 -log nolog # open-smart-router pithagoras-api' "$fake/fw-at-guest" ||
  fail 'the router was not admitted to the chat endpoint before the guest step'
args=$(< "$fake/integrate-args")
[[ $args == *'--webui-url http://127.0.0.1:8080 --endpoint-url http://192.0.2.84:4101/v1 --model-name pithagoras --task-model small'* &&
   $args == *'--admin-token-file /root/pithagoras-integration.Ab12Cd/admin-token --endpoint-key-file /root/pithagoras-integration.Ab12Cd/pithagoras-api-key'* ]] ||
  fail "integrate-webui arguments: $args"
[[ $(< "$fake/integrate-admin-token") == "$admin_token" ]] || fail 'the admin token did not reach the router as a file'
grep -q "pct push 280 .*/pithagoras-api-key /root/pithagoras-integration.Ab12Cd/pithagoras-api-key --perms 0600" "$log" &&
  grep -q 'pct push 280 .*integrate-webui.py /root/pithagoras-integration.Ab12Cd/integrate-webui.py --perms 0600' "$log" ||
  fail 'the key or the integration script was not pushed to the router'
grep -q 'pct exec 280 -- python3 -c ' "$log" || fail 'Open WebUI was not verified'
[[ -e $fake/router-stage-removed ]] || fail 'the router staging directory (admin token, key) was not removed'
(( $(grep -n 'pct exec 280 -- python3 -c ' "$log" | head -n1 | cut -d: -f1) < $(grep -n 'pct create 284' "$log" | cut -d: -f1) )) ||
  fail 'Open WebUI was not checked before the CT was created'
[[ -z $(secrets_in_argv) ]] || fail "a secret appeared in a command line: $(secrets_in_argv)"
[[ $out == *'choose "pithagoras" in the model list'* && $out == *'guard questions: reject'* ]] || fail "Open WebUI summary: $out"
pass 'the chat endpoint: pushed, admitted from the router only, registered in Open WebUI; the admin token and key travel as files and are removed'

out=$(real --reconfigure PITHAGORAS_ACCESS_CIDR=10.20.30.40/16) || fail "new access range: $out"
grep -qx 'IN ACCEPT -source 10.20.0.0/16 -p tcp -dport 4100 -log nolog # open-smart-router pithagoras-web' "$fwfile" || fail 'the new access range'
out=$(real --reconfigure PITHAGORAS_MAX_TOKENS=4096) || fail "plain reconfigure: $out"
[[ $(grep -c 'pithagoras-web$' "$fwfile") == 1 ]] && grep -q -- '-source 10.20.0.0/16 ' "$fwfile" || fail 'a reconfigure did not keep the access range from the firewall'
[[ $(< "$fake/guest-env") == *PITHAGORAS_MAX_TOKENS=4096* && $(< "$fake/guest-env") == *PITHAGORAS_EXTENSIONS=terminal,files* ]] ||
  fail 'the recorded settings were not the defaults of the reconfigure'
pass 'reconfigure takes a new access range and keeps it from the firewall afterwards'

reset_fake
out=$(real NO_TOKEN=1) && fail 'an unattended run without an admin token was accepted'
[[ $out == *'Set OPENWEBUI_ADMIN_TOKEN'* ]] || fail "missing token message: $out"
grep -q 'pct create' "$log" && fail 'a CT was created without the admin token'
reset_fake
out=$(real FAKE_NO_WEBUI=1) && fail 'a router without Open WebUI was accepted'
[[ $out == *'Open WebUI (open-webui.service) is not active'*'OPENWEBUI=false'* ]] || fail "no Open WebUI message: $out"
grep -q 'pct create' "$log" && fail 'a CT was created although Open WebUI is not running'
reset_fake
out=$(real NO_TOKEN=1 OPENWEBUI=false) || fail "without Open WebUI: $out"
[[ ! -e $fake/integrate-args && $(< "$fake/guest-env") == *PITHAGORAS_API=false* ]] || fail 'OPENWEBUI=false still registered or ran the chat endpoint'
grep -q 'pithagoras-api$' "$fwfile" && fail 'OPENWEBUI=false opened the chat endpoint port'
out=$(real --reconfigure NO_TOKEN=1) || fail "reconfigure keeps Open WebUI off: $out"
[[ ! -e $fake/integrate-args && $(< "$fake/guest-env") == *PITHAGORAS_API=false* ]] || fail 'a reconfigure turned the recorded choice around'
# A CT made before the chat endpoint existed records no PITHAGORAS_API: an
# unattended reconfigure (tools/upgrade-all.sh) leaves it off, needing no token.
sed -i '/^PITHAGORAS_API/d' "$fake/ct284/settings"
out=$(real --reconfigure NO_TOKEN=1) || fail "reconfigure of an older CT: $out"
[[ $(< "$fake/guest-env") == *PITHAGORAS_API=false* && ! -e $fake/integrate-args ]] || fail 'an older CT got the chat endpoint unasked'
out=$(real --integrate-only) && fail '--integrate-only on a CT with the chat endpoint off was accepted'
[[ $out == *"chat endpoint off; use --reconfigure"* ]] || fail "integrate refusal: $out"
out=$(real --reconfigure OPENWEBUI=true PITHAGORAS_API_PORT=4300 TASK_MODEL=) || fail "turning Open WebUI on: $out"
[[ $(< "$fake/integrate-args") == *'--endpoint-url http://192.0.2.84:4300/v1 --model-name pithagoras --task-model  --admin-token-file'* ]] ||
  fail "registration after turning it on: $(< "$fake/integrate-args")"
grep -q -- '-dport 4300 -log nolog # open-smart-router pithagoras-api' "$fwfile" || fail 'the chat endpoint port was not opened'
grep -q -- '-dport 4300 -log nolog # open-smart-router pithagoras-api' "$fake/fw-at-guest" ||
  fail 'a reconfigure did not admit the router to the new chat endpoint port before the guest step'
rm -f "$fake/integrate-args"; : > "$log"
out=$(real --reconfigure NO_TOKEN=1) && fail 'a reconfigure that registers again ran without a token'
[[ $out == *'Set OPENWEBUI_ADMIN_TOKEN'* ]] || fail "reconfigure token message: $out"
grep -q 'install-target.sh' "$log" && fail 'the guest ran although the token was missing'
out=$(real --reconfigure) || fail "reconfigure with Open WebUI recorded: $out"
[[ $(< "$fake/guest-env") == *PITHAGORAS_API=true*PITHAGORAS_API_PORT=4300* && $(< "$fake/integrate-args") == *':4300/v1'* ]] ||
  fail 'a reconfigure did not keep the chat endpoint (recorded port) and register it again'
rm -f "$fake/integrate-args" "$fake/guest-env"; : > "$log"
out=$(real --integrate-only) || fail "integrate only: $out"
[[ $(< "$fake/integrate-args") == *'--endpoint-url http://192.0.2.84:4300/v1'* ]] || fail 'integrate-only did not register the recorded port'
[[ ! -e $fake/guest-env ]] && ! grep -q -e 'install-target.sh' -e 'pct create' -e 'pct push 284' "$log" || fail '--integrate-only changed the CT'
[[ -z $(secrets_in_argv) ]] || fail "a secret appeared in a command line: $(secrets_in_argv)"
out=$(real --integrate-only FAKE_INTEGRATE_RC=1) && fail 'a failed registration was reported as done'
[[ -e $fake/router-stage-removed ]] || fail 'a failed registration left the router staging directory'
pass 'Open WebUI: token and service checked before anything is made; OPENWEBUI=false and older CTs need neither; reconfigure keeps the choice and registers again; --integrate-only only registers'

reset_fake
out=$(real FAKE_ROUTER_REJECTS=1) && fail 'a rejected router key was accepted'
[[ $out == *'rejected the key'* ]] || fail "rejected key message: $out"
grep -q 'pct create' "$log" && fail 'a CT was created although the router rejected the key'
reset_fake
out=$(real FAKE_NO_ROUTER_KEY=1) || fail "router without a key: $out"
[[ $out == *'has no ROUTER_API_KEY'* ]] || fail 'a router without a key is not reported'
[[ ! -e $fake/pushed-284-router-api-key ]] || fail 'an empty key file was pushed'
pass 'a router that rejects its own key stops before pct create; a router without a key is reported'

reset_fake
out=$(real FAKE_GUEST_RC=1) && fail 'a failed guest install was accepted'
[[ $out == *'re-run with --reconfigure'* ]] || fail "failure hint: $out"
[[ ! -e $fake/ct284/installed ]] || fail 'the failed guest install wrote completed settings'
: > "$log"; rm -f "$fake"/pushed-*
out=$(real --reconfigure PITHAGORAS_ACCESS_CIDR=192.0.2.0/24) || fail "resume: $out"
grep -q 'pct create' "$log" && fail '--reconfigure created a CT'
[[ -e $fake/ct284/installed && $out == *'resuming its partial installation'* ]] || fail "partial install not resumed: $out"
grep -qF 'pct set 284 --tags ai\;ai-tools\;osr-target\;pithagoras' "$log" || fail 'a reconfigure did not make sure of the tags'
pass 'a failed guest install leaves an incomplete CT; --reconfigure resumes it'

: > "$log"
out=$(real --reconfigure FAKE_MODEL_SERVER=192.0.2.72) || fail "changed model server: $out"
grep -qx 'OUT ACCEPT -dest 192.0.2.72/32 -p tcp -dport 8080 -log nolog # open-smart-router pithagoras-model' "$fwfile" || fail 'new model server not admitted'
grep -q '192.0.2.71/32.*pithagoras-model' "$fwfile" && fail 'old model server still admitted'
pass '--reconfigure follows the inventory'

# Honcho: given once, kept by a plain --reconfigure, turned off with HONCHO_URL=.
honcho_rule='OUT ACCEPT -dest 192.0.2.85/32 -p tcp -dport 3000 -log nolog # open-smart-router pithagoras-model'
: > "$log"; rm -f "$fake"/pushed-*
out=$(real --reconfigure HONCHO_URL=http://192.0.2.85:8000 FAKE_HONCHO_KEY=$honcho_key) || fail "Honcho on: $out"
grep -q 'pct exec 285 -- /usr/local/sbin/honcho-clients issue pithagoras-284 --workspace pithagoras-284' "$log" ||
  fail 'the key must be this CT'"'"'s own gateway key (Honcho CT found by its address), pinned to its own workspace'
[[ $(cat "$fake/pushed-284-honcho-api-key") == "$honcho_key" ]] || fail 'the Honcho key was not pushed as a file'
grep -qxF "$honcho_rule" "$fwfile" || fail "Honcho egress rule: $(cat "$fwfile")"
[[ $(< "$fake/guest-env") == *HONCHO_URL=http://192.0.2.85:8000* ]] || fail 'the guest did not get HONCHO_URL'
: > "$log"; rm -f "$fake"/pushed-*
out=$(real --reconfigure FAKE_HONCHO_KEY=honcho-rotated-key-0123456789) || fail "plain reconfigure: $out"
[[ $out == *'Keeping Honcho memory at http://192.0.2.85:8000'* ]] || fail "no keep notice: $out"
grep -q 'honcho-clients has pithagoras-284 [0-9a-f]* --workspace pithagoras-284' "$log" || fail 'the kept key was not checked with the Honcho CT'
grep -q 'honcho-clients issue' "$log" && fail 'a key Honcho accepts was replaced'
grep -qxF "$honcho_rule" "$fwfile" || fail 'a plain reconfigure dropped the Honcho egress rule'
[[ ! -e $fake/pushed-284-honcho-api-key ]] || fail 'the Honcho key already in the CT should be reused'
: > "$log"
out=$(real --reconfigure HONCHO_URL=) || fail "Honcho off: $out"
grep -q 'pct exec 285 -- /usr/local/sbin/honcho-clients revoke pithagoras-284 --missing-ok' "$log" || fail 'HONCHO_URL= did not revoke the key'
grep -q '192.0.2.85/32' "$fwfile" && fail 'HONCHO_URL= kept the Honcho egress rule'
[[ " $(< "$fake/guest-env") " == *' HONCHO_URL= '* ]] || fail 'the guest was not told to turn Honcho off'
: > "$log"
out=$(real --reconfigure) || fail "reconfigure after Honcho off: $out"
[[ $out != *'Keeping Honcho memory'* ]] || fail 'Honcho came back after it was turned off'
[[ -z $(secrets_in_argv) ]] || fail "a secret appeared in a command line: $(secrets_in_argv)"
pass 'Honcho: its own gateway key and workspace, as a file, and an egress rule; kept by a plain --reconfigure; HONCHO_URL= revokes it'

# Open Terminal: a client key issued by the terminal CT, admitted in its
# firewall, an egress rule here; kept by a plain --reconfigure; OPEN_TERMINAL_URL= revokes it.
printf '[OPTIONS]\nenable: 1\npolicy_in: DROP\n\n[RULES]\nIN ACCEPT -source 192.0.2.80/32 -p tcp -dport 8000 -log nolog\n' > "$fake/pve/firewall/270.fw"
ot_rule='IN ACCEPT -source 192.0.2.84/32 -p tcp -dport 8000 -log nolog # osr-open-terminal-client pithagoras-284'
ot_egress='OUT ACCEPT -dest 192.0.2.70/32 -p tcp -dport 8000 -log nolog # open-smart-router pithagoras-model'
: > "$log"; rm -f "$fake"/pushed-*
out=$(real --reconfigure OPEN_TERMINAL_URL=http://192.0.2.70:8000) || fail "Open Terminal on: $out"
grep -q 'pct exec 270 -- /usr/local/sbin/open-terminal-clients issue pithagoras-284 --default-user default' "$log" ||
  fail 'the terminal CT (found by its address) did not issue a key'
[[ $(cat "$fake/pushed-284-open-terminal-key") == ot-client-key-1-0123456789 ]] || fail 'the key was not pushed as a file'
grep -qxF "$ot_rule" "$fake/pve/firewall/270.fw" || fail "terminal firewall: $(cat "$fake/pve/firewall/270.fw")"
grep -qxF "$ot_egress" "$fwfile" || fail "Open Terminal egress rule: $(cat "$fwfile")"
: > "$log"; rm -f "$fake"/pushed-*
out=$(real --reconfigure) || fail "plain reconfigure with Open Terminal: $out"
[[ $out == *'Keeping the Open Terminal workspace at http://192.0.2.70:8000'* ]] || fail "no keep notice: $out"
grep -q ' issue ' "$log" && fail 'a plain reconfigure rotated a working key'
: > "$log"
out=$(real --reconfigure OPEN_TERMINAL_URL=) || fail "Open Terminal off: $out"
grep -q 'pct exec 270 -- /usr/local/sbin/open-terminal-clients revoke pithagoras-284 --missing-ok' "$log" || fail 'the key was not revoked'
grep -q 'pithagoras-284' "$fake/pve/firewall/270.fw" && fail 'the terminal firewall still admits the CT'
grep -q '192.0.2.70/32' "$fwfile" && fail 'OPEN_TERMINAL_URL= kept the egress rule'
[[ -z $(secrets_in_argv) ]] || fail "a secret appeared in a command line: $(secrets_in_argv)"
pass 'Open Terminal: key issued by the terminal CT and kept while valid, both firewalls; OPEN_TERMINAL_URL= revokes it'

: > "$log"
out=$(real --reconfigure ROUTER_IP=192.0.2.90 PITHAGORAS_PORT=4150) || fail "router move: $out"
grep -q 'OUT ACCEPT -dest 192.0.2.80/32 -p tcp -dport 8000' "$fake/fw-at-guest" &&
  grep -q 'OUT ACCEPT -dest 192.0.2.90/32 -p tcp -dport 8000' "$fake/fw-at-guest" ||
  fail "the guest step did not reach the old and the new router: $(cat "$fake/fw-at-guest")"
grep -q '192.0.2.80' "$fwfile" && fail "the old router address is still admitted: $(cat "$fwfile")"
grep -q -- '-dport 4150 -log nolog # open-smart-router pithagoras-web' "$fwfile" || fail 'new web rule'
grep -q 'dport 4100' "$fwfile" && fail 'the old port is still open'
grep -qx 'OUT ACCEPT -p tcp -dport 443 -log nolog' "$fwfile" || fail 'the other egress rules were lost'
: > "$log"
out=$(real --reconfigure ROUTER_IP=192.0.2.90 PITHAGORAS_PORT=4200 FAKE_GUEST_RC=1) && fail 'a failed guest step was accepted'
grep -q 'dport 4150 ' "$fwfile" && grep -q 'dport 4200 ' "$fwfile" || fail "a failed reconfigure closed the working port: $(cat "$fwfile")"
cp "$fwfile" "$fwfile.clean"
: > "$log"
out=$(real --reconfigure ROUTER_IP=192.0.2.90 PITHAGORAS_PORT=4150 FAKE_FW_EDIT=1) && fail 'a firewall edited during the run was accepted'
[[ $out == *'changed meanwhile'* ]] || fail "edited firewall message: $out"
cp "$fwfile.clean" "$fwfile"
: > "$log"; touch "$fake/swap-edit"
out=$(real --reconfigure ROUTER_IP=192.0.2.90 PITHAGORAS_PORT=4150 OSR_FW_SWAP_TEST_EDIT_FILE="$fake/swap-edit") &&
  fail 'an edit racing the first firewall update was overwritten'
[[ $out == *'Nothing was changed'* ]] || fail "racing first update message: $out"
grep -q 'install-target.sh' "$log" && fail 'the guest ran after the first firewall update was refused'
grep -q '# edited meanwhile' "$fwfile" || fail 'the racing edit was lost'
cp "$fwfile.clean" "$fwfile"; rm -f -- "$fake/swap-edit"
pass 'firewall updates follow a router move and port change, keep the old rules after a failed guest step, and never overwrite a racing edit'
rm -f -- "$fwfile"
: > "$log"
out=$(real --reconfigure ROUTER_IP=192.0.2.90 PITHAGORAS_PORT=4150 PITHAGORAS_ACCESS_CIDR=192.0.2.0/24) || fail "missing firewall file: $out"
[[ $out == *'does not exist'* ]] || fail "missing firewall warning: $out"
[[ ! -e $fwfile ]] || fail 'a firewall file was created for a CT that had none'
pass 'a missing firewall file stays missing, with a warning'

# Model servers by host name, and URLs without a port.
reset_fake
servers=strata+http://models.lan:8080,http://plain.lan,maya+https://secure.lan,http://192.0.2.75,http://nowhere.lan:11434
dns='FAKE_CT_DNS=models.lan=192.0.2.73,192.0.2.74;plain.lan=192.0.2.76;secure.lan=192.0.2.77'
out=$(real FAKE_INVENTORY_SERVERS=$servers "$dns") || fail "model servers by name: $out"
for want in 192.0.2.73/32:8080 192.0.2.74/32:8080 192.0.2.76/32:80 192.0.2.77/32:443 192.0.2.75/32:80; do
  rule="OUT ACCEPT -dest ${want%:*} -p tcp -dport ${want##*:} -log nolog # open-smart-router pithagoras-model"
  grep -qxF "$rule" "$fwfile" || fail "missing $rule: $(cat "$fwfile")"
  grep -qxF "$rule" "$fake/fw-at-guest" || fail "not admitted before the guest step: $rule"
done
grep -q '198.51.100.99' "$fwfile" && fail 'a model server was resolved on the Proxmox host'
[[ $out == *'cannot resolve model server nowhere.lan'* ]] || fail "unresolvable name not reported: $out"
pass 'model server names are resolved inside the CT (every address) and ports default to 80/443'

reset_fake
mkdir -p "$fake/ct284"
printf 'description: unrelated CT\n' > "$fake/ct284/description"
printf '[RULES]\nIN ACCEPT -source 192.0.2.0/24 -p tcp -dport 4100 -log nolog # open-smart-router pithagoras-web\n' > "$fwfile"
out=$(real --reconfigure) && fail 'an unrelated CT without Pithagoras settings was accepted'
[[ $out == *'no completed Pithagoras installation'* ]] || fail "unrelated CT message: $out"
grep -q 'pct push' "$log" && fail 'an unrelated CT was modified'
pass "partial recovery requires this target's CT description and firewall file"

reset_fake
out=$(real FAKE_UID=1000) && fail 'a run without root was accepted'
[[ $out == *'Run as root'* ]] || fail "no-root message: $out"
grep -q '^pct ' "$log" && fail 'a run without root reached Proxmox'
reset_fake
rmdir "$fake/net/lo"
out=$(real) && fail 'a missing bridge was accepted'
[[ $out == *'Bridge does not exist: lo'* ]] || fail "missing bridge message: $out"
mkdir -p "$fake/net/lo"; reset_fake
pass 'a run without root, or without its bridge, is refused before anything is created'

# Every OSR service on the host is found by its tag and connected, without a
# question. The connectors and hcom's provisioner are stand-ins that log their
# arguments; they have tests of their own.
suite=$tmp_root/suite; mkdir -p "$suite/tools" "$suite/targets"
for dir in pithagoras honcho open-terminal hermes hcom rag-mcp memora mem0 agentic-memora; do
  cp -R "$here/../$dir" "$suite/targets/$dir"
done
cp "$here"/../*.* "$suite/targets/"
cp "$here"/../../tools/* "$suite/tools/" 2>/dev/null || true
for dir in rag-mcp memora mem0 agentic-memora; do
  printf '#!/usr/bin/env bash\necho "connect %s $*" >> "$FAKE_LOG"\n[[ ${FAKE_CONNECT_FAILS:-} != %s ]]\n' "$dir" "$dir" > "$suite/targets/$dir/connect-agent.sh"
done
printf '#!/usr/bin/env bash\necho "hcom CT_ID=$CT_ID MQTT_CT_ID=$MQTT_CT_ID HCOM_TARGET=$HCOM_TARGET" >> "$FAKE_LOG"\n' > "$suite/targets/hcom/provision-lxc.sh"
printf '#!/usr/bin/env bash\necho "sleep $*" >> "$FAKE_LOG"\n' > "$bin/sleep"; chmod +x "$bin/sleep"
provision_real=$provision; provision=$suite/targets/pithagoras/provision-lxc.sh
services='270:open-terminal:70 285:honcho:85 286:mqtt:86 291:rag-mcp:91 292:memora:92 293:mem0:93 294:agentic-memora:94'
family() {  # family: a host with the router and one CT of each service
  local entry id tag ip
  lxc=$(mktemp -d "$tmp_root/lxc.XXXXXX")
  printf 'net0: name=eth0,bridge=vmbr0,ip=192.0.2.80/24,gw=192.0.2.1\ntags: osr-router\n' > "$lxc/280.conf"
  for entry in $services; do
    IFS=: read -r id tag ip <<< "$entry"
    mkdir -p "$fake/ct$id"
    printf 'net0: name=eth0,bridge=vmbr0,ip=192.0.2.%s/24,gw=192.0.2.1\ntags: osr-target;%s\n' "$ip" "$tag" > "$lxc/$id.conf"
  done
  printf '[RULES]\nIN ACCEPT -source 192.0.2.80/32 -p tcp -dport 8000 -log nolog\n' | tee "$fake/pve/firewall/270.fw" > "$fake/pve/firewall/285.fw"
  printf '[RULES]\nIN ACCEPT -source 192.0.2.0/24 -p tcp -dport 1883 -log nolog # osr-hcom-mqtt\n' > "$fake/pve/firewall/286.fw"
}
honcho_admits() { [[ $(grep -c -- "-source 192.0.2.84/32 -p tcp -dport \(8000\|3000\) " "$fake/pve/firewall/285.fw") == "$1" ]]; }

reset_fake; family
out=$(real ROUTER_CT_ID= FAKE_HONCHO_KEY=$honcho_key) || fail "auto-detect: $out"
[[ $out == *'Found the router: CT 280.'* ]] || fail "the router was not found: $out"
guest_env=" $(< "$fake/guest-env") "
[[ $guest_env == *' HONCHO_URL=http://192.0.2.85:8000 '* && $guest_env == *' OPEN_TERMINAL_URL=http://192.0.2.70:8000 '* ]] ||
  fail "Honcho or Open Terminal not connected: $guest_env"
honcho_admits 2 || fail "the Honcho firewall: $(cat "$fake/pve/firewall/285.fw")"
grep -q -- '-source 192.0.2.80/32 ' "$fake/pve/firewall/285.fw" || fail 'another rule of the Honcho firewall was lost'
grep -qx 'sleep 12' "$log" || fail 'the run did not wait for the new firewall rules'
for want in 'connect rag-mcp 291' 'connect memora 292' 'connect mem0 293' 'connect agentic-memora 294'; do
  grep -qx "$want pithagoras 284" "$log" || fail "missing: $want"
done
grep -qx 'hcom CT_ID=284 MQTT_CT_ID=286 HCOM_TARGET=pithagoras' "$log" || fail 'hcom was not installed'
[[ $out == *'rerun with its setting as none: HONCHO_URL=none OPEN_TERMINAL_URL=none RAG_CT_ID=none MEMORA_CT_ID=none MEM0_CT_ID=none AGENTIC_MEMORA_CT_ID=none MQTT_CT_ID=none'* ]] ||
  fail "the plan does not name what was found: $out"
[[ -z $(secrets_in_argv) ]] || fail "a secret appeared in a command line: $(secrets_in_argv)"
pass 'the router, Honcho, Open Terminal, RAG, the memory targets and hcom are found by their tags and connected; Honcho admits the new CT'

# "none" is remembered; an unattended reconfigure adds nothing on its own.
reset_fake; family
out=$(real HONCHO_URL=none RAG_CT_ID=none MQTT_CT_ID=none) || fail "opt-outs: $out"
[[ $(< "$fake/ct284/services-off") == 'honcho rag-mcp mqtt' ]] || fail "opt-outs recorded: $(cat "$fake/ct284/services-off" 2>&1)"
honcho_admits 0 && ! grep -qE 'connect rag-mcp|^hcom ' "$log" || fail 'a service set to none was connected'
grep -q 'connect memora 292' "$log" || fail 'the other services were not connected'
: > "$log"
out=$(real --reconfigure PITHAGORAS_AUTO_CONNECT=true) || fail "reconfigure after opt-outs: $out"
honcho_admits 0 && ! grep -qE 'connect rag-mcp|^hcom ' "$log" || fail 'a service turned off came back'
out=$(real --reconfigure HONCHO_URL=http://192.0.2.85:8000 FAKE_HONCHO_KEY=$honcho_key) || fail "Honcho back on: $out"
[[ $(< "$fake/ct284/services-off") == 'rag-mcp mqtt' ]] && honcho_admits 2 || fail 'naming a service does not turn it on again'
out=$(real --reconfigure HONCHO_URL=) || fail "Honcho off: $out"
honcho_admits 0 || fail 'the Honcho firewall still admits the CT after HONCHO_URL='
reset_fake; family
out=$(real PITHAGORAS_AUTO_CONNECT=false) || fail "auto-connect off: $out"
grep -qE '^connect |^hcom ' "$log" && fail 'PITHAGORAS_AUTO_CONNECT=false connected something'
: > "$log"
out=$(real --reconfigure) || fail "unattended reconfigure: $out"
grep -qE '^connect |^hcom ' "$log" && fail 'an unattended reconfigure (an upgrade) connected something new'
out=$(real --reconfigure PITHAGORAS_AUTO_CONNECT=true FAKE_HONCHO_KEY=$honcho_key) || fail "asked-for detection: $out"
grep -q 'connect rag-mcp 291' "$log" && grep -q '^hcom ' "$log" && honcho_admits 2 || fail 'PITHAGORAS_AUTO_CONNECT=true connected nothing on a reconfigure'
pass '"none" is remembered and can be undone; an unattended reconfigure keeps what is there unless PITHAGORAS_AUTO_CONNECT=true'

# What cannot be used is named and skipped; a found service that fails to
# connect does not fail the install, one that was asked for does.
reset_fake; family
rmdir "$fake/ct291"; touch "$fake/stopped-291"
cp "$lxc/292.conf" "$lxc/295.conf"
printf '[RULES]\nIN ACCEPT -source 198.51.100.0/24 -p tcp -dport 1883 -log nolog # osr-hcom-mqtt\n' > "$fake/pve/firewall/286.fw"
out=$(real FAKE_CONNECT_FAILS=mem0 FAKE_HONCHO_KEY=$honcho_key) || fail "unusable services failed the install: $out"
[[ $out == *'RAG CT 291 is stopped or not completely installed'* ]] || fail "stopped RAG CT: $out"
[[ $out == *'Several CTs are tagged memora (292 295)'*'MEMORA_CT_ID'* ]] || fail "two Memora CTs: $out"
[[ $out == *'does not admit 192.0.2.84'*'could not be connected (reasons above): Mem0, hcom.'* ]] || fail "failed connections: $out"
grep -qE 'connect (rag-mcp|memora) |^hcom ' "$log" && fail 'an unusable service was connected'
[[ $out == *'Web UI: http://192.0.2.84:4100/'* ]] || fail "no summary: $out"
out=$(real --reconfigure MEM0_CT_ID=293 FAKE_CONNECT_FAILS=mem0) && fail 'a failure to connect a named service was ignored'
[[ $out == *'Mem0 is not connected'* ]] || fail "named service: $out"
reset_fake; family
out=$(real PITHAGORAS_AUTO_CONNECT=maybe) && fail 'an invalid PITHAGORAS_AUTO_CONNECT was accepted'
grep -q 'pct create' "$log" && fail 'a CT was created with an invalid PITHAGORAS_AUTO_CONNECT'
pass 'stopped, ambiguous or unreachable services are named and skipped; only a service named by the user can fail the install'

# The same with the router and every service on other nodes: the CTs are found in
# /etc/pve/nodes and reached over SSH (a stand-in that runs the command here).
cat > "$bin/ssh" <<'SSH'
#!/usr/bin/env bash
node=''
for arg in "$@"; do case $arg in root@*) node=${arg#root@} ;; -fN|-O) exit 0 ;; esac; done
echo "ssh $node ${!#}" >> "$FAKE_LOG"
[[ $node != "${FAKE_DOWN_NODE:-}" ]] || exit 255
exec bash -c "${!#}"
SSH
chmod +x "$bin/ssh"
remote() { real PVE_LXC_DIR= OSR_LOCAL_NODE=pve1 OSR_REMOTE_PCT="$bin/pct" FAKE_HONCHO_KEY=$honcho_key "$@"; }
reset_fake; family
mkdir -p "$fake/pve/nodes/pve1/lxc" "$fake/pve/nodes/pve2/lxc" "$fake/pve/nodes/pve3/lxc"
cp "$lxc"/*.conf "$fake/pve/nodes/pve2/lxc/"
mv "$fake/pve/nodes/pve2/lxc/286.conf" "$fake/pve/nodes/pve3/lxc/"
out=$(remote ROUTER_CT_ID=) || fail "services on other nodes: $out"
[[ $out == *'Found the router: CT 280.'* && $out != *'on another node'* && $out != *'not connected'* ]] || fail "other nodes: $out"
guest_env=" $(< "$fake/guest-env") "
[[ $guest_env == *' HONCHO_URL=http://192.0.2.85:8000 '* && $guest_env == *' OPEN_TERMINAL_URL=http://192.0.2.70:8000 '* ]] ||
  fail "Honcho or Open Terminal on another node not connected: $guest_env"
honcho_admits 2 || fail 'the Honcho CT on another node does not admit the new CT'
grep -q -- 'osr-open-terminal-client pithagoras-284$' "$fake/pve/firewall/270.fw" || fail 'the terminal CT on another node does not admit the new CT'
[[ $(cat "$fake/pushed-284-honcho-api-key") == "$honcho_key" ]] || fail 'the key issued on another node did not reach the CT'
[[ $(cat "$fake/pushed-284-router-api-key") == "$router_key" ]] || fail 'the key of the router on another node did not reach the CT'
[[ $(< "$fake/integrate-admin-token") == "$admin_token" ]] || fail 'the admin token did not reach the router on another node'
grep -q '^ssh pve2 .*exec 285 .*honcho-clients issue pithagoras-284' "$log" || fail "Honcho was not reached through its node: $(grep '^ssh' "$log")"
grep -q '^ssh .* \(create\|start\) 284' "$log" && fail 'the new CT was created on another node'
grep -q '^ssh .*exec 284 ' "$log" && fail 'the CT on this node was reached over SSH'
for want in 'connect rag-mcp 291 pithagoras 284' 'connect agentic-memora 294 pithagoras 284' 'hcom CT_ID=284 MQTT_CT_ID=286 HCOM_TARGET=pithagoras'; do
  grep -qx "$want" "$log" || fail "missing: $want"
done
[[ -z $(secrets_in_argv) ]] || fail "a secret appeared in a command line: $(secrets_in_argv)"
# A Pithagoras CT on another node is reconfigured from here, and disconnected.
cp "$lxc/280.conf" "$fake/pve/nodes/pve3/lxc/284.conf"
sed -i 's/192.0.2.80/192.0.2.84/; s/osr-router/osr-target;pithagoras/' "$fake/pve/nodes/pve3/lxc/284.conf"
: > "$log"
out=$(remote --reconfigure HONCHO_URL=) || fail "a Pithagoras CT on another node: $out"
grep -q '^ssh pve3 .*exec 284 .*install-target.sh' "$log" || fail 'the CT was not reconfigured on its node'
grep -q '^ssh pve2 .*honcho-clients revoke pithagoras-284' "$log" && honcho_admits 0 || fail 'Honcho on another node was not disconnected'
# A node that does not answer costs only its services.
printf 'net0: name=eth0,ip=192.0.2.99/24\n' > "$fake/pve/nodes/pve1/lxc/199.conf"
unlink "$fake/pve/nodes/pve3/lxc/284.conf"
reset_fake
out=$(remote FAKE_DOWN_NODE=pve3) || fail "a node that is down: $out"
[[ $out == *'MQTT broker CT 286 cannot be reached: its node is offline or refuses SSH'* ]] || fail "unreachable node: $out"
grep -q '^hcom ' "$log" && fail 'hcom was installed through an unreachable broker'
grep -q 'connect memora 292' "$log" || fail 'a node that is down stopped the other services'
provision=$provision_real
pass 'the router, the services and an existing Pithagoras CT are reached on any node of the cluster; a node that is down costs only its services'

[[ -z $(find "$stages" -mindepth 1 -maxdepth 1) ]] ||
  fail 'a run left its host staging directory (it can hold the router key) behind'
pass 'every run, failed or not, removes its host staging directory'

# Guided prompts: the Pithagoras container, then its settings. The router, Honcho
# and Open Terminal are found by their tags and not asked for.
glxc=$(mktemp -d)
printf 'net0: name=eth0,bridge=vmbr0,gw=192.0.2.1,ip=192.0.2.80/24\ntags: osr-router\n' > "$glxc/280.conf"
printf 'net0: name=eth0,bridge=vmbr0,gw=192.0.2.1,ip=192.0.2.85/24\ntags: osr-target;honcho\n' > "$glxc/285.conf"
printf 'net0: name=eth0,bridge=vmbr0,gw=192.0.2.1,ip=192.0.2.70/24\ntags: osr-target;open-terminal\n' > "$glxc/270.conf"
answers=$'282\nlocal:vztmpl/debian-13-standard_13.1-1_amd64.tar.zst\nlocal-lvm\n192.0.2.82/24\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n'
out=$(env -i "PATH=$PATH" PVE_INTERACTIVE=true PVE_LXC_DIR="$glxc" bash "$provision" --dry-run 2>&1 <<< "$answers") ||
  fail "guided create: $out"
order=$(sed '/== Pithagoras: /q' <<< "$out" | grep -oE '== [A-Za-z: ]+ ==|Router CT ID or address|New Pithagoras CT ID|amd64 template|Root disk storage|Pithagoras IP/CIDR|Pithagoras gateway|OSR model or tier|Context window|Max reply tokens|Pithagoras release|Web UI and API port|Web UI allowed from|Offer Pithagoras in Open WebUI|Chat endpoint port|When its prompt-injection guard asks|Honcho API URL|Open Terminal URL' | paste -sd'|')
[[ $order == '== Pithagoras container ==|New Pithagoras CT ID|amd64 template|Root disk storage|Pithagoras IP/CIDR|Pithagoras gateway|== Pithagoras settings ==|OSR model or tier|Context window|Max reply tokens|Pithagoras release|Web UI and API port|Web UI allowed from|Offer Pithagoras in Open WebUI|Chat endpoint port|When its prompt-injection guard asks|== Pithagoras: create ==' ]] ||
  fail "create prompts out of order: $order"
[[ $out == *'Found the router: CT 280.'* && $out == *'Pithagoras gateway [192.0.2.1]'* && $out == *'Web UI allowed from (IPv4 CIDR) [192.0.2.0/24]'* &&
   $out == *'Offer Pithagoras in Open WebUI (as pithagoras)? [Y/n]'* && $out == *'Chat endpoint port (for Open WebUI) [4101]'* ]] ||
  fail "offers: $out"
[[ $out == *'HONCHO_URL=http://192.0.2.85:8000'* &&
   $out == *'honcho-clients issue pithagoras-282'* ]] || fail "the Honcho CT on this host was not taken: $out"
[[ $out == *'OPEN_TERMINAL_URL=http://192.0.2.70:8000'* ]] ||
  fail "the Open Terminal CT on this host was not taken: $out"
[[ $out == *'To leave one out, stop here and rerun with its setting as none: HONCHO_URL=none OPEN_TERMINAL_URL=none'* ]] ||
  fail "the plan does not say what was found: $out"
# Two routers: asked, because nothing tells which one is meant.
cp -R "$glxc" "$tmp_root/two-routers"; cp "$glxc/280.conf" "$tmp_root/two-routers/281.conf"
out=$(env -i "PATH=$PATH" PVE_INTERACTIVE=true PVE_LXC_DIR="$tmp_root/two-routers" bash "$provision" --dry-run 2>&1 <<< $'280\n'"$answers") ||
  fail "two routers: $out"
[[ $out == *'Router CT ID or address'* ]] || fail "two routers and no question: $out"
printf 'net0: name=eth0,bridge=vmbr0,gw=192.0.2.1,ip=192.0.2.82/24\ntags: osr-target;pithagoras\n' > "$glxc/282.conf"
out=$(env -i "PATH=$PATH" PVE_INTERACTIVE=true PVE_LXC_DIR="$glxc" HONCHO_URL= OPEN_TERMINAL_URL= bash "$provision" --dry-run --reconfigure 2>&1 <<< $'\n\n\n\n\n\n\n\n\n\n\n\n') ||
  fail "guided reconfigure: $out"
order=$(sed '/== Pithagoras: /q' <<< "$out" | grep -oE '== [A-Za-z: ]+ ==|Pithagoras CT ID|Router CT ID or address' | paste -sd'|')
[[ $order == '== Pithagoras container to reconfigure ==|Pithagoras CT ID|== Pithagoras settings ==|== Pithagoras: reconfigure ==' ]] ||
  fail "reconfigure prompts out of order: $order"
[[ $out == *'Pithagoras CT ID [282]'* && $out != *'Pithagoras IP/CIDR'* ]] || fail "reconfigure CT offer: $out"
[[ $out == *'Offer Pithagoras in Open WebUI (as pithagoras)? [y/N]'* ]] || fail "a reconfigure of a CT that records no chat endpoint offers it on: $out"
rm -rf -- "$glxc"
pass 'guided prompts: container, settings, Open WebUI; the router, Honcho and Open Terminal are found; two routers are asked about; a reconfigure starts with the CT, offered by its tag'

printf '%s provision cases passed. No CT was created.\n' "$passed"
