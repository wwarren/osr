#!/usr/bin/env bash
# Run on the Proxmox host with the NVIDIA GPU, never inside the router CT.
#
# Basalt-Ada (github.com/KurrynDev13/Basalt-Ada) is the Ada Lovelace fork of
# Basalt, a CUDA/C++ engine that must be BUILT for one compute capability: here
# 8.9 (sm_89: RTX 40, RTX 6000/4000 Ada, L4, L40) on CUDA 13.0+ with GCC 13+.
# This target installs host-matched NVIDIA user-space, a CUDA 13.0+ toolkit
# and a build toolchain inside the CT before running install-target.sh, which
# builds the engine, downloads the .basalt model and starts the service. The CT
# keeps Basalt's layout (basalt account and service, /etc/basalt-target), so
# the router registers it as basalt://<address>.
set -Eeuo pipefail

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
source "$(dirname -- "${BASH_SOURCE[0]}")/pve-select.sh"
source "$(dirname -- "${BASH_SOURCE[0]}")/../nvidia-lxc.sh"
source "$(dirname -- "${BASH_SOURCE[0]}")/model-select.sh"
usage() {
    cat <<'USAGE'
Usage: bash provision-lxc.sh [--dry-run]

The installer asks for the CT ID (default: the cluster's next free ID, which
unattended runs take), IP/CIDR (or dhcp), a gateway for static IPs, and a
model pack with a recommendation for the card's memory. Preset CT_ID to
choose another ID, and IP_CIDR and GATEWAY for unattended runs.

Creates an unprivileged Proxmox VE 9 LXC, passes an NVIDIA Ada Lovelace GPU
through, clones https://github.com/KurrynDev13/Basalt-Ada.git inside the CT,
installs host-matched NVIDIA user-space plus a CUDA 13.0+ toolkit and build
toolchain, builds Basalt-Ada for compute capability 8.9, downloads the .basalt
model from Hugging Face, and starts its API as a systemd service. A random API
key is generated inside the CT unless BASALT_ADA_API_KEY gives one (to share
the router's Basalt key). The model download is 21 to 33 GiB for the listed
packs and the build is slow, so provisioning can take a long time. --dry-run
validates settings and prints the PVE command plan.

Required: TEMPLATE (downloaded Ubuntu 24.04/26.04 or Debian 13 amd64; Basalt
          needs GCC 13, which Ubuntu 22.04 and Debian 12 do not have),
          STORAGE (rootdir storage), IP_CIDR (a.b.c.d/nn or dhcp).
          GATEWAY is required for a static address.
          The CT installs user-space matching the loaded host NVIDIA driver.
An interactive run lists downloaded templates and eligible rootdir storage
when TEMPLATE or STORAGE is unset.

Optional: CT_HOSTNAME=basalt-ada-target, BRIDGE=vmbr0, CORES=8,
          MEMORY_MB=49152 (the experts that do not fit the card are pinned
          host RAM; floor 32768), SWAP_MB=0, ROOTFS_GB=100 (the model file
          plus the CUDA toolkit and build tree; floor 80),
          ONBOOT=1, NAMESERVER, VLAN_TAG, SSH_PUBLIC_KEY=<readable file>,
          GPU_CARD=<PCI address of the Ada card, e.g. 0000:05:00.0; without
                      it, GPU_DEVICES or BASALT_ADA_GPUS, the host's Ada card
                      (compute capability 8.9) is found with nvidia-smi>,
          GPU_DEVICES='/dev/nvidia<N> /dev/nvidiactl /dev/nvidia-uvm' for the
                      selected cards (plus /dev/nvidia-uvm-tools when the host
                      has it),
          GPU_GID=44 (the CT group given the GPU nodes; 44 is "video"),
          NVIDIA_DRIVER_VERSION=auto (loaded host driver; or an exact-version check),
          NVIDIA_GUEST_INSTALLER=<host path to matching LXC helper>,
          CUDA_VERSION=13.0 (the toolkit floor; Basalt's CMake hard-errors below;
                    13.1 on Debian 13, 13.3 on Ubuntu 26.04),
          BASALT_ADA_URL=https://github.com/KurrynDev13/Basalt-Ada.git,
          BASALT_ADA_REF=main, BASALT_ADA_COMMIT=<optional full SHA-1 pin>,
          BASALT_ADA_MODEL=<a menu key such as STQ-12GB or NVFP4, or a pack
                    file; overrides the recommended pack>,
          BASALT_ADA_HF_REPO=<the listed pack's repository; required with a
                    pack that is not listed>,
          BASALT_ADA_ALIAS=<the listed pack's, e.g. qwen4-35b-a3b>,
          BASALT_ADA_GPUS=<GPU_CARD's /dev/nvidia number> (host device
                    numbers, e.g. 0 or "0,1"; every card must be Ada. The CT's
                    service sees only these cards, pinned by UUID),
          BASALT_ADA_GPU_MODE=auto (several cards: peer, split or tensor, as
                    the model takes; auto is peer),
          BASALT_ADA_BUILD_MODELS=qwen4exp (engine architectures: qwen4exp,
                    qwen35moe, qwen35, gemma4, inkling2, mistral5, ernie55,
                    deepseek41, hy4flash, glm5next, or all; a listed pack adds
                    its own when this is not set),
          BASALT_ADA_CONTEXT=65536, BASALT_ADA_PARALLEL=1 (1 to 64),
          BASALT_ADA_KV=int8 (fp16 passes no --kv; int8, nvfp4, k8v4 or k8v5
                    for Qwen4 and Flash-Next; fp8 for DeepSeek, Hy4-flash,
                    Gemma 4 and others), BASALT_ADA_KV_RESIDENT=0 (cells kept in
                    VRAM; streams the rest from pinned RAM, k8v4 included),
          BASALT_ADA_VRAM_RESERVE_MIB=700,
          BASALT_ADA_MTP=auto (drafting with the pack's drafter; off passes
                    --spec 0, frees its VRAM, at the price of speed),
          BASALT_ADA_DRAFTER=auto (Qwen4 packs: mtp, dflash2 or dmtp, if the pack
                    holds it; other packs take auto only),
          BASALT_ADA_PORT=8080, BASALT_ADA_READY_TIMEOUT=3600,
          BASALT_ADA_ALLOW_NO_KEY=false,
          BASALT_ADA_API_KEY=<optional: the key to use, e.g. the router's
                    BASALT_API_KEY when it already serves a Basalt CT; it goes
                    to the CT on stdin, never on a command line>.

With no BASALT_ADA_COMMIT, installation fetches the latest commit on BASALT_ADA_REF
(main by default).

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

dry_run=0
while (( $# )); do
    case $1 in
        --dry-run) dry_run=1 ;;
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
CT_HOSTNAME=${CT_HOSTNAME:-basalt-ada-target}
BRIDGE=${BRIDGE:-vmbr0}
CORES=${CORES:-8}
MEMORY_MB=${MEMORY_MB:-49152}
SWAP_MB=${SWAP_MB:-0}
ROOTFS_GB=${ROOTFS_GB:-100}
ONBOOT=${ONBOOT:-1}
NAMESERVER=${NAMESERVER:-}
VLAN_TAG=${VLAN_TAG:-}
SSH_PUBLIC_KEY=${SSH_PUBLIC_KEY:-}
# The card: GPU_CARD, or BASALT_ADA_GPUS and GPU_DEVICES; resolved below.
GPU_CARD=${GPU_CARD:-}
GPU_DEVICES=${GPU_DEVICES:-}
# The basalt service account joins this group. The guest installer checks actual node
# access as that account, including when a node appears as group root.
GPU_GID=${GPU_GID:-44}
NVIDIA_DRIVER_VERSION=${NVIDIA_DRIVER_VERSION:-auto}
CUDA_VERSION=${CUDA_VERSION:-13.0}
BASALT_ADA_URL=${BASALT_ADA_URL:-https://github.com/KurrynDev13/Basalt-Ada.git}
BASALT_ADA_REF=${BASALT_ADA_REF:-main}
BASALT_ADA_COMMIT=${BASALT_ADA_COMMIT:-}
BASALT_ADA_HF_REPO=${BASALT_ADA_HF_REPO:-}
BASALT_ADA_MODEL=${BASALT_ADA_MODEL:-}
BASALT_ADA_ALIAS=${BASALT_ADA_ALIAS:-}
# A listed pack adds its architecture to the build list unless one was given.
build_models_given=0
[[ -z ${BASALT_ADA_BUILD_MODELS:-} ]] || build_models_given=1
BASALT_ADA_BUILD_MODELS=${BASALT_ADA_BUILD_MODELS:-qwen4exp}
BASALT_ADA_BUILD_MODELS=${BASALT_ADA_BUILD_MODELS//,/;}
BASALT_ADA_GPUS=${BASALT_ADA_GPUS:-}
BASALT_ADA_CONTEXT=${BASALT_ADA_CONTEXT:-65536}
BASALT_ADA_PARALLEL=${BASALT_ADA_PARALLEL:-1}
BASALT_ADA_KV=${BASALT_ADA_KV:-int8}
BASALT_ADA_KV_RESIDENT=${BASALT_ADA_KV_RESIDENT:-0}
BASALT_ADA_VRAM_RESERVE_MIB=${BASALT_ADA_VRAM_RESERVE_MIB:-700}
BASALT_ADA_MTP=${BASALT_ADA_MTP:-auto}
BASALT_ADA_DRAFTER=${BASALT_ADA_DRAFTER:-auto}
BASALT_ADA_GPU_MODE=${BASALT_ADA_GPU_MODE:-auto}
BASALT_ADA_PORT=${BASALT_ADA_PORT:-8080}
BASALT_ADA_READY_TIMEOUT=${BASALT_ADA_READY_TIMEOUT:-3600}
BASALT_ADA_ALLOW_NO_KEY=${BASALT_ADA_ALLOW_NO_KEY:-false}
BASALT_ADA_API_KEY=${BASALT_ADA_API_KEY:-}

# --- Questions: the container, one section ----------------------------------
valid_template_volume() { [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9._-]*:vztmpl/[A-Za-z0-9._-]+$ ]]; }
valid_storage_id() { [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; }
pve_ask_new_ct Basalt-Ada
[[ $CT_ID =~ ^[1-9][0-9]{2,8}$ ]] || die 'CT_ID must be an unused numeric ID of 100 or more.'
if pve_interactive && (( ! dry_run )); then _pve_heading; fi
pve_select_template TEMPLATE '^[A-Za-z0-9][A-Za-z0-9._-]*:vztmpl/(ubuntu-(24\.04|26\.04)|debian-13)-[A-Za-z0-9._-]+_amd64\.tar\.(zst|xz|gz)$'
positive_int ROOTFS_GB "$ROOTFS_GB"
pve_select_storage STORAGE rootdir "$ROOTFS_GB"
pve_suggest TEMPLATE 'Template (storage:vztmpl/...)' '' valid_template_volume 'Use a downloaded LXC template volume (storage:vztmpl/...).'
pve_suggest STORAGE 'Root disk storage' '' valid_storage_id
pve_ask_network Basalt-Ada dhcp
[[ $TEMPLATE =~ ^[A-Za-z0-9][A-Za-z0-9._-]*:vztmpl/(ubuntu-(24\.04|26\.04)|debian-13)-[A-Za-z0-9._-]+_amd64\.tar\.(zst|xz|gz)$ ]] || \
    die 'TEMPLATE must be a downloaded Ubuntu 24.04/26.04 or Debian 13 amd64 LXC template (Basalt needs GCC 13; Ubuntu 22.04 and Debian 12 have older ones).'
[[ $STORAGE =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die 'STORAGE must be a Proxmox rootdir storage ID.'
valid_ip_cidr "$IP_CIDR" || die 'IP_CIDR must be dhcp or a valid IPv4 address/CIDR.'
if [[ $IP_CIDR != dhcp ]]; then ipv4 "$GATEWAY" || die 'GATEWAY must be a valid IPv4 address for a static IP.'; fi
[[ $CT_HOSTNAME =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]] || die 'CT_HOSTNAME must be a DNS label.'
[[ $BRIDGE =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die 'Invalid BRIDGE.'
for name in CORES MEMORY_MB ROOTFS_GB BASALT_ADA_READY_TIMEOUT; do positive_int "$name" "${!name}"; done
(( MEMORY_MB >= 32768 )) || die 'MEMORY_MB must be at least 32768; the experts that do not fit the card are pinned RAM.'
(( ROOTFS_GB >= 80 )) || die 'ROOTFS_GB must be at least 80 for the model plus the CUDA toolkit and build tree.'
[[ $SWAP_MB =~ ^(0|[1-9][0-9]{0,8})$ ]] || die 'SWAP_MB must be a nonnegative integer.'
[[ $ONBOOT =~ ^[01]$ ]] || die 'ONBOOT must be 0 or 1.'
[[ -z $NAMESERVER ]] || ipv4 "$NAMESERVER" || die 'NAMESERVER must be one IPv4 address.'
if [[ -n $VLAN_TAG ]]; then positive_int VLAN_TAG "$VLAN_TAG"; (( VLAN_TAG <= 4094 )) || die 'VLAN_TAG must be 1..4094.'; fi
[[ -z $SSH_PUBLIC_KEY || -r $SSH_PUBLIC_KEY ]] || die 'SSH_PUBLIC_KEY must be a readable file.'
[[ $GPU_GID =~ ^[1-9][0-9]{0,4}$ ]] && (( GPU_GID <= 65535 )) || die 'GPU_GID must be a non-root group ID (1..65535).'
[[ $NVIDIA_DRIVER_VERSION == auto || $NVIDIA_DRIVER_VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die 'Invalid NVIDIA_DRIVER_VERSION.'
[[ $NVIDIA_DRIVER_VERSION == auto ]] || nvidia_lxc_require_series "$NVIDIA_DRIVER_VERSION" 580 'CUDA 13'
[[ $CUDA_VERSION =~ ^[0-9]+\.[0-9]+$ ]] && (( ${CUDA_VERSION%%.*} >= 13 )) || die 'CUDA_VERSION must be 13.0 or newer (Basalt hard-errors below 13.0).'
[[ -z $BASALT_ADA_API_KEY || ( ${#BASALT_ADA_API_KEY} -ge 16 && ${#BASALT_ADA_API_KEY} -le 256 && $BASALT_ADA_API_KEY =~ ^[A-Za-z0-9._~+/=-]+$ ) ]] ||
    die 'BASALT_ADA_API_KEY must be 16 to 256 characters of letters, digits and ._~+/=-.'
[[ -z $BASALT_ADA_API_KEY || $BASALT_ADA_ALLOW_NO_KEY == false ]] ||
    die 'BASALT_ADA_API_KEY and BASALT_ADA_ALLOW_NO_KEY=true contradict each other.'
[[ $BASALT_ADA_URL =~ ^https://[A-Za-z0-9._/-]+$ ]] || die 'Invalid BASALT_ADA_URL (must be an https URL).'
[[ $BASALT_ADA_REF =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ && $BASALT_ADA_REF != HEAD && $BASALT_ADA_REF != *..* ]] || die 'BASALT_ADA_REF must be a branch or tag name.'
[[ -z $BASALT_ADA_COMMIT || $BASALT_ADA_COMMIT =~ ^[0-9a-fA-F]{40}$ ]] || die 'BASALT_ADA_COMMIT must be a full 40-digit SHA-1.'
[[ -z $BASALT_ADA_HF_REPO || $BASALT_ADA_HF_REPO =~ ^https://[A-Za-z0-9._/-]+$ ]] || die 'Invalid BASALT_ADA_HF_REPO (must be an https URL).'
[[ -z $BASALT_ADA_ALIAS || $BASALT_ADA_ALIAS =~ ^[A-Za-z0-9._:-]{1,128}$ ]] || die 'Invalid BASALT_ADA_ALIAS.'
[[ $BASALT_ADA_BUILD_MODELS =~ ^(all|[a-z0-9]+(;[a-z0-9]+)*)$ ]] ||
    die 'BASALT_ADA_BUILD_MODELS must be Basalt architecture ids such as qwen4exp,qwen35moe, or all.'
[[ -z $BASALT_ADA_GPUS || $BASALT_ADA_GPUS =~ ^[0-9]+(,[0-9]+)*$ ]] || die 'BASALT_ADA_GPUS must be a GPU list like 0 or 0,1.'
if [[ -n $GPU_CARD ]]; then
    GPU_CARD=$(basalt_pci_address "$GPU_CARD") || die 'GPU_CARD must be a PCI address such as 0000:05:00.0.'
fi
positive_int BASALT_ADA_CONTEXT "$BASALT_ADA_CONTEXT"
[[ $BASALT_ADA_CONTEXT =~ ^[1-9][0-9]{0,5}$ ]] || die 'BASALT_ADA_CONTEXT must be at most 999999 tokens (six digits).'
[[ $BASALT_ADA_PARALLEL =~ ^([1-9]|[1-5][0-9]|6[0-4])$ ]] || die 'BASALT_ADA_PARALLEL must be 1 to 64.'
[[ $BASALT_ADA_KV != q4_0 ]] ||
    die 'Basalt no longer has a q4_0 KV cache (removed 2026-12-12): set BASALT_ADA_KV=nvfp4, which takes the same memory.'
[[ $BASALT_ADA_KV =~ ^(fp16|fp8|int8|nvfp4|k8v4|k8v5)$ ]] || die 'BASALT_ADA_KV must be fp16, fp8, int8, nvfp4, k8v4 or k8v5.'
[[ $BASALT_ADA_KV_RESIDENT =~ ^(0|[1-9][0-9]{0,5})$ ]] || die 'BASALT_ADA_KV_RESIDENT must be zero or a positive number of cells.'
if (( BASALT_ADA_KV_RESIDENT > 0 )); then
    (( BASALT_ADA_KV_RESIDENT >= 20480 && BASALT_ADA_KV_RESIDENT <= BASALT_ADA_CONTEXT )) ||
        die 'BASALT_ADA_KV_RESIDENT must be at least 20480 and no greater than BASALT_ADA_CONTEXT.'
    # Basalt-Ada streams k8v4 too; which formats a pack streams is checked below.
    [[ $BASALT_ADA_KV != fp8 ]] || die 'BASALT_ADA_KV=fp8 cannot be combined with BASALT_ADA_KV_RESIDENT.'
fi
[[ $BASALT_ADA_VRAM_RESERVE_MIB =~ ^[1-9][0-9]{0,4}$ ]] && (( BASALT_ADA_VRAM_RESERVE_MIB >= 128 )) ||
    die 'BASALT_ADA_VRAM_RESERVE_MIB must be at least 128 MiB (Linux minimum).'
[[ $BASALT_ADA_PORT =~ ^[1-9][0-9]{0,4}$ ]] && (( BASALT_ADA_PORT <= 65535 )) || die 'BASALT_ADA_PORT must be 1..65535.'
[[ $BASALT_ADA_MTP =~ ^(auto|off)$ ]] || die 'BASALT_ADA_MTP must be auto or off.'
[[ $BASALT_ADA_GPU_MODE =~ ^(auto|peer|split|tensor)$ ]] || die 'BASALT_ADA_GPU_MODE must be auto, peer, split or tensor.'
[[ $BASALT_ADA_DRAFTER =~ ^(auto|mtp|dflash2|dmtp)$ ]] || die 'BASALT_ADA_DRAFTER must be auto, mtp, dflash2 or dmtp.'
[[ $BASALT_ADA_MTP != off || $BASALT_ADA_DRAFTER == auto ]] ||
    die "BASALT_ADA_DRAFTER=$BASALT_ADA_DRAFTER needs drafting: BASALT_ADA_MTP=off drafts nothing."
# Pinned RAM for a streamed KV cache (0 when it all stays in VRAM): the model
# suggestion sets it aside, and the plan warns when the CT or host lacks it.
# Every slot holds the whole context and its own pinned copy of it.
kv_host_mib=$(( $(basalt_kv_host_mib "$BASALT_ADA_CONTEXT" "$BASALT_ADA_KV" "$BASALT_ADA_KV_RESIDENT") * BASALT_ADA_PARALLEL ))
[[ $BASALT_ADA_READY_TIMEOUT =~ ^[1-9][0-9]{0,6}$ ]] || die 'BASALT_ADA_READY_TIMEOUT must be a positive number of seconds.'
[[ $BASALT_ADA_ALLOW_NO_KEY =~ ^(true|false)$ ]] || die 'BASALT_ADA_ALLOW_NO_KEY must be true or false.'

source_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# Where to send a host without an NVIDIA driver (the router installer runs it too).
gpu_hint=" Without an NVIDIA driver on this host, run: bash ${source_dir%/*/*}/tools/setup-host-gpu.sh"
for file in install-target.sh basalt.service cuda-toolkit.sh; do
    [[ -r $source_dir/$file ]] || die "Missing deployment file: $source_dir/$file"
done
# The template decides which NVIDIA CUDA repository the CT uses; refuse a
# combination that repository cannot install before any CT is created.
[[ $TEMPLATE =~ :vztmpl/(ubuntu|debian)-([0-9]+)(\.([0-9]+))?- ]]
template_dist=${BASH_REMATCH[1]}${BASH_REMATCH[2]}${BASH_REMATCH[4]}
CUDA_DIST=$template_dist CUDA_VERSION=$CUDA_VERSION bash "$source_dir/cuda-toolkit.sh" --check-repo ||
    die "CUDA_VERSION=$CUDA_VERSION cannot be installed in a $template_dist CT (see above)."
# The NVIDIA LXC user-space helper lives at the repository root, two levels up.
NVIDIA_GUEST_INSTALLER=${NVIDIA_GUEST_INSTALLER:-$source_dir/../../tools/install-nvidia-driver.sh}
[[ -r $NVIDIA_GUEST_INSTALLER ]] || die "Missing NVIDIA LXC user-space helper: $NVIDIA_GUEST_INSTALLER"

# --- The GPU --------------------------------------------------------------------
# BASALT_ADA_GPUS and GPU_DEVICES name cards by their host device number
# (/dev/nvidia<N>). GPU_CARD (a PCI address; the router installer passes the
# Ada card it chose) gives one card, and both follow from it. With none of the
# three, a real run takes the host's Ada Lovelace card (compute capability 8.9)
# by asking nvidia-smi; a dry run plans /dev/nvidia0.
if [[ -z $GPU_CARD && -z $BASALT_ADA_GPUS && -z $GPU_DEVICES ]] && (( ! dry_run )); then
    command -v nvidia-smi >/dev/null || die "Missing PVE/driver command: nvidia-smi.$gpu_hint"
    mapfile -t ada_cards < <(basalt_ada_cards)
    (( ${#ada_cards[@]} )) ||
        die "The NVIDIA driver on this host drives no Ada Lovelace GPU (compute capability 8.9: RTX 40, RTX Ada, L4, L40). Set GPU_CARD to the card's PCI address.$gpu_hint"
    GPU_CARD=${ada_cards[0]}
    if (( ${#ada_cards[@]} > 1 )); then
        printf 'Note: this host has several Ada Lovelace GPUs (%s); using %s. Set GPU_CARD to choose another.\n' \
            "${ada_cards[*]}" "$GPU_CARD" >&2
    fi
fi
if [[ -n $GPU_CARD ]]; then
    card_minor=$(basalt_card_minor "$GPU_CARD")
    [[ $card_minor =~ ^[0-9]+$ ]] ||
        die "The NVIDIA driver has no /dev/nvidia device for the GPU at $GPU_CARD (no NVIDIA driver for it, or bound to vfio-pci).$gpu_hint"
    [[ -n $BASALT_ADA_GPUS ]] || BASALT_ADA_GPUS=$card_minor
    [[ $BASALT_ADA_GPUS == "$card_minor" ]] ||
        die "GPU_CARD $GPU_CARD is /dev/nvidia$card_minor, but BASALT_ADA_GPUS selects $BASALT_ADA_GPUS. Leave BASALT_ADA_GPUS unset to follow GPU_CARD."
fi
BASALT_ADA_GPUS=${BASALT_ADA_GPUS:-0}
if [[ -z $GPU_DEVICES ]]; then
    # The selected cards' nodes, then the control and UVM devices.
    GPU_DEVICES="/dev/nvidia${BASALT_ADA_GPUS//,/ /dev/nvidia} /dev/nvidiactl /dev/nvidia-uvm"
    # Optional: only some driver setups create it, and nothing here needs it.
    [[ -c /dev/nvidia-uvm-tools ]] && GPU_DEVICES+=' /dev/nvidia-uvm-tools'
fi
read -r -a devices <<< "$GPU_DEVICES"
(( ${#devices[@]} >= 3 && ${#devices[@]} <= 32 )) || die 'GPU_DEVICES must list a GPU, control, and UVM device (at most 32 paths).'
declare -A seen_devices=()
have_gpu=0; have_ctl=0; have_uvm=0
for device in "${devices[@]}"; do
    [[ $device =~ ^/dev/[A-Za-z0-9_./-]+$ && $device != *'/../'* && $device != *'/./'* ]] || die "Invalid GPU device path: $device"
    [[ -z ${seen_devices[$device]:-} ]] || die "Duplicate GPU device path: $device"
    seen_devices[$device]=1
    [[ $device =~ ^/dev/nvidia[0-9]+$ ]] && have_gpu=1
    [[ $device == /dev/nvidiactl ]] && have_ctl=1
    [[ $device == /dev/nvidia-uvm ]] && have_uvm=1
    if (( ! dry_run )); then [[ -c $device ]] || die "GPU device is missing on the PVE host: $device.$gpu_hint"; fi
done
(( have_gpu && have_ctl && have_uvm )) || die 'GPU_DEVICES must include /dev/nvidiaN, /dev/nvidiactl, and /dev/nvidia-uvm.'
IFS=, read -r -a gpu_indices <<< "$BASALT_ADA_GPUS"
for gpu_index in "${gpu_indices[@]}"; do
    [[ -n ${seen_devices[/dev/nvidia$gpu_index]:-} ]] ||
        die "BASALT_ADA_GPUS selects GPU $gpu_index, but GPU_DEVICES does not pass through /dev/nvidia$gpu_index."
done
# Each selected card must be an Ada Lovelace card. Inside the CT, CUDA would
# number the passed-through cards its own way, so the service pins them by
# UUID (CUDA_VISIBLE_DEVICES) and the engine takes them as 0, 1, ...
gpu_uuids=()
gpu_labels=()
engine_gpus=''
for i in "${!gpu_indices[@]}"; do
    engine_gpus+="${engine_gpus:+,}$i"
    if (( dry_run )); then
        gpu_labels+=("/dev/nvidia${gpu_indices[i]}${GPU_CARD:+ ($GPU_CARD)}")
        continue
    fi
    command -v nvidia-smi >/dev/null || die "Missing PVE/driver command: nvidia-smi.$gpu_hint"
    gpu_pci=$(basalt_minor_card "${gpu_indices[i]}") ||
        die "No GPU of the NVIDIA driver is /dev/nvidia${gpu_indices[i]} on this host.$gpu_hint"
    gpu_cap=$(basalt_card_query "$gpu_pci" compute_cap) || gpu_cap=''
    [[ $gpu_cap == 8.9 ]] ||
        die "/dev/nvidia${gpu_indices[i]} ($gpu_pci) has compute capability ${gpu_cap:-unknown}, not 8.9: Basalt-Ada is built for Ada Lovelace (RTX 40, RTX Ada, L4, L40). Set GPU_CARD to the Ada card's PCI address."
    gpu_uuid=$(basalt_card_query "$gpu_pci" uuid) || gpu_uuid=''
    [[ $gpu_uuid =~ ^GPU-[0-9A-Fa-f-]+$ ]] || die "Cannot read the UUID of the GPU at $gpu_pci from nvidia-smi."
    gpu_uuids+=("$gpu_uuid")
    gpu_labels+=("/dev/nvidia${gpu_indices[i]} ($gpu_pci, $(basalt_card_query "$gpu_pci" name 2>/dev/null || echo NVIDIA))")
done

# --- Questions: Basalt-Ada model ----------------------------------------------
# A dry run uses unknown host resources so its plan is repeatable on laptops
# and in CI. A real run reads the selected cards and the host's available RAM.
host_available_mib=''
(( dry_run )) || host_available_mib=$(basalt_host_available_mib)
if [[ -z $BASALT_ADA_MODEL ]]; then
    [[ -z $BASALT_ADA_HF_REPO ]] ||
        die 'Set BASALT_ADA_MODEL with BASALT_ADA_HF_REPO; the model menu lists packs of their own repositories.'
    gpu_vram_mib=''
    (( dry_run )) || gpu_vram_mib=$(basalt_gpu_vram_mib "$BASALT_ADA_GPUS")
    # The pinned KV cache comes out of the same RAM as the experts.
    pack_host_mib=$host_available_mib
    [[ ! $pack_host_mib =~ ^[0-9]+$ ]] || pack_host_mib=$(( pack_host_mib - kv_host_mib ))
    suggested=$(basalt_model_recommendation "$gpu_vram_mib" "$pack_host_mib" "$(( MEMORY_MB - kv_host_mib ))" "$ROOTFS_GB")
    pve_section 'Basalt-Ada model'
    pve_note "Selected GPU VRAM: ${gpu_vram_mib:-unknown (taken as 12 GB)} MiB; host available RAM: ${host_available_mib:-unknown} MiB."
    pve_note "CT: $MEMORY_MB MiB RAM, $ROOTFS_GB GiB disk. Packs (sizes from Hugging Face and Basalt-Ada's model guides):"
    if (( kv_host_mib > 0 )); then
        pve_note "Streamed KV cache: about $(basalt_gib "$kv_host_mib") GiB of pinned RAM, set aside before the suggestion."
    fi
    while IFS= read -r row; do pve_note "$row"; done < <(basalt_model_menu)
    pve_note 'STQ: community per-expert quantizations of Qwen4-35B-A3B (smaller, lower quality than NVFP4).'
    if [[ -n $suggested ]]; then
        pve_note "Suggested: $suggested (the card's size; allows 16 GiB RAM and 30 GiB disk beyond the"
        pve_note "  pack's experts and file; not a runtime guarantee)."
    else
        pve_note 'No pack meets the conservative RAM and disk budget. Increase CT resources or'
        pve_note '  free host RAM; you can still choose a listed pack explicitly.'
    fi
    pve_ask BASALT_ADA_MODEL 'Model pack' "$suggested" basalt_model_choice 'Choose a listed pack (its key or file name).'
fi
if basalt_model_choice "$BASALT_ADA_MODEL"; then
    # A listed pack brings its repository and served name, unless they were set.
    [[ -n $BASALT_ADA_HF_REPO ]] || BASALT_ADA_HF_REPO=$(basalt_model_repo "$BASALT_ADA_MODEL")
    [[ -n $BASALT_ADA_ALIAS ]] || BASALT_ADA_ALIAS=$(basalt_model_alias "$BASALT_ADA_MODEL")
    BASALT_ADA_MODEL=$(basalt_model_file "$BASALT_ADA_MODEL")
fi
[[ $BASALT_ADA_MODEL =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ && $BASALT_ADA_MODEL == *.basalt ]] || die 'BASALT_ADA_MODEL must be a .basalt file name.'
[[ -n $BASALT_ADA_HF_REPO ]] ||
    die "Set BASALT_ADA_HF_REPO for $BASALT_ADA_MODEL: it is not a listed pack, so its repository is not known here."
# The served name of a pack that is not listed: its file name, lower case.
if [[ -z $BASALT_ADA_ALIAS ]]; then
    BASALT_ADA_ALIAS=${BASALT_ADA_MODEL%.basalt}
    BASALT_ADA_ALIAS=${BASALT_ADA_ALIAS,,}
fi
[[ $BASALT_ADA_ALIAS =~ ^[A-Za-z0-9._:-]{1,128}$ ]] || die 'Invalid BASALT_ADA_ALIAS.'
# The engine needs the pack's architecture. Unless a build list was given,
# add it (Qwen3.6-35B-A3B: qwen35moe beside the default qwen4exp).
pack_arch=$(basalt_pack_arch "$BASALT_ADA_MODEL")
if (( ! build_models_given )) && [[ -n $pack_arch && ";$BASALT_ADA_BUILD_MODELS;" != *";$pack_arch;"* ]]; then
    BASALT_ADA_BUILD_MODELS+=";$pack_arch"
fi
# A recognised pack's architecture must be built and take these settings
# (KV format, streaming, several requests, context, cards): model-select.sh.
pack_problem=$(basalt_settings_problem "$BASALT_ADA_MODEL")
[[ -z $pack_problem ]] || die "$pack_problem"
pack_problem=$(basalt_gpu_mode_problem "$BASALT_ADA_MODEL")
[[ -z $pack_problem ]] || die "$pack_problem"
pack_gib=$(basalt_pack_file_gib "$BASALT_ADA_MODEL")

ostype=debian
[[ $TEMPLATE == *:vztmpl/ubuntu-* ]] && ostype=ubuntu
net="name=eth0,bridge=$BRIDGE,ip=$IP_CIDR,firewall=1"
[[ -z $GATEWAY || $IP_CIDR == dhcp ]] || net+=",gw=$GATEWAY"
[[ -z $VLAN_TAG ]] || net+=",tag=$VLAN_TAG"
create=(pct create "$CT_ID" "$TEMPLATE" --hostname "$CT_HOSTNAME" --ostype "$ostype"
    --unprivileged 1 --features nesting=1 --cores "$CORES" --memory "$MEMORY_MB" --swap "$SWAP_MB"
    --rootfs "$STORAGE:$ROOTFS_GB" --net0 "$net" --onboot "$ONBOOT" --tags 'ai;ai-model;osr-target;basalt-ada'
    --description "Basalt-Ada inference target (Ada Lovelace); OpenAI API on TCP $BASALT_ADA_PORT")
[[ -z $NAMESERVER ]] || create+=(--nameserver "$NAMESERVER")
[[ -z $SSH_PUBLIC_KEY ]] || create+=(--ssh-public-keys "$SSH_PUBLIC_KEY")
for i in "${!devices[@]}"; do create+=("--dev$i" "path=${devices[$i]},gid=$GPU_GID,mode=0660"); done

if (( ! dry_run )); then
    [[ $EUID -eq 0 ]] || die 'Run as root on the PVE host.'
    for command_name in pveversion pct pvesh pvesm nvidia-smi; do
        if ! command -v "$command_name" >/dev/null; then
            [[ $command_name == nvidia-smi ]] || die "Missing PVE/driver command: $command_name"
            die "Missing PVE/driver command: nvidia-smi.$gpu_hint"
        fi
    done
    [[ $(pveversion) == pve-manager/9.* ]] || die 'This script targets Proxmox VE 9.x.'
    [[ -d /etc/pve/nodes ]] || die '/etc/pve is unavailable.'
    pvesh get /cluster/nextid --vmid "$CT_ID" >/dev/null || die "CT ID $CT_ID is already in use."
    [[ -d /sys/class/net/$BRIDGE ]] || die "Bridge interface is missing: $BRIDGE"
    template_path=$(pvesm path "$TEMPLATE")
    [[ -f $template_path && -r $template_path ]] || die "Template is not readable: $TEMPLATE"
    storage_ready=0
    while read -r storage_name _ status _; do
        [[ $storage_name == "$STORAGE" && $status == active ]] && storage_ready=1
    done < <(pvesm status --content rootdir 2>/dev/null || true)
    (( storage_ready )) || die "Storage is not active or does not support rootdir: $STORAGE"
    host_driver=$(nvidia_lxc_host_version) || die 'Cannot determine the loaded NVIDIA driver version on this Proxmox host.'
    [[ $NVIDIA_DRIVER_VERSION == auto || $host_driver == "$NVIDIA_DRIVER_VERSION" ]] ||
        die "Host NVIDIA driver is $host_driver; expected $NVIDIA_DRIVER_VERSION."
    NVIDIA_DRIVER_VERSION=$host_driver
    nvidia_lxc_require_series "$NVIDIA_DRIVER_VERSION" 580 'CUDA 13'
else
    [[ $NVIDIA_DRIVER_VERSION != auto ]] || NVIDIA_DRIVER_VERSION='<host-nvidia-driver-version>'
fi

trap 'printf "Provisioning stopped at line %s. CT %s is kept for inspection.\n" "$LINENO" "$CT_ID" >&2' ERR
pve_summary "Basalt-Ada: create"
pve_row 'Basalt-Ada CT' "$CT_ID ($CT_HOSTNAME), $CORES cores, ${MEMORY_MB} MiB, ${ROOTFS_GB} GiB on $STORAGE"
pve_row 'Template' "$TEMPLATE"
pve_row 'Network' "$IP_CIDR${GATEWAY:+ via $GATEWAY} on $BRIDGE${VLAN_TAG:+ (VLAN $VLAN_TAG)}"
pve_row 'GPU' "${gpu_labels[*]}"
pve_row 'Model' "${BASALT_ADA_MODEL} as ${BASALT_ADA_ALIAS} from ${BASALT_ADA_HF_REPO}"
pve_row 'Settings' "(context ${BASALT_ADA_CONTEXT}, parallel ${BASALT_ADA_PARALLEL}, KV ${BASALT_ADA_KV}, resident ${BASALT_ADA_KV_RESIDENT}, VRAM reserve ${BASALT_ADA_VRAM_RESERVE_MIB} MiB, port ${BASALT_ADA_PORT})"
pve_row 'Engine models' "${BASALT_ADA_BUILD_MODELS//;/, }"
[[ $BASALT_ADA_GPUS != *,* ]] || pve_row 'GPU mode' "$(basalt_gpu_mode) on GPUs $BASALT_ADA_GPUS"
pve_row 'Drafting' "draft layer $BASALT_ADA_MTP, drafter $BASALT_ADA_DRAFTER"
if [[ $BASALT_ADA_ALLOW_NO_KEY == true ]]; then key_source='none (BASALT_ADA_ALLOW_NO_KEY=true)'
elif [[ -n $BASALT_ADA_API_KEY ]]; then key_source='the given BASALT_ADA_API_KEY'
else key_source='generated in the CT'; fi
pve_row 'API key' "$key_source"
# 30 GiB beside the pack for the OS, CUDA, the source and the build (the model
# recommendation's budget). A warning: the pack may be placed by hand.
if [[ -n $pack_gib ]] && (( ROOTFS_GB < pack_gib + 30 )); then
    printf 'Warning: %s is about %s GiB; with 30 GiB for the OS, CUDA and the build that needs ROOTFS_GB of at least %s, more than the %s GiB planned. The download will run out of disk; raise ROOTFS_GB.\n' \
        "$BASALT_ADA_MODEL" "$pack_gib" "$(( pack_gib + 30 ))" "$ROOTFS_GB" >&2
fi
if (( kv_host_mib > 0 )); then
    kv_slots=''
    (( BASALT_ADA_PARALLEL == 1 )) || kv_slots=" in each of $BASALT_ADA_PARALLEL slots"
    pve_row 'KV streaming' "$BASALT_ADA_KV_RESIDENT of $BASALT_ADA_CONTEXT cells in VRAM$kv_slots; about $(basalt_gib "$kv_host_mib") GiB pinned RAM"
    kv_experts_mib=$(basalt_model_experts_mib "$BASALT_ADA_MODEL")
    basalt_kv_ram_warning "$kv_host_mib" "$kv_experts_mib" "$MEMORY_MB" "the CT's RAM (MEMORY_MB)" >&2
    basalt_kv_ram_warning "$kv_host_mib" "$kv_experts_mib" "$host_available_mib" "the host's available RAM" >&2
fi
pve_confirm "Create Basalt-Ada CT $CT_ID?"
(umask 022; run "${create[@]}")
# Basalt pins the experts that do not fit the card. systemd's LimitMEMLOCK must be
# allowed by the outer LXC hard limit too.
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
    online=0
    for (( attempt=0; attempt<60; attempt++ )); do
        if pct exec "$CT_ID" -- sh -c 'ip route show default | grep -q . && getent hosts github.com >/dev/null'; then
            online=1; break; fi
        sleep 3
    done
    (( online )) || die "CT $CT_ID has no default route or DNS after 180 seconds; check network settings."
fi
run pct exec "$CT_ID" -- install -d -m 0700 /root/basalt-ada-target-deploy
run pct push "$CT_ID" "$source_dir/install-target.sh" /root/basalt-ada-target-deploy/install-target.sh --perms 0755
run pct push "$CT_ID" "$source_dir/cuda-toolkit.sh" /root/basalt-ada-target-deploy/cuda-toolkit.sh --perms 0755
run pct push "$CT_ID" "$source_dir/basalt.service" /root/basalt-ada-target-deploy/basalt.service --perms 0644
run pct push "$CT_ID" "$NVIDIA_GUEST_INSTALLER" /root/basalt-ada-target-deploy/nvidia-guest-install.sh --perms 0755
# Host-matched NVIDIA user-space first; the installer is invoked in LXC mode
# (no driver, no kernel module -- just the user-space matched to the host driver).
nvidia_lxc_install_guest "$CT_ID" "$NVIDIA_DRIVER_VERSION" /root/basalt-ada-target-deploy/nvidia-guest-install.sh
# A given key (the router's Basalt key, so one BASALT_API_KEY serves every
# Basalt CT) is placed before the install, which keeps a key it finds. It
# reaches the CT on stdin, never on a command line.
if [[ -n $BASALT_ADA_API_KEY ]]; then
    if (( dry_run )); then
        printf '+ write the given BASALT_ADA_API_KEY to /etc/basalt-target/api-key in CT %s (on stdin, mode 0600)\n' "$CT_ID"
    else
        printf '%s' "$BASALT_ADA_API_KEY" |
            pct exec "$CT_ID" -- sh -c 'umask 077; mkdir -p /etc/basalt-target && chmod 0700 /etc/basalt-target && cat > /etc/basalt-target/api-key'
    fi
fi
# The service sees only the chosen cards, by UUID, so the engine's --gpu 0
# (0,1, ...) is that card whatever order CUDA finds the CT's devices in.
if (( dry_run )); then
    printf '+ write /etc/basalt-target/gpu.env in CT %s (CUDA_VISIBLE_DEVICES=<UUID of %s>; engine --gpu %s)\n' \
        "$CT_ID" "${gpu_labels[*]}" "$engine_gpus"
else
    gpu_list=$(IFS=,; printf '%s' "${gpu_uuids[*]}")
    printf '# Written by provision-lxc.sh: the GPUs basalt.service may use.\nCUDA_DEVICE_ORDER=PCI_BUS_ID\nCUDA_VISIBLE_DEVICES=%s\n' "$gpu_list" |
        pct exec "$CT_ID" -- sh -c 'umask 077; mkdir -p /etc/basalt-target && chmod 0700 /etc/basalt-target && umask 022 && cat > /etc/basalt-target/gpu.env'
fi
# Then the CUDA toolkit, build toolchain and engine build, the model download,
# and the service start all happen inside install-target.sh (so a failed build
# does not leave a half-configured service).
run pct exec "$CT_ID" -- env \
    "BASALT_ADA_URL=$BASALT_ADA_URL" "BASALT_ADA_REF=$BASALT_ADA_REF" "BASALT_ADA_COMMIT=$BASALT_ADA_COMMIT" \
    "BASALT_ADA_BUILD_MODELS=$BASALT_ADA_BUILD_MODELS" \
    "BASALT_ADA_HF_REPO=$BASALT_ADA_HF_REPO" "BASALT_ADA_MODEL=$BASALT_ADA_MODEL" "BASALT_ADA_ALIAS=$BASALT_ADA_ALIAS" \
    "BASALT_ADA_GPUS=$engine_gpus" "BASALT_ADA_GPU_MODE=$BASALT_ADA_GPU_MODE" "BASALT_ADA_CONTEXT=$BASALT_ADA_CONTEXT" "BASALT_ADA_PARALLEL=$BASALT_ADA_PARALLEL" \
    "BASALT_ADA_KV=$BASALT_ADA_KV" "BASALT_ADA_KV_RESIDENT=$BASALT_ADA_KV_RESIDENT" \
    "BASALT_ADA_VRAM_RESERVE_MIB=$BASALT_ADA_VRAM_RESERVE_MIB" "BASALT_ADA_MTP=$BASALT_ADA_MTP" "BASALT_ADA_DRAFTER=$BASALT_ADA_DRAFTER" \
    "BASALT_ADA_PORT=$BASALT_ADA_PORT" \
    "BASALT_ADA_READY_TIMEOUT=$BASALT_ADA_READY_TIMEOUT" "BASALT_ADA_ALLOW_NO_KEY=$BASALT_ADA_ALLOW_NO_KEY" \
    "CUDA_VERSION=$CUDA_VERSION" \
    bash /root/basalt-ada-target-deploy/install-target.sh

printf '\nBasalt-Ada target CT %s: API port %s, model %s. Read its key with:\n' "$CT_ID" "$BASALT_ADA_PORT" "$BASALT_ADA_ALIAS"
printf '  pct exec %s -- cat /etc/basalt-target/api-key\n' "$CT_ID"
printf 'Router registration: set the Basalt key, then add basalt://<CT-address> (see targets/basalt-ada/README.md).\n'
printf 'The router keeps one Basalt key: give a second Basalt CT the same one (BASALT_ADA_API_KEY).\n'
printf 'Service logs: pct exec %s -- journalctl -u basalt -f\n' "$CT_ID"
printf 'Upgrade later: push the current install-target.sh, cuda-toolkit.sh and basalt.service to\n'
printf '  /root/basalt-ada-target-deploy in the CT, then run install-target.sh there with --upgrade.\n'
