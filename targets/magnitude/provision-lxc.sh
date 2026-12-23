#!/usr/bin/env bash
# Run on the Proxmox host, never inside the router CT. A GPU is optional.
set -Eeuo pipefail

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
source "$(dirname -- "${BASH_SOURCE[0]}")/pve-select.sh"
source "$(dirname -- "${BASH_SOURCE[0]}")/../nvidia-lxc.sh"
source "$(dirname -- "${BASH_SOURCE[0]}")/model-select.sh"
usage() {
    cat <<'USAGE'
Usage: bash provision-lxc.sh [--dry-run]
       bash provision-lxc.sh --reconfigure [--dry-run]   add a model to an existing CT

The installer asks for the CT ID (default: the cluster's next free ID, which
unattended runs take), IP/CIDR (or dhcp) and a gateway for static IPs. Preset
CT_ID to choose another ID, and IP_CIDR and GATEWAY for unattended runs.

Creates an unprivileged Proxmox VE 9 LXC, unpacks a pinned, checksum-verified
release of https://github.com/magnitudedev/magnitude in it, and runs its
OpenAI-compatible API as a systemd service with a random API key generated in
the CT. After GPU selection it asks which model to download: Magnitude's own
recommendation for the CT, one of its catalog (model-select.sh), or a Hugging
Face GGUF. Unattended runs download none unless MAGNITUDE_MODEL is set.
--dry-run validates settings and prints the PVE command plan.

--reconfigure downloads and loads another model in an existing Magnitude CT
(CT_ID, or the one CT tagged magnitude on this node). The models already there
stay; remove one with: pct exec <CT_ID> -- magnitude models rm <model ID>.

Required: TEMPLATE (downloaded Ubuntu 22.04/24.04 or Debian 12/13 amd64;
Debian 13 for AMD and Intel GPUs), STORAGE (rootdir storage), IP_CIDR
(a.b.c.d/nn or dhcp). GATEWAY is required for a static address. A CT given an
NVIDIA GPU installs user-space matching the loaded host NVIDIA driver.
Interactive runs list downloaded templates and eligible rootdir storage when
those values are unset. This script creates a new CT; to resume or upgrade an
existing Magnitude CT, run its guest install-target.sh.

Optional: CT_HOSTNAME=magnitude-target, BRIDGE=vmbr0, CORES=8, MEMORY_MB=65536
          (8192 or more), SWAP_MB=0, ROOTFS_GB=160 (20 or more), ONBOOT=1,
          NAMESERVER, VLAN_TAG, SSH_PUBLIC_KEY=<readable file>,
          GPU_DEVICES= (empty: the host's GPU is found with
                      tools/setup-host-gpu.sh, which checks its driver and offers
                      to install one; no usable GPU gives the CPU. Or name the
                      devices: '/dev/nvidia0 /dev/nvidiactl /dev/nvidia-uvm', or
                      an AMD or Intel card's render node, e.g.
                      /dev/dri/renderD128),
          GPU_CARD=<PCI address> (with GPU_DEVICES empty: the card to use when
                      the host has several, as setup-host-gpu.sh --list prints it),
          GPU_GID=44 (the CT group given the GPU nodes; 44 is "video"),
          NVIDIA_DRIVER_VERSION=auto (loaded host driver; or an exact-version check),
          NVIDIA_GUEST_INSTALLER=<host path to matching LXC helper>,
          MAGNITUDE_BACKEND=auto (auto|gpu|cpu: gpu stops without a GPU; cpu
                      never looks for one. Magnitude itself picks CUDA or Vulkan),
          MAGNITUDE_VERSION=0.3.49 (tested default),
          MAGNITUDE_MODEL= (empty: the menu interactively, none unattended; none,
                      auto, an ID of model-select.sh, or owner/repo[:QUANT]),
          MAGNITUDE_CONTEXT=auto (that model's context, e.g. 64k),
          MAGNITUDE_DRAFTER=auto (that model's drafter: auto, none, built-in or
                      a reference),
          MAGNITUDE_PORT=10100,
          MAGNITUDE_IDLE_MINUTES=never (or 1-65535: unload an unused model),
          MAGNITUDE_WEB_APP=false (true: Magnitude's browser app, signed in to
                      with the API key),
          MAGNITUDE_ALLOWED_HOSTS=none (host names clients use for the CT
                      besides its IP address, comma-separated),
          MAGNITUDE_READY_TIMEOUT=900.

The new CT is retained if a later step fails so setup can be inspected and
resumed. No existing CT, router, host driver, or host network setting is changed.
USAGE
}

ipv4() {
    local value=$1 octet
    local -a octets
    [[ $value =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    IFS=. read -r -a octets <<< "$value"
    for octet in "${octets[@]}"; do
        [[ $octet =~ ^(0|[1-9][0-9]{0,2})$ ]] && (( octet <= 255 )) || return 1
    done
}
valid_ip_cidr() {
    local address prefix
    [[ $1 == dhcp ]] && return 0
    [[ $1 =~ ^([^/]+)/([0-9]{1,2})$ ]] || return 1
    address=${BASH_REMATCH[1]}; prefix=${BASH_REMATCH[2]}
    ipv4 "$address" && [[ $prefix =~ ^(0|[1-9][0-9]?)$ ]] && (( prefix <= 32 ))
}
positive_int() { [[ $2 =~ ^[1-9][0-9]{0,8}$ ]] || die "$1 must be a positive integer."; }
run() {
    printf '+'; printf ' %q' "$@"; printf '\n'
    if (( ! dry_run )); then "$@"; fi
}
push_deploy_files() {
    run pct exec "$CT_ID" -- install -d -m 0700 /root/magnitude-target-deploy
    run pct push "$CT_ID" "$1/install-target.sh" /root/magnitude-target-deploy/install-target.sh --perms 0755
    run pct push "$CT_ID" "$1/magnitude.service" /root/magnitude-target-deploy/magnitude.service --perms 0644
    run pct push "$CT_ID" "$1/magnitude-release.txt" /root/magnitude-target-deploy/magnitude-release.txt --perms 0644
    run pct push "$CT_ID" "$1/model-select.sh" /root/magnitude-target-deploy/model-select.sh --perms 0644
}

dry_run=0
reconfigure=0
while (( $# )); do
    case $1 in
        --dry-run) dry_run=1 ;;
        --reconfigure) reconfigure=1 ;;
        --help|-h) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
    shift
done

CT_ID=${CT_ID:-}
TEMPLATE=${TEMPLATE:-}
STORAGE=${STORAGE:-}
IP_CIDR=${IP_CIDR:-}
GATEWAY=${GATEWAY:-}
CT_HOSTNAME=${CT_HOSTNAME:-magnitude-target}
BRIDGE=${BRIDGE:-vmbr0}
CORES=${CORES:-8}
MEMORY_MB=${MEMORY_MB:-65536}
SWAP_MB=${SWAP_MB:-0}
ROOTFS_GB=${ROOTFS_GB:-160}
ONBOOT=${ONBOOT:-1}
NAMESERVER=${NAMESERVER:-}
VLAN_TAG=${VLAN_TAG:-}
SSH_PUBLIC_KEY=${SSH_PUBLIC_KEY:-}
# Magnitude runs on the CPU too: a GPU is a speedup, never a requirement. With
# GPU_DEVICES empty and none found on the host, the CT gets no --devN line.
GPU_DEVICES=${GPU_DEVICES:-}
# The Magnitude service runs as an unprivileged account that joins this group, so
# the nodes must not be root's group inside the CT.
GPU_GID=${GPU_GID:-44}
NVIDIA_DRIVER_VERSION=${NVIDIA_DRIVER_VERSION:-auto}
MAGNITUDE_DEFAULT_VERSION=$(sed -n 's/^version=//p' "$(dirname -- "${BASH_SOURCE[0]}")/magnitude-release.txt")
MAGNITUDE_VERSION=${MAGNITUDE_VERSION:-$MAGNITUDE_DEFAULT_VERSION}
MAGNITUDE_VERSION=${MAGNITUDE_VERSION#v}
MAGNITUDE_BACKEND=${MAGNITUDE_BACKEND:-auto}
MAGNITUDE_MODEL=${MAGNITUDE_MODEL:-}
MAGNITUDE_CONTEXT=${MAGNITUDE_CONTEXT:-auto}
MAGNITUDE_DRAFTER=${MAGNITUDE_DRAFTER:-auto}
MAGNITUDE_PORT=${MAGNITUDE_PORT:-10100}
MAGNITUDE_IDLE_MINUTES=${MAGNITUDE_IDLE_MINUTES:-never}
MAGNITUDE_WEB_APP=${MAGNITUDE_WEB_APP:-false}
MAGNITUDE_ALLOWED_HOSTS=${MAGNITUDE_ALLOWED_HOSTS:-none}
MAGNITUDE_READY_TIMEOUT=${MAGNITUDE_READY_TIMEOUT:-900}
deploy_files=(install-target.sh magnitude.service magnitude-release.txt model-select.sh)

# valid_model_options: what goes with a model download.
valid_model_options() {
    [[ $MAGNITUDE_CONTEXT =~ ^(auto|[1-9][0-9]{0,8}[kKmM]?)$ ]] || die 'MAGNITUDE_CONTEXT must be auto or a size such as 64k.'
    [[ ${#MAGNITUDE_DRAFTER} -le 400 && $MAGNITUDE_DRAFTER =~ ^[A-Za-z0-9][A-Za-z0-9._:/+@-]*$ ]] || die 'Invalid MAGNITUDE_DRAFTER.'
    [[ $MAGNITUDE_READY_TIMEOUT =~ ^[1-9][0-9]{0,5}$ ]] || die 'MAGNITUDE_READY_TIMEOUT must be a positive number of seconds.'
}

# --- --reconfigure: add a model to an existing Magnitude CT ------------------
# Reads the CT (read-only, so a dry run reads it too), asks, then runs the
# guest's install-target.sh --model. Nothing is replaced: Magnitude keeps
# several models and loads the one a request names.
reconfigure_model() {
    local source_dir file shown free
    source_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
    for file in "${deploy_files[@]}"; do [[ -r $source_dir/$file ]] || die "Missing deployment file: $source_dir/$file"; done
    command -v pct >/dev/null || die 'Missing PVE command: pct (run --reconfigure on the Proxmox host).'
    (( dry_run )) || [[ $EUID -eq 0 ]] || die 'Run as root on the PVE host.'
    valid_model_options
    if [[ -z $CT_ID ]]; then
        CT_ID=$(pve_tagged_ct magnitude) || CT_ID=''
        if pve_asks && (( ! dry_run )); then
            printf 'Magnitude CT ID%s: ' "${CT_ID:+ [$CT_ID]}" >&2
            IFS= read -r shown || die 'Input ended; nothing was changed.'
            CT_ID=${shown:-$CT_ID}
        fi
    fi
    [[ $CT_ID =~ ^[1-9][0-9]{2,8}$ ]] || die 'Set CT_ID to the Magnitude CT to reconfigure (no single CT here is tagged magnitude).'
    [[ $(pct status "$CT_ID" 2>/dev/null) == 'status: running' ]] || die "CT $CT_ID is not running (or does not exist); start it and retry."
    pct exec "$CT_ID" -- test -x /opt/magnitude/cli/current/magnitude </dev/null ||
        die "CT $CT_ID has no Magnitude installation (/opt/magnitude); create one with this script without --reconfigure."
    free=$(pct exec "$CT_ID" -- df -PB1 /var/lib/magnitude 2>/dev/null </dev/null | awk 'NR == 2 { print $4 }')
    [[ $free =~ ^[0-9]+$ ]] || free=''
    magnitude_choose_model "$(if pve_asks && (( ! dry_run )); then echo true; else echo false; fi)" "$free" ||
        die 'No model was chosen; nothing was changed.'
    if [[ $MAGNITUDE_MODEL == none ]]; then printf 'Nothing to change.\n'; return 0; fi
    pve_summary "Magnitude: add a model to CT $CT_ID"
    pve_row 'Model' "$(magnitude_model_label "$MAGNITUDE_MODEL")"
    pve_row 'Context, drafter' "$MAGNITUDE_CONTEXT, $MAGNITUDE_DRAFTER"
    [[ -z $free ]] || pve_row 'Free disk' "$(( free / 1000000000 )) GB"
    pve_confirm "Download this model in Magnitude CT $CT_ID?"
    push_deploy_files "$source_dir"
    run pct exec "$CT_ID" -- env "MAGNITUDE_MODEL=$MAGNITUDE_MODEL" "MAGNITUDE_CONTEXT=$MAGNITUDE_CONTEXT" \
        "MAGNITUDE_DRAFTER=$MAGNITUDE_DRAFTER" "MAGNITUDE_READY_TIMEOUT=$MAGNITUDE_READY_TIMEOUT" \
        bash /root/magnitude-target-deploy/install-target.sh --model
    if (( dry_run )); then printf 'Dry run: CT %s was only read.\n' "$CT_ID"; fi
}
if (( reconfigure )); then
    reconfigure_model
    exit 0
fi

# --- Questions: the container, one section ----------------------------------
valid_template_volume() { [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9._-]*:vztmpl/[A-Za-z0-9._-]+$ ]]; }
valid_storage_id() { [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; }
pve_ask_new_ct Magnitude
positive_int ROOTFS_GB "$ROOTFS_GB"
if pve_interactive && (( ! dry_run )); then _pve_heading; fi
pve_select_template TEMPLATE '^[A-Za-z0-9][A-Za-z0-9._-]*:vztmpl/(ubuntu-(22\.04|24\.04)|debian-(12|13))-[A-Za-z0-9._-]+_amd64\.tar\.(zst|xz|gz)$'
pve_select_storage STORAGE rootdir "$ROOTFS_GB"
pve_suggest TEMPLATE 'Ubuntu 22.04/24.04 or Debian 12/13 amd64 template' '' valid_template_volume 'Use a downloaded LXC template volume (storage:vztmpl/...).'
pve_suggest STORAGE 'Root disk storage' '' valid_storage_id
pve_ask_network Magnitude dhcp

[[ $CT_ID =~ ^[1-9][0-9]{2,8}$ ]] || die 'CT_ID must be an unused numeric ID of 100 or more.'
[[ $TEMPLATE =~ ^[A-Za-z0-9][A-Za-z0-9._-]*:vztmpl/(ubuntu-(22\.04|24\.04)|debian-(12|13))-[A-Za-z0-9._-]+_amd64\.tar\.(zst|xz|gz)$ ]] || \
    die 'TEMPLATE must be a downloaded Ubuntu 22.04/24.04 or Debian 12/13 amd64 LXC template.'
[[ $STORAGE =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die 'STORAGE must be a Proxmox rootdir storage ID.'
valid_ip_cidr "$IP_CIDR" || die 'IP_CIDR must be dhcp or a valid IPv4 address/CIDR.'
if [[ $IP_CIDR != dhcp ]]; then ipv4 "$GATEWAY" || die 'GATEWAY must be a valid IPv4 address for a static IP.'; fi
[[ $CT_HOSTNAME =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]] || die 'CT_HOSTNAME must be a DNS label.'
[[ $BRIDGE =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die 'Invalid BRIDGE.'
for name in CORES MEMORY_MB ROOTFS_GB; do positive_int "$name" "${!name}"; done
# Floors for Magnitude alone, not for a model.
(( MEMORY_MB >= 8192 )) || die 'MEMORY_MB must be at least 8192 for Magnitude (most models need more).'
(( ROOTFS_GB >= 20 )) || die 'ROOTFS_GB must be at least 20 for Magnitude and its smallest models.'
[[ $SWAP_MB =~ ^(0|[1-9][0-9]{0,8})$ ]] || die 'SWAP_MB must be a nonnegative integer.'
[[ $ONBOOT =~ ^[01]$ ]] || die 'ONBOOT must be 0 or 1.'
[[ -z $NAMESERVER ]] || ipv4 "$NAMESERVER" || die 'NAMESERVER must be one IPv4 address.'
if [[ -n $VLAN_TAG ]]; then positive_int VLAN_TAG "$VLAN_TAG"; (( VLAN_TAG <= 4094 )) || die 'VLAN_TAG must be 1..4094.'; fi
[[ -z $SSH_PUBLIC_KEY || -r $SSH_PUBLIC_KEY ]] || die 'SSH_PUBLIC_KEY must be a readable file.'
[[ $GPU_GID =~ ^[1-9][0-9]{0,4}$ ]] && (( GPU_GID <= 65535 )) || die 'GPU_GID must be a non-root group ID (1..65535).'
[[ $NVIDIA_DRIVER_VERSION == auto || $NVIDIA_DRIVER_VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die 'Invalid NVIDIA_DRIVER_VERSION.'
[[ $MAGNITUDE_VERSION =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z.-]+)?$ ]] || die 'MAGNITUDE_VERSION must be a release such as 0.3.49.'
[[ $MAGNITUDE_BACKEND =~ ^(auto|gpu|cpu)$ ]] || die 'MAGNITUDE_BACKEND must be auto, gpu or cpu.'
[[ $MAGNITUDE_PORT =~ ^[1-9][0-9]{0,4}$ ]] && (( MAGNITUDE_PORT >= 1024 && MAGNITUDE_PORT <= 65535 )) || die 'MAGNITUDE_PORT must be 1024..65535.'
[[ $MAGNITUDE_IDLE_MINUTES == never ]] || { [[ $MAGNITUDE_IDLE_MINUTES =~ ^[1-9][0-9]{0,4}$ ]] && (( MAGNITUDE_IDLE_MINUTES <= 65535 )); } ||
    die 'MAGNITUDE_IDLE_MINUTES must be never or 1..65535.'
[[ $MAGNITUDE_WEB_APP == true || $MAGNITUDE_WEB_APP == false ]] || die 'MAGNITUDE_WEB_APP must be true or false.'
[[ ${#MAGNITUDE_ALLOWED_HOSTS} -le 500 && $MAGNITUDE_ALLOWED_HOSTS =~ ^[A-Za-z0-9][A-Za-z0-9.,-]*$ ]] || die 'MAGNITUDE_ALLOWED_HOSTS must be none or host names separated by commas.'
valid_model_options

source_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# Where to send a host without a GPU driver (the router installer runs it too).
gpu_hint=" Without a driver for that GPU on this host, run: bash ${source_dir%/*/*}/tools/setup-host-gpu.sh"
for file in "${deploy_files[@]}"; do [[ -r $source_dir/$file ]] || die "Missing deployment file: $source_dir/$file"; done
NVIDIA_GUEST_INSTALLER=${NVIDIA_GUEST_INSTALLER:-$source_dir/../../tools/install-nvidia-driver.sh}
[[ -r $NVIDIA_GUEST_INSTALLER ]] || die "Missing NVIDIA LXC user-space helper: $NVIDIA_GUEST_INSTALLER"

# Check the CT and its host prerequisites before the GPU helper can change the
# host driver. In particular, an occupied CT ID or missing storage must not
# leave a driver installed for a CT that cannot be created.
if (( ! dry_run )); then
    [[ $EUID -eq 0 ]] || die 'Run as root on the PVE host.'
    for command_name in pveversion pct pvesh pvesm; do
        command -v "$command_name" >/dev/null || die "Missing PVE command: $command_name"
    done
    [[ $(pveversion) == pve-manager/9.* ]] || die 'This script targets Proxmox VE 9.x.'
    [[ -d /etc/pve/nodes ]] || die '/etc/pve is unavailable.'
    if ! pvesh get /cluster/nextid --vmid "$CT_ID" >/dev/null; then
        if pct status "$CT_ID" >/dev/null 2>&1; then
            die "CT $CT_ID already exists. This script only creates new Magnitude CTs; resume or upgrade it with: pct exec $CT_ID -- bash /root/magnitude-target-deploy/install-target.sh"
        fi
        die "CT ID $CT_ID is unavailable in this cluster."
    fi
    [[ -d /sys/class/net/$BRIDGE ]] || die "Bridge interface is missing: $BRIDGE"
    template_path=$(pvesm path "$TEMPLATE")
    [[ -f $template_path && -r $template_path ]] || die "Template is not readable: $TEMPLATE"
    storage_ready=0
    while read -r storage_name _ status _; do
        [[ $storage_name == "$STORAGE" && $status == active ]] && storage_ready=1
    done < <(pvesm status --content rootdir 2>/dev/null || true)
    (( storage_ready )) || die "Storage is not active or does not support rootdir: $STORAGE"
fi

# --- The host's GPU ------------------------------------------------------------
# With no GPU_DEVICES, find the GPU the way the OSR installer does: the host
# tool checks (and with consent installs) the driver and reports the card: its
# /dev/nvidia<minor>, or its render node for Vulkan. auto runs on the CPU
# without one; gpu needs one. HOST_GPU_TOOL is for tests.
HOST_GPU_TOOL=${HOST_GPU_TOOL:-${source_dir%/*/*}/tools/setup-host-gpu.sh}
GPU_CARD=${GPU_CARD:-}
[[ -z $GPU_CARD || $GPU_CARD =~ ^([0-9a-fA-F]{4}:)?[0-9a-fA-F]{2}:[0-9a-fA-F]{2}\.[0-7]$ ]] ||
    die 'GPU_CARD must be a PCI address such as 0000:03:00.0.'
gpu_detected=''
gpu_minor_pending=''
if [[ -z $GPU_DEVICES && $MAGNITUDE_BACKEND != cpu ]]; then
    case $MAGNITUDE_BACKEND in
        gpu) gpu_need=required gpu_vendors=nvidia,amd,intel ;;
        *) gpu_need=optional gpu_vendors=nvidia,amd,intel ;;
    esac
    [[ -r $HOST_GPU_TOOL ]] || die "Missing the host GPU tool: $HOST_GPU_TOOL"
    gpu_args=(--need "$gpu_need" --vendors "$gpu_vendors" --for Magnitude --amd-render-only)
    [[ -z $GPU_CARD ]] || gpu_args+=(--card "$GPU_CARD")
    (( ! dry_run )) || gpu_args+=(--dry-run)
    printf '\n== GPU on this host (%s) ==\n' "$gpu_vendors" >&2
    gpu_rc=0
    gpu_out=$(bash "$HOST_GPU_TOOL" "${gpu_args[@]}") || gpu_rc=$?
    case $gpu_rc in
        0) ;;
        2) die "Reboot this host, then run this again: the GPU driver is set up but needs a reboot to use the card. Nothing was created." ;;
        *) die "The host's GPU is not ready for MAGNITUDE_BACKEND=$MAGNITUDE_BACKEND (see above). Fix it with: bash $HOST_GPU_TOOL, or set MAGNITUDE_BACKEND=cpu. Nothing was created." ;;
    esac
    gpu_state=$(sed -n 's/^GPU_STATE=//p' <<< "$gpu_out")
    gpu_vendor=$(sed -n 's/^GPU_VENDOR=//p' <<< "$gpu_out")
    gpu_render=$(sed -n 's/^GPU_RENDER_NODE=//p' <<< "$gpu_out")
    gpu_minor=$(sed -n 's/^GPU_NVIDIA_MINOR=//p' <<< "$gpu_out")
    gpu_pci=$(sed -n 's/^GPU_PCI=//p' <<< "$gpu_out")
    case $gpu_state:$gpu_vendor in
        ready:nvidia|planned:nvidia)
            [[ -z $gpu_minor || $gpu_minor =~ ^[0-9]+$ ]] || die "The host GPU tool reported an invalid NVIDIA minor: $gpu_minor"
            # A ready card must name its own minor, or another card would be
            # mapped. A planned one (a dry run before the driver is installed)
            # has none yet: the plan shows /dev/nvidia0 and says so, and a real
            # run installs the driver first and maps the card's own minor.
            [[ $gpu_state != ready || -z $GPU_CARD || -n $gpu_minor ]] ||
                die "The host GPU tool could not identify /dev/nvidia<minor> for GPU_CARD=$GPU_CARD; refusing to map a different NVIDIA card."
            if [[ $gpu_state == planned && -n $GPU_CARD && -z $gpu_minor ]]; then
                gpu_minor_pending=" (dry run: the NVIDIA driver is not installed yet, so this card's /dev/nvidia<minor> is unknown; /dev/nvidia0 stands in for it, and a real run maps the card's own minor)"
                printf 'Note: GPU_CARD=%s%s.\n' "$GPU_CARD" "$gpu_minor_pending" >&2
            fi
            GPU_DEVICES="/dev/nvidia${gpu_minor:-0} /dev/nvidiactl /dev/nvidia-uvm"
            # Optional: only some driver setups create it, and nothing here needs it.
            if [[ -c /dev/nvidia-uvm-tools ]]; then GPU_DEVICES+=' /dev/nvidia-uvm-tools'; fi
            # The card's compute capability without the dot (86 is 8.6). CUDA
            # in Magnitude starts at 8.0; older cards go through Vulkan.
            gpu_arch=$(sed -n 's/^GPU_CUDA_ARCH=//p' <<< "$gpu_out")
            if [[ $gpu_arch =~ ^[0-9]+$ ]] && (( gpu_arch < 80 )); then
                printf 'Note: this NVIDIA card is older than Ampere, so Magnitude uses it through Vulkan instead of CUDA (slower; needs a driver with Vulkan 1.3).\n' >&2
            fi ;;
        ready:amd|ready:intel|planned:amd|planned:intel)
            if [[ $gpu_render =~ ^/dev/dri/renderD[0-9]+$ ]]; then
                GPU_DEVICES=$gpu_render
            elif [[ $gpu_state == ready ]]; then
                die "The host GPU tool found the $gpu_vendor GPU${gpu_pci:+ at $gpu_pci} but no render node for it; check its driver with: bash $HOST_GPU_TOOL"
            fi ;;
    esac
    if [[ -n $GPU_DEVICES ]]; then
        gpu_detected="$gpu_vendor${gpu_pci:+ at $gpu_pci}"
        printf 'Magnitude uses the %s GPU%s (%s): %s\n' "$gpu_vendor" "${gpu_pci:+ at $gpu_pci}" "$gpu_state" "$GPU_DEVICES" >&2
    elif [[ $MAGNITUDE_BACKEND == auto ]]; then
        printf 'Note: no usable GPU on this host (%s); Magnitude runs on the CPU. To use one, set up its driver with bash %s and run this again.\n' \
            "${gpu_state:-unknown}" "$HOST_GPU_TOOL" >&2
    else
        die "No ${gpu_vendors//,/ or } GPU is ready on this host for MAGNITUDE_BACKEND=$MAGNITUDE_BACKEND (${gpu_state:-unknown}); run bash $HOST_GPU_TOOL, or set MAGNITUDE_BACKEND=cpu."
    fi
fi

read -r -a devices <<< "$GPU_DEVICES"
declare -A seen_devices=()
have_gpu=0; have_ctl=0; have_uvm=0; have_nvidia=0; have_dri=0
for device in "${devices[@]}"; do
    [[ $device =~ ^/dev/[A-Za-z0-9_./-]+$ && $device != *'/../'* && $device != *'/./'* ]] || die "Invalid GPU device path: $device"
    [[ -z ${seen_devices[$device]:-} ]] || die "Duplicate GPU device path: $device"
    seen_devices[$device]=1
    case $device in
        /dev/nvidia[0-9]*) [[ $device =~ ^/dev/nvidia[0-9]+$ ]] || die "Invalid GPU device path: $device"; have_gpu=1; have_nvidia=1 ;;
        /dev/nvidiactl) have_ctl=1; have_nvidia=1 ;;
        /dev/nvidia-uvm) have_uvm=1; have_nvidia=1 ;;
        /dev/nvidia-uvm-tools) have_nvidia=1 ;;
        /dev/dri/renderD[0-9]*) have_dri=1 ;;
        *) die "GPU_DEVICES takes NVIDIA nodes (/dev/nvidia*) or a render node (/dev/dri/renderD<n>), not $device." ;;
    esac
    if (( ! dry_run )); then [[ -c $device ]] || die "GPU device is missing on the PVE host: $device.$gpu_hint"; fi
done
(( ${#devices[@]} <= 32 )) || die 'GPU_DEVICES lists too many device paths (32 at most).'
(( ! (have_nvidia && have_dri) )) || die "GPU_DEVICES mixes NVIDIA nodes and a render node; pass one vendor's."
if (( have_nvidia )); then
    # A CUDA CT: it must get the full NVIDIA node set, or the guest driver cannot
    # work. An empty GPU_DEVICES is the supported CPU-only case and skips this.
    (( have_gpu && have_ctl && have_uvm )) ||
        die 'GPU_DEVICES must include /dev/nvidiaN, /dev/nvidiactl and /dev/nvidia-uvm, or be empty for a CPU-only CT.'
    [[ $NVIDIA_DRIVER_VERSION == auto ]] || nvidia_lxc_require_series "$NVIDIA_DRIVER_VERSION" 525 'Magnitude'
fi
[[ $MAGNITUDE_BACKEND != gpu ]] || (( have_nvidia || have_dri )) ||
    die 'MAGNITUDE_BACKEND=gpu needs a GPU: none was found and GPU_DEVICES is empty.'
gpu_label='none (CPU)'
(( ! have_nvidia )) || gpu_label="NVIDIA: ${devices[*]}"
(( ! have_dri )) || gpu_label="render node (Vulkan): ${devices[*]}"
[[ -z $gpu_detected ]] || gpu_label+=" (found on this host: $gpu_detected)$gpu_minor_pending"

# Models go on the root disk: its size less about 6 GiB for the system, the
# release (0.9 GB, twice during an upgrade) and compiled kernels.
model_disk=$(( (ROOTFS_GB - 6) * 1073741824 ))
magnitude_choose_model "$(if pve_asks && (( ! dry_run )); then echo true; else echo false; fi)" "$model_disk" ||
    die 'Could not choose a Magnitude model.'

ostype=debian
[[ $TEMPLATE == *:vztmpl/ubuntu-* ]] && ostype=ubuntu
net="name=eth0,bridge=$BRIDGE,ip=$IP_CIDR,firewall=1"
[[ -z $GATEWAY || $IP_CIDR == dhcp ]] || net+=",gw=$GATEWAY"
[[ -z $VLAN_TAG ]] || net+=",tag=$VLAN_TAG"
create=(pct create "$CT_ID" "$TEMPLATE" --hostname "$CT_HOSTNAME" --ostype "$ostype"
    --unprivileged 1 --features nesting=1 --cores "$CORES" --memory "$MEMORY_MB" --swap "$SWAP_MB"
    --rootfs "$STORAGE:$ROOTFS_GB" --net0 "$net" --onboot "$ONBOOT" --tags 'ai;ai-model;osr-target;magnitude'
    --description "Magnitude inference target; OpenAI API on TCP $MAGNITUDE_PORT, /inference/v1")
[[ -z $NAMESERVER ]] || create+=(--nameserver "$NAMESERVER")
[[ -z $SSH_PUBLIC_KEY ]] || create+=(--ssh-public-keys "$SSH_PUBLIC_KEY")
for i in "${!devices[@]}"; do create+=("--dev$i" "path=${devices[$i]},gid=$GPU_GID,mode=0660"); done

if (( ! dry_run )); then
    # nvidia-smi is only needed when the CT is handed NVIDIA devices.
    if (( have_nvidia )); then
        command -v nvidia-smi >/dev/null || die "Missing PVE/driver command: nvidia-smi.$gpu_hint"
    fi
    if (( have_nvidia )); then
        host_driver=$(nvidia_lxc_host_version) || die 'Cannot determine the loaded NVIDIA driver version on this Proxmox host.'
        [[ $NVIDIA_DRIVER_VERSION == auto || $host_driver == "$NVIDIA_DRIVER_VERSION" ]] ||
            die "Host NVIDIA driver is $host_driver; expected $NVIDIA_DRIVER_VERSION."
        NVIDIA_DRIVER_VERSION=$host_driver
        nvidia_lxc_require_series "$NVIDIA_DRIVER_VERSION" 525 'Magnitude'
    fi
else
    [[ $NVIDIA_DRIVER_VERSION != auto ]] || NVIDIA_DRIVER_VERSION='<host-nvidia-driver-version>'
fi

trap 'printf "Provisioning stopped at line %s. CT %s is kept for inspection.\n" "$LINENO" "$CT_ID" >&2' ERR
pve_summary "Magnitude: create"
pve_row 'Magnitude CT' "$CT_ID ($CT_HOSTNAME), $CORES cores, ${MEMORY_MB} MiB, ${ROOTFS_GB} GiB on $STORAGE"
pve_row 'Template' "$TEMPLATE"
pve_row 'Network' "$IP_CIDR${GATEWAY:+ via $GATEWAY} on $BRIDGE${VLAN_TAG:+ (VLAN $VLAN_TAG)}"
pve_row 'GPU' "$gpu_label"
pve_row 'Server' "Magnitude $MAGNITUDE_VERSION, port $MAGNITUDE_PORT, API at /inference/v1"
pve_row 'Browser app' "$( [[ $MAGNITUDE_WEB_APP == true ]] && echo "http://<CT>:$MAGNITUDE_PORT/, signed in to with the API key" || echo 'off (API only)')"
pve_row 'Unload an idle model' "$( [[ $MAGNITUDE_IDLE_MINUTES == never ]] && echo never || echo "after $MAGNITUDE_IDLE_MINUTES minutes")"
pve_row 'Model' "$(magnitude_model_label "$MAGNITUDE_MODEL")"
[[ $MAGNITUDE_MODEL == none ]] || pve_row 'Context, drafter' "$MAGNITUDE_CONTEXT, $MAGNITUDE_DRAFTER"
pve_confirm "Create Magnitude CT $CT_ID?"
(umask 022; run "${create[@]}")
# GPU drivers lock host memory for the experts kept in RAM. systemd's
# LimitMEMLOCK must be allowed by the outer LXC hard limit too.
ct_config="/etc/pve/lxc/${CT_ID}.conf"
if (( dry_run )); then
    printf '+ set lxc.prlimit.memlock: unlimited in %s\n' "$ct_config"
else
    [[ -f $ct_config ]] || die "New CT configuration was not created: $ct_config"
    if grep -q '^lxc\.prlimit\.memlock:' "$ct_config"; then
        die "New CT already has a memlock limit; inspect $ct_config before starting."
    fi
    printf 'lxc.prlimit.memlock: unlimited\n' >> "$ct_config"
fi
run pct start "$CT_ID"
if (( ! dry_run )); then
    ready=0
    for (( attempt=0; attempt<60; attempt++ )); do
        if pct exec "$CT_ID" -- test -d /run/systemd/system; then ready=1; break; fi
        sleep 1
    done
    (( ready )) || die "CT $CT_ID did not start systemd within 60 seconds."
    for i in "${!devices[@]}"; do
        pct exec "$CT_ID" -- test -c "${devices[$i]}" ||
            die "CT $CT_ID has no character device at ${devices[$i]}; inspect its --dev$i mapping with 'pct config $CT_ID'."
        guest_perms=$(pct exec "$CT_ID" -- stat -c '%g %a' "${devices[$i]}") ||
            die "CT $CT_ID cannot stat ${devices[$i]}; inspect its --dev$i mapping with 'pct config $CT_ID'."
        read -r guest_gid guest_mode <<< "$guest_perms"
        if [[ $guest_gid != "$GPU_GID" ]]; then
            printf 'Warning: CT %s sees %s with gid %s and mode %s although --dev%s requests gid %s and mode 0660. The guest installer will check access as the magnitude account.\n' \
                "$CT_ID" "${devices[$i]}" "$guest_gid" "$guest_mode" "$i" "$GPU_GID" >&2
        fi
    done
    online=0
    for (( attempt=0; attempt<60; attempt++ )); do
        if pct exec "$CT_ID" -- sh -c 'ip route show default | grep -q . && getent hosts github.com >/dev/null'; then
            online=1; break
        fi
        sleep 3
    done
    (( online )) || die "CT $CT_ID has no default route or DNS after 180 seconds; check network settings."
fi
push_deploy_files "$source_dir"
run pct push "$CT_ID" "$NVIDIA_GUEST_INSTALLER" /root/magnitude-target-deploy/nvidia-guest-install.sh --perms 0755
# Only an NVIDIA CT needs the NVIDIA user-space in the guest; a CPU-only or
# Vulkan CT must not be told to install that driver (Mesa's Vulkan driver is
# installed by install-target.sh).
if (( have_nvidia )); then
    nvidia_lxc_install_guest "$CT_ID" "$NVIDIA_DRIVER_VERSION" /root/magnitude-target-deploy/nvidia-guest-install.sh
fi
run pct exec "$CT_ID" -- env "MAGNITUDE_VERSION=$MAGNITUDE_VERSION" "MAGNITUDE_PORT=$MAGNITUDE_PORT" \
    "MAGNITUDE_IDLE_MINUTES=$MAGNITUDE_IDLE_MINUTES" "MAGNITUDE_WEB_APP=$MAGNITUDE_WEB_APP" \
    "MAGNITUDE_ALLOWED_HOSTS=$MAGNITUDE_ALLOWED_HOSTS" "MAGNITUDE_READY_TIMEOUT=$MAGNITUDE_READY_TIMEOUT" \
    "MAGNITUDE_MODEL=$MAGNITUDE_MODEL" "MAGNITUDE_CONTEXT=$MAGNITUDE_CONTEXT" "MAGNITUDE_DRAFTER=$MAGNITUDE_DRAFTER" \
    bash /root/magnitude-target-deploy/install-target.sh

printf '\nMagnitude target CT %s: API port %s, base URL http://<CT address>:%s/inference/v1. Read its generated key with:\n' "$CT_ID" "$MAGNITUDE_PORT" "$MAGNITUDE_PORT"
printf '  pct exec %s -- cat /etc/magnitude-target/api-key\n' "$CT_ID"
printf 'Then on OSR: manage-model-servers set-magnitude-token (paste it), and\n'
printf '  manage-model-servers add magnitude://<CT address>:%s --tier <tier> --apply\n' "$MAGNITUDE_PORT"
printf '(the OSR installer does both for a CT it creates).\n'
if [[ $MAGNITUDE_MODEL == none ]]; then
    printf 'No model is downloaded, so the router counts this server as down until it has one.\n'
fi
printf 'Add a model: CT_ID=%s bash %s/provision-lxc.sh --reconfigure\n' "$CT_ID" "$source_dir"
printf 'Models in the CT: pct exec %s -- magnitude models list   (show, load, rm, ...)\n' "$CT_ID"
printf 'Service logs: pct exec %s -- journalctl -u magnitude -f\n' "$CT_ID"
printf 'Upgrade later: tools/upgrade-all.sh, or push %s to\n' "${deploy_files[*]}"
printf '  /root/magnitude-target-deploy in the CT and run install-target.sh --upgrade there.\n'
