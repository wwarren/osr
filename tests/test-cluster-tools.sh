#!/usr/bin/env bash
# tools/cluster-lib.sh and the tools that use it, on a mocked two-node cluster
# (plus an offline node): started on pve1, each finds its CT or host by itself
# and acts on the node that holds it. A fake ssh runs the "remote" command here
# as the node it was meant for; a mock pct records what each node was asked.
set -uo pipefail
exec </dev/null

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd -- "$HERE/.." && pwd)
# shellcheck source=tests/lib/assert.sh
source "$HERE/lib/assert.sh"
if (( EUID != 0 )); then
    printf 'SKIP cluster tool runs (they insist on root, as on a Proxmox host)\n'
    summary
    exit
fi

tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
nodes=$tmp/pve/nodes log=$tmp/log
mkdir -p "$tmp/bin" "$tmp/stage" "$tmp/ct" "$nodes"/{pve1,pve2,pve3}/lxc
ct() {  # ct NODE ID TAGS [LINE]
    printf 'hostname: ct%s\nnet0: name=eth0,bridge=vmbr7,ip=192.0.2.%s/24,gw=192.0.2.1\ntags: %s\n%s\n' "$2" "$((10#${2#?}))" "$3" "${4:-}" > "$nodes/$1/lxc/$2.conf"
}
ct pve1 101 'ai;osr-target;hermes' 'dev0: /dev/nvidia0'
ct pve2 201 'ai;osr-router'
ct pve2 202 'osr-target;monitoring'
ct pve2 203 'osr-target;mqtt' 'dev0: /dev/nvidia0'
ct pve2 204 'osr-target;circuitbreaker'
ct pve1 105 'osr-target;gitea'
ct pve2 205 'osr-target;gitea'
cat > "$tmp/pve/.members" <<'JSON'
{"nodename": "pve1", "nodelist": {"pve1": {"id": 1, "online": 1, "ip": "192.0.2.11"},
 "pve2": {"id": 2, "online": 1, "ip": "192.0.2.12"}, "pve3": {"id": 3, "online": 0, "ip": "192.0.2.13"}}}
JSON

stub() { { printf '#!/usr/bin/env bash\nnode=${MOCK_NODE:-pve1}\n'; cat; } > "$tmp/bin/$1"; chmod +x "$tmp/bin/$1"; }
stub hostname <<'M'
echo "$node"
M
# pct refuses another node's CT, like Proxmox's own.
stub pct <<'M'
printf '%s pct %s\n' "$node" "$*" >> "$MOCK_LOG"
sub=$1 id=${2:-}
[[ $sub == list || -f $MOCK_NODES/$node/lxc/$id.conf ]] || { echo "CT $id does not exist on $node" >&2; exit 2; }
case $sub in
    list) printf 'VMID Status Lock Name\n'
          for c in "$MOCK_NODES/$node"/lxc/*.conf; do c=${c##*/}; echo "${c%.conf} running ct"; done ;;
    status) echo 'status: running' ;;
    config) cat "$MOCK_NODES/$node/lxc/$id.conf" ;;
    push) cat -- "$3" > "$MOCK_CT/pushed" ;;
    exec) shift 3
          case "$*" in
              *'mktemp -d '*) t=${*: -1}; echo "${t/XXXXXX/ABC123}" ;;
              *'cat /proc/driver/nvidia/version'*) echo 'NVRM version: NVIDIA UNIX x86_64 Kernel Module  575.64.03  Tue' ;;
              *admin-token*'cat >'*|*'tar --no-same-owner'*) cat > /dev/null ;;
              *'--host-credential'*) echo '$2b$10$aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' ;;
          esac ;;
esac
M
stub ssh <<'M'
alias='' cmd=''
while (( $# )); do
    case $1 in
        -o) [[ $2 != HostKeyAlias=* ]] || alias=${2#*=}; shift 2 ;;
        -e|-O) [[ $1 != -O ]] || exit 0; shift 2 ;;
        -fN) exit 0 ;;
        -*) shift ;;
        root@*) dest=$1; shift; [[ ${1:-} != -- ]] || shift; cmd=$1; break ;;
        *) exit 97 ;;
    esac
