#!/usr/bin/env bash
# Run on the Proxmox host with the NVIDIA GPU, never inside the router CT.
#
# Basalt is a CUDA/C++ engine that must be BUILT for compute capability 12.0
# (Blackwell, sm_120) on CUDA 13.0+. Unlike Strata (pre-built binaries), this
# target also installs host-matched NVIDIA user-space, a CUDA 13.0+ toolkit
# and a build toolchain inside the CT before running install-target.sh, which
# builds the engine, downloads the .basalt model and starts the service.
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
model pack with a resource-based recommendation. Preset CT_ID to choose
another ID, and IP_CIDR and GATEWAY for unattended runs.

Creates an unprivileged Proxmox VE 9 LXC, passes an NVIDIA GPU through, clones
https://github.com/jesdga95/basalt.git inside the CT, installs host-matched
NVIDIA user-space plus a CUDA 13.0+ toolkit and build toolchain, builds Basalt
for compute capability 12.0, downloads the .basalt model from Hugging Face,
and starts its API as a systemd service. A random API key is generated inside
the CT unless BASALT_API_KEY supplies the router's existing shared key. The
model download is tens to hundreds of GiB and the build is slow,
so provisioning can take a long time. --dry-run validates settings and prints
the PVE command plan.

Required: TEMPLATE (downloaded Debian 13 or Ubuntu 26.04 amd64: current releases
          with GCC 13+, which Basalt's build needs, and long-term support),
          STORAGE (rootdir storage), IP_CIDR (a.b.c.d/nn or dhcp).
          GATEWAY is required for a static address.
          The CT installs user-space matching the loaded host NVIDIA driver.
An interactive run lists downloaded templates and eligible rootdir storage
when TEMPLATE or STORAGE is unset.

Optional: CT_HOSTNAME=basalt-target, BRIDGE=vmbr0, CORES=8,
          MEMORY_MB=131072 (the model's expert arena is tens of GiB of pinned
          host RAM; floor 65536), SWAP_MB=0, ROOTFS_GB=200 (the model file plus
          the CUDA toolkit and build tree; the Q8_0 pack needs more),
          ONBOOT=1, NAMESERVER, VLAN_TAG, SSH_PUBLIC_KEY=<readable file>,
          GPU_DEVICES='/dev/nvidia0 /dev/nvidiactl /dev/nvidia-uvm'
                      (plus /dev/nvidia-uvm-tools when the host has it),
          GPU_GID=44 (the CT group given the GPU nodes; 44 is "video"),
          NVIDIA_DRIVER_VERSION=auto (loaded host driver; or an exact-version check),
          NVIDIA_GUEST_INSTALLER=<host path to matching LXC helper>,
          CUDA_VERSION=13.0 (the toolkit floor; basalt's CMake hard-errors below),
          BASALT_URL=https://github.com/jesdga95/basalt.git,
          BASALT_REF=main, BASALT_COMMIT=<optional full SHA-1 pin>,
          BASALT_HF_REPO=https://huggingface.co/jesdga/Qwen3.8-Flash-Next-Basalt,
          BASALT_MODEL=<pack file; overrides the recommended model>,
          BASALT_ALIAS=qwen3.8-flash-next, BASALT_GPUS=0 (or "0,1"),
          BASALT_GPU_MODE=auto (several cards: peer, split or tensor, as the
                    model takes; auto is peer),
          BASALT_BUILD_MODELS=qwen4exp (engine architectures: qwen4exp,
                    deepseek41, hy4flash, gemma4, inkling2, mistral5,
                    glm5next, or all),
          BASALT_CONTEXT=65536, BASALT_PARALLEL=1 (1 to 64),
          BASALT_KV=fp16 (fp16 passes no --kv; int8, nvfp4, k8v4 or k8v5
                    for Qwen3.8-Flash-Next and Qwen4; fp8 for DeepSeek,
                    Hy4-flash and Gemma 4; fp8, int8 or nvfp4 for
                    Inkling 2 Mini; fp8 or int8 for Mistral 5 Nano), BASALT_KV_RESIDENT=0,
          BASALT_VRAM_RESERVE_MIB=700,
          BASALT_MTP=auto (drafting with the pack's drafter; off passes
                    --spec 0, frees its VRAM, at the price of speed),
          BASALT_DRAFTER=auto (Qwen4 packs: mtp, dflash2 or dmtp, if the pack
                    holds it; other packs take auto only),
          BASALT_PORT=8080, BASALT_READY_TIMEOUT=3600,
           BASALT_ALLOW_NO_KEY=false, BASALT_API_KEY=<optional shared key>.

With no BASALT_COMMIT, installation fetches the latest commit on BASALT_REF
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
CT_HOSTNAME=${CT_HOSTNAME:-basalt-target}
BRIDGE=${BRIDGE:-vmbr0}
CORES=${CORES:-8}
MEMORY_MB=${MEMORY_MB:-131072}
SWAP_MB=${SWAP_MB:-0}
ROOTFS_GB=${ROOTFS_GB:-200}
ONBOOT=${ONBOOT:-1}
NAMESERVER=${NAMESERVER:-}
VLAN_TAG=${VLAN_TAG:-}
SSH_PUBLIC_KEY=${SSH_PUBLIC_KEY:-}
if [[ -z ${GPU_DEVICES:-} ]]; then
    GPU_DEVICES='/dev/nvidia0 /dev/nvidiactl /dev/nvidia-uvm'
    # Optional: only some driver setups create it, and nothing here needs it.
    [[ -c /dev/nvidia-uvm-tools ]] && GPU_DEVICES+=' /dev/nvidia-uvm-tools'
fi
# The Basalt service joins this group. The guest installer checks actual node
# access as that account, including when a node appears as group root.
GPU_GID=${GPU_GID:-44}
NVIDIA_DRIVER_VERSION=${NVIDIA_DRIVER_VERSION:-auto}
CUDA_VERSION=${CUDA_VERSION:-13.0}
BASALT_URL=${BASALT_URL:-https://github.com/jesdga95/basalt.git}
BASALT_REF=${BASALT_REF:-main}
BASALT_COMMIT=${BASALT_COMMIT:-}
BASALT_HF_REPO=${BASALT_HF_REPO:-https://huggingface.co/jesdga/Qwen3.8-Flash-Next-Basalt}
BASALT_MODEL=${BASALT_MODEL:-}
BASALT_ALIAS=${BASALT_ALIAS:-qwen3.8-flash-next}
BASALT_BUILD_MODELS=${BASALT_BUILD_MODELS:-qwen4exp}
BASALT_BUILD_MODELS=${BASALT_BUILD_MODELS//,/;}
BASALT_GPUS=${BASALT_GPUS:-0}
BASALT_CONTEXT=${BASALT_CONTEXT:-65536}
BASALT_PARALLEL=${BASALT_PARALLEL:-1}
BASALT_KV=${BASALT_KV:-fp16}
BASALT_KV_RESIDENT=${BASALT_KV_RESIDENT:-0}
BASALT_VRAM_RESERVE_MIB=${BASALT_VRAM_RESERVE_MIB:-700}
BASALT_MTP=${BASALT_MTP:-auto}
BASALT_DRAFTER=${BASALT_DRAFTER:-auto}
BASALT_GPU_MODE=${BASALT_GPU_MODE:-auto}
BASALT_PORT=${BASALT_PORT:-8080}
BASALT_READY_TIMEOUT=${BASALT_READY_TIMEOUT:-3600}
BASALT_ALLOW_NO_KEY=${BASALT_ALLOW_NO_KEY:-false}
BASALT_API_KEY=${BASALT_API_KEY:-}

# --- Questions: the container, one section ----------------------------------
valid_template_volume() { [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9._-]*:vztmpl/[A-Za-z0-9._-]+$ ]]; }
valid_storage_id() { [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; }
pve_ask_new_ct Basalt
[[ $CT_ID =~ ^[1-9][0-9]{2,8}$ ]] || die 'CT_ID must be an unused numeric ID of 100 or more.'
if pve_interactive && (( ! dry_run )); then _pve_heading; fi
pve_select_template TEMPLATE '^[A-Za-z0-9][A-Za-z0-9._-]*:vztmpl/(ubuntu-26\.04|debian-13)-[A-Za-z0-9._-]+_amd64\.tar\.(zst|xz|gz)$'
positive_int ROOTFS_GB "$ROOTFS_GB"
pve_select_storage STORAGE rootdir "$ROOTFS_GB"
pve_suggest TEMPLATE 'Template (storage:vztmpl/...)' '' valid_template_volume 'Use a downloaded LXC template volume (storage:vztmpl/...).'
pve_suggest STORAGE 'Root disk storage' '' valid_storage_id
pve_ask_network Basalt dhcp
[[ $TEMPLATE =~ ^[A-Za-z0-9][A-Za-z0-9._-]*:vztmpl/(ubuntu-26\.04|debian-13)-[A-Za-z0-9._-]+_amd64\.tar\.(zst|xz|gz)$ ]] || \
    die 'TEMPLATE must be a downloaded Debian 13 or Ubuntu 26.04 amd64 LXC template (Basalt needs GCC 13; older releases are not supported).'
[[ $STORAGE =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die 'STORAGE must be a Proxmox rootdir storage ID.'
valid_ip_cidr "$IP_CIDR" || die 'IP_CIDR must be dhcp or a valid IPv4 address/CIDR.'
if [[ $IP_CIDR != dhcp ]]; then ipv4 "$GATEWAY" || die 'GATEWAY must be a valid IPv4 address for a static IP.'; fi
[[ $CT_HOSTNAME =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]] || die 'CT_HOSTNAME must be a DNS label.'
[[ $BRIDGE =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die 'Invalid BRIDGE.'
for name in CORES MEMORY_MB ROOTFS_GB BASALT_READY_TIMEOUT; do positive_int "$name" "${!name}"; done
(( MEMORY_MB >= 65536 )) || die 'MEMORY_MB must be at least 65536; the Basalt model arena is tens of GiB of pinned RAM.'
(( ROOTFS_GB >= 120 )) || die 'ROOTFS_GB must be at least 120 for the Basalt model plus the CUDA toolkit and build tree.'
[[ $SWAP_MB =~ ^(0|[1-9][0-9]{0,8})$ ]] || die 'SWAP_MB must be a nonnegative integer.'
[[ $ONBOOT =~ ^[01]$ ]] || die 'ONBOOT must be 0 or 1.'
[[ -z $NAMESERVER ]] || ipv4 "$NAMESERVER" || die 'NAMESERVER must be one IPv4 address.'
if [[ -n $VLAN_TAG ]]; then positive_int VLAN_TAG "$VLAN_TAG"; (( VLAN_TAG <= 4094 )) || die 'VLAN_TAG must be 1..4094.'; fi
[[ -z $SSH_PUBLIC_KEY || -r $SSH_PUBLIC_KEY ]] || die 'SSH_PUBLIC_KEY must be a readable file.'
[[ $GPU_GID =~ ^[1-9][0-9]{0,4}$ ]] && (( GPU_GID <= 65535 )) || die 'GPU_GID must be a non-root group ID (1..65535).'
[[ $NVIDIA_DRIVER_VERSION == auto || $NVIDIA_DRIVER_VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die 'Invalid NVIDIA_DRIVER_VERSION.'
[[ $NVIDIA_DRIVER_VERSION == auto ]] || nvidia_lxc_require_series "$NVIDIA_DRIVER_VERSION" 580 'CUDA 13'
[[ $CUDA_VERSION =~ ^[0-9]+\.[0-9]+$ ]] && (( ${CUDA_VERSION%%.*} >= 13 )) || die 'CUDA_VERSION must be 13.0 or newer (Basalt hard-errors below 13.0).'
[[ $BASALT_URL =~ ^https://[A-Za-z0-9._/-]+$ ]] || die 'Invalid BASALT_URL (must be an https URL).'
[[ $BASALT_REF =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ && $BASALT_REF != HEAD && $BASALT_REF != *..* ]] || die 'BASALT_REF must be a branch or tag name.'
[[ -z $BASALT_COMMIT || $BASALT_COMMIT =~ ^[0-9a-fA-F]{40}$ ]] || die 'BASALT_COMMIT must be a full 40-digit SHA-1.'
[[ $BASALT_HF_REPO =~ ^https://[A-Za-z0-9._/-]+$ ]] || die 'Invalid BASALT_HF_REPO (must be an https URL).'
[[ $BASALT_ALIAS =~ ^[A-Za-z0-9._:-]{1,128}$ ]] || die 'Invalid BASALT_ALIAS.'
[[ $BASALT_BUILD_MODELS =~ ^(all|[a-z0-9]+(;[a-z0-9]+)*)$ ]] ||
    die 'BASALT_BUILD_MODELS must be Basalt architecture ids such as qwen4exp,deepseek41, or all.'
[[ $BASALT_GPUS =~ ^[0-9]+(,[0-9]+)*$ ]] || die 'BASALT_GPUS must be a GPU list like 0 or 0,1.'
positive_int BASALT_CONTEXT "$BASALT_CONTEXT"
[[ $BASALT_CONTEXT =~ ^[1-9][0-9]{0,5}$ ]] || die 'BASALT_CONTEXT must be at most 999999 tokens (six digits).'
[[ $BASALT_PARALLEL =~ ^([1-9]|[1-5][0-9]|6[0-4])$ ]] || die 'BASALT_PARALLEL must be 1 to 64.'
[[ $BASALT_KV != q4_0 ]] ||
    die 'Basalt no longer has a q4_0 KV cache (removed 2026-12-12): set BASALT_KV=nvfp4, which takes the same memory.'
[[ $BASALT_KV =~ ^(fp16|fp8|int8|nvfp4|k8v4|k8v5)$ ]] || die 'BASALT_KV must be fp16, fp8, int8, nvfp4, k8v4 or k8v5.'
[[ $BASALT_KV_RESIDENT =~ ^(0|[1-9][0-9]{0,5})$ ]] || die 'BASALT_KV_RESIDENT must be zero or a positive number of cells.'
if (( BASALT_KV_RESIDENT > 0 )); then
    (( BASALT_KV_RESIDENT >= 20480 && BASALT_KV_RESIDENT <= BASALT_CONTEXT )) ||
        die 'BASALT_KV_RESIDENT must be at least 20480 and no greater than BASALT_CONTEXT.'
    [[ $BASALT_KV != k8v4 ]] || die 'BASALT_KV=k8v4 cannot be combined with BASALT_KV_RESIDENT.'
fi
[[ $BASALT_VRAM_RESERVE_MIB =~ ^[1-9][0-9]{0,4}$ ]] && (( BASALT_VRAM_RESERVE_MIB >= 128 )) ||
    die 'BASALT_VRAM_RESERVE_MIB must be at least 128 MiB (Linux minimum).'
[[ $BASALT_PORT =~ ^[1-9][0-9]{0,4}$ ]] && (( BASALT_PORT <= 65535 )) || die 'BASALT_PORT must be 1..65535.'
[[ $BASALT_MTP =~ ^(auto|off)$ ]] || die 'BASALT_MTP must be auto or off.'
[[ $BASALT_GPU_MODE =~ ^(auto|peer|split|tensor)$ ]] || die 'BASALT_GPU_MODE must be auto, peer, split or tensor.'
[[ $BASALT_DRAFTER =~ ^(auto|mtp|dflash2|dmtp)$ ]] || die 'BASALT_DRAFTER must be auto, mtp, dflash2 or dmtp.'
[[ $BASALT_MTP != off || $BASALT_DRAFTER == auto ]] ||
    die "BASALT_DRAFTER=$BASALT_DRAFTER needs drafting: BASALT_MTP=off drafts nothing."
# Pinned RAM for a streamed KV cache (0 when it all stays in VRAM): the model
# suggestion sets it aside, and the plan warns when the CT or host lacks it.
# Every slot holds the whole context and its own pinned copy of it.
kv_host_mib=$(( $(basalt_kv_host_mib "$BASALT_CONTEXT" "$BASALT_KV" "$BASALT_KV_RESIDENT") * BASALT_PARALLEL ))
[[ $BASALT_READY_TIMEOUT =~ ^[1-9][0-9]{0,6}$ ]] || die 'BASALT_READY_TIMEOUT must be a positive number of seconds.'
[[ $BASALT_ALLOW_NO_KEY =~ ^(true|false)$ ]] || die 'BASALT_ALLOW_NO_KEY must be true or false.'
[[ -z $BASALT_API_KEY || ( ${#BASALT_API_KEY} -ge 16 && ${#BASALT_API_KEY} -le 256 && $BASALT_API_KEY =~ ^[A-Za-z0-9._~+/=-]+$ ) ]] ||
    die 'BASALT_API_KEY must be 16 to 256 characters of letters, digits and ._~+/=-.'
[[ -z $BASALT_API_KEY || $BASALT_ALLOW_NO_KEY == false ]] ||
    die 'BASALT_API_KEY and BASALT_ALLOW_NO_KEY=true contradict each other.'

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
IFS=, read -r -a gpu_indices <<< "$BASALT_GPUS"
for gpu_index in "${gpu_indices[@]}"; do
    [[ -n ${seen_devices[/dev/nvidia$gpu_index]:-} ]] ||
        die "BASALT_GPUS selects GPU $gpu_index, but GPU_DEVICES does not pass through /dev/nvidia$gpu_index."
done

# --- Questions: Basalt model -------------------------------------------------
# A dry run uses unknown host resources so its plan is repeatable on laptops
# and in CI. A real run reads the selected cards and the host's available RAM.
host_available_mib=''
(( dry_run )) || host_available_mib=$(basalt_host_available_mib)
if [[ -z $BASALT_MODEL ]]; then
    [[ $BASALT_HF_REPO == https://huggingface.co/jesdga/Qwen3.8-Flash-Next-Basalt ]] ||
        die 'Set BASALT_MODEL when BASALT_HF_REPO is a custom repository; the model menu lists the official Qwen3.8-Flash-Next packs.'
    gpu_vram_mib=''
    (( dry_run )) || gpu_vram_mib=$(basalt_gpu_vram_mib "$BASALT_GPUS")
    # The pinned KV cache comes out of the same RAM as the experts.
    pack_host_mib=$host_available_mib
    [[ ! $pack_host_mib =~ ^[0-9]+$ ]] || pack_host_mib=$(( pack_host_mib - kv_host_mib ))
    suggested=$(basalt_model_recommendation "$gpu_vram_mib" "$pack_host_mib" "$(( MEMORY_MB - kv_host_mib ))" "$ROOTFS_GB")
    pve_section 'Basalt model'
    pve_note "Selected GPU VRAM: ${gpu_vram_mib:-unknown} MiB; host available RAM: ${host_available_mib:-unknown} MiB."
    pve_note "CT: $MEMORY_MB MiB RAM, $ROOTFS_GB GiB disk. Pack sizes from the Basalt model card:"
    if (( kv_host_mib > 0 )); then
        pve_note "Streamed KV cache: about $(basalt_gib "$kv_host_mib") GiB of pinned RAM, set aside before the suggestion."
    fi
    while IFS= read -r row; do pve_note "$row"; done < <(basalt_model_menu)
    if [[ -n $suggested ]]; then
        pve_note "Suggested: $suggested (allows 16 GiB RAM and 30 GiB disk beyond the pack's experts/file;"
        pve_note '  GPU tiers guide performance, and the recommendation is not a runtime guarantee).'
    else
        pve_note 'No pack meets the conservative RAM and disk budget. Increase CT resources or'
        pve_note '  free host RAM; you can still choose a listed pack explicitly.'
    fi
    pve_ask BASALT_MODEL 'Model pack suffix' "$suggested" basalt_model_choice 'Choose a listed pack suffix.'
fi
if basalt_model_choice "$BASALT_MODEL" && [[ $BASALT_MODEL != *.basalt ]]; then
    BASALT_MODEL=$(basalt_model_file "$BASALT_MODEL")
fi
[[ $BASALT_MODEL =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ && $BASALT_MODEL == *.basalt ]] || die 'BASALT_MODEL must be a .basalt file name.'
# A recognised pack's architecture must be built and take these settings
# (KV format, streaming, several requests, context): model-select.sh.
pack_problem=$(basalt_settings_problem "$BASALT_MODEL")
[[ -z $pack_problem ]] || die "$pack_problem"
pack_problem=$(basalt_gpu_mode_problem "$BASALT_MODEL")
[[ -z $pack_problem ]] || die "$pack_problem"
pack_gib=$(basalt_pack_file_gib "$BASALT_MODEL")

ostype=debian
[[ $TEMPLATE == *:vztmpl/ubuntu-* ]] && ostype=ubuntu
net="name=eth0,bridge=$BRIDGE,ip=$IP_CIDR,firewall=1"
[[ -z $GATEWAY || $IP_CIDR == dhcp ]] || net+=",gw=$GATEWAY"
[[ -z $VLAN_TAG ]] || net+=",tag=$VLAN_TAG"
create=(pct create "$CT_ID" "$TEMPLATE" --hostname "$CT_HOSTNAME" --ostype "$ostype"
    --unprivileged 1 --features nesting=1 --cores "$CORES" --memory "$MEMORY_MB" --swap "$SWAP_MB"
    --rootfs "$STORAGE:$ROOTFS_GB" --net0 "$net" --onboot "$ONBOOT" --tags 'ai;ai-model;osr-target;basalt'
    --description "Basalt inference target; OpenAI API on TCP $BASALT_PORT")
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
pve_summary "Basalt: create"
pve_row 'Basalt CT' "$CT_ID ($CT_HOSTNAME), $CORES cores, ${MEMORY_MB} MiB, ${ROOTFS_GB} GiB on $STORAGE"
pve_row 'Template' "$TEMPLATE"
pve_row 'Network' "$IP_CIDR${GATEWAY:+ via $GATEWAY} on $BRIDGE${VLAN_TAG:+ (VLAN $VLAN_TAG)}"
pve_row 'Model' "${BASALT_MODEL} (context ${BASALT_CONTEXT}, parallel ${BASALT_PARALLEL}, KV ${BASALT_KV}, resident ${BASALT_KV_RESIDENT}, VRAM reserve ${BASALT_VRAM_RESERVE_MIB} MiB, port ${BASALT_PORT})"
pve_row 'Engine models' "${BASALT_BUILD_MODELS//;/, }"
[[ $BASALT_GPUS != *,* ]] || pve_row 'GPU mode' "$(basalt_gpu_mode) on GPUs $BASALT_GPUS"
pve_row 'Drafting' "draft layer $BASALT_MTP, drafter $BASALT_DRAFTER"
# 30 GiB beside the pack for the OS, CUDA, the source and the build (the model
# recommendation's budget). A warning: the pack may be placed by hand.
if [[ -n $pack_gib ]] && (( ROOTFS_GB < pack_gib + 30 )); then
    printf 'Warning: %s is about %s GiB; with 30 GiB for the OS, CUDA and the build that needs ROOTFS_GB of at least %s, more than the %s GiB planned. The download will run out of disk; raise ROOTFS_GB.\n' \
        "$BASALT_MODEL" "$pack_gib" "$(( pack_gib + 30 ))" "$ROOTFS_GB" >&2
fi
if (( kv_host_mib > 0 )); then
    kv_slots=''
    (( BASALT_PARALLEL == 1 )) || kv_slots=" in each of $BASALT_PARALLEL slots"
    pve_row 'KV streaming' "$BASALT_KV_RESIDENT of $BASALT_CONTEXT cells in VRAM$kv_slots; about $(basalt_gib "$kv_host_mib") GiB pinned RAM"
    kv_experts_mib=$(basalt_model_experts_mib "$BASALT_MODEL")
    basalt_kv_ram_warning "$kv_host_mib" "$kv_experts_mib" "$MEMORY_MB" "the CT's RAM (MEMORY_MB)" >&2
    basalt_kv_ram_warning "$kv_host_mib" "$kv_experts_mib" "$host_available_mib" "the host's available RAM" >&2
fi
pve_confirm "Create Basalt CT $CT_ID?"
(umask 022; run "${create[@]}")
# Basalt pins tens of GiB of expert memory. systemd's LimitMEMLOCK must be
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
run pct exec "$CT_ID" -- install -d -m 0700 /root/basalt-target-deploy
run pct push "$CT_ID" "$source_dir/install-target.sh" /root/basalt-target-deploy/install-target.sh --perms 0755
run pct push "$CT_ID" "$source_dir/cuda-toolkit.sh" /root/basalt-target-deploy/cuda-toolkit.sh --perms 0755
run pct push "$CT_ID" "$source_dir/basalt.service" /root/basalt-target-deploy/basalt.service --perms 0644
run pct push "$CT_ID" "$NVIDIA_GUEST_INSTALLER" /root/basalt-target-deploy/nvidia-guest-install.sh --perms 0755
# Host-matched NVIDIA user-space first; the installer is invoked in LXC mode
# (no driver, no kernel module -- just the user-space matched to the host driver).
nvidia_lxc_install_guest "$CT_ID" "$NVIDIA_DRIVER_VERSION" /root/basalt-target-deploy/nvidia-guest-install.sh
# A second Basalt CT must use the router's existing Basalt key. Place it via
# stdin before the guest installer, which keeps a key it finds.
if [[ -n $BASALT_API_KEY ]]; then
    if (( dry_run )); then
        printf '+ write the given BASALT_API_KEY to /etc/basalt-target/api-key in CT %s (on stdin, mode 0600)\n' "$CT_ID"
    else
        printf '%s' "$BASALT_API_KEY" |
            pct exec "$CT_ID" -- sh -c 'umask 077; mkdir -p /etc/basalt-target && chmod 0700 /etc/basalt-target && cat > /etc/basalt-target/api-key'
    fi
fi
# Then the CUDA toolkit, build toolchain and engine build, the model download,
# and the service start all happen inside install-target.sh (so a failed build
# does not leave a half-configured service).
run pct exec "$CT_ID" -- env \
    "BASALT_URL=$BASALT_URL" "BASALT_REF=$BASALT_REF" "BASALT_COMMIT=$BASALT_COMMIT" \
    "BASALT_BUILD_MODELS=$BASALT_BUILD_MODELS" \
    "BASALT_HF_REPO=$BASALT_HF_REPO" "BASALT_MODEL=$BASALT_MODEL" "BASALT_ALIAS=$BASALT_ALIAS" \
    "BASALT_GPUS=$BASALT_GPUS" "BASALT_GPU_MODE=$BASALT_GPU_MODE" "BASALT_CONTEXT=$BASALT_CONTEXT" "BASALT_PARALLEL=$BASALT_PARALLEL" \
    "BASALT_KV=$BASALT_KV" "BASALT_KV_RESIDENT=$BASALT_KV_RESIDENT" \
    "BASALT_VRAM_RESERVE_MIB=$BASALT_VRAM_RESERVE_MIB" "BASALT_MTP=$BASALT_MTP" "BASALT_DRAFTER=$BASALT_DRAFTER" \
    "BASALT_PORT=$BASALT_PORT" \
    "BASALT_READY_TIMEOUT=$BASALT_READY_TIMEOUT" "BASALT_ALLOW_NO_KEY=$BASALT_ALLOW_NO_KEY" \
    "CUDA_VERSION=$CUDA_VERSION" \
    bash /root/basalt-target-deploy/install-target.sh

printf '\nBasalt target CT %s: API port %s. Read its key with:\n' "$CT_ID" "$BASALT_PORT"
printf '  pct exec %s -- cat /etc/basalt-target/api-key\n' "$CT_ID"
printf 'Router registration: set the Basalt key, then add basalt://<CT-address> (see targets/basalt/README.md).\n'
printf 'Service logs: pct exec %s -- journalctl -u basalt -f\n' "$CT_ID"
printf 'Upgrade later: push the current install-target.sh, cuda-toolkit.sh and basalt.service to\n'
printf '  /root/basalt-target-deploy in the CT, then run install-target.sh there with --upgrade.\n'
