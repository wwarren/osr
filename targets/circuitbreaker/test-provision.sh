#!/usr/bin/env bash
# Offline contract checks; no CT or network access is needed.
set -Eeuo pipefail
exec </dev/null
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
python_bin=${PYTHON_BIN:-python3}
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
common=(CT_ID=295 TEMPLATE=local:vztmpl/debian-13-standard_13.1-2_amd64.tar.zst
        STORAGE=local-lvm IP_CIDR=192.0.2.95/24 GATEWAY=192.0.2.1
        "PYTHON_BIN=$python_bin")
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
pass() { printf 'PASS %s\n' "$*"; }
has() { [[ $output == *"$1"* ]] || fail "missing '$1' in: $output"; }
lacks() { [[ $output != *"$1"* ]] || fail "unexpected '$1' in: $output"; }
plan() { output=$(env -i "PATH=$PATH" "${common[@]}" "$@" bash "$here/provision-lxc.sh" --dry-run 2>&1) ||
    fail "the plan with ${*:-the defaults} was refused: $output"; }
# reject REASON SETTING...: the dry run refuses SETTING, saying REASON.
reject() {
    local reason=$1; shift
    if output=$(env -i "PATH=$PATH" "${common[@]}" "$@" bash "$here/provision-lxc.sh" --dry-run 2>&1); then
        fail "accepted $*: $output"
    fi
    has "$reason"
    lacks '+ create CT'
}

plan
has 'HTTPS access'
has '192.0.2.0/24 on TCP 443'
has 'ai;ai-tools;osr-target;circuitbreaker'
has '+ create CT 295; install Circuit Breaker; open https://192.0.2.95/'
plan CB_ACCESS_CIDR=10.8.0.0/24
has '10.8.0.0/24 on TCP 443'
pass 'creation plan and access range'

reject 'MEMORY_MB must be at least 4096' MEMORY_MB=2048
reject 'ROOTFS_GB must be at least 20' ROOTFS_GB=10
reject 'CB_VERSION must be a stable release version' CB_VERSION=main
reject 'CB_VERSION must be a stable release version' CB_VERSION=1.0.0-rc.4
reject 'CB_ALLOW_UNFIREWALLED must be true or false' CB_ALLOW_UNFIREWALLED=maybe
reject 'IP_CIDR must be a valid static IPv4 CIDR' IP_CIDR=192.0.2.999/24
reject 'IP_CIDR must be a valid static IPv4 CIDR' IP_CIDR=dhcp
reject 'GATEWAY must be a valid IPv4 address' GATEWAY=gateway
reject 'Invalid CB_ACCESS_CIDR' CB_ACCESS_CIDR=everyone
reject 'CT_ID must be 100 or greater' CT_ID=99
reject 'Invalid CT_HOSTNAME' CT_HOSTNAME=-bad
reject 'positive integers' CORES=0
pass 'invalid settings are rejected, each with its reason'

# Debian 13 is preferred and Debian 12 (upstream's own Proxmox template) is
# accepted; other releases and distributions are not.
plan TEMPLATE=local:vztmpl/debian-13-standard_13.1-2_amd64.tar.zst
has 'debian-13-standard_13.1-2_amd64.tar.zst'
plan TEMPLATE=local:vztmpl/debian-12-standard_12.7-1_amd64.tar.zst
has 'debian-12-standard_12.7-1_amd64.tar.zst'
for template in debian-11-standard_11.7-1_amd64.tar.zst ubuntu-24.04-standard_24.04-2_amd64.tar.zst \
                debian-13-standard_13.1-2_arm64.tar.zst; do
    reject 'Use a Debian 13 or 12 amd64 LXC template' TEMPLATE=local:vztmpl/$template
done
grep -q "pve_select_template TEMPLATE ':vztmpl/debian-1\[23\]-" "$here/provision-lxc.sh" ||
    fail 'the template selector does not offer Debian 13 and 12'
pass 'Debian 13 and 12 templates are accepted; others are refused'

output=$(env -i "PATH=$PATH" CT_ID=295 CB_VERSION=0.4.7 bash "$here/provision-lxc.sh" --upgrade --dry-run 2>&1) ||
    fail "upgrade dry run: $output"
has 'Circuit Breaker upgrade'
has '0.4.7'
output=$(env -i "PATH=$PATH" CT_ID=295 CB_VERSION=0.4.7 bash "$here/provision-lxc.sh" --reconfigure --dry-run 2>&1) ||
    fail "reconfigure dry run: $output"
has 'Circuit Breaker upgrade'
if output=$(env -i "PATH=$PATH" CT_ID=295 CB_VERSION=main bash "$here/provision-lxc.sh" --upgrade --dry-run 2>&1); then
    fail "an upgrade to main was planned: $output"
fi
has 'CB_VERSION must be a stable release version'
pass 'upgrade dry run'

# The provisioner's default release is the repository pin that
# tools/upgrade-all.sh reads from install-target.sh.
pin=$(sed -n 's/^CB_DEFAULT_VERSION=//p' "$here/install-target.sh")
[[ -n $pin ]] || fail 'install-target.sh has no CB_DEFAULT_VERSION'
plan
has "Release"
has "$pin"
pass "the plan installs the pinned release $pin"

mkdir -p "$tmp/nodes/pve1/lxc" "$tmp/firewall"
cat > "$tmp/nodes/pve1/lxc/295.conf" <<'CONF'
hostname: circuitbreaker
net0: name=eth0,bridge=vmbr0,ip=192.0.2.95/24,gw=192.0.2.1,firewall=1
tags: ai;ai-tools;osr-target;circuitbreaker
CONF
cat > "$tmp/firewall/295.fw" <<'FW'
[OPTIONS]
enable: 1
policy_in: DROP
[RULES]
FW
"$python_bin" "$here/../monitoring/discover.py" probes --monitor-ip 192.0.2.90 \
  --nodes-dir "$tmp/nodes" --firewall-dir "$tmp/firewall" --out "$tmp/probes.json" \
  --summary "$tmp/summary.json" || fail 'monitoring discovery failed'
"$python_bin" - "$tmp/probes.json" "$tmp/summary.json" <<'PY' || fail 'monitoring does not probe Circuit Breaker as expected'
import json, sys
probes = json.load(open(sys.argv[1], encoding='utf-8'))
summary = json.load(open(sys.argv[2], encoding='utf-8'))
assert len(probes) == 1, probes
assert probes[0]['targets'] == ['192.0.2.95:443'], probes
assert probes[0]['labels']['__param_module'] == 'tcp_connect', probes
assert summary['firewall'] == {'295': [443]}, summary
PY
pass 'OSR monitoring discovers Circuit Breaker and its probe firewall rule'

bash -n "$here/provision-lxc.sh" "$here/install-target.sh"
printf 'Circuit Breaker dry-run plans and validation passed. No CT was created.\n'
