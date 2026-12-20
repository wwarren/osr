#!/usr/bin/env bash
# Create an OSR-tagged Circuit Breaker LXC using its official native installer.
set -Eeuo pipefail
umask 077
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$here/pve-select.sh"
die() { printf 'Error: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'USAGE'
Usage: bash targets/circuitbreaker/provision-lxc.sh [--dry-run | --upgrade | --reconfigure]

Creates an unprivileged Debian 13 (or 12) amd64 CT for Circuit Breaker. The upstream
native installer supplies PostgreSQL, Redis, NATS, nginx and the app. Open
https://<CT-IP>/ to finish the first-run wizard. Existing CTs are never
deleted or replaced.

Settings: CT_ID=<next free> TEMPLATE=<Debian 13 or 12 template> STORAGE=<rootdir>
  IP_CIDR=<a.b.c.d/nn> GATEWAY=<a.b.c.d> BRIDGE=vmbr0
  CT_HOSTNAME=circuitbreaker CORES=2 MEMORY_MB=4096 ROOTFS_GB=20
  CB_ACCESS_CIDR=<CT subnet> CB_VERSION=0.4.7
  CB_ALLOW_UNFIREWALLED=false  (true explicitly accepts unrestricted access)

--dry-run shows the creation plan without changing anything.
--upgrade (also --reconfigure) runs the upstream installer in a CT tagged circuitbreaker.
Set CB_VERSION to the version to install or upgrade to.
USAGE
}

dry_run=0 mode=create
for arg in "$@"; do
  case $arg in
    --dry-run) dry_run=1 ;;
    --upgrade|--reconfigure) mode=upgrade ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
done
CT_ID=${CT_ID:-}; TEMPLATE=${TEMPLATE:-}; STORAGE=${STORAGE:-}
IP_CIDR=${IP_CIDR:-}; GATEWAY=${GATEWAY:-}; BRIDGE=${BRIDGE:-vmbr0}
CT_HOSTNAME=${CT_HOSTNAME:-circuitbreaker}; CORES=${CORES:-2}
MEMORY_MB=${MEMORY_MB:-4096}; ROOTFS_GB=${ROOTFS_GB:-20}
CB_ACCESS_CIDR=${CB_ACCESS_CIDR:-}; CB_VERSION=${CB_VERSION:-0.4.7}
CB_ALLOW_UNFIREWALLED=${CB_ALLOW_UNFIREWALLED:-false}
PYTHON_BIN=${PYTHON_BIN:-python3}

