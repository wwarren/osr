#!/usr/bin/env bash
# Create or reconfigure the CPU-only Mem0 LXC on the router's Proxmox host, and
# register its memory tools in the router's Open WebUI.
set -Eeuo pipefail
umask 077

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
# Mem0 firewall helpers
# mem0_rules ROUTER_IP CLIENT_IPS: the CT's inbound rules. The router (Open
# WebUI) and every agent reach the client gateway; nothing else is open.
mem0_rules() {
  local source
  printf 'IN ACCEPT -source %s/32 -p tcp -dport 8888 -log nolog # osr-mem0-router\n' "$1"
  for source in $2; do printf 'IN ACCEPT -source %s/32 -p tcp -dport 8888 -log nolog # osr-mem0-client\n' "$source"; done
}
# mem0_fw_sources FILE TAG: the addresses FILE admits under TAG, space-separated.
mem0_fw_sources() {
  awk -v tag="# $2" 'substr($0, length($0) - length(tag) + 1) == tag { sub(/\/32$/, "", $4); print $4 }' "$1" | sort -u | paste -sd' ' -
}
# mem0_fw_update FILE TAGS RULES STAGE VMID PVE_ETC SWAP: FILE's lines tagged
# with one of TAGS (a regular expression) replaced by RULES, every other line
# kept, through the shared locked swap. 0: done or unchanged; 1: FILE changed
# meanwhile; 2: the copy or the write failed.
mem0_fw_update() {
  local file=$1 tags=$2 rules=$3 stage=$4 vmid=$5 pve_etc=$6 swap=$7
  cp -- "$file" "$stage/firewall.seen" || return 2
  awk -v rules="$rules" -v owned=" # ($tags)\$" '
    $0 == "[RULES]" && !seen { print; print rules; seen=1; next }
    $0 !~ owned { print }
    END { if (!seen) { print ""; print "[RULES]"; print rules } }
  ' "$stage/firewall.seen" > "$stage/firewall.new" || return 2
  ! cmp -s "$stage/firewall.seen" "$stage/firewall.new" || return 0
  perl "$swap" "$file" "$stage/firewall.seen" "$stage/firewall.new" "$vmid" "$pve_etc"
}
# End Mem0 firewall helpers.
source "$(dirname -- "${BASH_SOURCE[0]}")/pve-select.sh"
usage() {
  cat <<'USAGE'
Usage: bash provision-lxc.sh [--dry-run] [--reconfigure [--rotate-keys]]

Run as root on the Proxmox host, from a full checkout. Creates an unprivileged
Debian 13 LXC (4 cores, 8 GiB RAM, 32 GiB disk, no GPU) with Mem0's server,
PostgreSQL and pgvector, an embedding model of its own and a client gateway
(REST and MCP, port 8888), then registers the memory tools in Open WebUI.
It asks for the CT ID, IP/CIDR, gateway and router CT; preset CT_ID, IP_CIDR,
GATEWAY, ROUTER_CT_ID, ROUTER_IP, TEMPLATE and STORAGE for unattended runs.
OPENWEBUI_ADMIN_TOKEN is asked for without echo unless it is set.

Settings (a reconfigure keeps the CT's when they are unset; set and empty
returns to the default):
  MEM0_MODEL            the chat model that picks facts out of messages: a router
                        tier (small, the default) or a model name. It needs a
                        context window of 32768 tokens; no tool support
  MEM0_CLIENT_IPS       agent CT addresses admitted to the gateway. "auto" adds
                        every agent CT in the cluster. Each agent also needs a
                        key, which connect-agent.sh gives it
  MEM0_WEBUI_ACCESS     all (default for a new CT): every Open WebUI user may use
                        the tools, each with a memory of their own. keep: a new
                        connection is admin-only until you grant it there, an
                        existing one is left as it is
  MEM0_SKIP_CHAT_PROBE  true: do not test the model's JSON output
  MEM0_ROUTER_FIREWALL  false: do not admit this CT in the router CT's firewall
  CORES, MEMORY_MB, SWAP_MB, ROOTFS_GB, BRIDGE, VLAN_TAG, NAMESERVER, ONBOOT,
  CT_HOSTNAME, OPENWEBUI_PORT

After a new CT is installed at a terminal, connect-agent.sh lists the agent CTs
in the cluster and asks which to connect; run it again at any time.

--reconfigure upgrades an existing Mem0 CT to this checkout, or changes its
settings. The database is dumped first and restored if the run fails.
--rotate-keys also replaces Mem0's internal keys and Open WebUI's key; agents
keep theirs. Memories are kept either way.
USAGE
}
mode=create dry_run=0 rotate_keys=false
for arg in "$@"; do
  case $arg in
    --dry-run) dry_run=1 ;;
    --reconfigure) mode=reconfigure ;;
    --rotate-keys) rotate_keys=true ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
