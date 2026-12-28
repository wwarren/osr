#!/usr/bin/env bash
# Create or reconfigure the CPU-only RAG LXC on the Proxmox host, and register
# its MCP tools in the router's Open WebUI. Design: RAG_ARCHITECTURE.md.
set -Eeuo pipefail
umask 077

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
# RAG firewall helpers
# rag_rules ROUTER_IP ADMIN_CIDRS CLIENT_IPS: the CT's inbound rules. The router
# (Open WebUI and checks) reaches the REST API and the MCP gateway, an agent the
# gateway only, an administrator's network the API only. connect-agent.sh adds
# the REST API for an agent with an upload key (# osr-rag-upload).
rag_rules() {
  local router=$1 source
  printf 'IN ACCEPT -source %s/32 -p tcp -dport 8090 -log nolog # osr-rag-router\n' "$router"
  printf 'IN ACCEPT -source %s/32 -p tcp -dport 8091 -log nolog # osr-rag-router\n' "$router"
  for source in $2; do printf 'IN ACCEPT -source %s -p tcp -dport 8090 -log nolog # osr-rag-admin\n' "$source"; done
  for source in $3; do printf 'IN ACCEPT -source %s/32 -p tcp -dport 8091 -log nolog # osr-rag-client\n' "$source"; done
}
# rag_fw_sources FILE TAG: the addresses FILE admits under TAG, space-separated.
rag_fw_sources() {
  awk -v tag="# $2" 'substr($0, length($0) - length(tag) + 1) == tag { sub(/\/32$/, "", $4); print $4 }' "$1" | sort -u | paste -sd' ' -
}
# rag_fw_update FILE RULES STAGE VMID PVE_ETC SWAP: FILE's owned rules replaced
# by RULES, every other line kept, through the shared locked swap. An agent's
# upload rule (connect-agent.sh) stays while RULES admit that agent. 0: done or
# unchanged; 1: FILE changed meanwhile; 2: the copy or the write failed.
rag_fw_update() {
  local file=$1 rules=$2 stage=$3 vmid=$4 pve_etc=$5 swap=$6
  cp -- "$file" "$stage/firewall.seen" || return 2
  awk -v rules="$rules" '
    $0 == "[RULES]" && !seen { print; print rules; seen=1; next }
    / # osr-rag-upload$/ { if (index(rules, "-source " $4 " -p tcp -dport 8091 -log nolog # osr-rag-client")) print; next }
    $0 !~ / # osr-rag-(router|admin|client)$/ { print }
    END { if (!seen) { print ""; print "[RULES]"; print rules } }
  ' "$stage/firewall.seen" > "$stage/firewall.new" || return 2
  perl "$swap" "$file" "$stage/firewall.seen" "$stage/firewall.new" "$vmid" "$pve_etc"
}
# rag_network a.b.c.d/nn: the network that address is in.
rag_network() {
  local prefix=${1#*/} a b c d ip
  IFS=. read -r a b c d <<< "${1%/*}"
  ip=$(( (10#$a << 24 | 10#$b << 16 | 10#$c << 8 | 10#$d) & (0xffffffff << (32 - 10#$prefix)) ))
  printf '%d.%d.%d.%d/%d\n' $(( ip >> 24 & 255 )) $(( ip >> 16 & 255 )) $(( ip >> 8 & 255 )) $(( ip & 255 )) "$((10#$prefix))"
}
# End RAG firewall helpers.
source "$(dirname -- "${BASH_SOURCE[0]}")/pve-select.sh"
usage() {
  cat <<'USAGE'
Usage: bash provision-lxc.sh [--dry-run] [--reconfigure [--rotate-keys]]

Run as root on the Proxmox host, from a full checkout. Creates an unprivileged
Debian 13 LXC (4 cores, 8 GiB RAM, 64 GiB disk, no GPU) with PostgreSQL and
pgvector, the RAG REST API (8090), the MCP gateway (8091), an ingestion worker
and an embedding model of its own, then registers the MCP tools in Open WebUI.
It asks for the CT ID, IP/CIDR, gateway and router CT; preset CT_ID, IP_CIDR,
GATEWAY, ROUTER_CT_ID, ROUTER_IP, TEMPLATE and STORAGE for unattended runs.
OPENWEBUI_ADMIN_TOKEN is asked for without echo unless it is set.

Settings (a reconfigure keeps the CT's when they are unset; set and empty
returns to the default):
  RAG_CLIENT_IPS         agent CT addresses admitted to the MCP gateway. "auto"
                         adds every agent CT in the cluster. Each agent also
                         needs a key: rag-clients issue, in the CT
  RAG_ADMIN_CIDRS        networks admitted to the REST API (a.b.c.d/nn ...). A
                         new CT admits its own IP_CIDR network; set and empty
                         admits only the router
  RAG_COLLECTION         the first collection (shared); Open WebUI may read it
  RAG_EMBEDDING_URL      another OpenAI-style embedding endpoint, http://host:port/v1,
                         instead of the CT's own; it must return 1024 dimensions.
                         Fixed once documents are indexed
  RAG_EMBEDDING_MODEL    its model name
  RAG_EMBEDDING_API_KEY  its key, if it needs one
  RAG_URL_ALLOWLIST      hosts the url connector may read (any public host)
  RAG_WEBUI_ACCESS       all (default for a new CT): every Open WebUI user may
                         use the tools. keep: a new connection is admin-only
                         until you grant it there, an existing one is left as it
                         is. Each user sees a private collection of their own
                         and those granted to openwebui-users.
                         Whoever may use the tools may also save attached files
                         there with the "Save to my documents" button
  CORES, MEMORY_MB, SWAP_MB, ROOTFS_GB, BRIDGE, VLAN_TAG, NAMESERVER, ONBOOT,
  CT_HOSTNAME, OPENWEBUI_PORT

After a new CT is installed at a terminal, connect-agent.sh lists the agent CTs
in the cluster and asks which to connect; run it again at any time.

--reconfigure upgrades an existing RAG CT to this checkout, or changes its
settings. The database is dumped first and restored if the run fails.
--rotate-keys also replaces the administrator, Open WebUI and internal keys;
agents keep theirs. Nothing is indexed again.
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
ROOTFS_GB=${ROOTFS_GB:-64}
ONBOOT=${ONBOOT:-1}
CT_HOSTNAME=${CT_HOSTNAME:-osr-rag}
OPENWEBUI_PORT=${OPENWEBUI_PORT:-8080}
RAG_WEBUI_ACCESS=${RAG_WEBUI_ACCESS:-}
[[ $mode != create ]] || RAG_WEBUI_ACCESS=${RAG_WEBUI_ACCESS:-all}
PVE_ETC=${PVE_ETC:-/etc/pve}
[[ $PVE_ETC == / ]] || PVE_ETC=${PVE_ETC%/}
# Forwarded only when set here: a plain --reconfigure keeps the CT's values.
kept_env=()
for name in RAG_COLLECTION RAG_EMBEDDING_URL RAG_EMBEDDING_MODEL RAG_URL_ALLOWLIST; do
  [[ -z ${!name+set} ]] || kept_env+=("$name=${!name}")
done
clients_given=${RAG_CLIENT_IPS+set} admins_given=${RAG_ADMIN_CIDRS+set}
RAG_CLIENT_IPS=${RAG_CLIENT_IPS:-}
RAG_ADMIN_CIDRS=${RAG_ADMIN_CIDRS:-}
embedding_key=${RAG_EMBEDDING_API_KEY:-}
unset RAG_EMBEDDING_API_KEY
if (( ! dry_run )); then [[ $(id -u) == 0 ]] || die 'Run as root on the Proxmox host.'; fi

# --- Questions ----------------------------------------------------------------
template_re='^[A-Za-z0-9][A-Za-z0-9._-]*:vztmpl/debian-13-[A-Za-z0-9._-]+_amd64\.tar\.(zst|xz|gz)$'
valid_template() { [[ $1 =~ $template_re ]]; }
valid_name() { [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; }
valid_ips() { local ip; for ip in $1; do pve_valid_ipv4 "$ip" || return 1; done; }
valid_cidrs() { local cidr; for cidr in $1; do pve_valid_cidr "$cidr" || return 1; done; }
valid_url() { [[ -z $1 || $1 =~ ^https?://[A-Za-z0-9][A-Za-z0-9.-]*(:[0-9]{1,5})?/v1$ ]]; }
fw_file='' admitted_clients=''
if [[ $mode == create ]]; then
  pve_ask_router ip
  pve_ask_new_ct RAG
  pve_select_template TEMPLATE "$template_re"
  pve_select_storage STORAGE rootdir "$ROOTFS_GB"
  pve_suggest TEMPLATE 'Debian 13 amd64 template' '' valid_template 'Use a downloaded Debian 13 amd64 template.'
  pve_suggest STORAGE 'Root disk storage' '' valid_name
  pve_ask_network RAG
else
  pve_ask_existing_ct rag-mcp RAG
  pve_valid_ct_id "$CT_ID" || die 'Set a valid CT_ID (>=100).'
  fw_file=$PVE_ETC/firewall/$CT_ID.fw
  if [[ -f $fw_file ]]; then
    admitted_clients=$(rag_fw_sources "$fw_file" osr-rag-client)
    [[ -n $clients_given ]] || RAG_CLIENT_IPS=$admitted_clients
    [[ -n $admins_given ]] || RAG_ADMIN_CIDRS=$(rag_fw_sources "$fw_file" osr-rag-admin)
    # shellcheck disable=SC2034  # read by pve_ask_router
    PVE_ROUTER_SUGGESTION=$(pve_ct_with_ip "$(rag_fw_sources "$fw_file" osr-rag-router)")
  fi
  pve_ask_router
  [[ -n $IP_CIDR || $dry_run == 1 ]] || IP_CIDR=$(pct config "$CT_ID" 2>/dev/null | sed -nE 's/^net0:.*[ ,:]ip=([^,]*).*/\1/p' | head -n1)
fi
# "auto": every agent CT in the cluster, beside those admitted already.
if pve_wants_agents "$RAG_CLIENT_IPS"; then
  RAG_CLIENT_IPS=$(pve_with_agents "$RAG_CLIENT_IPS" "$admitted_clients")
fi
if [[ $mode == create ]]; then
  pve_section 'RAG settings'
  pve_note 'Agents reach the MCP gateway only when their CT address is admitted here and they have a key.'
  if [[ -z $clients_given ]] && pve_asks; then
    pve_scan_agents
    pve_note_agents
    pve_offer RAG_CLIENT_IPS 'Agent CT IPs (space-separated)' "$PVE_AGENT_IPS" valid_ips 'Use IPv4 addresses separated by spaces, or none.'
  fi
  pve_note 'Documents are uploaded and administered through the REST API, from the CT itself or a network you name.'
  if [[ -z $admins_given ]]; then
    # The new CT's own network: the router is admitted whatever is answered.
    lan=''
    ! pve_valid_cidr "$IP_CIDR" || lan=$(rag_network "$IP_CIDR")
    pve_ask RAG_ADMIN_CIDRS 'Networks admitted to the REST API (none for the router only)' "$lan" valid_cidrs 'Use a.b.c.d/nn separated by spaces, or none.'
  fi
elif [[ -z $clients_given ]] && pve_asks; then
  # Asked only when the cluster has an agent CT that is not admitted yet.
  pve_scan_agents
  offer=$(pve_unique_words "$admitted_clients $PVE_AGENT_IPS")
  if [[ $offer != "$(pve_unique_words "$admitted_clients")" ]]; then
    pve_section 'Agents admitted to RAG'
    pve_note "Admitted now: ${admitted_clients:-none}. Enter also admits the new ones."
    pve_note_agents "$admitted_clients"
    RAG_CLIENT_IPS=''
    pve_ask RAG_CLIENT_IPS 'Agent CT IPs (space-separated; none for no agents)' "$offer" valid_ips 'Use IPv4 addresses separated by spaces, or none.'
  fi
fi

# --- Checks -------------------------------------------------------------------
pve_valid_ct_id "$CT_ID" && pve_valid_ct_id "$ROUTER_CT_ID" || die 'Set valid CT_ID and ROUTER_CT_ID (both >=100).'
[[ $CT_ID != "$ROUTER_CT_ID" ]] || die 'RAG and router CT IDs must differ.'
[[ $rotate_keys == false || $mode == reconfigure ]] || die '--rotate-keys needs --reconfigure: a new CT gets new keys anyway.'
valid_ips "$RAG_CLIENT_IPS" || die 'RAG_CLIENT_IPS takes IPv4 addresses separated by spaces.'
valid_cidrs "$RAG_ADMIN_CIDRS" || die 'RAG_ADMIN_CIDRS takes networks such as 192.168.1.0/24, separated by spaces.'
valid_url "${RAG_EMBEDDING_URL:-}" || die 'RAG_EMBEDDING_URL must look like http://host:port/v1.'
[[ -z ${RAG_EMBEDDING_MODEL:-} || $RAG_EMBEDDING_MODEL =~ ^[A-Za-z0-9][A-Za-z0-9._:/+-]*$ ]] || die 'Invalid RAG_EMBEDDING_MODEL.'
[[ $mode != create || -z ${RAG_EMBEDDING_MODEL:-} || -n ${RAG_EMBEDDING_URL:-} || $RAG_EMBEDDING_MODEL == qwen3-embedding-0.6b ]] ||
  die 'RAG_EMBEDDING_MODEL needs RAG_EMBEDDING_URL: the CT itself serves qwen3-embedding-0.6b only.'
[[ $embedding_key =~ ^[A-Za-z0-9._~+/=:-]*$ ]] || die 'RAG_EMBEDDING_API_KEY has characters no bearer key has.'
[[ -z ${RAG_COLLECTION:-} || $RAG_COLLECTION =~ ^[a-z0-9][a-z0-9._-]{0,62}$ ]] || die 'RAG_COLLECTION is 1-63 characters: a-z, 0-9, dot, _ or -.'
[[ ${RAG_URL_ALLOWLIST:-} =~ ^[A-Za-z0-9.\ -]*$ ]] || die 'RAG_URL_ALLOWLIST takes host names separated by spaces.'
[[ -z $RAG_WEBUI_ACCESS || $RAG_WEBUI_ACCESS =~ ^(all|keep)$ ]] || die 'RAG_WEBUI_ACCESS must be all or keep.'
[[ $OPENWEBUI_PORT =~ ^[0-9]{2,5}$ ]] && (( OPENWEBUI_PORT <= 65535 )) || die 'Invalid OPENWEBUI_PORT.'
if [[ $mode == create ]]; then
  valid_name "$BRIDGE" && valid_name "$STORAGE" || die 'Invalid BRIDGE or STORAGE.'
  valid_template "$TEMPLATE" || die 'TEMPLATE must be a downloaded Debian 13 amd64 LXC template.'
  [[ $CT_HOSTNAME =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,61}$ ]] || die 'Invalid CT_HOSTNAME.'
  for number in CORES MEMORY_MB ROOTFS_GB; do [[ ${!number} =~ ^[1-9][0-9]{0,6}$ ]] || die "Invalid $number."; done
  (( ROOTFS_GB >= 16 )) || die 'ROOTFS_GB must be 16 or more.'
  if [[ -z ${RAG_EMBEDDING_URL:-} ]]; then
    (( MEMORY_MB >= 6144 )) || die "MEMORY_MB must be 6144 or more: the CT's embedding model alone uses about 3.3 GB."
  else (( MEMORY_MB >= 2048 )) || die 'MEMORY_MB must be 2048 or more.'; fi
  [[ $SWAP_MB =~ ^(0|[1-9][0-9]*)$ && $ONBOOT =~ ^[01]$ ]] || die 'Invalid SWAP_MB or ONBOOT.'
  [[ -z $VLAN_TAG || $VLAN_TAG =~ ^[1-9][0-9]{0,3}$ ]] || die 'Invalid VLAN_TAG.'
  pve_valid_optional_ipv4 "$NAMESERVER" || die 'Invalid NAMESERVER.'
  pve_valid_ipv4 "$GATEWAY" || die 'Set a static GATEWAY.'
  pve_valid_ipv4 "$ROUTER_IP" || die 'Set ROUTER_IP to the router address.'
  pve_valid_cidr "$IP_CIDR" || die 'Set a static IP_CIDR.'
elif [[ $dry_run == 0 ]]; then
  pve_valid_cidr "$IP_CIDR" || die "CT $CT_ID has no static IPv4 address."
fi
rag_ip=${IP_CIDR%/*}
[[ -z $rag_ip || $rag_ip != "$ROUTER_IP" ]] || die 'RAG and router IP addresses must differ.'
for ip in $RAG_CLIENT_IPS; do [[ $ip != "$rag_ip" ]] || die 'An agent IP address must differ from the RAG IP.'; done
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
root=$(cd -- "$here/../.." && pwd)
units=(osr-rag-api osr-rag-mcp osr-rag-gateway osr-rag-worker osr-rag-embedding)
for file in "$here/install-target.sh" "$here/integrate-webui.py" "$here/webui-save-action.py" "${units[@]/#/$here/}" "$here/../pve-firewall-swap.pl" \
            "$root/tools/webui-model-tools.py" "$root/env/rag.env" "$root/services/rag/requirements.lock" "$root/services/rag/osr_rag/api.py"; do
  [[ -r $file || -r $file.service ]] || die "Missing $file: run this from a full checkout."
done

# --- Plan -----------------------------------------------------------------------
kept() { if [[ $mode == reconfigure && -z ${!1+set} ]]; then echo 'kept from the CT'; else printf '%s\n' "${!1:-$2}"; fi; }
access_label=${RAG_WEBUI_ACCESS:-the recorded choice}
[[ $access_label != keep ]] || access_label=$([[ $mode == create ]] && echo 'admin-only until you grant it in Open WebUI' || echo 'left as it is set in Open WebUI')
[[ $access_label != all ]] || access_label='all users, each with a private collection beside the shared ones'
pve_summary "RAG: $mode"
pve_row 'Router' "CT $ROUTER_CT_ID${ROUTER_IP:+ at $ROUTER_IP}"
if [[ $mode == create ]]; then
  pve_row 'RAG CT' "$CT_ID ($CT_HOSTNAME), $CORES cores, $MEMORY_MB MiB, $ROOTFS_GB GiB on $STORAGE"
  pve_row 'Template' "$TEMPLATE"
  pve_row 'Network' "$IP_CIDR via $GATEWAY on $BRIDGE${VLAN_TAG:+ (VLAN $VLAN_TAG)}"
else
  pve_row 'RAG CT' "$CT_ID at ${IP_CIDR:-<existing address>}"
fi
pve_row 'Embeddings' "$(kept RAG_EMBEDDING_URL "Qwen3-Embedding-0.6B on the CT's CPU")"
pve_row 'First collection' "$(kept RAG_COLLECTION shared)"
pve_row 'Agents admitted (8091)' "${RAG_CLIENT_IPS:-none}"
pve_row 'REST API admitted (8090)' "router${RAG_ADMIN_CIDRS:+, $RAG_ADMIN_CIDRS}"
pve_row 'Open WebUI access' "$access_label"
[[ $rotate_keys == false ]] || pve_row 'Keys' 'replace the administrator, Open WebUI and internal keys'
pve_confirm "$( [[ $mode == create ]] && echo "Create RAG CT $CT_ID?" || echo "Reconfigure RAG CT $CT_ID?")"
if (( dry_run )); then
  printf 'Would %s RAG CT %s%s, then register its MCP tools in router CT %s.\n' "$mode" "$CT_ID" "${rag_ip:+ at $rag_ip}" "$ROUTER_CT_ID"
  printf 'Would set these firewall rules in %s/firewall/%s.fw:\n' "$PVE_ETC" "$CT_ID"
  rag_rules "${ROUTER_IP:-<router address>}" "$RAG_ADMIN_CIDRS" "$RAG_CLIENT_IPS"
  [[ $rotate_keys == false ]] || printf 'Would replace the administrator, Open WebUI and internal keys.\n'
  [[ $mode != reconfigure ]] || printf 'Not checked by a dry run: CT %s must be running and tagged rag-mcp.\n' "$CT_ID"
  exit 0
fi

# --- Everything that can fail early, before a CT exists -------------------------
for tool in pct pvesh pvesm perl tar; do command -v "$tool" >/dev/null || die "Missing $tool"; done
if [[ $mode == reconfigure ]]; then
  pct status "$CT_ID" 2>/dev/null | grep -q 'status: running' || die "RAG CT $CT_ID is not running."
  pct config "$CT_ID" 2>/dev/null | sed -n 's/^tags:[[:space:]]*//p' | head -n1 | tr ';, ' '\n\n\n' | grep -qx rag-mcp ||
    die "CT $CT_ID has no rag-mcp tag. Check pct config $CT_ID and select the RAG CT."
  if [[ -z $RAG_WEBUI_ACCESS ]]; then
    RAG_WEBUI_ACCESS=$(pct exec "$CT_ID" -- sed -n 1p /etc/osr-rag/webui-access 2>/dev/null | tr -d '\r\n ' || true)
  fi
fi
[[ $RAG_WEBUI_ACCESS == all ]] || RAG_WEBUI_ACCESS=keep
pct status "$ROUTER_CT_ID" 2>/dev/null | grep -q 'status: running' || die "Router CT $ROUTER_CT_ID is not running."
route_ip=$(pct exec "$ROUTER_CT_ID" -- ip -4 route get "$rag_ip" | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -n1)
pve_valid_ipv4 "$route_ip" || die "Cannot detect the address router CT $ROUTER_CT_ID reaches $rag_ip from."
[[ -z $ROUTER_IP || $ROUTER_IP == "$route_ip" ]] || die "ROUTER_IP=$ROUTER_IP, but router CT $ROUTER_CT_ID reaches $rag_ip from $route_ip."
ROUTER_IP=$route_ip
if [[ -z ${OPENWEBUI_ADMIN_TOKEN:-} ]]; then
  [[ ${NONINTERACTIVE:-false} != true && -t 0 ]] || die 'Set OPENWEBUI_ADMIN_TOKEN to register the MCP tools in Open WebUI.'
  printf '\n== Open WebUI ==\n' >&2
  IFS= read -r -s -p '  Open WebUI admin API key (required, not shown): ' OPENWEBUI_ADMIN_TOKEN || die 'No Open WebUI admin key was entered.'
  printf '\n' >&2
  [[ -n $OPENWEBUI_ADMIN_TOKEN ]] || die 'The Open WebUI admin key is required.'
fi
stage=$(mktemp -d "${TMPDIR:-/tmp}/rag-target.XXXXXX")
router_stage=/root/rag-integration-$$ router_staged=false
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
router_staged=true
pct exec "$ROUTER_CT_ID" -- install -d -m 0700 "$router_stage"
pct push "$ROUTER_CT_ID" "$here/integrate-webui.py" "$router_stage/integrate-webui.py" --perms 0600
pct push "$ROUTER_CT_ID" "$here/webui-save-action.py" "$router_stage/webui-save-action.py" --perms 0600
pct push "$ROUTER_CT_ID" "$stage/admin-token" "$router_stage/admin-token" --perms 0600
pct exec "$ROUTER_CT_ID" -- python3 "$router_stage/integrate-webui.py" --check "http://127.0.0.1:$OPENWEBUI_PORT" "$router_stage/admin-token"
# One archive with fixed times and owners: the same files give the same release.
tar -C "$root/services/rag" --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner --mode='u=rwX,go=rX' \
  --exclude=__pycache__ --exclude='*.pyc' -cf "$stage/app.tar" osr_rag

# --- The CT and its firewall -----------------------------------------------------
fw_file=$PVE_ETC/firewall/$CT_ID.fw
rules=$(rag_rules "$ROUTER_IP" "$RAG_ADMIN_CIDRS" "$RAG_CLIENT_IPS")
if [[ $mode == create ]]; then
  [[ ! -e $fw_file ]] || die "Refusing to replace $fw_file"
  pvesh get /cluster/nextid --vmid "$CT_ID" >/dev/null 2>&1 || die "CT $CT_ID already exists."
  [[ -r $(pvesm path "$TEMPLATE") ]] || die "Template is unreadable: $TEMPLATE"
  net="name=eth0,bridge=$BRIDGE,ip=$IP_CIDR,gw=$GATEWAY,firewall=1"
  [[ -z $VLAN_TAG ]] || net+=",tag=$VLAN_TAG"
  create=(pct create "$CT_ID" "$TEMPLATE" --hostname "$CT_HOSTNAME" --ostype debian
    --unprivileged 1 --features nesting=1 --cores "$CORES" --memory "$MEMORY_MB"
    --swap "$SWAP_MB" --rootfs "$STORAGE:$ROOTFS_GB" --net0 "$net"
    --onboot "$ONBOOT" --tags 'ai;ai-tools;osr-target;rag-mcp'
    --description 'RAG and MCP document retrieval for Open Smart Router')
  [[ -z $NAMESERVER ]] || create+=(--nameserver "$NAMESERVER")
  (umask 022; "${create[@]}")
  # Before the first start, so that no port is ever open to the network.
  printf '[OPTIONS]\nenable: 1\npolicy_in: DROP\npolicy_out: ACCEPT\n\n[RULES]\n%s\n' "$rules" > "$fw_file"
  pct start "$CT_ID"
else
  pve_ensure_tags "$CT_ID" ai ai-tools osr-target rag-mcp
  if [[ -f $fw_file ]]; then
    result=0
    rag_fw_update "$fw_file" "$rules" "$stage" "$CT_ID" "$PVE_ETC" "$here/../pve-firewall-swap.pl" || result=$?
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
  printf 'Warning: the Proxmox datacenter firewall is off, so the rules in %s do not apply. Keys still protect both ports.\n' "$fw_file" >&2
fi
for attempt in {1..60}; do
  if pct exec "$CT_ID" -- sh -c 'test -d /run/systemd/system && ip route show default | grep -q . && getent hosts deb.debian.org >/dev/null' 2>/dev/null; then break; fi
  (( attempt < 60 )) || die 'The RAG CT did not get network and systemd readiness.'
  sleep 2
done

# --- The guest ---------------------------------------------------------------------
deploy=/root/rag-mcp-deploy
pct exec "$CT_ID" -- install -d -m 0700 "$deploy"
pct push "$CT_ID" "$stage/app.tar" "$deploy/app.tar" --perms 0600
pct push "$CT_ID" "$root/services/rag/requirements.lock" "$deploy/requirements.lock" --perms 0600
pct push "$CT_ID" "$root/env/rag.env" "$deploy/rag.env" --perms 0600
pct push "$CT_ID" "$here/install-target.sh" "$deploy/install-target.sh" --perms 0600
for unit in "${units[@]}"; do pct push "$CT_ID" "$here/$unit.service" "$deploy/$unit.service" --perms 0600; done
if [[ -n $embedding_key ]]; then
  printf '%s\n' "$embedding_key" > "$stage/embedding-key"
  pct push "$CT_ID" "$stage/embedding-key" "$deploy/embedding-key" --perms 0600
fi
pct exec "$CT_ID" -- env "RAG_ROTATE_KEYS=$rotate_keys" "${kept_env[@]}" bash "$deploy/install-target.sh"
# Recorded before Open WebUI is touched: a rerun after a failure there keeps it.
pct exec "$CT_ID" -- sh -c 'umask 022; printf "%s\n" "$1" > /etc/osr-rag/webui-access' sh "$RAG_WEBUI_ACCESS" ||
  printf 'Could not record RAG_WEBUI_ACCESS=%s in CT %s; give it again on the next reconfigure.\n' "$RAG_WEBUI_ACCESS" "$CT_ID" >&2

# --- Open WebUI -----------------------------------------------------------------------
webui_failed() {
  die "$1
The RAG service itself is running. Rerun this provisioner with --reconfigure (without --rotate-keys): it registers
Open WebUI with the key the service has now.$([[ $rotate_keys == false ]] || printf ' Until then Open WebUI holds a key that no longer works.')"
}
pct exec "$ROUTER_CT_ID" -- curl -fsS --max-time 10 "http://$rag_ip:8091/health" >/dev/null ||
  webui_failed 'The router CT cannot reach the MCP gateway; check the CT firewall.'
pct exec "$CT_ID" -- cat /etc/osr-rag/openwebui-key > "$stage/key"
[[ -s $stage/key ]] || webui_failed 'The RAG CT has no Open WebUI key.'
pct push "$ROUTER_CT_ID" "$stage/key" "$router_stage/key" --perms 0600
button_missing=false
pct exec "$ROUTER_CT_ID" -- python3 "$router_stage/integrate-webui.py" "--access=$RAG_WEBUI_ACCESS" \
  "http://127.0.0.1:$OPENWEBUI_PORT" "$router_stage/admin-token" "$router_stage/key" "http://$rag_ip:8091" || {
  # 3: the tools are registered; only the "Save to my documents" button is not.
  (( $? == 3 )) || webui_failed 'Open WebUI did not take the connection.'
  button_missing=true
}
# Registered tools are only available: a chat starts with those its model lists.
pct push "$ROUTER_CT_ID" "$root/tools/webui-model-tools.py" "$router_stage/webui-model-tools.py" --perms 0600 &&
  pct exec "$ROUTER_CT_ID" -- python3 "$router_stage/webui-model-tools.py" "http://127.0.0.1:$OPENWEBUI_PORT" \
    "$router_stage/admin-token" osr-rag ||
  printf 'Warning: the OSR Knowledge tools are available, but not switched on for every model (above). Retry: bash tools/webui-model-tools.sh\n' >&2

# Read by tools/upgrade-all.sh: the router this CT belongs to.
pct exec "$CT_ID" -- sh -c 'umask 022; printf "ROUTER_URL=http://%s\n" "$1" > /etc/osr-rag/provision' sh "$ROUTER_IP" || true

printf '\nREST API: http://%s:8090; MCP: http://%s:8091/mcp\n' "$rag_ip" "$rag_ip"
printf 'Administrator key: pct exec %s -- cat /etc/osr-rag/admin-api-key\n' "$CT_ID"
[[ $RAG_WEBUI_ACCESS == all ]] ||
  printf 'The OSR Knowledge tools are admin-only in Open WebUI until you grant them (Admin Settings > External Tools), or rerun with RAG_WEBUI_ACCESS=all.\n'
printf 'Uploading documents and adding Git sources: targets/rag-mcp/README.md\n'
# A new RAG CT: offer it to the agents already in the cluster. The OSR
# installer does this itself, once every target of its run is installed.
if [[ $mode == create ]] && pve_asks; then
  unstage   # the admin key does not wait in the router CT for an answer
  bash "$here/connect-agent.sh" "$CT_ID" ||
    printf 'Warning: not every agent was connected (above). The RAG CT itself is installed.\n' >&2
else
  printf 'Connect agents to it: bash targets/rag-mcp/connect-agent.sh\n'
fi
# Last, so that it is seen. Not a failure: upgrade-all would roll the CT back.
[[ $button_missing == false ]] ||
  printf '\nWARNING: the "Save to my documents" button is NOT set up in Open WebUI (reason above). The RAG service and tools are. Fix it, then rerun with --reconfigure.\n' >&2
