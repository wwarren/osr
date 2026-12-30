#!/usr/bin/env bash
# Run on the Proxmox host that holds the monitoring CT, as root
# (tools/add-monitoring-host.sh runs it from any node of the cluster): put a host
# under the monitoring target's watch. It installs and configures
# node_exporter on the host (host-agent.sh, run over SSH or right here), then
# registers it with the monitoring CT's Prometheus and waits until it is
# scraped. Hosts appear on the OSR Hosts dashboard and get the host alerts
# (down, disk, memory, CPU, read-only filesystem, GPU heat) through ntfy.
set -Eeuo pipefail
umask 077
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
note() { printf '%s\n' "$*" >&2; }
source "$here/pve-select.sh"

usage() {
  cat <<'USAGE'
Usage:
  add-host.sh --name NODE [options]                                 one node of this Proxmox cluster
  add-host.sh --name NAME (--ssh [USER@]HOST | --local) [options]   any other host
  add-host.sh --pve-nodes [options]                                 every node of this Proxmox cluster
  add-host.sh --remove NAME [--ssh [USER@]HOST | --local]           stop watching (and uninstall there;
                                                                    always on a cluster node)
                                                                    (a cluster node needs neither)
  add-host.sh --list                                                registered hosts and their state

Options:
  --ssh DEST        run the agent on DEST over SSH (keys or a password prompt; root,
                    or a user with --sudo)
  --local           run the agent on this Proxmox host
  --sudo            run the agent through sudo on the SSH host
  --address ADDR    the address Prometheus scrapes (default: the one the host binds,
                    i.e. its source address towards the monitoring CT)
  --port N          node_exporter port (default 9100)
  --labels K=V,...  extra labels, e.g. role=gpu,site=lab
  --gpu auto|true|false   GPU metrics (default auto: nvidia-smi or amdgpu present)
  --no-firewall     do not open the port in the host's ufw, firewalld or Proxmox host firewall
  --keep-agent      with --remove: unregister only, leave node_exporter installed
  --dry-run         show what would happen; only reads (the agent runs with --dry-run)
Environment: MONITORING_CT_ID (default: the CT tagged monitoring), SSH_OPTIONS (extra
ssh arguments, e.g. '-p 2222 -i ~/.ssh/lab'), HOST_WAIT (seconds to wait for the
first scrape, default 120).

The host needs systemd, curl, tar and python3 (installed with its package manager
when missing: apt, dnf, yum, zypper, pacman or apk) and an amd64 or arm64 CPU. Its
port must be reachable from the monitoring CT; the agent opens it in an active
ufw, firewalld or Proxmox host firewall, for the monitoring CT's address only.
USAGE
}

action='' name='' ssh_dest='' local_run=false use_sudo=false address='' port=9100 labels=''
gpu=auto firewall=auto keep_agent=false dry_run=0
while (( $# )); do
  case $1 in
    --name) name=${2:-}; action=${action:-add}; shift ;;
    --pve-nodes) action=pve-nodes ;;
    --remove) name=${2:-}; action=remove; shift ;;
    --list) action=list ;;
    --ssh) ssh_dest=${2:-}; shift ;;
    --local) local_run=true ;;
    --sudo) use_sudo=true ;;
    --address) address=${2:-}; shift ;;
    --port) port=${2:-}; shift ;;
    --labels) labels=${2:-}; shift ;;
    --gpu) gpu=${2:-}; shift ;;
    --no-firewall) firewall=false ;;
    --keep-agent) keep_agent=true ;;
    --dry-run) dry_run=1 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
  shift
done
[[ -n $action ]] || { usage >&2; exit 2; }
[[ -z $name || $name =~ ^[A-Za-z0-9][A-Za-z0-9.-]{0,62}$ ]] || die "Invalid host name: '$name'"
[[ -z $ssh_dest || $ssh_dest =~ ^([A-Za-z0-9._-]+@)?[A-Za-z0-9][A-Za-z0-9.:-]*$ ]] || die "Invalid --ssh destination: '$ssh_dest'"
[[ -z $ssh_dest || $local_run == false ]] || die 'Use one of --ssh and --local.'
[[ -z $address || $address =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ ]] || die "Invalid --address: '$address'"
[[ $port =~ ^[1-9][0-9]{0,4}$ ]] && (( port <= 65535 )) || die "Invalid --port: $port"
[[ $gpu == auto || $gpu == true || $gpu == false ]] || die '--gpu takes auto, true or false.'
for pair in ${labels//,/ }; do
  [[ $pair =~ ^([a-z_][a-z0-9_]{0,31})=([A-Za-z0-9._-]{0,64})$ ]] || die "Invalid --labels entry (key=value): '$pair'"
  case ${BASH_REMATCH[1]} in host|job|instance|__*) die "--labels cannot set '${BASH_REMATCH[1]}'." ;; esac