done
CT_ID=${CT_ID:-}
ROUTER_CT_ID=${ROUTER_CT_ID:-${ROUTER:-}}
ROUTER_IP=${ROUTER_IP:-}
TEMPLATE=${TEMPLATE:-}
STORAGE=${STORAGE:-}
IP_CIDR=${IP_CIDR:-}
GATEWAY=${GATEWAY:-}
BRIDGE=${BRIDGE:-vmbr0}
NAMESERVER=${NAMESERVER:-}
VLAN_TAG=${VLAN_TAG:-}
CORES=${CORES:-4}
MEMORY_MB=${MEMORY_MB:-8192}
SWAP_MB=${SWAP_MB:-1024}
ROOTFS_GB=${ROOTFS_GB:-32}
ONBOOT=${ONBOOT:-1}
CT_HOSTNAME=${CT_HOSTNAME:-osr-mem0}
OPENWEBUI_PORT=${OPENWEBUI_PORT:-8080}
MEM0_SKIP_CHAT_PROBE=${MEM0_SKIP_CHAT_PROBE:-false}
MEM0_ROUTER_FIREWALL=${MEM0_ROUTER_FIREWALL:-true}
MEM0_WEBUI_ACCESS=${MEM0_WEBUI_ACCESS:-}
[[ $mode != create ]] || MEM0_WEBUI_ACCESS=${MEM0_WEBUI_ACCESS:-all}
PVE_ETC=${PVE_ETC:-/etc/pve}
[[ $PVE_ETC == / ]] || PVE_ETC=${PVE_ETC%/}
clients_given=${MEM0_CLIENT_IPS+set}
MEM0_CLIENT_IPS=${MEM0_CLIENT_IPS:-}
if (( ! dry_run )); then [[ $(id -u) == 0 ]] || die 'Run as root on the Proxmox host.'; fi

# --- Questions ----------------------------------------------------------------
template_re='^[A-Za-z0-9][A-Za-z0-9._-]*:vztmpl/debian-13-[A-Za-z0-9._-]+_amd64\.tar\.(zst|xz|gz)$'
valid_template() { [[ $1 =~ $template_re ]]; }
valid_name() { [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; }
valid_ips() { local ip; for ip in $1; do pve_valid_ipv4 "$ip" || return 1; done; }
valid_model() { [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9._:/+-]*$ ]]; }
fw_file='' admitted_clients=''
if [[ $mode == create ]]; then
  pve_ask_router ip
  pve_ask_new_ct Mem0
  pve_select_template TEMPLATE "$template_re"
  pve_select_storage STORAGE rootdir "$ROOTFS_GB"
  pve_suggest TEMPLATE 'Debian 13 amd64 template' '' valid_template 'Use a downloaded Debian 13 amd64 template.'
  pve_suggest STORAGE 'Root disk storage' '' valid_name
  pve_ask_network Mem0
