#!/usr/bin/env bash
# Create or reconfigure the CPU-only Memora LXC on the Proxmox host, and register
# its MCP tools in the router's Open WebUI.
set -Eeuo pipefail
umask 077

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
# Memora firewall helpers
# memora_rules ROUTER_IP CLIENT_IPS: the CT's inbound rules. The router (Open
# WebUI and checks) and each admitted agent reach the one port, 8095.
memora_rules() {
  local source
  printf 'IN ACCEPT -source %s/32 -p tcp -dport 8095 -log nolog # osr-memora-router\n' "$1"
  for source in $2; do printf 'IN ACCEPT -source %s/32 -p tcp -dport 8095 -log nolog # osr-memora-client\n' "$source"; done
}
# memora_fw_sources FILE TAG: the addresses FILE admits under TAG, space-separated.
memora_fw_sources() {
  awk -v tag="# $2" 'substr($0, length($0) - length(tag) + 1) == tag { sub(/\/32$/, "", $4); print $4 }' "$1" | sort -u | paste -sd' ' -
}
# memora_fw_update FILE RULES STAGE VMID PVE_ETC SWAP: FILE's owned rules replaced
# by RULES, every other line kept, through the shared locked swap. 0: done or
# unchanged; 1: FILE changed meanwhile; 2: the copy or the write failed.
memora_fw_update() {
  local file=$1 rules=$2 stage=$3 vmid=$4 pve_etc=$5 swap=$6
  cp -- "$file" "$stage/firewall.seen" || return 2
  awk -v rules="$rules" '
    $0 == "[RULES]" && !seen { print; print rules; seen=1; next }
    $0 !~ / # osr-memora-(router|client)$/ { print }
    END { if (!seen) { print ""; print "[RULES]"; print rules } }
  ' "$stage/firewall.seen" > "$stage/firewall.new" || return 2
  perl "$swap" "$file" "$stage/firewall.seen" "$stage/firewall.new" "$vmid" "$pve_etc"
}
# End Memora firewall helpers.
# Router firewall helper
# router_fw_with_memora FILE IP PORT: FILE with this target's one rule (IP to
# the router API PORT) first in [RULES]; an older one is dropped, the rest kept.
router_fw_with_memora() {
  awk -v rule="IN ACCEPT -source $2/32 -p tcp -dport $3 -log nolog # osr-memora-router" '
    / # osr-memora-router$/ { next }
    $0 == "[RULES]" && !seen { print; print rule; seen=1; next }
    { print }
    END { if (!seen) { print ""; print "[RULES]"; print rule } }
  ' "$1"
}
# memora_router_fw_update FILE IP PORT VMID PVE_ETC STAGE SWAP: admit Memora
# in the router CT's firewall FILE through the shared locked swap. 0: changed;
# 3: already admitted; 1: swap refused or failed and the previous content is
# saved to a private file whose path is printed; 2: no backup could be saved.
memora_router_fw_update() {
  local file=$1 ip=$2 port=$3 vmid=$4 pve_etc=$5 stage=$6 swap=$7 backup cmp_status=0
  cp -- "$file" "$stage/router.fw.before" || return 2
  router_fw_with_memora "$stage/router.fw.before" "$ip" "$port" > "$stage/router.fw" || return 2
  cmp -s "$stage/router.fw" "$stage/router.fw.before" || cmp_status=$?
  case $cmp_status in 0) return 3 ;; 1) ;; *) return 2 ;; esac
  perl "$swap" "$file" "$stage/router.fw.before" "$stage/router.fw" "$vmid" "$pve_etc" && return 0
  backup=$(mktemp "${TMPDIR:-/tmp}/memora-router-fw.${vmid}.XXXXXX") || return 2
  if ! cp -- "$stage/router.fw.before" "$backup"; then
    rm -f -- "$backup"
    return 2
  fi
  printf '%s\n' "$backup"
  return 1
}
# End router firewall helper.
source "$(dirname -- "${BASH_SOURCE[0]}")/pve-select.sh"
usage() {
  cat <<'USAGE'
Usage: bash provision-lxc.sh [--dry-run] [--reconfigure [--rotate-keys]]

Run as root on the Proxmox host, from a full checkout. Creates an unprivileged
Debian 13 LXC (4 cores, 8 GiB RAM, 32 GiB disk, no GPU) with Microsoft Memora
as a memory service for agents and Open WebUI (MCP and REST, port 8095), a
loopback proxy to the router's chat models and an embedding model of its own,
then registers the MCP tools in Open WebUI. It asks for the CT ID, IP/CIDR,
gateway, router CT and chat model; preset CT_ID, IP_CIDR, GATEWAY,
ROUTER_CT_ID, ROUTER_IP, TEMPLATE and STORAGE for unattended runs.
OPENWEBUI_ADMIN_TOKEN is asked for without echo unless it is set.

Settings (a reconfigure keeps the CT's when they are unset; set and empty
returns to the default):
  MEMORA_MODEL           OSR tier (default small) or chat model that extracts the
                         facts. It needs 16384 tokens of context or more
  MEMORA_STRUCTURED_OUTPUT_MODE
                         json_schema (default), or json_object for a model
                         server that takes no schema
  MEMORA_SKIP_CHAT_PROBE true installs without the check that the model
                         answers in JSON
  MEMORA_QUERY_THRESHOLD, MEMORA_UPDATE_THRESHOLD
                         similarity (0 to 1) a memory needs to be found (0.4)
                         and to be considered for an update (0.8)
  MEMORA_CLIENT_IPS      agent CT addresses admitted to the service. "auto" adds
                         every agent CT in the cluster. Each agent also needs a
                         key: connect-agent.sh, or memora-clients issue in the CT
  MEMORA_WEBUI_ACCESS    all (default for a new CT): every Open WebUI user may
                         use the tools, each with a memory of their own. keep: a
                         new connection is admin-only until you grant it there,
                         an existing one is left as it is
  MEMORA_ROUTER_FIREWALL false leaves the router CT's firewall file alone. By
                         default a rule in it admits this CT to the router API
  CORES, MEMORY_MB, SWAP_MB, ROOTFS_GB, BRIDGE, VLAN_TAG, NAMESERVER, ONBOOT,
  CT_HOSTNAME, OPENWEBUI_PORT

After a new CT is installed at a terminal, connect-agent.sh lists the agent CTs
in the cluster and asks which to connect; run it again at any time.

--reconfigure upgrades an existing Memora CT to this checkout, or changes its
settings. The memories are copied first and restored if the run fails.
--rotate-keys also replaces Open WebUI's key; agents keep theirs.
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
CT_HOSTNAME=${CT_HOSTNAME:-osr-memora}
OPENWEBUI_PORT=${OPENWEBUI_PORT:-8080}
MEMORA_WEBUI_ACCESS=${MEMORA_WEBUI_ACCESS:-}
[[ $mode != create ]] || MEMORA_WEBUI_ACCESS=${MEMORA_WEBUI_ACCESS:-all}
MEMORA_ROUTER_FIREWALL=${MEMORA_ROUTER_FIREWALL:-true}
PVE_ETC=${PVE_ETC:-/etc/pve}
[[ $PVE_ETC == / ]] || PVE_ETC=${PVE_ETC%/}
# Forwarded only when set here: a plain --reconfigure keeps the CT's values.
kept_env=()
[[ -z ${MEMORA_MODEL+set} || -n $MEMORA_MODEL ]] || MEMORA_MODEL=small
for name in MEMORA_STRUCTURED_OUTPUT_MODE MEMORA_SKIP_CHAT_PROBE MEMORA_QUERY_THRESHOLD MEMORA_UPDATE_THRESHOLD; do
  [[ -z ${!name+set} ]] || kept_env+=("$name=${!name}")
done
clients_given=${MEMORA_CLIENT_IPS+set}
MEMORA_CLIENT_IPS=${MEMORA_CLIENT_IPS:-}
if (( ! dry_run )); then [[ $(id -u) == 0 ]] || die 'Run as root on the Proxmox host.'; fi

# --- Questions ----------------------------------------------------------------
template_re='^[A-Za-z0-9][A-Za-z0-9._-]*:vztmpl/debian-13-[A-Za-z0-9._-]+_amd64\.tar\.(zst|xz|gz)$'
valid_template() { [[ $1 =~ $template_re ]]; }
valid_name() { [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; }
valid_ips() { local ip; for ip in $1; do pve_valid_ipv4 "$ip" || return 1; done; }
valid_model() { [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9._:/+-]*$ ]]; }
valid_threshold() { [[ $1 =~ ^(0(\.[0-9]{1,4})?|1(\.0{1,4})?)?$ ]]; }
fw_file='' admitted_clients='' model_recorded=''
if [[ $mode == create ]]; then
  pve_ask_router ip
  pve_ask_new_ct Memora
  pve_select_template TEMPLATE "$template_re"
  pve_select_storage STORAGE rootdir "$ROOTFS_GB"
  pve_suggest TEMPLATE 'Debian 13 amd64 template' '' valid_template 'Use a downloaded Debian 13 amd64 template.'
  pve_suggest STORAGE 'Root disk storage' '' valid_name
  pve_ask_network Memora