done
printf '%s ssh %s %s\n' "$alias" "$dest" "$cmd" >> "$MOCK_LOG"
[[ ! -e $MOCK_CT/down-$alias ]] || exit 255
extra=()
# /etc/pve/lxc is each node's own; the driver tool reads it.
[[ $cmd != *update-gpu-drivers* ]] || extra=("PVE_LXC_DIR=$MOCK_NODES/$alias/lxc")
exec env -i "${extra[@]}" PATH="$MOCK_PATH" HOME="$HOME" TMPDIR="$MOCK_STAGE" MOCK_NODE="$alias" MOCK_LOG="$MOCK_LOG" MOCK_NODES="$MOCK_NODES" \
    MOCK_CT="$MOCK_CT" MOCK_STAGE="$MOCK_STAGE" MOCK_PATH="$MOCK_PATH" MOCK_FAIL="${MOCK_FAIL:-}" PVE_NODES_DIR="$MOCK_NODES" PVE_ETC="$PVE_ETC" \
    OSR_REMOTE_PCT="$OSR_REMOTE_PCT" OSR_LOCAL_NODE="$alias" bash -c "$cmd"
M
stub lspci <<'M'
printf '%s lspci\n' "$node" >> "$MOCK_LOG"
[[ $node == pve2 ]] || exit 0
echo '0000:01:00.0 VGA compatible controller [0300]: NVIDIA Corporation AD102 [GeForce RTX 4090] [10de:2684] (rev a1)'
printf '\tKernel driver in use: nvidia\n'
M
stub nvidia-smi <<'M'
[[ $node == pve2 ]] || exit 9
case $* in *compute_cap*) echo 8.9 ;; esac
M
stub apt-cache </dev/null
export PATH="$tmp/bin:$PATH"
export MOCK_PATH=$PATH MOCK_LOG=$log MOCK_NODES=$nodes MOCK_CT=$tmp/ct MOCK_STAGE=$tmp/stage \
       PVE_ETC=$tmp/pve OSR_REMOTE_PCT=$tmp/bin/pct OSR_LOCAL_NODE=pve1 TMPDIR=$tmp/scratch
mkdir -p "$tmp/scratch"
unset CT_ID ROUTER_CT_ID MONITORING_CT_ID PVE_LXC_DIR
run() { : > "$log"; out=$("$@" 2>&1); rc=$?; }
left() { find "$tmp/stage" "$tmp/scratch" -mindepth 1; }
tool() { bash "$ROOT/tools/$1" "${@:2}"; }

describe 'finding the CT'
run bash -c 'source "$1/tools/cluster-lib.sh"; cluster_load; cluster_find_ct X osr-router router; echo "$X ${CT_NODE[$X]} $LOCAL_NODE"' _ "$ROOT"
assert_contains 'the only tagged CT, wherever it is' '201 pve2 pve1' "$out"
run bash -c 'source "$1/tools/cluster-lib.sh"; cluster_load; cluster_find_ct CT_ID gitea Gitea' _ "$ROOT"
assert_eq 'several stop an unattended run' 1 "$rc"
assert_contains 'naming them' 'Several CTs are tagged gitea (105 205): set CT_ID' "$out"
run env CT_ID=999 bash "$ROOT/tools/install-gitea.sh" --reconfigure --dry-run
assert_contains 'a CT that is nowhere is refused' 'CT 999 (CT_ID) is not on any node' "$out"

describe 'tools that work inside a CT'
run env OPENWEBUI_ADMIN_TOKEN=sekrit bash "$ROOT/tools/webui-images.sh"
assert_eq 'webui-images works on a router on another node' 0 "$rc"
assert_file_contains 'on its node' 'pve2 pct exec 201 -- python3 /root/webui-images.ABC123/webui-images.py' "$log"
assert_not_contains 'the key stays off command lines' sekrit "$(cat "$log")"
assert_eq 'and leaves nothing behind' '' "$(left)"
run tool update-router-services.sh --dry-run
assert_contains 'update-router-services asks nothing on a node' 'Found the router: CT 201 on node pve2' "$out"
assert_not_contains 'not even the location' 'Where is this script' "$out"
assert_file_contains 'and inspects that CT there' 'pve2 pct exec 201 -- systemctl show' "$log"
run env UI_PORT=8081 bash "$ROOT/tools/manager-ui/install.sh"
assert_eq 'the manager UI installs from a node' 0 "$rc"
assert_file_contains 'in the router CT' 'pve2 pct exec 201 -- env NODE_MAJOR=26 NODE_VERSION= UI_PORT=8081 bash /root/manager-ui.ABC123/install.sh' "$log"
run tool install-circuitbreaker.sh --upgrade
assert_eq 'a target upgrade finds its CT' 0 "$rc"
assert_file_contains 'and runs there' 'pve2 pct exec 204 -- env CB_VERSION=' "$log"
run env HCOM_TARGET=hermes bash "$ROOT/tools/install-hcom.sh" --dry-run
assert_contains 'hcom finds the agent' 'the agent: CT 101 on node pve1' "$out"
assert_contains 'and a broker on another node' 'the MQTT broker: CT 203 on node pve2' "$out"
run tool install-nvidia-driver.sh lxc --ct 203
assert_eq 'NVIDIA libraries go into a CT on another node' 0 "$rc"
assert_file_contains "with its host's release" 'pve2 pct exec 203 -- env DRIVER_VERSION=575.64.03' "$log"