else
  pve_ask_existing_ct mem0 Mem0
  pve_valid_ct_id "$CT_ID" || die 'Set a valid CT_ID (>=100).'
  fw_file=$PVE_ETC/firewall/$CT_ID.fw
  if [[ -f $fw_file ]]; then
    admitted_clients=$(mem0_fw_sources "$fw_file" osr-mem0-client)
    [[ -n $clients_given ]] || MEM0_CLIENT_IPS=$admitted_clients
    # shellcheck disable=SC2034  # read by pve_ask_router
    PVE_ROUTER_SUGGESTION=$(pve_ct_with_ip "$(mem0_fw_sources "$fw_file" osr-mem0-router)")
  fi
  pve_ask_router
  [[ -n $IP_CIDR || $dry_run == 1 ]] || IP_CIDR=$(pct config "$CT_ID" 2>/dev/null | sed -nE 's/^net0:.*[ ,:]ip=([^,]*).*/\1/p' | head -n1)
fi
# "auto": every agent CT in the cluster, beside those admitted already.
if pve_wants_agents "$MEM0_CLIENT_IPS"; then
  MEM0_CLIENT_IPS=$(pve_with_agents "$MEM0_CLIENT_IPS" "$admitted_clients")
fi
if [[ $mode == create ]]; then
  pve_section 'Mem0 settings'
  if [[ -z ${MEM0_MODEL+set} ]] && pve_asks; then
    pve_note 'A chat model picks the facts out of what is remembered. A tier follows the router; a model name stays fixed.'
    pve_ask MEM0_MODEL 'Chat model or tier' small valid_model 'Use a tier (small, medium ...) or a model name as the router lists it.'
  fi
  if [[ -z $clients_given ]] && pve_asks; then
    pve_note 'Agents reach Mem0 only when their CT address is admitted here and they have a key.'
    pve_scan_agents
    pve_note_agents
    pve_offer MEM0_CLIENT_IPS 'Agent CT IPs (space-separated)' "$PVE_AGENT_IPS" valid_ips 'Use IPv4 addresses separated by spaces, or none.'
  fi
elif [[ -z $clients_given ]] && pve_asks; then
  # Asked only when the cluster has an agent CT that is not admitted yet.
  pve_scan_agents
  offer=$(pve_unique_words "$admitted_clients $PVE_AGENT_IPS")
  if [[ $offer != "$(pve_unique_words "$admitted_clients")" ]]; then
    pve_section 'Agents admitted to Mem0'
    pve_note "Admitted now: ${admitted_clients:-none}. Enter also admits the new ones."
    pve_note_agents "$admitted_clients"
    MEM0_CLIENT_IPS=''
    pve_ask MEM0_CLIENT_IPS 'Agent CT IPs (space-separated; none for no agents)' "$offer" valid_ips 'Use IPv4 addresses separated by spaces, or none.'
  fi
fi
# Forwarded only when chosen here: a plain --reconfigure keeps the CT's.
kept_env=()
[[ -z ${MEM0_MODEL+set} ]] || kept_env+=("MEM0_MODEL=$MEM0_MODEL")

# --- Checks -------------------------------------------------------------------
pve_valid_ct_id "$CT_ID" && pve_valid_ct_id "$ROUTER_CT_ID" || die 'Set valid CT_ID and ROUTER_CT_ID (both >=100).'
[[ $CT_ID != "$ROUTER_CT_ID" ]] || die 'Mem0 and router CT IDs must differ.'
[[ $rotate_keys == false || $mode == reconfigure ]] || die '--rotate-keys needs --reconfigure: a new CT gets new keys anyway.'
valid_ips "$MEM0_CLIENT_IPS" || die 'MEM0_CLIENT_IPS takes IPv4 addresses separated by spaces.'
[[ -z ${MEM0_MODEL:-} ]] || valid_model "$MEM0_MODEL" || die 'Invalid MEM0_MODEL.'
[[ -z $MEM0_WEBUI_ACCESS || $MEM0_WEBUI_ACCESS =~ ^(all|keep)$ ]] || die 'MEM0_WEBUI_ACCESS must be all or keep.'
[[ $MEM0_SKIP_CHAT_PROBE =~ ^(true|false)$ && $MEM0_ROUTER_FIREWALL =~ ^(true|false)$ ]] ||
  die 'MEM0_SKIP_CHAT_PROBE and MEM0_ROUTER_FIREWALL are true or false.'