[[ $CB_VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die 'CB_VERSION must be a stable release version.'
[[ $CB_ALLOW_UNFIREWALLED == true || $CB_ALLOW_UNFIREWALLED == false ]] || die 'CB_ALLOW_UNFIREWALLED must be true or false.'
if [[ $mode == upgrade ]]; then
  pve_ask_existing_ct circuitbreaker 'Circuit Breaker' upgrade
  pve_valid_ct_id "$CT_ID" || die 'CT_ID must be 100 or greater.'
  pve_summary 'Circuit Breaker upgrade'
  pve_row 'CT ID' "$CT_ID"
  pve_row 'Release' "$CB_VERSION"
  if (( dry_run )); then exit 0; fi
  [[ $EUID == 0 ]] || die 'Run on the Proxmox host as root.'
  # Read each command whole before matching: a grep -q in a pipe can end it
  # early, and pipefail then reports the writer's SIGPIPE as a failure.
  tags=$(pct config "$CT_ID" | sed -n 's/^tags:[[:space:]]*//p')
  tags=";${tags//[[:space:],]/;};"
  [[ $tags == *';circuitbreaker;'* ]] || die "CT $CT_ID is not tagged circuitbreaker."
  ct_status=$(pct status "$CT_ID")
  [[ $ct_status == 'status: running' ]] || die "CT $CT_ID must be running."
  pct push "$CT_ID" "$here/install-target.sh" /root/osr-circuitbreaker-install.sh --perms 0700
  pct exec "$CT_ID" -- env CB_VERSION="$CB_VERSION" bash /root/osr-circuitbreaker-install.sh --upgrade </dev/null
  exit 0
fi

pve_ask_new_ct 'Circuit Breaker'
# Debian 13 is preferred (the selector lists newest first); Debian 12 is the
# release upstream's own Proxmox script uses, and stays accepted.
pve_select_template TEMPLATE ':vztmpl/debian-1[23]-.*amd64.*\.tar\.(zst|gz|xz)$'
pve_select_storage STORAGE rootdir "$ROOTFS_GB"
pve_prompt_required TEMPLATE 'Debian 13 or 12 amd64 template'
pve_prompt_required STORAGE 'Root disk storage'
[[ $TEMPLATE =~ ^[A-Za-z0-9_-]+:vztmpl/debian-1[23]-[A-Za-z0-9._-]+amd64[A-Za-z0-9._-]*\.tar\.(zst|gz|xz)$ ]] ||
  die 'Use a Debian 13 or 12 amd64 LXC template.'
[[ $STORAGE =~ ^[A-Za-z0-9_-]+$ ]] || die 'Invalid STORAGE.'
pve_ask_network 'Circuit Breaker'
pve_valid_ct_id "$CT_ID" || die 'CT_ID must be 100 or greater.'
pve_valid_cidr "$IP_CIDR" || die 'IP_CIDR must be a valid static IPv4 CIDR.'
pve_valid_ipv4 "$GATEWAY" || die 'GATEWAY must be a valid IPv4 address.'
[[ $BRIDGE =~ ^[A-Za-z0-9_.-]+$ ]] || die 'Invalid BRIDGE.'
[[ $CT_HOSTNAME =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]] || die 'Invalid CT_HOSTNAME.'
for value in "$CORES" "$MEMORY_MB" "$ROOTFS_GB"; do
  [[ $value =~ ^[1-9][0-9]{0,6}$ ]] || die 'CORES, MEMORY_MB and ROOTFS_GB must be positive integers.'
done
(( MEMORY_MB >= 4096 )) || die 'MEMORY_MB must be at least 4096.'
(( ROOTFS_GB >= 20 )) || die 'ROOTFS_GB must be at least 20.'

subnet=$("$PYTHON_BIN" -c 'import ipaddress,sys; print(ipaddress.IPv4Interface(sys.argv[1]).network)' "$IP_CIDR")
pve_section Access
pve_note 'Only this range may open the Circuit Breaker HTTPS UI.'
pve_ask CB_ACCESS_CIDR 'Allowed IPv4 range (a.b.c.d/nn)' "$subnet" pve_valid_cidr 'Use a.b.c.d/nn.'
pve_valid_cidr "$CB_ACCESS_CIDR" || die 'Invalid CB_ACCESS_CIDR.'

pve_summary 'Circuit Breaker target'
pve_row 'CT ID / hostname' "$CT_ID / $CT_HOSTNAME"
pve_row 'Address / gateway' "$IP_CIDR / $GATEWAY"
pve_row 'Template / storage' "$TEMPLATE / $STORAGE"
pve_row 'Cores / RAM / disk' "$CORES / $MEMORY_MB MB / $ROOTFS_GB GB"
pve_row 'HTTPS access' "$CB_ACCESS_CIDR on TCP 443"
pve_row 'Release' "$CB_VERSION"
pve_row 'Tags' 'ai;ai-tools;osr-target;circuitbreaker'
if (( dry_run )); then
  printf '+ create CT %s; install Circuit Breaker; open https://%s/\n' "$CT_ID" "${IP_CIDR%/*}"
  exit 0
fi
pve_confirm 'Create this Circuit Breaker CT?'
[[ $EUID == 0 ]] || die 'Run on the Proxmox host as root.'
for cmd in pct qm "$PYTHON_BIN"; do command -v "$cmd" >/dev/null || die "$cmd is required."; done
if pct config "$CT_ID" >/dev/null 2>&1 || qm config "$CT_ID" >/dev/null 2>&1; then
  die "CT_ID $CT_ID is already in use."
fi
fw_dir=${PVE_FW_DIR:-/etc/pve/firewall}
[[ -d $fw_dir ]] || die "Proxmox firewall directory $fw_dir is missing."
fw="$fw_dir/$CT_ID.fw"
[[ ! -e $fw ]] || die "Firewall file $fw already exists; choose another CT ID or inspect that file."
if ! awk '/^\[/ { s = toupper($0) } s == "[OPTIONS]" && /^enable:[[:space:]]*1[[:space:]]*$/ { on = 1 } END { exit !on }' \
  "$fw_dir/cluster.fw" 2>/dev/null; then
  [[ $CB_ALLOW_UNFIREWALLED == true ]] || die "The Proxmox datacenter firewall is off; the CT access rule would not apply. Enable it or set CB_ALLOW_UNFIREWALLED=true to accept unrestricted access."
  printf 'Warning: the datacenter firewall is off; HTTPS will be reachable outside %s.\n' "$CB_ACCESS_CIDR" >&2
fi

( umask 022; pct create "$CT_ID" "$TEMPLATE" --hostname "$CT_HOSTNAME" --ostype debian \
  --unprivileged 1 --features nesting=1 --cores "$CORES" --memory "$MEMORY_MB" \
  --swap 512 --rootfs "$STORAGE:$ROOTFS_GB" \
  --net0 "name=eth0,bridge=$BRIDGE,ip=$IP_CIDR,gw=$GATEWAY,firewall=1" \
  --onboot 1 --description 'OSR Circuit Breaker infrastructure monitoring target' \
  --tags 'ai;ai-tools;osr-target;circuitbreaker' )
cat > "$fw" <<EOF
[OPTIONS]
enable: 1
policy_in: DROP
policy_out: ACCEPT

[RULES]
IN ACCEPT -source $CB_ACCESS_CIDR -p tcp -dport 443 -log nolog # osr-circuitbreaker-web
EOF
pct start "$CT_ID"
ready=false
for (( attempt=0; attempt<60; attempt++ )); do
  if pct exec "$CT_ID" -- true >/dev/null 2>&1; then ready=true; break; fi
  sleep 1
done
$ready || die "CT $CT_ID did not become ready."
pct exec "$CT_ID" -- bash -c 'apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends ca-certificates curl openssl' </dev/null
pct push "$CT_ID" "$here/install-target.sh" /root/osr-circuitbreaker-install.sh --perms 0700
pct exec "$CT_ID" -- env CB_VERSION="$CB_VERSION" bash /root/osr-circuitbreaker-install.sh </dev/null
printf '\nCircuit Breaker: https://%s/\n' "${IP_CIDR%/*}"
printf 'Complete the first-run wizard and save its vault key.\n'
printf 'If install failed, repair CT %s and rerun /root/osr-circuitbreaker-install.sh inside it.\n' "$CT_ID"
