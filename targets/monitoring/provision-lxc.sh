#!/usr/bin/env bash
# Run on the Proxmox host: create (or reconfigure) the monitoring CT, a Debian
# 13 container with Prometheus, Grafana and ntfy that watches the router and
# every OSR target, and alerts through ntfy. Never deletes or replaces a CT.
set -Eeuo pipefail
umask 077
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
warn() { printf 'Warning: %s\n' "$*" >&2; }
source "$here/pve-select.sh"

usage() {
  cat <<'USAGE'
Usage: bash targets/monitoring/provision-lxc.sh [--dry-run] [--reconfigure | --refresh-targets]

Creates an unprivileged Debian 13 CT (tags ai;ai-tools;osr-target;monitoring)
and runs install-target.sh in it: Prometheus, the blackbox exporter, the
Proxmox VE exporter, Grafana (port 3000) and ntfy (NTFY_PORT, default 80).

What it watches:
  - every service endpoint of the router CT (tag osr-router) and of each CT
    tagged osr-target, found from the cluster's CT configurations
  - the router's /metrics (requests, errors, latency, model servers), with the
    router's API key read from the router CT
  - each TrashCanAI CT's llama.cpp metrics (speed, tokens, the loaded preset),
    with its API key read from the CT
  - every node, guest and storage through the Proxmox VE API, with a read-only
    API token (PVEAuditor) it creates: osr-monitoring@pve!prometheus
  - this host's CPU/GPU temperatures, when the OSR temperature exporter runs here
Grafana alerts (22 rules: services down, router errors, full disks, stopped
CTs, heat, ...) are published to ntfy topic NTFY_TOPIC; subscribe with the ntfy
app as user "alerts" (password printed at the end, and by
`pct exec <CT> -- osr-monitoring-login`).

Settings (environment; defaults shown):
  CT_ID=<next free>  CT_HOSTNAME=monitoring  CORES=2  MEMORY_MB=2048  ROOTFS_GB=32
  TEMPLATE=<Debian 13 amd64 template>  STORAGE=<rootdir storage>
  BRIDGE=vmbr0  IP_CIDR=<a.b.c.d/nn>  GATEWAY=<a.b.c.d>
  MONITORING_ACCESS_CIDR=<the CT's subnet>  who may open Grafana and ntfy
  ROUTER_CT_ID=<the CT tagged osr-router>   none: no router metrics
  PVE_EXPORTER=true  PVE_API_HOST=<this host's address on BRIDGE>  PVE_ROTATE_TOKEN=false
  TEMPERATURE=auto   (false: do not scrape this host's temperature exporter)
  MONITORING_PROBE_FIREWALL=true   add a probe rule (from this CT only, marked
                     "# osr-monitoring-probe") to target CTs whose firewall drops inbound
  MONITORING_ALLOW_UNFIREWALLED=true   install with a warning while the Proxmox
                     datacenter firewall is off; false: refuse (for that run only)
  MONITORING_EXTRA_PROBES='name=http://host:port/path name2=tcp://host:port'
  NTFY_PORT=80  NTFY_TOPIC=osr-alerts  NTFY_UPSTREAM_BASE_URL=  (https://ntfy.sh for the iOS app)
  PROMETHEUS_RETENTION=30d  PROMETHEUS_RETENTION_SIZE=8GB  SCRAPE_INTERVAL=30s
  GRAFANA_VERSION=<newest>  GRAFANA_KEY_FINGERPRINT=<40 hex digits>
--reconfigure reruns the install in the existing CT with its recorded settings
(environment values win): after a key rotation, new targets, or to
repair. --refresh-targets only rediscovers the CTs and replaces the probe list
(and the probe firewall rules): run it after adding or removing a target.
--dry-run validates and prints the plan without changing anything.
USAGE
}

dry_run=0 mode=create
for arg in "$@"; do
  case $arg in
    --dry-run) dry_run=1 ;;
    --reconfigure) [[ $mode == create ]] || die 'Use one of --reconfigure and --refresh-targets.'; mode=reconfigure ;;
    --refresh-targets) [[ $mode == create ]] || die 'Use one of --reconfigure and --refresh-targets.'; mode=refresh ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
done

CT_ID=${CT_ID:-}; TEMPLATE=${TEMPLATE:-}; STORAGE=${STORAGE:-}
IP_CIDR=${IP_CIDR:-}; GATEWAY=${GATEWAY:-}; BRIDGE=${BRIDGE:-vmbr0}
CT_HOSTNAME=${CT_HOSTNAME:-monitoring}; CORES=${CORES:-2}; MEMORY_MB=${MEMORY_MB:-2048}; ROOTFS_GB=${ROOTFS_GB:-32}
MONITORING_ACCESS_CIDR=${MONITORING_ACCESS_CIDR:-}
ROUTER_CT_ID=${ROUTER_CT_ID:-}
PVE_EXPORTER=${PVE_EXPORTER:-}
PVE_API_HOST=${PVE_API_HOST:-}
PVE_ROTATE_TOKEN=${PVE_ROTATE_TOKEN:-false}
TEMPERATURE=${TEMPERATURE:-}
MONITORING_PROBE_FIREWALL=${MONITORING_PROBE_FIREWALL:-}
MONITORING_EXTRA_PROBES=${MONITORING_EXTRA_PROBES:-}
NTFY_PORT=${NTFY_PORT:-}; NTFY_TOPIC=${NTFY_TOPIC:-}; NTFY_UPSTREAM_BASE_URL=${NTFY_UPSTREAM_BASE_URL:-}
PROMETHEUS_RETENTION=${PROMETHEUS_RETENTION:-}; PROMETHEUS_RETENTION_SIZE=${PROMETHEUS_RETENTION_SIZE:-}
SCRAPE_INTERVAL=${SCRAPE_INTERVAL:-}
GRAFANA_VERSION=${GRAFANA_VERSION:-}; GRAFANA_KEY_FINGERPRINT=${GRAFANA_KEY_FINGERPRINT:-}
readonly PVE_TOKEN_USER=osr-monitoring@pve
PVE_TOKEN_NAME=${PVE_TOKEN_NAME:-}
# Not recorded: CTs installed while false was the default have a false in their
# provision.env that nobody chose.
MONITORING_ALLOW_UNFIREWALLED=${MONITORING_ALLOW_UNFIREWALLED:-true}
# Host paths, overridable for the tests only.
PVE_ETC=${PVE_ETC:-/etc/pve}
PVE_NODES_DIR=${PVE_NODES_DIR:-$PVE_ETC/nodes}
PVE_FW_DIR=${PVE_FW_DIR:-$PVE_ETC/firewall}
TEMP_EXPORTER_UNIT=${TEMP_EXPORTER_UNIT:-/etc/systemd/system/osr-temperature-exporter.service}
TEMP_EXPORTER_DIR=${TEMP_EXPORTER_DIR:-/etc/osr-temperature-exporter}
TEMP_EXPORTER_BIN=${TEMP_EXPORTER_BIN:-/usr/local/libexec/osr-temperature-exporter.py}
# The CT configurations pve-select.sh reads (this node's, unless upgrade-all.sh
# gives the whole cluster's).
PVE_LXC_DIR=${PVE_LXC_DIR:-$PVE_ETC/lxc}
export PVE_LXC_DIR
FW_WEB_MARK='# osr-monitoring-web'