[[ $OPENWEBUI_PORT =~ ^[0-9]{2,5}$ ]] && (( OPENWEBUI_PORT <= 65535 )) || die 'Invalid OPENWEBUI_PORT.'
if [[ $mode == create ]]; then
  valid_name "$BRIDGE" && valid_name "$STORAGE" || die 'Invalid BRIDGE or STORAGE.'
  valid_template "$TEMPLATE" || die 'TEMPLATE must be a downloaded Debian 13 amd64 LXC template.'
  [[ $CT_HOSTNAME =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,61}$ ]] || die 'Invalid CT_HOSTNAME.'
  for number in CORES MEMORY_MB ROOTFS_GB; do [[ ${!number} =~ ^[1-9][0-9]{0,6}$ ]] || die "Invalid $number."; done
  (( ROOTFS_GB >= 16 )) || die 'ROOTFS_GB must be 16 or more.'
  (( MEMORY_MB >= 6144 )) || die "MEMORY_MB must be 6144 or more: the CT's embedding model alone uses about 3.3 GB."
  [[ $SWAP_MB =~ ^(0|[1-9][0-9]*)$ && $ONBOOT =~ ^[01]$ ]] || die 'Invalid SWAP_MB or ONBOOT.'
  [[ -z $VLAN_TAG || $VLAN_TAG =~ ^[1-9][0-9]{0,3}$ ]] || die 'Invalid VLAN_TAG.'
  pve_valid_optional_ipv4 "$NAMESERVER" || die 'Invalid NAMESERVER.'
  pve_valid_ipv4 "$GATEWAY" || die 'Set a static GATEWAY.'
  pve_valid_ipv4 "$ROUTER_IP" || die 'Set ROUTER_IP to the router address.'
  pve_valid_cidr "$IP_CIDR" || die 'Set a static IP_CIDR.'
elif [[ $dry_run == 0 ]]; then
  pve_valid_cidr "$IP_CIDR" || die "CT $CT_ID has no static IPv4 address."