done
PVE_ETC=${PVE_ETC:-/etc/pve}
# pve_nodes: "NAME IP ONLINE" for every member of this Proxmox cluster.
pve_nodes() {
  [[ -r $PVE_ETC/.members ]] || return 0
  python3 - "$PVE_ETC/.members" <<'PY'
import json, sys
members = json.load(open(sys.argv[1]))
for name, info in sorted(members.get("nodelist", {}).items()):
    print(name, info.get("ip", ""), info.get("online", 1))
PY
}
# use_node NODE IP: dest becomes that node: this one locally, another as root
# over SSH with the options Proxmox itself uses (see tools/pct-cluster.sh).
node_opts=()
use_node() {
  local pinned=$PVE_ETC/nodes/$1/ssh_known_hosts
  node_opts=()
  if [[ $1 == "$(hostname -s)" ]]; then dest=local; return; fi
  dest=root@$2
  node_opts=(-o EscapeChar=none -o BatchMode=yes -o "HostKeyAlias=$1")
  [[ ! -f $pinned ]] || node_opts+=(-o "UserKnownHostsFile=$pinned" -o GlobalKnownHostsFile=none)
}
dest=''
if [[ $local_run == true ]]; then dest=local; else dest=$ssh_dest; fi
if [[ -z $dest && -n $name && ( $action == add || $action == remove ) ]]; then
  while read -r node ip online; do
    [[ $node == "$name" ]] || continue
    if [[ $online == 0 && $keep_agent == false ]]; then
      die "Node $name is offline in the cluster.$([[ $action != remove ]] || echo ' With --keep-agent it is only unregistered.')"
    fi
    use_node "$node" "$ip"
  done < <(pve_nodes)
fi
case $action in
  add) [[ -n $name ]] || die '--name needs a value.'
       [[ -n $dest ]] || die "$name is not a node of this cluster. Say where it is: --ssh [USER@]HOST, or --local for this Proxmox host." ;;
  remove) [[ -n $name ]] || die '--remove needs a host name.' ;;
esac
read -r -a ssh_opts <<< "${SSH_OPTIONS:-}"

# --- The monitoring CT --------------------------------------------------------------------
PVE_LXC_DIR=${PVE_LXC_DIR:-$PVE_ETC/lxc}
export PVE_LXC_DIR
CT=${MONITORING_CT_ID:-$(pve_tagged_ct monitoring)}
[[ -n $CT ]] || die 'No CT on this node is tagged monitoring: run this on the node with the monitoring CT, or set MONITORING_CT_ID.'
pve_valid_ct_id "$CT" || die "Invalid MONITORING_CT_ID: $CT"
MONITORING_IP=$(pve_ct_net "$CT" ip)
[[ -n $MONITORING_IP ]] || die "Monitoring CT $CT has no static IPv4 address in net0."
if (( ! dry_run )) || [[ $action == list ]]; then
  [[ $EUID == 0 ]] || die 'Run on the Proxmox host as root.'
  command -v pct >/dev/null || die 'pct is required.'
  pct status "$CT" 2>/dev/null | grep -q running || die "Monitoring CT $CT is not running."
fi
ct_installer() {  # ct_installer ENV=... -- MODE: the CT's installer in a host mode
  local -a envs=()
  while [[ $1 != -- ]]; do envs+=("$1"); shift; done
  shift
  pct exec "$CT" -- env "${envs[@]}" bash /opt/monitoring-target/install-target.sh "$@" </dev/null
}

if [[ $action == list ]]; then
  ct_installer -- --list-hosts
  exit 0
fi