else
  pve_ask_existing_ct memora Memora
  pve_valid_ct_id "$CT_ID" || die 'Set a valid CT_ID (>=100).'
  fw_file=$PVE_ETC/firewall/$CT_ID.fw
  if [[ -f $fw_file ]]; then
    admitted_clients=$(memora_fw_sources "$fw_file" osr-memora-client)
    [[ -n $clients_given ]] || MEMORA_CLIENT_IPS=$admitted_clients
    # shellcheck disable=SC2034  # read by pve_ask_router
    PVE_ROUTER_SUGGESTION=$(pve_ct_with_ip "$(memora_fw_sources "$fw_file" osr-memora-router)")
  fi
  pve_ask_router
  [[ -n $IP_CIDR || $dry_run == 1 ]] || IP_CIDR=$(pct config "$CT_ID" 2>/dev/null | sed -nE 's/^net0:.*[ ,:]ip=([^,]*).*/\1/p' | head -n1)
  (( dry_run )) || model_recorded=$(pct exec "$CT_ID" -- sed -n 's/^MEMORA_MODEL=//p' /etc/osr-memora/settings 2>/dev/null | tr -d '\r' | head -n1 || true)
fi
# "auto": every agent CT in the cluster, beside those admitted already.
if pve_wants_agents "$MEMORA_CLIENT_IPS"; then
  MEMORA_CLIENT_IPS=$(pve_with_agents "$MEMORA_CLIENT_IPS" "$admitted_clients")