fi
mem0_ip=${IP_CIDR%/*}
[[ -z $mem0_ip || $mem0_ip != "$ROUTER_IP" ]] || die 'Mem0 and router IP addresses must differ.'
for ip in $MEM0_CLIENT_IPS; do [[ $ip != "$mem0_ip" ]] || die 'An agent IP address must differ from the Mem0 IP.'; done
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
root=$(cd -- "$here/../.." && pwd)
guest_files=(install-target.sh requirements.lock mem0-server.py mem0-check.py mem0-proxy.py direct_dispatch.py mem0-gateway.py
  mem0-clients mem0-embedding.service mem0-proxy.service mem0-api.service mem0-gateway.service)
for file in "${guest_files[@]/#/$here/}" "$here/integrate-webui.py" "$here/../pve-firewall-swap.pl" "$root/tools/webui-model-tools.py"; do
  [[ -r $file ]] || die "Missing $file: run this from a full checkout."
done

# --- Plan -----------------------------------------------------------------------
model_label=${MEM0_MODEL:-small}
[[ $mode == create || -n ${MEM0_MODEL+set} ]] || model_label='kept from the CT'
access_label=${MEM0_WEBUI_ACCESS:-the recorded choice}
[[ $access_label != keep ]] || access_label=$([[ $mode == create ]] && echo 'admin-only until you grant it in Open WebUI' || echo 'left as it is set in Open WebUI')
[[ $access_label != all ]] || access_label='all users, each with a memory of their own'
pve_summary "Mem0: $mode"
pve_row 'Router' "CT $ROUTER_CT_ID${ROUTER_IP:+ at $ROUTER_IP}"
if [[ $mode == create ]]; then
  pve_row 'Mem0 CT' "$CT_ID ($CT_HOSTNAME), $CORES cores, $MEMORY_MB MiB, $ROOTFS_GB GiB on $STORAGE"
  pve_row 'Template' "$TEMPLATE"
  pve_row 'Network' "$IP_CIDR via $GATEWAY on $BRIDGE${VLAN_TAG:+ (VLAN $VLAN_TAG)}"
else
  pve_row 'Mem0 CT' "$CT_ID at ${IP_CIDR:-<existing address>}"
fi
pve_row 'Chat model' "$model_label"
pve_row 'Embeddings' "Qwen3-Embedding-0.6B on the CT's CPU"
pve_row 'Agents admitted (8888)' "${MEM0_CLIENT_IPS:-none}"
pve_row 'Open WebUI access' "$access_label"
[[ $rotate_keys == false ]] || pve_row 'Keys' "replace Mem0's internal keys and Open WebUI's key"
pve_confirm "$( [[ $mode == create ]] && echo "Create Mem0 CT $CT_ID?" || echo "Reconfigure Mem0 CT $CT_ID?")"
router_rule() { printf 'IN ACCEPT -source %s/32 -p tcp -dport %s -log nolog # osr-mem0-access' "$1" "$2"; }
if (( dry_run )); then
  printf 'Would %s Mem0 CT %s%s, then register its memory tools in router CT %s.\n' "$mode" "$CT_ID" "${mem0_ip:+ at $mem0_ip}" "$ROUTER_CT_ID"
  printf 'Would set these firewall rules in %s/firewall/%s.fw:\n' "$PVE_ETC" "$CT_ID"
  mem0_rules "${ROUTER_IP:-<router address>}" "$MEM0_CLIENT_IPS"
  [[ $MEM0_ROUTER_FIREWALL == false ]] ||
    printf 'Would admit it in %s/firewall/%s.fw, if that file exists:\n%s\n' "$PVE_ETC" "$ROUTER_CT_ID" "$(router_rule "${mem0_ip:-<Mem0 address>}" '<router port>')"
  [[ $rotate_keys == false ]] || printf "Would replace Mem0's internal keys and Open WebUI's key.\n"
  [[ $mode != reconfigure ]] || printf 'Not checked by a dry run: CT %s must be running and tagged mem0.\n' "$CT_ID"
  exit 0
fi

# --- Everything that can fail early, before a CT exists -------------------------
for tool in pct pvesh pvesm perl; do command -v "$tool" >/dev/null || die "Missing $tool"; done
if [[ $mode == reconfigure ]]; then
  pct status "$CT_ID" 2>/dev/null | grep -q 'status: running' || die "Mem0 CT $CT_ID is not running."
  pct config "$CT_ID" 2>/dev/null | sed -n 's/^tags:[[:space:]]*//p' | head -n1 | tr ';, ' '\n\n\n' | grep -qx mem0 ||
    die "CT $CT_ID has no mem0 tag. Check pct config $CT_ID and select the Mem0 CT."
  if [[ -z $MEM0_WEBUI_ACCESS ]]; then
    MEM0_WEBUI_ACCESS=$(pct exec "$CT_ID" -- sed -n 1p /etc/mem0-target/webui-access 2>/dev/null | tr -d '\r\n ' || true)
  fi
fi
[[ $MEM0_WEBUI_ACCESS == all ]] || MEM0_WEBUI_ACCESS=keep
pct status "$ROUTER_CT_ID" 2>/dev/null | grep -q 'status: running' || die "Router CT $ROUTER_CT_ID is not running."
route_ip=$(pct exec "$ROUTER_CT_ID" -- ip -4 route get "$mem0_ip" | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -n1)
pve_valid_ipv4 "$route_ip" || die "Cannot detect the address router CT $ROUTER_CT_ID reaches $mem0_ip from."
[[ -z $ROUTER_IP || $ROUTER_IP == "$route_ip" ]] || die "ROUTER_IP=$ROUTER_IP, but router CT $ROUTER_CT_ID reaches $mem0_ip from $route_ip."
ROUTER_IP=$route_ip
router_port=$(pct exec "$ROUTER_CT_ID" -- sh -c "sed -n 's/^ROUTER_PORT=//p' /app/router/.env | head -n1" | tr -d '\r\n')
router_port=${router_port:-8000}
[[ $router_port =~ ^[0-9]{2,5}$ ]] || die 'Invalid router port.'
kindi_timeout=$(pct exec "$ROUTER_CT_ID" -- python3 -c 'import configparser, math, sys; c=configparser.ConfigParser(); c.read(sys.argv[1]); print(math.ceil(max(c.getfloat("http", "read_timeout_seconds", fallback=300), c.getfloat("http", "kindi_read_timeout_seconds", fallback=3600))))' /app/router/router.ini) ||
  die 'Cannot read the router timeout.'
kindi_timeout=${kindi_timeout//[$'\r\n ']/}
[[ $kindi_timeout =~ ^[1-9][0-9]{0,5}$ ]] || die "Invalid router Kindi timeout: $kindi_timeout"
if [[ -z ${OPENWEBUI_ADMIN_TOKEN:-} ]]; then
  [[ ${NONINTERACTIVE:-false} != true && -t 0 ]] || die 'Set OPENWEBUI_ADMIN_TOKEN to register the memory tools in Open WebUI.'
  printf '\n== Open WebUI ==\n' >&2
  IFS= read -r -s -p '  Open WebUI admin API key (required, not shown): ' OPENWEBUI_ADMIN_TOKEN || die 'No Open WebUI admin key was entered.'
  printf '\n' >&2
  [[ -n $OPENWEBUI_ADMIN_TOKEN ]] || die 'The Open WebUI admin key is required.'
fi
stage=$(mktemp -d "${TMPDIR:-/tmp}/mem0-target.XXXXXX")
router_stage=/root/mem0-integration-$$ router_staged=false
unstage() {
  rm -rf -- "${stage:?}"
  if $router_staged; then
    router_staged=false
    pct exec "$ROUTER_CT_ID" -- rm -rf -- "${router_stage:?}" >/dev/null 2>&1 ||
      printf 'Could not remove router CT %s:%s, which holds an Open WebUI admin key. Delete it when the CT is reachable.\n' "$ROUTER_CT_ID" "$router_stage" >&2
  fi
}
cleanup() {
  local rc=$?
  trap - EXIT
  unstage
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
printf '%s\n' "$OPENWEBUI_ADMIN_TOKEN" > "$stage/admin-token"
unset OPENWEBUI_ADMIN_TOKEN
pct exec "$ROUTER_CT_ID" -- awk -F= '$1=="ROUTER_API_KEY" {sub(/^[^=]*=/,""); print; exit}' \
  /app/router/secrets.env > "$stage/router-api-key"
[[ -s $stage/router-api-key ]] || printf 'no-key\n' > "$stage/router-api-key"
pct exec "$ROUTER_CT_ID" -- awk -F= '$1 ~ /^(LMSTUDIO_API_TOKEN|STRATA_API_KEY|BASALT_API_KEY|MAYA_API_KEY|XOLOTL_API_KEY|AVALON_API_KEY|KINDI_API_KEY|COLIBRI_API_KEY|POLYSTRATA_API_KEY|MAGNITUDE_API_KEY|TRASHCANAI_API_KEY)$/ {print}' \
  /app/router/secrets.env > "$stage/backend-keys"
router_staged=true
pct exec "$ROUTER_CT_ID" -- install -d -m 0700 "$router_stage"
pct push "$ROUTER_CT_ID" "$here/integrate-webui.py" "$router_stage/integrate-webui.py" --perms 0600
pct push "$ROUTER_CT_ID" "$stage/admin-token" "$router_stage/admin-token" --perms 0600
pct exec "$ROUTER_CT_ID" -- python3 "$router_stage/integrate-webui.py" --check "http://127.0.0.1:$OPENWEBUI_PORT" "$router_stage/admin-token"

# --- The CT and the firewalls ----------------------------------------------------
fw_file=$PVE_ETC/firewall/$CT_ID.fw
rules=$(mem0_rules "$ROUTER_IP" "$MEM0_CLIENT_IPS")
# swap_rules CT TAGS RULES: in the firewall file of CT.
swap_rules() {
  local file=$PVE_ETC/firewall/$1.fw result=0
  mem0_fw_update "$file" "$2" "$3" "$stage" "$1" "$PVE_ETC" "$here/../pve-firewall-swap.pl" || result=$?
  case $result in
    0) ;;
    1) die "$file changed while it was read; it was left as it is. Check it, then rerun --reconfigure." ;;
    *) die "Could not update $file; it was left as it was. Check it, then rerun --reconfigure." ;;
  esac
}
if [[ $mode == create ]]; then
  [[ ! -e $fw_file ]] || die "Refusing to replace $fw_file"
  pvesh get /cluster/nextid --vmid "$CT_ID" >/dev/null 2>&1 || die "CT $CT_ID already exists."
  [[ -r $(pvesm path "$TEMPLATE") ]] || die "Template is unreadable: $TEMPLATE"
  net="name=eth0,bridge=$BRIDGE,ip=$IP_CIDR,gw=$GATEWAY,firewall=1"
  [[ -z $VLAN_TAG ]] || net+=",tag=$VLAN_TAG"
  create=(pct create "$CT_ID" "$TEMPLATE" --hostname "$CT_HOSTNAME" --ostype debian
    --unprivileged 1 --features nesting=1 --cores "$CORES" --memory "$MEMORY_MB"
    --swap "$SWAP_MB" --rootfs "$STORAGE:$ROOTFS_GB" --net0 "$net"
    --onboot "$ONBOOT" --tags 'ai;ai-tools;osr-target;mem0'
    --description 'Mem0 long-term memory for Open Smart Router')
  [[ -z $NAMESERVER ]] || create+=(--nameserver "$NAMESERVER")
  (umask 022; "${create[@]}")
  # Before the first start, so that no port is ever open to the network.
  printf '[OPTIONS]\nenable: 1\npolicy_in: DROP\npolicy_out: ACCEPT\n\n[RULES]\n%s\n' "$rules" > "$fw_file"
  pct start "$CT_ID"