describe 'tools that work on a host run on the right one'
run tool setup-host-gpu.sh --node pve2
assert_eq 'the exit status comes back' 0 "$rc"
assert_contains 'with its output' 'GPU_GENERATION=rtx40' "$out"
assert_eq 'the copy is removed' '' "$(left)"
run tool setup-host-gpu.sh --ct 203 --list
assert_contains 'a CT names its node' 'GPU_CARD=0000:01:00.0|nvidia|rtx40' "$out"
run tool setup-host-gpu.sh --list --node all
assert_contains 'every node is listed' 'Node pve2:' "$out"
assert_contains 'an offline one is named' 'Node pve3 is offline' "$out"
run tool setup-host-gpu.sh --need optional
assert_contains 'a caller that reads the output gets this node' 'GPU_STATE=absent' "$out"
assert_not_contains 'and no SSH' ' ssh ' "$(cat "$log")"
run env GPU_GENERATION="x'; touch $tmp/pwned; '" bash "$ROOT/tools/setup-host-gpu.sh" --node pve2 --for "a b; touch $tmp/pwned"
assert_not_contains 'settings are not on the command line' GPU_GENERATION "$(grep ' ssh ' "$log")"
assert_fail 'and are never run' test -e "$tmp/pwned"
if command -v script >/dev/null; then
    out=$(script -qec "bash '$ROOT/tools/setup-host-gpu.sh'" /dev/null </dev/null 2>&1)
    assert_contains 'by hand, the node with the GPU is found' 'Running tools/setup-host-gpu.sh on node pve2' "$out"
    assert_contains 'and reported' 'GPU_STATE=ready' "$out"
fi

run tool update-gpu-drivers.sh --check --no-refresh
assert_contains 'update-gpu-drivers covers this node' '######## Node pve1' "$out"
assert_contains 'and the other with a GPU CT' '######## Node pve2' "$out"
assert_not_contains 'but not one without' 'Node pve3' "$out"
assert_file_contains 'each node probes its own CTs' 'pve2 pct exec 203' "$log"
assert_not_contains 'only its own' 'pve2 pct exec 101' "$(cat "$log")"
run tool update-gpu-drivers.sh --check --no-refresh --ct 203
assert_contains 'one CT means its node' 'Running tools/update-gpu-drivers.sh on node pve2' "$out"
assert_not_contains 'and no other' 'Node pve1' "$out"
touch "$tmp/ct/down-pve2"
run tool update-gpu-drivers.sh --check --no-refresh --node pve2
assert_eq 'an unreachable node is a failure' 1 "$rc"
assert_contains 'with the repair command' 'setup-cluster-ssh.sh --node pve2' "$out"
rm -f "$tmp/ct/down-pve2"

# The setting it needs unattended also shows that settings reach the node.
run env PVE_API_HOST=192.0.2.12 bash "$ROOT/tools/install-monitoring.sh" --reconfigure --dry-run
assert_eq 'a monitoring reconfigure works from another node' 0 "$rc"
assert_contains 'on the node holding the CT' 'Running tools/install-monitoring.sh on node pve2' "$out"
assert_contains 'for that CT' 'reconfigure monitoring CT 202' "$out"
assert_eq 'and leaves nothing behind' '' "$(left)"
run tool add-monitoring-host.sh --name pve2 --dry-run
assert_eq 'a cluster node is watched by its name' 0 "$rc"
assert_contains 'over its cluster address' 'over SSH to root@192.0.2.12' "$out"
assert_contains 'registered in the CT found' 'in monitoring CT 202' "$out"
assert_file_contains 'as the node Proxmox pinned' 'pve2 ssh root@192.0.2.12' "$log"
run tool add-monitoring-host.sh --name elsewhere
assert_contains 'another host still needs an address' 'elsewhere is not a node of this cluster' "$out"

# The exporter tool changes the machine it runs on: only up to its first check.
stub ip </dev/null
run tool setup-temperature-exporter.sh
assert_contains 'the temperature exporter goes to the router host' 'Running tools/setup-temperature-exporter.sh on node pve2' "$out"
assert_contains 'with the bridge of the CT' 'No IPv4 address on vmbr7' "$out"

summary