fi
if [[ $mode == create ]]; then
  pve_section 'Memora settings'
  pve_note 'Agents reach the memory service only when their CT address is admitted here and they have a key.'
  if [[ -z $clients_given ]] && pve_asks; then
    pve_scan_agents
    pve_note_agents
    pve_offer MEMORA_CLIENT_IPS 'Agent CT IPs (space-separated)' "$PVE_AGENT_IPS" valid_ips 'Use IPv4 addresses separated by spaces, or none.'
  fi
elif [[ -z $clients_given ]] && pve_asks; then
  # Asked only when the cluster has an agent CT that is not admitted yet.
  pve_scan_agents
  offer=$(pve_unique_words "$admitted_clients $PVE_AGENT_IPS")
  if [[ $offer != "$(pve_unique_words "$admitted_clients")" ]]; then
    pve_section 'Agents admitted to Memora'
    pve_note "Admitted now: ${admitted_clients:-none}. Enter also admits the new ones."
    pve_note_agents "$admitted_clients"
    MEMORA_CLIENT_IPS=''
    pve_ask MEMORA_CLIENT_IPS 'Agent CT IPs (space-separated; none for no agents)' "$offer" valid_ips 'Use IPv4 addresses separated by spaces, or none.'
  fi
fi

# The tier (or model) that extracts facts; the proxy in the CT picks from what the
# router serves, again at every upgrade or reconfigure.
if [[ -z ${MEMORA_MODEL:-} && ( $mode == create || -n $model_recorded ) ]]; then
  [[ $model_recorded != fast ]] || model_recorded=small   # the tier's name before
  model_offer=${model_recorded:-small} pinned=false
  [[ $model_offer =~ ^(auto|small|medium|large|xlarge)$ ]] || pinned=true
  if pve_asks; then
    pve_note 'A tier is recommended: a usable model is picked from what the router serves, again at'
    pve_note 'every upgrade. A model name pins that one model.'
    if $pinned; then
      pve_note "This CT is pinned to $model_recorded: type that name to keep it, or press Enter for small."
      model_offer=small
    fi
  elif $pinned; then
    printf 'Note: Memora is pinned to the model %s. A tier is recommended: set MEMORA_MODEL=small with --reconfigure.\n' "$model_recorded" >&2
  fi
  pve_ask MEMORA_MODEL 'Chat model that extracts the facts (a tier or a model name)' "$model_offer" valid_model