else
  pve_ensure_tags "$CT_ID" ai ai-tools osr-target mem0
  if [[ -f $fw_file ]]; then swap_rules "$CT_ID" 'osr-mem0-(router|client)' "$rules"
  else printf '[OPTIONS]\nenable: 1\npolicy_in: DROP\npolicy_out: ACCEPT\n\n[RULES]\n%s\n' "$rules" > "$fw_file"; fi
fi
if ! sed -n '/^\[OPTIONS\]/,/^\[RULES\]/p' "$PVE_ETC/firewall/cluster.fw" 2>/dev/null | grep -qE '^enable:[[:space:]]*1'; then
  printf 'Warning: the Proxmox datacenter firewall is off, so the rules in %s do not apply. Keys still protect the port.\n' "$fw_file" >&2
fi
# Mem0 asks the router which model to use: its firewall, if it has one, gets
# one rule for that, replaced when an address or the port changes.
if [[ $MEM0_ROUTER_FIREWALL == true && -f $PVE_ETC/firewall/$ROUTER_CT_ID.fw ]]; then
  swap_rules "$ROUTER_CT_ID" osr-mem0-access "$(router_rule "$mem0_ip" "$router_port")"
fi
for attempt in {1..60}; do
  if pct exec "$CT_ID" -- sh -c 'test -d /run/systemd/system && ip route show default | grep -q . && getent hosts github.com >/dev/null' 2>/dev/null; then break; fi
  (( attempt < 60 )) || die 'The Mem0 CT did not get network and systemd readiness.'
  sleep 2