# --- Running the agent ------------------------------------------------------------------
# run_agent DEST|local ENV... -- ARGS...: host-agent.sh on that host; its output
# passes through, and the bind line it ends with lands in $agent_bind.
agent_bind=''
run_agent() {
  local dest=$1 output status=0 remote
  shift
  local -a envs=() args=()
  while [[ $1 != -- ]]; do envs+=("$1"); shift; done
  shift; args=("$@")
  if [[ $dest == local ]]; then
    output=$(env "${envs[@]}" bash "$here/host-agent.sh" "${args[@]}" 2>&1 </dev/null) || status=$?
  else
    # The script is copied first and run from a file, with stdin closed: a
    # package manager reading stdin would otherwise eat the rest of the script.
    remote=$(printf '%q ' env "${envs[@]}" bash)
    $use_sudo && remote="sudo $remote"
    remote="t=\$(mktemp) && cat > \"\$t\" && $remote \"\$t\" ${args[*]:+$(printf '%q ' "${args[@]}")} </dev/null; s=\$?; rm -f \"\$t\"; exit \$s"
    output=$(ssh -o ConnectTimeout=15 "${node_opts[@]}" "${ssh_opts[@]}" "$dest" "$remote" < "$here/host-agent.sh" 2>&1) || status=$?
  fi
  printf '%s\n' "$output" | grep -v '^bind=' | sed 's/^/  | /' >&2
  agent_bind=$(printf '%s\n' "$output" | sed -n 's/^bind=//p' | tail -n 1)
  return "$status"
}

# add_one NAME DEST|local LABELS: install, configure and register one host.
hash=''
dry_args=()
(( dry_run )) && dry_args=(--dry-run)
add_one() {
  local host=$1 dest=$2 host_labels=$3 target
  local -a envs=("MONITORING_IP=$MONITORING_IP" "NODE_EXPORTER_PORT=$port" "GPU_METRICS=$gpu" "HOST_FIREWALL=$firewall")
  if (( dry_run )); then
    # A stand-in hash: the dry run validates the rest and changes nothing.
    envs+=("NODE_EXPORTER_PASSWORD_HASH=\$2a\$10\$$(printf '%053d' 0 | tr 0 A)")
  else
    if [[ -z $hash ]]; then
      hash=$(ct_installer -- --host-credential) || die "Monitoring CT $CT gave no host credential."
      [[ $hash =~ ^\$2[aby]\$[0-9]{2}\$[./A-Za-z0-9]{53}$ ]] || die "Monitoring CT $CT gave an invalid host credential."
    fi
    envs+=("NODE_EXPORTER_PASSWORD_HASH=$hash")
  fi
  note "== $host: node_exporter ($([[ $dest == local ]] && echo 'this host' || echo "over SSH to $dest")) =="
  if ! run_agent "$dest" "${envs[@]}" -- "${dry_args[@]}"; then
    note "Host $host: the agent failed (see above); it is not registered."
    return 1
  fi
  target=${address:-}${address:+:$port}
  target=${target:-$agent_bind}
  [[ -n $target ]] || { note "Host $host: the agent did not say where it listens; pass --address."; return 1; }
  if (( dry_run )); then
    note "+ register $host at $target in monitoring CT $CT${host_labels:+ (labels $host_labels)} and wait for the first scrape"
    return 0
  fi
  note "== $host: registering at $target =="
  ct_installer "HOST_NAME=$host" "HOST_TARGET=$target" "HOST_LABELS=$host_labels" "HOST_WAIT=${HOST_WAIT:-120}" -- --add-host
}

case $action in
  add)
    add_one "$name" "$dest" "$labels" ;;
  pve-nodes)
    [[ -z $address ]] || die '--address applies to one host, not --pve-nodes.'
    [[ -r $PVE_ETC/.members ]] || die "$PVE_ETC/.members is missing: run this on a Proxmox node."
    self=$(hostname -s)
    mapfile -t nodes < <(pve_nodes)
    (( ${#nodes[@]} )) || nodes=("$self 127.0.0.1 1")
    failed=()
    for line in "${nodes[@]}"; do
      read -r node ip online <<< "$line"
      if [[ $online == 0 ]]; then note "Node $node is offline: skipped."; failed+=("$node"); continue; fi
      use_node "$node" "$ip"
      add_one "$node" "$dest" "role=pve-node${labels:+,$labels}" || failed+=("$node")
    done
    if (( ${#failed[@]} )); then die "Not done for: ${failed[*]}"; fi
    note "Every node of the cluster is watched (${#nodes[@]})." ;;
  remove)
    if (( dry_run )); then
      note "+ unregister $name from monitoring CT $CT"
    else
      ct_installer "HOST_NAME=$name" -- --remove-host
    fi
    if [[ $keep_agent == false && -n $dest ]]; then
      note "== $name: uninstalling node_exporter =="
      run_agent "$dest" -- --uninstall "${dry_args[@]}"
    fi ;;
esac