fi
[[ -z ${MEMORA_MODEL:-} ]] || kept_env+=("MEMORA_MODEL=$MEMORA_MODEL")

# --- Checks -------------------------------------------------------------------
pve_valid_ct_id "$CT_ID" && pve_valid_ct_id "$ROUTER_CT_ID" || die 'Set valid CT_ID and ROUTER_CT_ID (both >=100).'
[[ $CT_ID != "$ROUTER_CT_ID" ]] || die 'Memora and router CT IDs must differ.'
[[ $rotate_keys == false || $mode == reconfigure ]] || die '--rotate-keys needs --reconfigure: a new CT gets new keys anyway.'
valid_ips "$MEMORA_CLIENT_IPS" || die 'MEMORA_CLIENT_IPS takes IPv4 addresses separated by spaces.'
[[ -z ${MEMORA_MODEL:-} ]] || valid_model "$MEMORA_MODEL" || die 'Invalid MEMORA_MODEL.'
[[ ${MEMORA_STRUCTURED_OUTPUT_MODE:-json_schema} =~ ^json_(schema|object)$ ]] || die 'MEMORA_STRUCTURED_OUTPUT_MODE must be json_schema or json_object.'
[[ ${MEMORA_SKIP_CHAT_PROBE:-false} =~ ^(true|false)$ ]] || die 'MEMORA_SKIP_CHAT_PROBE must be true or false.'
for name in MEMORA_QUERY_THRESHOLD MEMORA_UPDATE_THRESHOLD; do
  valid_threshold "${!name:-}" || die "$name must be a number from 0 to 1."