done

# --- The guest ---------------------------------------------------------------------
deploy=/root/mem0-deploy
pct exec "$CT_ID" -- install -d -m 0700 "$deploy"
for file in "${guest_files[@]}"; do pct push "$CT_ID" "$here/$file" "$deploy/$file" --perms 0600; done
pct push "$CT_ID" "$stage/router-api-key" "$deploy/router-api-key" --perms 0600
pct push "$CT_ID" "$stage/backend-keys" "$deploy/backend-keys" --perms 0600
pct exec "$CT_ID" -- env "ROUTER_URL=http://$ROUTER_IP:$router_port" "KINDI_READ_TIMEOUT_SECONDS=$kindi_timeout" \
  "MEM0_SKIP_CHAT_PROBE=$MEM0_SKIP_CHAT_PROBE" "MEM0_ROTATE_KEYS=$rotate_keys" "${kept_env[@]}" \
  bash "$deploy/install-target.sh"
# Recorded before Open WebUI is touched: a rerun after a failure there keeps it.
pct exec "$CT_ID" -- sh -c 'umask 022; printf "%s\n" "$1" > /etc/mem0-target/webui-access' sh "$MEM0_WEBUI_ACCESS" ||
  printf 'Could not record MEM0_WEBUI_ACCESS=%s in CT %s; give it again on the next reconfigure.\n' "$MEM0_WEBUI_ACCESS" "$CT_ID" >&2

