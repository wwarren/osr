#!/usr/bin/env bash
# Run on the Proxmox host with the NVIDIA GPU, never inside the router CT.
set -Eeuo pipefail

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
source "$(dirname -- "${BASH_SOURCE[0]}")/pve-select.sh"
source "$(dirname -- "${BASH_SOURCE[0]}")/../nvidia-lxc.sh"
source "$(dirname -- "${BASH_SOURCE[0]}")/../model-select.sh"
source "$(dirname -- "${BASH_SOURCE[0]}")/families.sh"
usage() {
    cat <<'USAGE'
Usage: bash provision-lxc.sh [--dry-run]

The installer asks for the CT ID (default: the cluster's next free ID, which
unattended runs take), IP/CIDR (or dhcp) and a gateway for static IPs. Preset
CT_ID to choose another ID, and IP_CIDR and GATEWAY for unattended runs.

Creates an unprivileged Proxmox VE 9 LXC, passes an NVIDIA GPU through, clones
https://github.com/Niko1221/Strata.git inside the CT, runs Strata's Linux
setup, and starts its API as a systemd service. A random API key is generated
inside the CT. Setup downloads the model from Strata's upstream sources and can
take a long time. --dry-run validates settings and prints the PVE command plan.

Required: TEMPLATE (downloaded Ubuntu 22.04/24.04 or
Debian 12/13 amd64), STORAGE (rootdir storage), IP_CIDR (a.b.c.d/nn or dhcp).
GATEWAY is required for a static address. The CT installs user-space matching
the loaded host NVIDIA driver.
Interactive runs list downloaded templates and eligible rootdir storage when
those values are unset. This script creates a new
CT; to resume or upgrade an existing Strata CT, run its guest install-target.sh.

Optional: CT_HOSTNAME=strata-target, BRIDGE=vmbr0, CORES=8, MEMORY_MB=65536,
          SWAP_MB=0, ROOTFS_GB=160, ONBOOT=1, NAMESERVER, VLAN_TAG,
          SSH_PUBLIC_KEY=<readable file>,
          GPU_DEVICES='/dev/nvidia0 /dev/nvidiactl /dev/nvidia-uvm'
                      (plus /dev/nvidia-uvm-tools when the host has it),
          GPU_GID=44 (the CT group given the GPU nodes; 44 is "video"),
          NVIDIA_DRIVER_VERSION=auto (loaded host driver; or an exact-version check),
          NVIDIA_GUEST_INSTALLER=<host path to matching LXC helper>,
          STRATA_COMMIT=69332f62ec804194c8c32070e49c8bf4610a96a8 (tested default),
          STRATA_REF=<branch or tag> (explicitly follow it when no commit is set),
          STRATA_FAMILY=<asked, default qwen> (families.sh: qwen, swift, coder,
                    unsloth, gyro, nvfp4 on the Qwen3.8-Flash-Next engine;
                    qwen36, ornith, hy4-flash, inkling-2-mini, ling-3.2-air,
                    qwen4-35b-a3b, nemochonk on engines of their own),
          STRATA_MODEL=<asked, default the family's in families.sh>,
          STRATA_CONTEXT=65536, STRATA_PARALLEL=1 (1 to 8),
          STRATA_KV=<asked> (the KV cache. Qwen3.8-Flash-Next families: int8,
                    k8v4 = 8-bit keys and 4-bit values, or q4_0; suggested:
                    int8 when the cache fits in the CT's RAM from a 64K
                    context, else k8v4 for 12 and 16 GB cards and int8 for 24
                    and 32 GB cards. Other families: auto (setup's own choice)
                    or the formats families.sh lists for them),
          STRATA_MESSAGE_CACHE=<asked, default false; Qwen3.8-Flash-Next
                    families only> (true: checkpoint a long conversation
                    before its last message, for agents that rewrite it),
          STRATA_MTP=auto (drafting: auto keeps setup's default, on wherever
                    the model has a drafter; off frees about 1 GB of VRAM and
                    skips the MTP download, at the price of speed; on turns it
                    back on),
          STRATA_DRAFTER=auto (which drafter: auto, or the family's in
                    families.sh: mtp, dflash2 for qwen, gyro, unsloth, coder,
                    qwen4-35b-a3b and inkling-2-mini, dfly2 for hy4-flash's SQ sizes; not
                    with STRATA_MTP=off),
          STRATA_VISION=no, STRATA_PORT=8080 (or 11434),
          STRATA_READY_TIMEOUT=900, STRATA_ALLOW_NO_KEY=false.

Strata's setup.sh options vary between releases; the guest installer reads
setup.sh --help and stops with an explanation when a required one (--host,
--api-key, --no-start, ...) is missing. Explicit STRATA_REF or an empty
STRATA_COMMIT follows a branch tip (main if no ref is set).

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

# strata_gpu_vram_mib NODE...: the memory in MiB of the card behind the first
# /dev/nvidiaN among NODE, or nothing when it is not known (no driver, no
# nvidia-smi, or the card is not listed). The driver's /proc information maps
# the node's minor number to the card's PCI address; nvidia-smi gives its size.
strata_gpu_vram_mib() {
    local node minor info address='' bus mib
    for node in "$@"; do
        [[ $node =~ ^/dev/nvidia([0-9]+)$ ]] || continue
        minor=${BASH_REMATCH[1]}
        for info in "${NVIDIA_PROC:-/proc/driver/nvidia}"/gpus/*/information; do
            [[ -r $info ]] || continue
            if [[ $(sed -n 's/^Device Minor:[[:space:]]*\([0-9][0-9]*\)[[:space:]]*$/\1/p' "$info" | head -n1) == "$minor" ]]; then
                address=${info%/information}; address=${address##*/}
                break
            fi
        done
        [[ -n $address ]] && command -v nvidia-smi >/dev/null 2>&1 || return 0
        while IFS=', ' read -r bus mib; do
            [[ $mib =~ ^[0-9]+$ ]] || continue
            # nvidia-smi writes the domain with 8 digits (00000000:03:00.0).
            if [[ ${bus,,} == *":${address#*:}" ]]; then printf '%s\n' "$mib"; return 0; fi
        done < <(nvidia-smi --query-gpu=pci.bus_id,memory.total --format=csv,noheader,nounits 2>/dev/null)
        return 0
    done
    return 0
}
# strata_model_ram_gb MODEL: the RAM (GB) Strata's setup counts for the
# STRATA_FAMILY family's MODEL (families.sh, from setup.py at the tested
# commit); nothing for a model the catalog does not know.
strata_model_ram_gb() { strata_model_ram_gb_for "$STRATA_FAMILY" "$1"; }
# strata_kv_streams CONTEXT MODEL RAM_MIB: will setup keep this context's KV
# cache in RAM, with only a 32K-token window on the GPU? Its rule, for the
# Qwen3.8-Flash-Next families: from 65536 tokens, when the RAM (GiB) holds the
# model's RAM, the 8-bit cache (13 x 1056 bytes per token, in GB) and 1 GB
# more. Compared in integers.
strata_kv_streams() {
    local ram_gb
    [[ $1 =~ ^[0-9]+$ && $3 =~ ^[0-9]+$ ]] && (( $1 >= 65536 )) || return 1
    [[ $(strata_family_engine "$STRATA_FAMILY" 2>/dev/null) == flash ]] || return 1
    ram_gb=$(strata_model_ram_gb "$2")
    [[ -n $ram_gb ]] || return 1
    (( $3 * 1000000000 >= 1024 * ((ram_gb + 1) * 1000000000 + $1 * 13728) ))
}
# strata_kv_recommendation VRAM_MIB [CONTEXT MODEL RAM_MIB]: VALUE|REASON, the
# KV cache to suggest (the OSR installer suggests the same). When the cache is
# streamed to RAM (strata_kv_streams), int8: the GPU holds only a 32K window,
# so the most precise cache costs it about 0.1 GB more than k8v4. Otherwise by
# the card: below 24 GB (12 and 16 GB cards) k8v4, whose 23% smaller cache
# leaves room for more of the model on the GPU (about 700 experts per GB
# freed) and reads long documents better than q4_0; on 24 and 32 GB cards,
# and on an unknown card, int8, Strata's default.
strata_kv_recommendation() {
    if strata_kv_streams "${2:-}" "${3:-}" "${4:-}"; then
        echo "int8|at this context the cache is kept in the CT's RAM with only a 32K window on the GPU"
    elif [[ ! $1 =~ ^[0-9]+$ ]]; then
        echo "int8|the GPU's memory is not known; int8 is Strata's default"
    elif (( $1 >= 24000 )); then
        echo "int8|its $1 MiB GPU has room for the most precise cache"
    else
        echo "k8v4|its $1 MiB GPU fits more of the model with a 23% smaller cache"
    fi
}
# valid_strata_kv VALUE: one of the chosen family's formats (families.sh).
valid_strata_kv() { [[ " $(strata_kv_choices "$STRATA_FAMILY") " == *" $1 "* ]]; }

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
CT_HOSTNAME=${CT_HOSTNAME:-strata-target}
STRATA_TARGET_TAG=${STRATA_TARGET_TAG:-strata}
BRIDGE=${BRIDGE:-vmbr0}
CORES=${CORES:-8}
MEMORY_MB=${MEMORY_MB:-65536}
SWAP_MB=${SWAP_MB:-0}
ROOTFS_GB=${ROOTFS_GB:-160}
ONBOOT=${ONBOOT:-1}
NAMESERVER=${NAMESERVER:-}
VLAN_TAG=${VLAN_TAG:-}
SSH_PUBLIC_KEY=${SSH_PUBLIC_KEY:-}
if [[ -z ${GPU_DEVICES:-} ]]; then
    GPU_DEVICES='/dev/nvidia0 /dev/nvidiactl /dev/nvidia-uvm'
    # Optional: only some driver setups create it, and nothing here needs it.
    [[ -c /dev/nvidia-uvm-tools ]] && GPU_DEVICES+=' /dev/nvidia-uvm-tools'
fi
# The Strata service runs as an unprivileged account that joins this group, so
# the nodes must not be root's group inside the CT.
GPU_GID=${GPU_GID:-44}
NVIDIA_DRIVER_VERSION=${NVIDIA_DRIVER_VERSION:-auto}
# Pin an unconfigured install to the source used by the upstream regression
# test. An explicit ref, or an explicitly empty commit, opts into branch tips.
STRATA_DEFAULT_COMMIT=69332f62ec804194c8c32070e49c8bf4610a96a8
if [[ ! ${STRATA_COMMIT+x} && ! ${STRATA_REF+x} ]]; then
    STRATA_COMMIT=$STRATA_DEFAULT_COMMIT
else
    STRATA_COMMIT=${STRATA_COMMIT:-}
fi
STRATA_REF=${STRATA_REF:-main}
STRATA_FAMILY=${STRATA_FAMILY:-}
STRATA_MODEL=${STRATA_MODEL:-}
STRATA_CONTEXT=${STRATA_CONTEXT:-65536}
STRATA_PARALLEL=${STRATA_PARALLEL:-1}
STRATA_KV=${STRATA_KV:-}
STRATA_MESSAGE_CACHE=${STRATA_MESSAGE_CACHE:-}
STRATA_MTP=${STRATA_MTP:-auto}
STRATA_DRAFTER=${STRATA_DRAFTER:-auto}
STRATA_VISION=${STRATA_VISION:-no}
STRATA_PORT=${STRATA_PORT:-8080}
STRATA_READY_TIMEOUT=${STRATA_READY_TIMEOUT:-900}
STRATA_ALLOW_NO_KEY=${STRATA_ALLOW_NO_KEY:-false}

# --- Questions: the container, one section ----------------------------------
valid_template_volume() { [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9._-]*:vztmpl/[A-Za-z0-9._-]+$ ]]; }
valid_storage_id() { [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; }
pve_ask_new_ct Strata
positive_int ROOTFS_GB "$ROOTFS_GB"
if pve_interactive && (( ! dry_run )); then _pve_heading; fi
pve_select_template TEMPLATE '^[A-Za-z0-9][A-Za-z0-9._-]*:vztmpl/(ubuntu-(22\.04|24\.04)|debian-(12|13))-[A-Za-z0-9._-]+_amd64\.tar\.(zst|xz|gz)$'
pve_select_storage STORAGE rootdir "$ROOTFS_GB"
pve_suggest TEMPLATE 'Ubuntu 22.04/24.04 or Debian 12/13 amd64 template' '' valid_template_volume 'Use a downloaded LXC template volume (storage:vztmpl/...).'
pve_suggest STORAGE 'Root disk storage' '' valid_storage_id
pve_ask_network Strata dhcp
# Family, then size (families.sh). A preset STRATA_FAMILY or STRATA_MODEL skips
# its menu; the guest checks both against the pinned checkout's setup.sh.
valid_strata_menu_family() { [[ $1 =~ ^[a-z][a-z0-9._-]{0,31}$ ]]; }
valid_strata_menu_model() { [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; }
target_model_select STRATA_FAMILY Strata qwen valid_strata_menu_family "$(strata_menu_families)" family \
    'Strata model family' || die 'Family selection cancelled.'
if [[ -z $STRATA_MODEL ]]; then
    strata_model_default=$(strata_family_default "$STRATA_FAMILY") ||
        die "families.sh has no sizes for STRATA_FAMILY=$STRATA_FAMILY; set STRATA_MODEL too."
    target_model_select STRATA_MODEL Strata "$strata_model_default" valid_strata_menu_model \
        "$(strata_menu_models "$STRATA_FAMILY")" size "Strata $STRATA_FAMILY size" || die 'Model selection cancelled.'
fi
strata_engine=$(strata_family_engine "$STRATA_FAMILY" || true)

[[ $CT_ID =~ ^[1-9][0-9]{2,8}$ ]] || die 'CT_ID must be an unused numeric ID of 100 or more.'
[[ $TEMPLATE =~ ^[A-Za-z0-9][A-Za-z0-9._-]*:vztmpl/(ubuntu-(22\.04|24\.04)|debian-(12|13))-[A-Za-z0-9._-]+_amd64\.tar\.(zst|xz|gz)$ ]] || \
    die 'TEMPLATE must be a downloaded Ubuntu 22.04/24.04 or Debian 12/13 amd64 LXC template.'
[[ $STORAGE =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die 'STORAGE must be a Proxmox rootdir storage ID.'
valid_ip_cidr "$IP_CIDR" || die 'IP_CIDR must be dhcp or a valid IPv4 address/CIDR.'
if [[ $IP_CIDR != dhcp ]]; then ipv4 "$GATEWAY" || die 'GATEWAY must be a valid IPv4 address for a static IP.'; fi
[[ $CT_HOSTNAME =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]] || die 'CT_HOSTNAME must be a DNS label.'
[[ $STRATA_TARGET_TAG == strata || $STRATA_TARGET_TAG == strata-avx ]] || die 'Invalid STRATA_TARGET_TAG.'
[[ $BRIDGE =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die 'Invalid BRIDGE.'
for name in CORES MEMORY_MB ROOTFS_GB STRATA_CONTEXT; do positive_int "$name" "${!name}"; done
(( MEMORY_MB >= 32768 )) || die 'MEMORY_MB must be at least 32768 for Strata.'
(( ROOTFS_GB >= 100 )) || die 'ROOTFS_GB must be at least 100 for Strata model downloads.'
[[ $SWAP_MB =~ ^(0|[1-9][0-9]{0,8})$ ]] || die 'SWAP_MB must be a nonnegative integer.'
[[ $ONBOOT =~ ^[01]$ ]] || die 'ONBOOT must be 0 or 1.'
[[ -z $NAMESERVER ]] || ipv4 "$NAMESERVER" || die 'NAMESERVER must be one IPv4 address.'
if [[ -n $VLAN_TAG ]]; then positive_int VLAN_TAG "$VLAN_TAG"; (( VLAN_TAG <= 4094 )) || die 'VLAN_TAG must be 1..4094.'; fi
[[ -z $SSH_PUBLIC_KEY || -r $SSH_PUBLIC_KEY ]] || die 'SSH_PUBLIC_KEY must be a readable file.'
[[ $GPU_GID =~ ^[1-9][0-9]{0,4}$ ]] && (( GPU_GID <= 65535 )) || die 'GPU_GID must be a non-root group ID (1..65535).'
[[ $NVIDIA_DRIVER_VERSION == auto || $NVIDIA_DRIVER_VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die 'Invalid NVIDIA_DRIVER_VERSION.'
[[ $NVIDIA_DRIVER_VERSION == auto ]] || nvidia_lxc_require_series "$NVIDIA_DRIVER_VERSION" 580 'CUDA 13'
[[ $STRATA_REF =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ && $STRATA_REF != HEAD && $STRATA_REF != *..* ]] || die 'STRATA_REF must be a branch or tag name.'
[[ -z $STRATA_COMMIT || $STRATA_COMMIT =~ ^[0-9a-fA-F]{40}$ ]] || die 'STRATA_COMMIT must be a full 40-digit SHA-1.'
[[ $STRATA_MODEL =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die 'Invalid STRATA_MODEL.'
[[ $STRATA_FAMILY =~ ^[a-z][a-z0-9._-]{0,31}$ ]] || die 'STRATA_FAMILY must be a family name such as qwen, swift, qwen4-35b-a3b or hy4-flash (the guest checks it against setup.sh).'
strata_ram_gb=$(strata_model_ram_gb "$STRATA_MODEL")
if [[ -n $strata_ram_gb ]] && (( MEMORY_MB < strata_ram_gb * 1000 * 1000 / 1024 )); then
    printf 'Warning: %s %s wants about %s GB of RAM by setup'"'"'s estimate and the CT gets %s MiB; setup may page experts from disk or refuse it.\n' \
        "$STRATA_FAMILY" "$STRATA_MODEL" "$strata_ram_gb" "$MEMORY_MB" >&2
fi
# The download is about as large as setup's RAM estimate; the checkout, its
# build and Python need some 30 GB beside it.
if [[ -n $strata_ram_gb ]] && (( ROOTFS_GB < strata_ram_gb + 30 )); then
    printf 'Warning: %s %s downloads roughly %s GB and the CT disk is %s GiB; set ROOTFS_GB to at least %s.\n' \
        "$STRATA_FAMILY" "$STRATA_MODEL" "$strata_ram_gb" "$ROOTFS_GB" "$((strata_ram_gb + 30))" >&2
fi
[[ $STRATA_VISION =~ ^(yes|no|gpu|cpu)$ ]] || die 'STRATA_VISION must be yes, no, gpu, or cpu.'
[[ $STRATA_PORT =~ ^[1-9][0-9]{0,4}$ ]] && (( STRATA_PORT <= 65535 )) || die 'STRATA_PORT must be 1..65535.'
[[ $STRATA_PARALLEL =~ ^[1-8]$ ]] || die 'STRATA_PARALLEL must be 1 to 8.'
[[ $STRATA_READY_TIMEOUT =~ ^[1-9][0-9]{0,5}$ ]] || die 'STRATA_READY_TIMEOUT must be a positive number of seconds.'
[[ $STRATA_ALLOW_NO_KEY =~ ^(true|false)$ ]] || die 'STRATA_ALLOW_NO_KEY must be true or false.'

source_dir=${STRATA_SOURCE_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)}
# Where to send a host without an NVIDIA driver (the router installer runs it too).
gpu_hint=" Without an NVIDIA driver on this host, run: bash ${source_dir%/*/*}/tools/setup-host-gpu.sh"
for file in install-target.sh strata.service families.sh; do
    [[ -r $source_dir/$file ]] || die "Missing deployment file: $source_dir/$file"
done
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

# --- Questions: Strata settings ----------------------------------------------
# The KV cache formats depend on the family's engine (families.sh).
strata_kv_formats=$(strata_kv_choices "$STRATA_FAMILY")
if [[ -n $STRATA_KV ]]; then
    :
elif [[ $strata_engine != flash && $strata_kv_formats == auto ]]; then
    STRATA_KV=auto   # this family's engine takes no --kv: nothing to choose.
elif [[ $strata_engine != flash && -n $strata_engine ]]; then
    pve_section 'Strata settings'
    pve_note "KV cache: how the $STRATA_FAMILY family's engine stores the text it is working on."
    pve_note '  auto  setup'"'"'s own choice for this engine (the default)'
    pve_note "  other formats for this family: ${strata_kv_formats#auto } (smaller ones are a little less precise)"
    pve_ask STRATA_KV "KV cache (${strata_kv_formats// /, })" auto valid_strata_kv \
        "Choose one of: ${strata_kv_formats// /, }."
elif [[ $strata_engine != flash ]]; then
    STRATA_KV=int8   # a family families.sh does not list: int8, as before it
elif (( STRATA_CONTEXT <= 8192 )); then
    STRATA_KV=int8   # Strata keeps a 16-bit cache up to 8192 tokens: nothing to choose.
else
    IFS='|' read -r kv_suggestion kv_reason <<< "$(strata_kv_recommendation "$(strata_gpu_vram_mib "${devices[@]}")" \
        "$STRATA_CONTEXT" "$STRATA_MODEL" "$MEMORY_MB")"
    pve_section 'Strata settings'
    pve_note 'KV cache: how Strata stores the text it is working on (its context).'
    pve_note "  int8  8-bit keys and values: the most precise, Strata's default"
    pve_note '  k8v4  8-bit keys, 4-bit values: 23% smaller, more of the model fits on the GPU'
    pve_note '  q4_0  4-bit keys and values: 45% smaller, less precise on long documents'
    pve_note 'Suggested: k8v4 for 12 GB and 16 GB cards, int8 for 24 GB and 32 GB cards;'
    pve_note '  int8 on any card when the cache fits in the CT'"'"'s RAM (from a 64K context).'
    pve_note "This CT: $kv_suggestion ($kv_reason)."
    pve_ask STRATA_KV 'KV cache (int8, k8v4 or q4_0)' "$kv_suggestion" valid_strata_kv 'Choose int8, k8v4 or q4_0.'
fi
valid_strata_kv "$STRATA_KV" ||
    die "STRATA_KV=$STRATA_KV does not fit the $STRATA_FAMILY family; choose one of: ${strata_kv_formats// /, }."
if [[ -z $STRATA_MESSAGE_CACHE ]] && [[ $strata_engine != flash && -n $strata_engine ]]; then
    STRATA_MESSAGE_CACHE=false   # a Qwen3.8-Flash-Next engine setting; other engines do not read it
elif [[ -z $STRATA_MESSAGE_CACHE ]] && (( STRATA_CONTEXT <= 8192 )); then
    STRATA_MESSAGE_CACHE=false   # it only checkpoints prompts of 8192 tokens or more
elif [[ -z $STRATA_MESSAGE_CACHE ]]; then
    pve_section 'Strata settings'
    pve_note 'Message cache: one more checkpoint before the last message of a long'
    pve_note '  conversation (8192+ tokens), so an agent that rewrites its last message does'
    pve_note '  not make Strata read the history again. Off upstream by default: it adds'
    pve_note '  about 0.2 s to a fresh long request.'
    pve_ask_yes_no STRATA_MESSAGE_CACHE 'Message cache for agents that rewrite their last message' false
fi
[[ $STRATA_MESSAGE_CACHE =~ ^(true|false)$ ]] || die 'STRATA_MESSAGE_CACHE must be true or false.'
[[ $STRATA_MESSAGE_CACHE == false || $strata_engine == flash || -z $strata_engine ]] ||
    die "STRATA_MESSAGE_CACHE=true is a Qwen3.8-Flash-Next engine setting; the $STRATA_FAMILY family runs on another engine."
# Drafting and the drafter: not asked (auto keeps Strata's own choice, as
# PolyStrata's); the guest checks them again against its checkout's setup.sh.
strata_mtp_formats=$(strata_mtp_choices "$STRATA_FAMILY")
[[ " $strata_mtp_formats " == *" $STRATA_MTP "* ]] ||
    die "STRATA_MTP=$STRATA_MTP does not fit the $STRATA_FAMILY family; choose one of: $strata_mtp_formats."
strata_drafters=$(strata_drafter_choices "$STRATA_FAMILY" "$STRATA_MODEL")
[[ " $strata_drafters " == *" $STRATA_DRAFTER "* ]] ||
    die "STRATA_DRAFTER=$STRATA_DRAFTER does not fit $STRATA_FAMILY $STRATA_MODEL; choose one of: $strata_drafters."
[[ $STRATA_MTP != off || $STRATA_DRAFTER == auto ]] ||
    die "STRATA_DRAFTER=$STRATA_DRAFTER needs drafting on: STRATA_MTP=off starts without any drafter."

ostype=debian
[[ $TEMPLATE == *:vztmpl/ubuntu-* ]] && ostype=ubuntu
net="name=eth0,bridge=$BRIDGE,ip=$IP_CIDR,firewall=1"
[[ -z $GATEWAY || $IP_CIDR == dhcp ]] || net+=",gw=$GATEWAY"
[[ -z $VLAN_TAG ]] || net+=",tag=$VLAN_TAG"
create=(pct create "$CT_ID" "$TEMPLATE" --hostname "$CT_HOSTNAME" --ostype "$ostype"
    --unprivileged 1 --features nesting=1 --cores "$CORES" --memory "$MEMORY_MB" --swap "$SWAP_MB"
    --rootfs "$STORAGE:$ROOTFS_GB" --net0 "$net" --onboot "$ONBOOT" --tags "ai;ai-model;osr-target;$STRATA_TARGET_TAG"
    --description "Strata inference target; OpenAI API on TCP $STRATA_PORT")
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
    if ! pvesh get /cluster/nextid --vmid "$CT_ID" >/dev/null; then
        if pct status "$CT_ID" >/dev/null 2>&1; then
            die "CT $CT_ID already exists. This script only creates new Strata CTs; resume or upgrade it with: pct exec $CT_ID -- bash /root/strata-target-deploy/install-target.sh"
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
    host_driver=$(nvidia_lxc_host_version) || die 'Cannot determine the loaded NVIDIA driver version on this Proxmox host.'
    [[ $NVIDIA_DRIVER_VERSION == auto || $host_driver == "$NVIDIA_DRIVER_VERSION" ]] ||
        die "Host NVIDIA driver is $host_driver; expected $NVIDIA_DRIVER_VERSION."
    NVIDIA_DRIVER_VERSION=$host_driver
    nvidia_lxc_require_series "$NVIDIA_DRIVER_VERSION" 580 'CUDA 13'
else
    [[ $NVIDIA_DRIVER_VERSION != auto ]] || NVIDIA_DRIVER_VERSION='<host-nvidia-driver-version>'
fi

trap 'printf "Provisioning stopped at line %s. CT %s is kept for inspection.\n" "$LINENO" "$CT_ID" >&2' ERR
pve_summary "Strata: create"
pve_row 'Strata CT' "$CT_ID ($CT_HOSTNAME), $CORES cores, ${MEMORY_MB} MiB, ${ROOTFS_GB} GiB on $STORAGE"
pve_row 'Template' "$TEMPLATE"
pve_row 'Network' "$IP_CIDR${GATEWAY:+ via $GATEWAY} on $BRIDGE${VLAN_TAG:+ (VLAN $VLAN_TAG)}"
pve_row 'Model' "$STRATA_FAMILY $STRATA_MODEL ($( strata_family_title "$STRATA_FAMILY" 2>/dev/null || printf 'not in families.sh' ))${strata_ram_gb:+, about $strata_ram_gb GB of RAM}"
pve_row 'Server' "context $STRATA_CONTEXT, parallel $STRATA_PARALLEL, KV cache $STRATA_KV, message cache $STRATA_MESSAGE_CACHE, port $STRATA_PORT"
pve_row 'Drafting' "draft layer $STRATA_MTP, drafter $STRATA_DRAFTER"
pve_confirm "Create Strata CT $CT_ID?"
(umask 022; run "${create[@]}")
# Strata pins tens of GiB of model memory. systemd's LimitMEMLOCK must be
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
    for i in "${!devices[@]}"; do
        pct exec "$CT_ID" -- test -c "${devices[$i]}" ||
            die "CT $CT_ID has no character device at ${devices[$i]}; inspect its --dev$i mapping with 'pct config $CT_ID'."
        guest_perms=$(pct exec "$CT_ID" -- stat -c '%g %a' "${devices[$i]}") ||
            die "CT $CT_ID cannot stat ${devices[$i]}; inspect its --dev$i mapping with 'pct config $CT_ID'."
        read -r guest_gid guest_mode <<< "$guest_perms"
        if [[ $guest_gid != "$GPU_GID" ]]; then
            printf 'Warning: CT %s sees %s with gid %s and mode %s although --dev%s requests gid %s and mode 0660. The guest installer will check access as the strata account.\n' \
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
run pct exec "$CT_ID" -- install -d -m 0700 /root/strata-target-deploy
run pct push "$CT_ID" "$source_dir/install-target.sh" /root/strata-target-deploy/install-target.sh --perms 0755
run pct push "$CT_ID" "$source_dir/strata.service" /root/strata-target-deploy/strata.service --perms 0644
run pct push "$CT_ID" "$source_dir/families.sh" /root/strata-target-deploy/families.sh --perms 0644
run pct push "$CT_ID" "$NVIDIA_GUEST_INSTALLER" /root/strata-target-deploy/nvidia-guest-install.sh --perms 0755
nvidia_lxc_install_guest "$CT_ID" "$NVIDIA_DRIVER_VERSION" /root/strata-target-deploy/nvidia-guest-install.sh
run pct exec "$CT_ID" -- env "STRATA_REF=$STRATA_REF" "STRATA_COMMIT=$STRATA_COMMIT" \
    "STRATA_MODEL=$STRATA_MODEL" "STRATA_FAMILY=$STRATA_FAMILY" \
    "STRATA_CONTEXT=$STRATA_CONTEXT" "STRATA_PARALLEL=$STRATA_PARALLEL" "STRATA_KV=$STRATA_KV" "STRATA_MESSAGE_CACHE=$STRATA_MESSAGE_CACHE" \
    "STRATA_MTP=$STRATA_MTP" "STRATA_DRAFTER=$STRATA_DRAFTER" \
    "STRATA_VISION=$STRATA_VISION" "STRATA_PORT=$STRATA_PORT" \
    "STRATA_READY_TIMEOUT=$STRATA_READY_TIMEOUT" "STRATA_ALLOW_NO_KEY=$STRATA_ALLOW_NO_KEY" \
    bash /root/strata-target-deploy/install-target.sh

printf '\nStrata target CT %s: API port %s. Read its generated key with:\n' "$CT_ID" "$STRATA_PORT"
printf '  pct exec %s -- cat /etc/strata-target/api-key\n' "$CT_ID"
printf 'Then on the router, set the Strata key and add strata://<CT address>:%s.\n' "$STRATA_PORT"
printf 'Service logs: pct exec %s -- journalctl -u strata -f\n' "$CT_ID"
printf 'Upgrade later: push the current install-target.sh, strata.service and families.sh to\n'
printf '  /root/strata-target-deploy in the CT, then run it there with --upgrade.\n'