done
[[ $MEMORA_ROUTER_FIREWALL =~ ^(true|false)$ ]] || die 'MEMORA_ROUTER_FIREWALL must be true or false.'
[[ -z $MEMORA_WEBUI_ACCESS || $MEMORA_WEBUI_ACCESS =~ ^(all|keep)$ ]] || die 'MEMORA_WEBUI_ACCESS must be all or keep.'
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
memora_ip=${IP_CIDR%/*}
[[ -z $memora_ip || $memora_ip != "$ROUTER_IP" ]] || die 'Memora and router IP addresses must differ.'
for ip in $MEMORA_CLIENT_IPS; do [[ $ip != "$memora_ip" ]] || die 'An agent IP address must differ from the Memora IP.'; done
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
root=$(cd -- "$here/../.." && pwd)
units=(osr-memora osr-memora-proxy osr-memora-embedding)
dispatch=$here/../honcho/direct_dispatch.py
for file in "$here/install-target.sh" "$here/integrate-webui.py" "$here/memora-proxy.py" "$dispatch" "${units[@]/#/$here/}" "$here/../pve-firewall-swap.pl" \
            "$root/tools/webui-model-tools.py" "$root/env/memora.env" "$root/services/memora/requirements.lock" "$root/services/memora/osr_memora/server.py"; do
  [[ -r $file || -r $file.service ]] || die "Missing $file: run this from a full checkout."
done

# --- Plan -----------------------------------------------------------------------
kept() { if [[ $mode == reconfigure && -z ${!1+set} ]]; then echo 'kept from the CT'; else printf '%s\n' "${!1:-$2}"; fi; }
access_label=${MEMORA_WEBUI_ACCESS:-the recorded choice}
[[ $access_label != keep ]] || access_label=$([[ $mode == create ]] && echo 'admin-only until you grant it in Open WebUI' || echo 'left as it is set in Open WebUI')
[[ $access_label != all ]] || access_label='all users, each with a memory of their own'
pve_summary "Memora: $mode"
pve_row 'Router' "CT $ROUTER_CT_ID${ROUTER_IP:+ at $ROUTER_IP}"
if [[ $mode == create ]]; then
  pve_row 'Memora CT' "$CT_ID ($CT_HOSTNAME), $CORES cores, $MEMORY_MB MiB, $ROOTFS_GB GiB on $STORAGE"
  pve_row 'Template' "$TEMPLATE"
  pve_row 'Network' "$IP_CIDR via $GATEWAY on $BRIDGE${VLAN_TAG:+ (VLAN $VLAN_TAG)}"
else
  pve_row 'Memora CT' "$CT_ID at ${IP_CIDR:-<existing address>}"
fi
pve_row 'Chat model' "$(kept MEMORA_MODEL small)"
pve_row 'Embeddings' "Qwen3-Embedding-0.6B on the CT's CPU"
pve_row 'Agents admitted (8095)' "${MEMORA_CLIENT_IPS:-none}"
pve_row 'Open WebUI access' "$access_label"
[[ $rotate_keys == false ]] || pve_row 'Keys' "replace Open WebUI's key"
pve_confirm "$( [[ $mode == create ]] && echo "Create Memora CT $CT_ID?" || echo "Reconfigure Memora CT $CT_ID?")"
if (( dry_run )); then
  printf 'Would %s Memora CT %s%s, then register its MCP tools in router CT %s.\n' "$mode" "$CT_ID" "${memora_ip:+ at $memora_ip}" "$ROUTER_CT_ID"
  printf 'Would set these firewall rules in %s/firewall/%s.fw:\n' "$PVE_ETC" "$CT_ID"
  memora_rules "${ROUTER_IP:-<router address>}" "$MEMORA_CLIENT_IPS"
  [[ $MEMORA_ROUTER_FIREWALL == false ]] ||
    printf 'Would admit %s to the router API in %s/firewall/%s.fw, if that file exists.\n' "${memora_ip:-the CT}" "$PVE_ETC" "$ROUTER_CT_ID"
  [[ $rotate_keys == false ]] || printf 'Would replace the key of Open WebUI.\n'
  [[ $mode != reconfigure ]] || printf 'Not checked by a dry run: CT %s must be running and tagged memora.\n' "$CT_ID"
  exit 0
fi

# --- Everything that can fail early, before a CT exists -------------------------
for tool in pct pvesh pvesm perl tar; do command -v "$tool" >/dev/null || die "Missing $tool"; done
if [[ $mode == reconfigure ]]; then
  pct status "$CT_ID" 2>/dev/null | grep -q 'status: running' || die "Memora CT $CT_ID is not running."
  pct config "$CT_ID" 2>/dev/null | sed -n 's/^tags:[[:space:]]*//p' | head -n1 | tr ';, ' '\n\n\n' | grep -qx memora ||
    die "CT $CT_ID has no memora tag. Check pct config $CT_ID and select the Memora CT."
  if [[ -z $MEMORA_WEBUI_ACCESS ]]; then
    MEMORA_WEBUI_ACCESS=$(pct exec "$CT_ID" -- sed -n 1p /etc/osr-memora/webui-access 2>/dev/null | tr -d '\r\n ' || true)
  fi
fi
[[ $MEMORA_WEBUI_ACCESS == all ]] || MEMORA_WEBUI_ACCESS=keep
pct status "$ROUTER_CT_ID" 2>/dev/null | grep -q 'status: running' || die "Router CT $ROUTER_CT_ID is not running."
route_ip=$(pct exec "$ROUTER_CT_ID" -- ip -4 route get "$memora_ip" | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -n1)
pve_valid_ipv4 "$route_ip" || die "Cannot detect the address router CT $ROUTER_CT_ID reaches $memora_ip from."
[[ -z $ROUTER_IP || $ROUTER_IP == "$route_ip" ]] || die "ROUTER_IP=$ROUTER_IP, but router CT $ROUTER_CT_ID reaches $memora_ip from $route_ip."
ROUTER_IP=$route_ip
router_port=$(pct exec "$ROUTER_CT_ID" -- sh -c "sed -n 's/^ROUTER_PORT=//p' /app/router/.env | head -n1" | tr -d '\r\n')
router_port=${router_port:-8000}
[[ $router_port =~ ^[0-9]{2,5}$ ]] || die 'Invalid router port.'
router_url=http://$ROUTER_IP:$router_port
# The router's own limit for one answer: the CT waits as long.
kindi_timeout=$(pct exec "$ROUTER_CT_ID" -- python3 -c 'import configparser, math, sys; c=configparser.ConfigParser(); c.read(sys.argv[1]); print(math.ceil(max(c.getfloat("http", "read_timeout_seconds", fallback=300), c.getfloat("http", "kindi_read_timeout_seconds", fallback=3600))))' /app/router/router.ini) ||
  die 'Cannot read the router timeout.'
kindi_timeout=${kindi_timeout//$'\r'/}
[[ $kindi_timeout =~ ^[1-9][0-9]{0,4}$ ]] || die "Invalid router timeout: $kindi_timeout"
if [[ -z ${OPENWEBUI_ADMIN_TOKEN:-} ]]; then
  [[ ${NONINTERACTIVE:-false} != true && -t 0 ]] || die 'Set OPENWEBUI_ADMIN_TOKEN to register the MCP tools in Open WebUI.'
  printf '\n== Open WebUI ==\n' >&2
  IFS= read -r -s -p '  Open WebUI admin API key (required, not shown): ' OPENWEBUI_ADMIN_TOKEN || die 'No Open WebUI admin key was entered.'
  printf '\n' >&2
  [[ -n $OPENWEBUI_ADMIN_TOKEN ]] || die 'The Open WebUI admin key is required.'
fi
stage=$(mktemp -d "${TMPDIR:-/tmp}/memora-target.XXXXXX")
router_stage=/root/memora-integration-$$ router_staged=false
unstage() {
  rm -rf -- "$stage"
  if $router_staged; then
    router_staged=false
    pct exec "$ROUTER_CT_ID" -- rm -rf -- "$router_stage" >/dev/null 2>&1 ||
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
# What the CT's proxy needs to reach the router and the model servers.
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
# One archive with fixed times and owners: the same files give the same release.
tar -C "$root/services/memora" --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner --mode='u=rwX,go=rX' \
  --exclude=__pycache__ --exclude='*.pyc' -cf "$stage/app.tar" osr_memora

# --- The CT and its firewall -----------------------------------------------------
fw_file=$PVE_ETC/firewall/$CT_ID.fw
rules=$(memora_rules "$ROUTER_IP" "$MEMORA_CLIENT_IPS")
if [[ $mode == create ]]; then
  [[ ! -e $fw_file ]] || die "Refusing to replace $fw_file"
  pvesh get /cluster/nextid --vmid "$CT_ID" >/dev/null 2>&1 || die "CT $CT_ID already exists."
  [[ -r $(pvesm path "$TEMPLATE") ]] || die "Template is unreadable: $TEMPLATE"
  net="name=eth0,bridge=$BRIDGE,ip=$IP_CIDR,gw=$GATEWAY,firewall=1"
  [[ -z $VLAN_TAG ]] || net+=",tag=$VLAN_TAG"
  create=(pct create "$CT_ID" "$TEMPLATE" --hostname "$CT_HOSTNAME" --ostype debian
    --unprivileged 1 --features nesting=1 --cores "$CORES" --memory "$MEMORY_MB"
    --swap "$SWAP_MB" --rootfs "$STORAGE:$ROOTFS_GB" --net0 "$net"
    --onboot "$ONBOOT" --tags 'ai;ai-tools;osr-target;memora'
    --description 'Long-term memory (Microsoft Memora) for Open Smart Router')
  [[ -z $NAMESERVER ]] || create+=(--nameserver "$NAMESERVER")
  (umask 022; "${create[@]}")
  # Before the first start, so that no port is ever open to the network.
  printf '[OPTIONS]\nenable: 1\npolicy_in: DROP\npolicy_out: ACCEPT\n\n[RULES]\n%s\n' "$rules" > "$fw_file"
  pct start "$CT_ID"
else
  pve_ensure_tags "$CT_ID" ai ai-tools osr-target memora
  if [[ -f $fw_file ]]; then
    result=0
    memora_fw_update "$fw_file" "$rules" "$stage" "$CT_ID" "$PVE_ETC" "$here/../pve-firewall-swap.pl" || result=$?
    case $result in
      0) ;;
      1) die "$fw_file changed while it was read; nothing was changed. Check it, then rerun --reconfigure." ;;
      *) die "Could not update $fw_file; it was left as it was. Check it, then rerun --reconfigure." ;;
    esac
  else
    printf '[OPTIONS]\nenable: 1\npolicy_in: DROP\npolicy_out: ACCEPT\n\n[RULES]\n%s\n' "$rules" > "$fw_file"
  fi