# --- Open WebUI -----------------------------------------------------------------------
webui_failed() {
  die "$1
Mem0 itself is running. Rerun this provisioner with --reconfigure (without --rotate-keys): it registers Open WebUI
with the key Mem0 has now.$([[ $rotate_keys == false ]] || printf ' Until then Open WebUI holds a key that no longer works.')"
}
pct exec "$ROUTER_CT_ID" -- curl -fsS --max-time 20 "http://$mem0_ip:8888/health" >/dev/null ||
  webui_failed 'The router CT cannot reach the Mem0 gateway; check the CT firewall.'
pct exec "$CT_ID" -- cat /etc/mem0-target/openwebui-key > "$stage/key"
[[ -s $stage/key ]] || webui_failed 'The Mem0 CT has no Open WebUI key.'
pct push "$ROUTER_CT_ID" "$stage/key" "$router_stage/key" --perms 0600
pct exec "$ROUTER_CT_ID" -- python3 "$router_stage/integrate-webui.py" "--access=$MEM0_WEBUI_ACCESS" \
  "http://127.0.0.1:$OPENWEBUI_PORT" "$router_stage/admin-token" "$router_stage/key" "http://$mem0_ip:8888" ||
  webui_failed 'Open WebUI did not take the connection.'
# Registered tools are only available: a chat starts with those its model lists.
pct push "$ROUTER_CT_ID" "$root/tools/webui-model-tools.py" "$router_stage/webui-model-tools.py" --perms 0600 &&
  pct exec "$ROUTER_CT_ID" -- python3 "$router_stage/webui-model-tools.py" "http://127.0.0.1:$OPENWEBUI_PORT" \
    "$router_stage/admin-token" mem0 ||
  printf 'Warning: the Mem0 Memory tools are available, but not switched on for every model (above). Retry: bash tools/webui-model-tools.sh\n' >&2

printf '\nMem0 API: http://%s:8888; MCP: http://%s:8888/mcp\n' "$mem0_ip" "$mem0_ip"
if [[ $MEM0_WEBUI_ACCESS == all ]]; then
  printf 'Every Open WebUI user has a memory of their own; pct exec %s -- /usr/local/sbin/mem0-clients users lists them.\n' "$CT_ID"
else
  printf 'Access to the Mem0 Memory tools was left alone: a new connection is admin-only until you grant it (Admin Settings > External Tools), or rerun with MEM0_WEBUI_ACCESS=all.\n'
fi
# A new Mem0 CT: offer it to the agents already in the cluster. The OSR
# installer does this itself, once every target of its run is installed.
if [[ $mode == create ]] && pve_asks; then
  unstage   # the admin key does not wait in the router CT for an answer
  bash "$here/connect-agent.sh" "$CT_ID" ||
    printf 'Warning: not every agent was connected (above). The Mem0 CT itself is installed.\n' >&2
else
  printf 'Connect agents to it: bash targets/mem0/connect-agent.sh\n'
fi