valid_bool() { [[ $1 == true || $1 == false ]]; }
valid_optional_ct() { [[ -z $1 ]] || pve_valid_ct_id "$1"; }
valid_router_choice() { [[ $1 == none ]] || pve_valid_ct_id "$1"; }
valid_port() { [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && (( $1 <= 65535 )); }
valid_topic() { [[ $1 =~ ^[A-Za-z0-9_-]{1,64}$ ]]; }
valid_extra_probes() {
  local entry
  for entry in $1; do
    [[ $entry =~ ^[a-z0-9][a-z0-9-]{0,62}=(https?://[A-Za-z0-9.-]+:[0-9]{1,5}(/[^[:space:]]*)?|tcp://[A-Za-z0-9.-]+:[0-9]{1,5})$ ]] || return 1
  done
}
host_ip_on() { { ip -4 -o addr show dev "$1" 2>/dev/null || true; } | awk 'NR == 1 { split($4, a, "/"); print a[1] }'; }

# CT firewall rules apply only while the datacenter firewall is on: without it
# Grafana and ntfy would answer everyone, whatever MONITORING_ACCESS_CIDR says.
datacenter_firewall_on() {
  [[ -r $PVE_FW_DIR/cluster.fw ]] &&
    awk '/^\[/ { s = toupper($0) } s == "[OPTIONS]" && /^enable:[[:space:]]*1[[:space:]]*$/ { on = 1 } END { exit !on }' \
      "$PVE_FW_DIR/cluster.fw"
}
# ct_place ID: "CT 150 (router) on node pve1", as far as the cluster's CT
# configurations tell; just "CT 150" otherwise.
ct_place() {
  local conf name=''
  for conf in "$PVE_NODES_DIR"/*/lxc/"$1".conf; do
    [[ -f $conf ]] || continue
    name=$(awk '/^\[/ { exit } $1 == "hostname:" { print $2; exit }' "$conf")
    conf=${conf%/lxc/*}
    printf 'CT %s%s on node %s\n' "$1" "${name:+ ($name)}" "${conf##*/}"
    return 0
  done
  printf 'CT %s\n' "$1"
}
# node_at IP: the name of the cluster node with that address, or nothing.
node_at() {
  python3 - "$PVE_ETC/.members" "$1" <<'PY' 2>/dev/null || true
import json, sys
for name, info in json.load(open(sys.argv[1])).get("nodelist", {}).items():
    if info.get("ip") == sys.argv[2]: print(name)
PY
}

# recorded KEY: a value the existing CT recorded (installer settings, then
# this provisioner's own choices), or nothing.
declare -A RECORDED=()
read_recorded() {
  local line
  while IFS= read -r line; do
    [[ $line =~ ^([A-Z][A-Z0-9_]*)=(.*)$ ]] && RECORDED[${BASH_REMATCH[1]}]=${BASH_REMATCH[2]}
  done < <(pct exec "$CT_ID" -- sh -c 'cat /etc/monitoring-target/settings /etc/monitoring-target/provision.env 2>/dev/null' </dev/null | tr -d '\r')
}
take_recorded() {  # take_recorded VAR...: unset VARs take the CT's recorded value
  local var
  for var in "$@"; do
    [[ -n ${!var:-} || -z ${RECORDED[$var]+x} ]] || printf -v "$var" '%s' "${RECORDED[$var]}"
  done
}

# --- Which CT ---------------------------------------------------------------------------
if [[ $mode != create ]]; then
  pve_ask_existing_ct monitoring Monitoring "$([[ $mode == refresh ]] && echo refresh || echo reconfigure)"
  pve_valid_ct_id "$CT_ID" || die 'CT_ID must be a Proxmox ID of 100 or more.'
  IP_CIDR=${IP_CIDR:-$(pve_ct_net "$CT_ID" cidr)}
  GATEWAY=${GATEWAY:-$(pve_ct_net "$CT_ID" gw)}
  if (( ! dry_run )); then
    [[ $EUID == 0 ]] || die 'Run on the Proxmox host as root.'
    command -v pct >/dev/null || die 'pct is required.'
    # Before the rename the project was Ollama Smart Router; a CT made by hand may say neither.
    pct config "$CT_ID" | grep -qE '^description: (OSR monitoring|Monitoring for (Open|Ollama) Smart Router)' ||
      die "CT $CT_ID is not the OSR monitoring target."
    pct config "$CT_ID" | grep -qE '^net0: .*(,|[[:space:]])firewall=1(,|$)' ||
      die "CT $CT_ID must have net0 firewall=1 before its access range can be enforced."
    pct status "$CT_ID" | grep -q running || die "Monitoring CT $CT_ID must be running."
    read_recorded
    # Settings that are not asked keep their recorded value; the asked ones
    # offer it as the default below, so Enter keeps it.
    take_recorded TEMPERATURE MONITORING_EXTRA_PROBES NTFY_UPSTREAM_BASE_URL PROMETHEUS_RETENTION \
      PROMETHEUS_RETENTION_SIZE SCRAPE_INTERVAL GRAFANA_VERSION PVE_TOKEN_NAME
  fi
  [[ -n $IP_CIDR ]] || die "CT $CT_ID has no static IPv4 address in net0."
else
  pve_ask_new_ct Monitoring
  pve_valid_ct_id "$CT_ID" || die 'CT_ID must be a Proxmox ID of 100 or more.'
  pve_select_template TEMPLATE ':vztmpl/debian-13-.*amd64.*\.tar\.(zst|gz|xz)$'
  pve_select_storage STORAGE rootdir "$ROOTFS_GB"
  pve_prompt_required TEMPLATE 'Debian 13 amd64 template'
  pve_prompt_required STORAGE 'Root disk storage'
  [[ $TEMPLATE =~ ^[A-Za-z0-9_-]+:vztmpl/debian-13-[A-Za-z0-9._-]+amd64[A-Za-z0-9._-]*\.tar\.(zst|gz|xz)$ ]] ||
    die 'Use a Debian 13 amd64 template (the Proxmox VE exporter is locked for its Python 3.13).'
  [[ $STORAGE =~ ^[A-Za-z0-9_-]+$ ]] || die 'Invalid storage.'
  pve_ask_network Monitoring
fi
PVE_TOKEN_NAME=${PVE_TOKEN_NAME:-prometheus}
[[ $PVE_TOKEN_NAME =~ ^[A-Za-z][A-Za-z0-9._-]*$ ]] || die 'Invalid PVE_TOKEN_NAME.'
pve_valid_cidr "$IP_CIDR" || die "Invalid IP_CIDR: $IP_CIDR"
pve_valid_ipv4 "$GATEWAY" || die "Invalid GATEWAY: $GATEWAY"
MONITORING_IP=${IP_CIDR%/*}
[[ $BRIDGE =~ ^[A-Za-z0-9_.-]+$ && $CT_HOSTNAME =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ ]] || die 'Invalid BRIDGE or CT_HOSTNAME.'
for value in "$CORES" "$MEMORY_MB" "$ROOTFS_GB"; do
  [[ $value =~ ^[1-9][0-9]{0,6}$ ]] || die 'CORES, MEMORY_MB and ROOTFS_GB must be positive integers.'
done
(( MEMORY_MB >= 1024 )) || die 'MEMORY_MB must be at least 1024 (Grafana and Prometheus share it).'
(( ROOTFS_GB >= 8 )) || die 'ROOTFS_GB must be at least 8.'

# --- Settings ---------------------------------------------------------------------------
subnet=$(python3 -c 'import ipaddress, sys; print(ipaddress.IPv4Interface(sys.argv[1]).network)' "$IP_CIDR")
if [[ $mode != refresh ]]; then
  firewall_on=true; datacenter_firewall_on || firewall_on=false
  pve_section 'Who can open Grafana and ntfy'
  [[ $mode != reconfigure ]] || pve_note "Values in [brackets] here and below are what CT $CT_ID uses now, or the default. Enter keeps them."
  pve_note "One IPv4 range may open Grafana (http://$MONITORING_IP:3000) and ntfy, which sends alerts to phones."
  pve_note 'It must cover your computers, and your phones on Wi-Fi or a VPN. Others are blocked by the CT firewall.'
  if ! $firewall_on; then
    pve_note 'NOT ENFORCED NOW: the Proxmox datacenter firewall is off, so any address that reaches the CT can'
    pve_note 'open both. The range is saved and applies once that firewall is on.'
  fi
  pve_ask MONITORING_ACCESS_CIDR "Range allowed to open Grafana and ntfy on $MONITORING_IP (a.b.c.d/nn)" "${RECORDED[MONITORING_ACCESS_CIDR]:-$subnet}" pve_valid_cidr \
    'Use a.b.c.d/nn, e.g. 192.168.1.0/24.'
fi

# A refresh only rediscovers: the scrape sources stay as installed.
if [[ $mode != refresh ]]; then
  pve_section 'Router metrics'
  router_suggestion=$(pve_tagged_ct osr-router)
  # A recorded empty router means none was chosen.
  if [[ -n ${RECORDED[ROUTER_CT_ID]+x} ]]; then router_suggestion=${RECORDED[ROUTER_CT_ID]:-none}; fi
  pve_note "Fills the Open Smart Router dashboard and its alerts from the router's /metrics page."
  pve_note "The router's API key is read from its CT."
  [[ ${router_suggestion:-none} == none ]] || pve_note "Suggested router: $(ct_place "$router_suggestion")."
  pve_note 'none: that dashboard stays empty; the router is still checked for being up.'
  pve_ask ROUTER_CT_ID 'CT ID of the router to collect metrics from, or none' "${router_suggestion:-none}" \
    valid_router_choice 'Use the router CT ID, or none.'
  [[ $ROUTER_CT_ID == none ]] && ROUTER_CT_ID=''
  valid_optional_ct "$ROUTER_CT_ID" || die "Invalid ROUTER_CT_ID: $ROUTER_CT_ID"

  pve_section 'Proxmox VE metrics'
  pve_note 'Fills the OSR Proxmox dashboard: CPU, memory, disk and network of every node, CT and VM, and storage.'
  pve_note "Uses the API token $PVE_TOKEN_USER!$PVE_TOKEN_NAME (role PVEAuditor: it can read, not change anything)."
  pve_note 'The token this CT already has is kept; without one, it is created.'
  pve_ask_yes_no PVE_EXPORTER 'Collect metrics from every Proxmox node through the Proxmox VE API?' "${RECORDED[PVE_EXPORTER]:-true}"
  valid_bool "$PVE_EXPORTER" || die 'PVE_EXPORTER must be true or false.'
  if [[ $PVE_EXPORTER == true ]]; then
    default_api=${RECORDED[PVE_API_HOST]:-$(host_ip_on "$BRIDGE")}
    default_node=$(node_at "$default_api")
    pve_section 'Proxmox node that answers for the cluster'
    pve_note "Cluster-wide metrics are read from this one node (port 8006), so pick one that is always on."
    pve_note "Each node's own metrics are read from that node, whichever you pick."
    [[ -z $default_node ]] || pve_note "$default_api is node $default_node."
    pve_ask PVE_API_HOST 'IPv4 address of that Proxmox node' "$default_api" pve_valid_ipv4 'Use an IPv4 address.'
  fi
fi
PVE_EXPORTER=${PVE_EXPORTER:-${RECORDED[PVE_EXPORTER]:-false}}
TEMPERATURE=${TEMPERATURE:-auto}
[[ $TEMPERATURE == auto || $TEMPERATURE == false ]] || die 'TEMPERATURE must be auto or false.'
pve_section 'Firewalls of the monitored CTs'
pve_note "CT $CT_ID checks that each service is up by connecting to it from $MONITORING_IP."
pve_note 'A CT whose own firewall drops inbound traffic needs a rule for that, or its services show as down.'
pve_note "Yes: in those CTs only, add one rule per checked port that lets in $MONITORING_IP and nobody else."
pve_note 'No: leave the firewalls of all monitored CTs as they are.'
pve_ask_yes_no MONITORING_PROBE_FIREWALL "Add rules for $MONITORING_IP to the monitored CTs whose firewall would block it?" \
  "${RECORDED[MONITORING_PROBE_FIREWALL]:-true}"
valid_bool "$MONITORING_PROBE_FIREWALL" || die 'MONITORING_PROBE_FIREWALL must be true or false.'
valid_bool "$PVE_ROTATE_TOKEN" || die 'PVE_ROTATE_TOKEN must be true or false.'
valid_bool "$MONITORING_ALLOW_UNFIREWALLED" || die 'MONITORING_ALLOW_UNFIREWALLED must be true or false.'
valid_extra_probes "$MONITORING_EXTRA_PROBES" ||
  die 'MONITORING_EXTRA_PROBES takes space-separated name=http://host:port/path or name=tcp://host:port entries.'

if [[ $mode != refresh ]]; then
  pve_section 'Alerts on phones (ntfy)'
  pve_note "The ntfy server in CT $CT_ID sends the alerts to the ntfy app, which subscribes to its address and a topic."
  [[ $mode != reconfigure ]] || pve_note 'After changing the port or the topic, every phone has to subscribe again.'
  pve_ask NTFY_PORT "TCP port of the ntfy server on $MONITORING_IP (80: no port needed in the address)" "${RECORDED[NTFY_PORT]:-80}" valid_port 'Use a TCP port.'
  pve_ask NTFY_TOPIC 'ntfy topic the alerts are sent to (the name phones subscribe to)' "${RECORDED[NTFY_TOPIC]:-osr-alerts}" valid_topic 'Letters, digits, - and _.'
  PROMETHEUS_RETENTION=${PROMETHEUS_RETENTION:-30d}
  PROMETHEUS_RETENTION_SIZE=${PROMETHEUS_RETENTION_SIZE:-8GB}
  SCRAPE_INTERVAL=${SCRAPE_INTERVAL:-30s}
fi
NTFY_PORT=${NTFY_PORT:-80}; NTFY_TOPIC=${NTFY_TOPIC:-osr-alerts}

# The guest validates every value it receives; a dry run asks it now.
guest_env=("MONITORING_IP=$MONITORING_IP" "NTFY_PORT=$NTFY_PORT" "NTFY_TOPIC=$NTFY_TOPIC"
           "NTFY_UPSTREAM_BASE_URL=$NTFY_UPSTREAM_BASE_URL" "PROMETHEUS_RETENTION=${PROMETHEUS_RETENTION:-30d}"
           "PROMETHEUS_RETENTION_SIZE=${PROMETHEUS_RETENTION_SIZE:-8GB}" "SCRAPE_INTERVAL=${SCRAPE_INTERVAL:-30s}"
           "GRAFANA_VERSION=$GRAFANA_VERSION" "GRAFANA_KEY_FINGERPRINT=$GRAFANA_KEY_FINGERPRINT")
[[ $mode == refresh ]] || env "${guest_env[@]}" bash "$here/install-target.sh" --dry-run >/dev/null

if [[ $mode != refresh ]] && ! $firewall_on; then
  if [[ $MONITORING_ALLOW_UNFIREWALLED == true ]]; then
    warn "The Proxmox datacenter firewall is off: Grafana and ntfy will be reachable from everywhere, not only $MONITORING_ACCESS_CIDR. To stop here instead of continuing, run with MONITORING_ALLOW_UNFIREWALLED=false."
  else
    die "The Proxmox datacenter firewall is off ($PVE_FW_DIR/cluster.fw has no 'enable: 1'), so the CT's rules would not apply and Grafana and ntfy would answer everyone. Turn it on (first put your computer's address in an IPSet named management, or you may lose the web UI and SSH; then Datacenter > Firewall > Options), or leave out MONITORING_ALLOW_UNFIREWALLED=false to accept that."
  fi
fi

pve_summary "Monitoring: $mode"
if [[ $mode == create ]]; then
  pve_row 'Monitoring CT' "new CT $CT_ID ($CT_HOSTNAME) at $IP_CIDR"
  pve_row 'Size' "$CORES cores, $MEMORY_MB MB, $ROOTFS_GB GB on $STORAGE"
else
  pve_row 'Monitoring CT' "$(ct_place "$CT_ID") at $IP_CIDR"
fi
if [[ $mode != refresh ]]; then
  ntfy_url=http://$MONITORING_IP; [[ $NTFY_PORT == 80 ]] || ntfy_url+=:$NTFY_PORT
  api_node=$(node_at "$PVE_API_HOST")
  pve_row 'Grafana' "http://$MONITORING_IP:3000"
  pve_row 'Alerts' "ntfy at $ntfy_url, topic $NTFY_TOPIC"
  pve_row 'Grafana and ntfy from' "$MONITORING_ACCESS_CIDR$($firewall_on || echo ' (not enforced: the datacenter firewall is off)')"
  pve_row 'Router metrics' "$([[ -z $ROUTER_CT_ID ]] || ct_place "$ROUTER_CT_ID")"
  pve_row 'Proxmox VE metrics' "$([[ $PVE_EXPORTER != true ]] || echo "every node; cluster data from $PVE_API_HOST${api_node:+ (node $api_node)}")"
  pve_row 'Metrics kept' "$PROMETHEUS_RETENTION or $PROMETHEUS_RETENTION_SIZE, whichever is reached first"
fi
pve_row 'Monitored CT firewalls' "$([[ $MONITORING_PROBE_FIREWALL == true ]] && echo "let in $MONITORING_IP where they would block it" || echo 'left as they are')"
case $mode in
  create) question="Create monitoring CT $CT_ID with these settings?" ;;
  reconfigure)
    printf '\n  Installs this checkout'"'"'s dashboards, alert rules and settings in CT %s and restarts its services if\n' "$CT_ID" >&2
    printf '  anything changed. Collected metrics and logins are kept; alert thresholds edited in Grafana are reset.\n' >&2
    question="Apply these settings to monitoring CT $CT_ID now?" ;;
  refresh)
    printf '\n  Looks up the CTs to monitor again and replaces the list of checked services. Nothing else changes in CT %s.\n' "$CT_ID" >&2
    question="Refresh the list of services that CT $CT_ID checks?" ;;
esac
pve_confirm "$question"

# run_discovery: $stage/probes.json and $stage/summary.json from the cluster's
# CT configurations, and a list of what was found. Local CTs that run are asked
# which TCP ports they listen on (not on loopback), so optional endpoints (an
# agent's dashboard, a second port) are probed only where they exist; CTs on
# other nodes, and every CT in a dry run, get their primary endpoints.
run_discovery() {
  local conf id ports entry
  local -a listening=() discover_args=()
  if (( ! dry_run )); then
    for conf in "$PVE_NODES_DIR/$(hostname -s)"/lxc/*.conf "$PVE_ETC"/lxc/*.conf; do
      [[ -f $conf ]] || continue
      id=$(basename "$conf" .conf)
      [[ $id != "$CT_ID" ]] || continue
      [[ " ${listening[*]} " != *" $id="* ]] || continue
      grep -qE '^tags:.*(osr-target|osr-router)' "$conf" || continue
      pct status "$id" 2>/dev/null | grep -q running || continue
      ports=$(timeout 15 pct exec "$id" -- ss -ltnH 2>/dev/null </dev/null | awk '
        { addr = $4; port = addr; sub(/.*:/, "", port); host = addr; sub(/:[0-9]+$/, "", host)
          if (host ~ /^127\./ || host == "[::1]" || host ~ /%lo$/) next
          if (port ~ /^[0-9]+$/) print port }' | sort -un | paste -sd, -) || continue
      listening+=("$id=$ports")
    done
  fi
  discover_args=(probes --monitor-ip "$MONITORING_IP" --self-ct "$CT_ID" --nodes-dir "$PVE_NODES_DIR"
                 --firewall-dir "$PVE_FW_DIR" --out "$stage/probes.json" --summary "$stage/summary.json")
  for entry in "${listening[@]}"; do discover_args+=(--listening "$entry"); done
  for entry in $MONITORING_EXTRA_PROBES; do discover_args+=(--extra "$entry"); done
  python3 "$here/discover.py" "${discover_args[@]}"
  python3 - "$stage/summary.json" <<'PY2'
import json, sys
s = json.load(open(sys.argv[1]))
print(f"Found {len(s['found'])} CTs to watch:", file=sys.stderr)
for c in s["found"]:
    print(f"  CT {c['ct']} {c['name'] or ''} ({c['target']}, {c['ip']}): {', '.join(c['services']) or 'no endpoint'}", file=sys.stderr)
for c in s["skipped"]:
    print(f"  skipped CT {c['ct']}: {c['reason']}", file=sys.stderr)
for ct, ports in s["firewall"].items():
    print(f"  CT {ct} firewall needs probe rules for TCP {', '.join(map(str, ports)) or '(none: remove ours)'}", file=sys.stderr)
PY2
}

# trashcanai_cts: the TrashCanAI CTs run_discovery found, as ct@node=address:port.
trashcanai_cts() {
  python3 -c 'import json, sys
for c in json.load(open(sys.argv[1]))["found"]:
    if c["target"] == "trashcanai": print("%s@%s=%s:8080" % (c["ct"], c["node"], c["ip"]))' "$stage/summary.json"
}
# trashcanai_presets: every preset id the target knows; a CT without one just
# answers that it has no such model.
trashcanai_presets() {
  awk '!/^#/ && NF && !seen[$1]++ { print $1 }' "$here/../trashcanai/trashcanai-weights.txt" | paste -sd' ' -
}

if (( dry_run )); then
  stage=$(mktemp -d)
  trap 'rm -rf -- "$stage"' EXIT
  run_discovery
  case $mode in
    create) printf '+ create monitoring CT %s at %s (unprivileged Debian 13, tags ai;ai-tools;osr-target;monitoring)\n' "$CT_ID" "$IP_CIDR" ;;
    reconfigure) printf '+ reconfigure monitoring CT %s at %s\n' "$CT_ID" "$IP_CIDR" ;;
    refresh) printf '+ refresh the probe list of monitoring CT %s\n' "$CT_ID" ;;
  esac
  [[ $mode == refresh ]] || printf '+ CT firewall: drop inbound except TCP 3000 and %s from %s\n' "$NTFY_PORT" "$MONITORING_ACCESS_CIDR"
  printf '+ discover the CTs tagged osr-router or osr-target (%s) and their service endpoints\n' "$PVE_NODES_DIR"
  [[ $MONITORING_PROBE_FIREWALL != true ]] ||
    printf '+ add "IN ACCEPT -source %s/32 ... %s" to target CT firewalls that drop inbound traffic\n' "$MONITORING_IP" '# osr-monitoring-probe'
  if [[ $mode != refresh ]]; then
    [[ -z $ROUTER_CT_ID ]] || printf '+ read the router API key from CT %s for its /metrics\n' "$ROUTER_CT_ID"
    [[ $PVE_EXPORTER != true ]] || printf '+ create or reuse the API token %s!%s with role PVEAuditor on /\n' "$PVE_TOKEN_USER" "$PVE_TOKEN_NAME"
    [[ $TEMPERATURE != auto ]] || printf '+ scrape the OSR temperature exporter on this host if it runs (and allow this CT)\n'
    env "${guest_env[@]}" ${PVE_API_HOST:+"PVE_API_HOST=$PVE_API_HOST"} MONITORING_PROBES_IN="$stage/probes.json" \
      TRASHCANAI_TARGETS="$(trashcanai_cts | paste -sd' ' -)" \
      bash "$here/install-target.sh" --dry-run
  fi
  exit 0
fi

[[ $EUID == 0 ]] || die 'Run on the Proxmox host as root.'
command -v pct >/dev/null || die 'pct is required.'

stage=$(mktemp -d)
token_created=false token_active=false
cleanup() {
  local status=$?
  trap - EXIT
  if (( status != 0 )) && $token_created && ! $token_active; then
    pveum user token remove "$PVE_TOKEN_USER" "$PVE_TOKEN_NAME" >/dev/null 2>&1 ||
      warn "Could not remove the unused API token $PVE_TOKEN_USER!$PVE_TOKEN_NAME after the failed install."
  fi
  pct exec "$CT_ID" -- rm -rf /root/osr-monitoring-setup 2>/dev/null || true
  rm -rf -- "$stage"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# --- Create -----------------------------------------------------------------------------
fw=$PVE_FW_DIR/$CT_ID.fw
# web_firewall IN OUT: allow the access range for Grafana and ntfy, then
# explicitly drop other traffic to those ports, ahead of any existing rule.
# The CT's firewall is switched on; its other rules and its policy_in stay as
# they are (a new file drops all other inbound traffic).
web_firewall() {
  python3 - "$1" "$2" "$MONITORING_ACCESS_CIDR" "$NTFY_PORT" "$FW_WEB_MARK" <<'PY'
from pathlib import Path
import ipaddress, sys
src, dst, cidr, port, mark = sys.argv[1:]
text = Path(src).read_text() if Path(src).exists() and Path(src).stat().st_size else \
    "[OPTIONS]\nenable: 1\npolicy_in: DROP\npolicy_out: ACCEPT\n\n[RULES]\n"
lines = [l for l in text.splitlines() if not l.rstrip().endswith(mark)]
net = ipaddress.IPv4Network(cidr, strict=False)
def set_option(key, value):
    try:
        start = next(i for i, line in enumerate(lines) if line.strip().upper() == "[OPTIONS]")
    except StopIteration:
        lines[:0] = ["[OPTIONS]", ""]
        start = 0
    end = next((i for i in range(start + 1, len(lines))
                if lines[i].strip().startswith("[")), len(lines))
    for i in range(start + 1, end):
        if lines[i].partition(":")[0].strip().lower() == key:
            lines[i] = f"{key}: {value}"
            return
    lines.insert(end, f"{key}: {value}")
set_option("enable", "1")
rules = []
for p in sorted({3000, int(port)}):
    rules.extend((f"IN ACCEPT -source {net} -p tcp -dport {p} -log nolog {mark}",
                  f"IN DROP -p tcp -dport {p} -log nolog {mark}"))
for i, line in enumerate(lines):
    if line.strip().upper() == "[RULES]":
        lines[i + 1:i + 1] = rules
        break
else:
    lines += ["", "[RULES]"] + rules
Path(dst).write_text("\n".join(lines).rstrip("\n") + "\n")
PY
}
publish_firewall() {  # publish_firewall ID SEEN NEW
  cmp -s "$2" "$3" && return 0
  [[ -e $PVE_FW_DIR/$1.fw ]] || touch "$PVE_FW_DIR/$1.fw"
  perl "$here/../pve-firewall-swap.pl" "$PVE_FW_DIR/$1.fw" "$2" "$3" "$1" "$PVE_ETC"
}

if [[ $mode == create ]]; then
  if pct config "$CT_ID" >/dev/null 2>&1 || qm config "$CT_ID" >/dev/null 2>&1; then die "CT_ID $CT_ID is already in use."; fi
  ( umask 022; pct create "$CT_ID" "$TEMPLATE" --hostname "$CT_HOSTNAME" --unprivileged 1 --features nesting=1 \
    --cores "$CORES" --memory "$MEMORY_MB" --swap 512 --rootfs "$STORAGE:$ROOTFS_GB" \
    --net0 "name=eth0,bridge=$BRIDGE,ip=$IP_CIDR,gw=$GATEWAY,firewall=1" \
    --onboot 1 --description 'OSR monitoring: Prometheus, Grafana and ntfy for Open Smart Router' \
    --tags 'ai;ai-tools;osr-target;monitoring' )
  # The allowlist exists before any listener starts.
  [[ -f $fw ]] && cp "$fw" "$stage/fw.seen" || : > "$stage/fw.seen"
  web_firewall "$stage/fw.seen" "$stage/fw.new"
  publish_firewall "$CT_ID" "$stage/fw.seen" "$stage/fw.new" || die 'Could not install the monitoring CT firewall.'
  pct start "$CT_ID"
else
  # A monitoring CT made by an older version gets the tags upgrade-all finds it by.
  pve_ensure_tags "$CT_ID" ai ai-tools osr-target monitoring
fi
ready=false
for (( attempt = 0; attempt < 60; attempt++ )); do
  if pct exec "$CT_ID" -- true 2>/dev/null; then ready=true; break; fi
  sleep 1
done
$ready || die "Monitoring CT $CT_ID did not become ready."

# --- Discovery and probe firewall rules ----------------------------------------------
run_discovery
if [[ $MONITORING_PROBE_FIREWALL == true ]]; then
  while IFS=' ' read -r id ports; do
    [[ -n $id ]] || continue
    cp "$PVE_FW_DIR/$id.fw" "$stage/$id.fw.seen" 2>/dev/null || : > "$stage/$id.fw.seen"
    port_args=()
    for p in ${ports//,/ }; do port_args+=(--port "$p"); done
    python3 "$here/discover.py" firewall "$stage/$id.fw.seen" "$stage/$id.fw.new" --source "$MONITORING_IP" "${port_args[@]}"
    if ! cmp -s "$stage/$id.fw.seen" "$stage/$id.fw.new"; then
      if publish_firewall "$id" "$stage/$id.fw.seen" "$stage/$id.fw.new"; then
        printf '  CT %s firewall: probe rules for TCP %s\n' "$id" "${ports:-(removed)}" >&2
      else
        warn "CT $id's firewall changed meanwhile or could not be written; its probes may fail. Rerun --refresh-targets."
      fi
    fi
  done < <(python3 -c 'import json,sys; [print(k, ",".join(map(str, v))) for k, v in json.load(open(sys.argv[1]))["firewall"].items()]' "$stage/summary.json")
fi

push_setup() {  # push_setup FILE...: into /root/osr-monitoring-setup
  local file
  pct exec "$CT_ID" -- install -d -m 0700 /root/osr-monitoring-setup /root/osr-monitoring-setup/secrets
  for file in "$@"; do
    pct push "$CT_ID" "$file" "/root/osr-monitoring-setup/${file#"$stage"/}" --perms 0600
  done
}
target_files=(install-target.sh blackbox.yml ntfy-osr-grafana.yml alert-rules.yml requirements.lock
              dashboard-overview.json dashboard-router.json dashboard-proxmox.json dashboard-hosts.json
              dashboard-trashcanai.json
              monitoring-prometheus.service monitoring-blackbox.service monitoring-ntfy.service monitoring-pve-exporter.service)

if [[ $mode == refresh ]]; then
  push_setup "$stage/probes.json"
  pct push "$CT_ID" "$here/install-target.sh" /root/osr-monitoring-setup/install-target.sh --perms 0600
  pct exec "$CT_ID" -- bash /root/osr-monitoring-setup/install-target.sh --refresh-probes </dev/null
  if [[ -n $(trashcanai_cts) ]]; then
    printf 'A TrashCanAI CT that is new, or has a new key, also needs --reconfigure for its dashboard.\n'
  fi
  exit 0
fi

# --- Scrape secrets ---------------------------------------------------------------------
install -d -m 0700 "$stage/secrets"
router_target=''
if [[ -n $ROUTER_CT_ID ]]; then
  router_ip=$(pve_ct_net "$ROUTER_CT_ID" ip)
  if [[ -z $router_ip ]]; then  # the router on another node
    for conf in "$PVE_NODES_DIR"/*/lxc/"$ROUTER_CT_ID".conf; do
      [[ -f $conf ]] && router_ip=$(PVE_LXC_DIR=$(dirname -- "$conf") pve_ct_net "$ROUTER_CT_ID" ip) && break
    done
  fi
  router_port=$(pct exec "$ROUTER_CT_ID" -- sed -n 's/^ROUTER_PORT=//p' /app/router/.env 2>/dev/null </dev/null | tail -n 1 | tr -d '"\r ') || true
  router_port=${router_port:-8000}
  if [[ -z $router_ip ]]; then
    warn "Router CT $ROUTER_CT_ID has no static IPv4 address: router metrics are not scraped."
  elif ! pct exec "$ROUTER_CT_ID" -- sh -c 'sed -n "s/^ROUTER_API_KEY=//p" /app/router/secrets.env | tail -n 1' \
         </dev/null > "$stage/secrets/router-key" 2>/dev/null; then
    warn "Cannot read the router key in CT $ROUTER_CT_ID (run this on its node): router metrics are not scraped."
  else
    tr -d '"\r' < "$stage/secrets/router-key" > "$stage/secrets/router-key.clean"
    mv -f "$stage/secrets/router-key.clean" "$stage/secrets/router-key"
    [[ $router_port =~ ^[0-9]{1,5}$ ]] || router_port=8000
    router_target=$router_ip:$router_port
    [[ -s $stage/secrets/router-key ]] || warn 'The router has no API key: its /metrics is scraped without one.'
  fi
fi

# TrashCanAI CTs: Prometheus needs each one's own key.
trashcanai_targets='' trashcanai_preset_ids=''
while IFS= read -r entry; do
  [[ -n $entry ]] || continue
  id=${entry%%@*} key=$stage/secrets/trashcanai-${entry%%@*}-key
  if pct exec "$id" -- cat /etc/trashcanai-target/api-key </dev/null > "$key" 2>/dev/null &&
     [[ $(tr -d '\r\n' < "$key") =~ ^[A-Za-z0-9._~+/=:-]+$ ]]; then
    trashcanai_targets+="${trashcanai_targets:+ }$entry"
  else
    rm -f -- "$key"
    warn "Cannot read the TrashCanAI key in CT $id (start it, or run this on its node): its llama.cpp metrics are not scraped."
  fi
done < <(trashcanai_cts)
[[ -z $trashcanai_targets ]] || trashcanai_preset_ids=$(trashcanai_presets)

temperature_target='' temperature_node=''
if [[ $TEMPERATURE == auto && -f $TEMP_EXPORTER_UNIT ]] && systemctl is-active --quiet osr-temperature-exporter.service; then
  bind=$(sed -nE 's/^ExecStart=.*--bind[ =]([0-9.]+).*/\1/p' "$TEMP_EXPORTER_UNIT" | head -n 1)
  if [[ -n $bind && -s $TEMP_EXPORTER_DIR/token ]]; then
    # The exporter answers only the addresses it allows: add this CT to its
    # allow file (a newer exporter, installed from this checkout, reads it).
    install -m 0755 "$here/../../services/temperature-exporter/exporter.py" "$TEMP_EXPORTER_BIN"
    touch "$TEMP_EXPORTER_DIR/allow"
    chmod 0644 "$TEMP_EXPORTER_DIR/allow"
    grep -qxF "$MONITORING_IP" "$TEMP_EXPORTER_DIR/allow" || printf '%s\n' "$MONITORING_IP" >> "$TEMP_EXPORTER_DIR/allow"
    if ! grep -q -- '--allow-file' "$TEMP_EXPORTER_UNIT"; then
      sed -i -E "s#^(ExecStart=.*)\$#\1 --allow-file $TEMP_EXPORTER_DIR/allow#" "$TEMP_EXPORTER_UNIT"
      systemctl daemon-reload
    fi
    systemctl restart osr-temperature-exporter.service
    cp "$TEMP_EXPORTER_DIR/token" "$stage/secrets/temperature-token"
    temperature_target=$bind:9408
    temperature_node=$(hostname -s)
  fi
fi

recorded_token_name=${RECORDED[PVE_TOKEN_NAME]:-}
node_hosts='' old_token_name=${recorded_token_name:-$PVE_TOKEN_NAME} token_rotated=false
if [[ $PVE_EXPORTER == true ]]; then
  # Reuse the token the CT has unless asked to rotate it: Proxmox shows a
  # token's secret only when it is created.
  pct exec "$CT_ID" -- sed -n 's/^  token_value: "\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' /etc/monitoring-target/pve.yml \
    </dev/null > "$stage/secrets/pve-token" 2>/dev/null || : > "$stage/secrets/pve-token"
  if [[ -s $stage/secrets/pve-token && $PVE_TOKEN_NAME != "$old_token_name" ]]; then
    # A new name was chosen: the CT's secret belongs to the old one. Create the
    # new token and revoke the old one once the guest runs with it.
    token_rotated=true
  elif [[ $PVE_ROTATE_TOKEN == true && -s $stage/secrets/pve-token ]]; then
    # Keep the current token valid until the guest has accepted the new one.
    if [[ $old_token_name == prometheus ]]; then PVE_TOKEN_NAME=prometheus-alt
    else PVE_TOKEN_NAME=prometheus; fi
    token_rotated=true
  fi
  if $token_rotated || [[ ! -s $stage/secrets/pve-token ]]; then
    pveum user list --output-format json 2>/dev/null | grep -q "\"$PVE_TOKEN_USER\"" ||
      pveum user add "$PVE_TOKEN_USER" --comment 'OSR monitoring (read-only, API token only)'
    pveum acl modify / --users "$PVE_TOKEN_USER" --roles PVEAuditor
    # A previous interrupted attempt may have left this alternate name behind.
    pveum user token remove "$PVE_TOKEN_USER" "$PVE_TOKEN_NAME" >/dev/null 2>&1 || true
    pveum user token add "$PVE_TOKEN_USER" "$PVE_TOKEN_NAME" --privsep 1 --comment 'OSR monitoring Prometheus' \
      --output-format json | python3 -c 'import json, sys; print(json.load(sys.stdin)["value"])' > "$stage/secrets/pve-token"
    token_created=true
    pveum acl modify / --tokens "$PVE_TOKEN_USER!$PVE_TOKEN_NAME" --roles PVEAuditor
  fi
  [[ -s $stage/secrets/pve-token ]] || die 'No Proxmox VE API token value.'
  # Every node, for the per-node metrics (guest onboot flags).
  node_hosts=$(python3 - "$PVE_ETC/.members" <<'PY' 2>/dev/null || true
import json, sys
nodes = json.load(open(sys.argv[1])).get("nodelist", {})
print(",".join(f"{name}={info['ip']}" for name, info in sorted(nodes.items()) if info.get("ip")))
PY
)
fi

# --- Install ----------------------------------------------------------------------------
if [[ $mode == reconfigure ]]; then
  cp "$fw" "$stage/fw.seen" 2>/dev/null || : > "$stage/fw.seen"
  web_firewall "$stage/fw.seen" "$stage/fw.new"
  grep -qiE '^policy_in:[[:space:]]*(DROP|REJECT)[[:space:]]*$' "$stage/fw.new" ||
    warn "CT $CT_ID's firewall lets other inbound traffic in (policy_in is not DROP): Grafana and ntfy are limited to $MONITORING_ACCESS_CIDR by their own rules, other ports are left as they are."
fi
printf '%s\n' "MONITORING_ACCESS_CIDR=$MONITORING_ACCESS_CIDR" "ROUTER_CT_ID=$ROUTER_CT_ID" "PVE_EXPORTER=$PVE_EXPORTER" \
  "TEMPERATURE=$TEMPERATURE" "MONITORING_PROBE_FIREWALL=$MONITORING_PROBE_FIREWALL" \
  "MONITORING_EXTRA_PROBES=$MONITORING_EXTRA_PROBES" > "$stage/provision.env"
push_setup "$stage/probes.json" "$stage"/secrets/*
for file in "${target_files[@]}"; do
  pct push "$CT_ID" "$here/$file" "/root/osr-monitoring-setup/$file" --perms 0600
done
pct push "$CT_ID" "$here/../hcom/install-state.sh" /root/osr-monitoring-setup/install-state.sh --perms 0600
env_args=("${guest_env[@]}" "ROUTER_TARGET=$router_target" "ROUTER_CT=${router_target:+$ROUTER_CT_ID}"
          "TEMPERATURE_TARGET=$temperature_target" "TEMPERATURE_NODE=$temperature_node"
          "TRASHCANAI_TARGETS=$trashcanai_targets" "TRASHCANAI_PRESETS=$trashcanai_preset_ids")
[[ $PVE_EXPORTER != true ]] || env_args+=("PVE_API_HOST=$PVE_API_HOST" "PVE_NODE_HOSTS=$node_hosts" "PVE_TOKEN_NAME=$PVE_TOKEN_NAME")
status=0
pct exec "$CT_ID" -- env "${env_args[@]}" bash /root/osr-monitoring-setup/install-target.sh </dev/null || status=$?
if (( status == 0 )); then
  token_active=true
  if $token_rotated; then
    pveum user token remove "$PVE_TOKEN_USER" "$old_token_name" >/dev/null ||
      warn "The previous API token $PVE_TOKEN_USER!$old_token_name is still active; revoke it after checking the new exporter."
  fi
  pct exec "$CT_ID" -- install -d -m 0755 /etc/monitoring-target
  pct push "$CT_ID" "$stage/provision.env" /etc/monitoring-target/provision.env --perms 0644
  if [[ $mode == reconfigure ]]; then
    publish_firewall "$CT_ID" "$stage/fw.seen" "$stage/fw.new" ||
      die 'Monitoring is reconfigured, but its firewall changed meanwhile or could not be written; rerun --reconfigure.'
  fi
  printf '\nRefresh the probe list after adding or removing a target:\n  bash %s/provision-lxc.sh --refresh-targets\n' "$here"
  printf 'Watch a host outside the CTs (a Proxmox node, a GPU box, a NAS):\n  bash %s/add-host.sh --name <name> --ssh root@<host>   (or --pve-nodes for every node)\n' "$here"
fi
exit "$status"