fi
if ! sed -n '/^\[OPTIONS\]/,/^\[RULES\]/p' "$PVE_ETC/firewall/cluster.fw" 2>/dev/null | grep -qE '^enable:[[:space:]]*1'; then
  printf 'Warning: the Proxmox datacenter firewall is off, so the rules in %s do not apply. Keys still protect the service.\n' "$fw_file" >&2
fi
# The router CT's own firewall must let this CT reach the router API. One owned
# rule, replaced when the address or port changes; the rest stays as it is.
router_fw=$PVE_ETC/firewall/$ROUTER_CT_ID.fw
if [[ $MEMORA_ROUTER_FIREWALL == true && -f $router_fw ]]; then
  result=0
  backup=$(memora_router_fw_update "$router_fw" "$memora_ip" "$router_port" "$ROUTER_CT_ID" \
    "$PVE_ETC" "$stage" "$here/../pve-firewall-swap.pl") || result=$?
  case $result in
    0) printf 'Router CT %s firewall: admitted Memora %s to port %s.\n' "$ROUTER_CT_ID" "$memora_ip" "$router_port" ;;
    3) ;;
    1) die "Could not safely update $router_fw. Check the live file; its previous content is in $backup." ;;
    *) die "Could not safely update $router_fw. No verified backup was saved; check the live file before rerunning." ;;
  esac
fi
for attempt in {1..60}; do
  if pct exec "$CT_ID" -- sh -c 'test -d /run/systemd/system && ip route show default | grep -q . && getent hosts deb.debian.org >/dev/null' 2>/dev/null; then break; fi
  (( attempt < 60 )) || die 'The Memora CT did not get network and systemd readiness.'
  sleep 2
done

# --- The guest ---------------------------------------------------------------------
deploy=/root/memora-deploy
pct exec "$CT_ID" -- install -d -m 0700 "$deploy"
pct push "$CT_ID" "$stage/app.tar" "$deploy/app.tar" --perms 0600
pct push "$CT_ID" "$root/services/memora/requirements.lock" "$deploy/requirements.lock" --perms 0600
pct push "$CT_ID" "$root/env/memora.env" "$deploy/memora.env" --perms 0600
for file in "$here/install-target.sh" "$here/memora-proxy.py" "$dispatch"; do
  pct push "$CT_ID" "$file" "$deploy/${file##*/}" --perms 0600
done
for unit in "${units[@]}"; do pct push "$CT_ID" "$here/$unit.service" "$deploy/$unit.service" --perms 0600; done
for file in router-api-key backend-keys; do pct push "$CT_ID" "$stage/$file" "$deploy/$file" --perms 0600; done
pct exec "$CT_ID" -- env "ROUTER_URL=$router_url" "KINDI_READ_TIMEOUT_SECONDS=$kindi_timeout" \
  "MEMORA_ROTATE_KEYS=$rotate_keys" "${kept_env[@]}" bash "$deploy/install-target.sh"
# Recorded before Open WebUI is touched: a rerun after a failure there keeps it.
pct exec "$CT_ID" -- sh -c 'umask 022; printf "%s\n" "$1" > /etc/osr-memora/webui-access' sh "$MEMORA_WEBUI_ACCESS" ||
  printf 'Could not record MEMORA_WEBUI_ACCESS=%s in CT %s; give it again on the next reconfigure.\n' "$MEMORA_WEBUI_ACCESS" "$CT_ID" >&2

# --- Open WebUI -----------------------------------------------------------------------
webui_failed() {
  die "$1
The Memora service itself is running. Rerun this provisioner with --reconfigure (without --rotate-keys): it registers
Open WebUI with the key the service has now.$([[ $rotate_keys == false ]] || printf ' Until then Open WebUI holds a key that no longer works.')"
}
pct exec "$ROUTER_CT_ID" -- curl -fsS --max-time 10 "http://$memora_ip:8095/health" >/dev/null ||
  webui_failed 'The router CT cannot reach the memory service; check the CT firewall.'
pct exec "$CT_ID" -- cat /etc/osr-memora/openwebui-key > "$stage/key"
[[ -s $stage/key ]] || webui_failed 'The Memora CT has no Open WebUI key.'
pct push "$ROUTER_CT_ID" "$stage/key" "$router_stage/key" --perms 0600
pct exec "$ROUTER_CT_ID" -- python3 "$router_stage/integrate-webui.py" "--access=$MEMORA_WEBUI_ACCESS" \
  "http://127.0.0.1:$OPENWEBUI_PORT" "$router_stage/admin-token" "$router_stage/key" "http://$memora_ip:8095" ||
  webui_failed 'Open WebUI did not take the connection.'
# Registered tools are only available: a chat starts with those its model lists.
pct push "$ROUTER_CT_ID" "$root/tools/webui-model-tools.py" "$router_stage/webui-model-tools.py" --perms 0600 &&
  pct exec "$ROUTER_CT_ID" -- python3 "$router_stage/webui-model-tools.py" "http://127.0.0.1:$OPENWEBUI_PORT" \
    "$router_stage/admin-token" osr-memora ||
  printf 'Warning: the Memora Memory tools are available, but not switched on for every model (above). Retry: bash tools/webui-model-tools.sh\n' >&2

# Read by tools/upgrade-all.sh: the router this CT belongs to.
pct exec "$CT_ID" -- sh -c 'umask 022; printf "ROUTER_URL=%s\n" "$1" > /etc/osr-memora/provision' sh "$router_url" || true

printf '\nMCP: http://%s:8095/mcp; REST: http://%s:8095/osr/v1\n' "$memora_ip" "$memora_ip"
[[ $MEMORA_WEBUI_ACCESS == all ]] ||
  printf 'The Memora Memory tools are admin-only in Open WebUI until you grant them (Admin Settings > External Tools), or rerun with MEMORA_WEBUI_ACCESS=all.\n'
printf 'Clients, memories and how to delete them: targets/memora/README.md\n'
# A new Memora CT: offer it to the agents already in the cluster. The OSR
# installer does this itself, once every target of its run is installed.
if [[ $mode == create ]] && pve_asks; then
  unstage   # the admin key does not wait in the router CT for an answer
  bash "$here/connect-agent.sh" "$CT_ID" ||
    printf 'Warning: not every agent was connected (above). The Memora CT itself is installed.\n' >&2
else
  printf 'Connect agents to it: bash targets/memora/connect-agent.sh\n'
fi
