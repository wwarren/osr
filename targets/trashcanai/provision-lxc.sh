#!/usr/bin/env bash
# Run on the Proxmox host with the GPUs, never inside the router CT.
set -Eeuo pipefail

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
source "$(dirname -- "${BASH_SOURCE[0]}")/pve-select.sh"
source "$(dirname -- "${BASH_SOURCE[0]}")/../model-select.sh"
usage() {
    cat <<'USAGE'
Usage: bash provision-lxc.sh [--dry-run]

The installer asks for the CT ID (default: the cluster's next free ID, which
unattended runs take), IP/CIDR (or dhcp) and a gateway for static IPs. Preset
CT_ID to choose another ID, and IP_CIDR and GATEWAY for unattended runs.

Creates an unprivileged Proxmox VE 9 LXC, passes the AMD cards through (both
FirePro cards of a 2013 Mac Pro; or none, for the CPU), clones
https://github.com/devwithzachary/TrashCanAI.git inside the CT, builds the
pinned llama.cpp there (Vulkan, for the CPU's instruction set), downloads the
pinned GGUF files of the selected presets and starts llama-server's
OpenAI-compatible model router as a systemd service. A random API key is
generated inside the CT. --dry-run validates settings and prints the PVE
command plan.

Required: TEMPLATE (a downloaded Debian 13 amd64 template; the CPU backend also
runs on Debian 12 and Ubuntu 24.04), STORAGE (rootdir storage), IP_CIDR
(a.b.c.d/nn or dhcp). GATEWAY is required for a static address.

GPU: the host must drive the cards with amdgpu. For the FirePro D300, D500 and
D700 that takes amdgpu.si_support=1 radeon.si_support=0 on the host's kernel
command line and a reboot. When they are missing, this script asks, adds them
for the host's boot loader (GRUB or systemd-boot; the old file is kept) and
offers the reboot; run it again afterwards to create the CT (exit status 2).
TRASHCANAI_HOST_FIX=yes adds them without asking (it never reboots without a
yes on the terminal), no leaves the host alone. TRASHCANAI_BACKEND=auto picks vulkan when GPU_DEVICES is set
or the host has an AMD render node, else cpu.

Optional: CT_HOSTNAME=trashcanai-target, BRIDGE=vmbr0, CORES=12,
          MEMORY_MB=<MiB> (default: what the largest selected preset needs, within
          this host's available RAM), SWAP_MB=0, ROOTFS_GB=64, ONBOOT=1, NAMESERVER, VLAN_TAG,
          SSH_PUBLIC_KEY=<readable file>, TRASHCANAI_BACKEND=auto|vulkan|cpu,
          GPU_DEVICES='/dev/dri/renderD128 /dev/dri/renderD129' (one or two
          render nodes; default: a Mac Pro's own cards, else the host's AMD
          cards when there are at most two),
          GPU_GID=44 (the CT group given the GPU nodes; 44 is "video"),
          TRASHCANAI_REF=<branch or tag>, TRASHCANAI_COMMIT=<full SHA-1 pin>
          (default: tested commit in upstream-commit.txt),
          TRASHCANAI_LLAMA_COMMIT=<full SHA-1> (default: llama-commit.txt),
          TRASHCANAI_MODELS=auto or a comma-separated list of presets (the first
          is loaded at start; one is in memory at a time), TRASHCANAI_PORT=8080,
          TRASHCANAI_CONTEXT=auto, TRASHCANAI_THREADS=auto, TRASHCANAI_VERIFY=true,
          TRASHCANAI_BUILD_JOBS=auto, TRASHCANAI_READY_TIMEOUT=1800,
          ROUTER_CT_ID=<CT> (default: the CT tagged osr-router on any node; none
          leaves the router alone).

At the end set-router-timeout.sh measures how fast the CT reads a prompt and
raises the router's read_timeout_seconds, when it is lower than a prompt filling
the context needs. That restarts the router.

The new CT is retained if a later step fails so the install can be inspected
and resumed (rerunning install-target.sh in the CT resumes the download). No
other CT or host network setting is changed, and of the host only the kernel
options above.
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

# amd_cards: the host's AMD display devices as "node driver vendor-of-board
# VRAM-MiB PCI-address device-ID" lines; node is - for a card without a render node.
amd_cards() {
    local dev node driver board vram
    for dev in "${PCI_SYSFS:-/sys/bus/pci/devices}"/*; do
        [[ $(cat -- "$dev/vendor" 2>/dev/null) == 0x1002 && $(cat -- "$dev/class" 2>/dev/null) == 0x03* ]] || continue
        node=-
        for node in "$dev"/drm/renderD*; do [[ -e $node ]] && node=/dev/dri/${node##*/} || node=-; break; done
        driver=-
        [[ ! -e $dev/driver ]] || driver=$(basename -- "$(readlink -f -- "$dev/driver")")
        board=$(cat -- "$dev/subsystem_vendor" 2>/dev/null || echo -)
        vram=$(cat -- "$dev/mem_info_vram_total" 2>/dev/null || true)
        [[ $vram =~ ^[0-9]+$ ]] && vram=$(( vram / 1048576 )) || vram=0
        printf '%s %s %s %s %s %s\n' "$node" "$driver" "$board" "$vram" "${dev##*/}" "$(cat -- "$dev/device" 2>/dev/null || echo -)"
    done
}
# --- The host's GPU driver ------------------------------------------------------
# Host driver helpers (sourced by test-provision.sh)
# GCN 1.0 cards (FirePro D300, D500, D700) go to the old radeon driver, which has
# no Vulkan, until the kernel command line says otherwise. The paths below are
# overridable for tests only.
SI_OPTIONS='amdgpu.si_support=1 radeon.si_support=0'
GRUB_DEFAULTS=${GRUB_DEFAULTS:-/etc/default/grub}
GRUB_CFG=${GRUB_CFG:-/boot/grub/grub.cfg}
KERNEL_CMDLINE=${KERNEL_CMDLINE:-/etc/kernel/cmdline}
PROC_CMDLINE=${PROC_CMDLINE:-/proc/cmdline}
MODPROBE_DIR=${MODPROBE_DIR:-/etc/modprobe.d}
manual_fix="Add \"$SI_OPTIONS\" to the host's kernel command line yourself (GRUB: GRUB_CMDLINE_LINUX_DEFAULT in $GRUB_DEFAULTS, then update-grub; systemd-boot: $KERNEL_CMDLINE, then proxmox-boot-tool refresh) and reboot the host. Or choose TRASHCANAI_BACKEND=cpu"

# si_card ID: a PCI device ID of a GCN 1.0 (Southern Islands) card, the only
# generation these options are for.
si_card() { [[ ${1,,} =~ ^0x(660|661|662|663|666|678|679|680|681|682|683)[0-9a-f]$ ]]; }
# has_si_options TEXT: both options are in it, as whole words.
has_si_options() {
    local option
    for option in $SI_OPTIONS; do [[ " ${1//[$'\t\n\"\'']/ } " == *" $option "* ]] || return 1; done
}
# with_si_options LINE: a kernel command line with both options at its end, and
# any other setting of them removed.
with_si_options() {
    local line
    line=$(sed -E 's/(^|[[:space:]]+)(amdgpu|radeon)\.si_support=[^[:space:]]*//g; s/^[[:space:]]+//; s/[[:space:]]+$//' <<< "$1")
    printf '%s\n' "${line:+$line }$SI_OPTIONS"
}
# boot_loaders: how this host boots: systemd-boot, grub or both, one a line.
# proxmox-boot-tool lists each boot partition it manages as "configured with:
# uefi" (systemd-boot) or "grub"; a host it does not manage boots with GRUB.
boot_loaders() {
    local status='' configured
    if command -v proxmox-boot-tool >/dev/null; then status=$(proxmox-boot-tool status 2>&1 || true); fi
    configured=$(grep 'is configured with:' <<< "$status" | sed 's/.*is configured with://' || true)
    if [[ -n $configured ]]; then
        if grep -qw uefi <<< "$configured"; then echo systemd-boot; fi
        if grep -qw grub <<< "$configured"; then echo grub; fi
    elif [[ -f $GRUB_DEFAULTS ]] && command -v update-grub >/dev/null; then echo grub
    fi
}
# grub_line: the one GRUB_CMDLINE_LINUX_DEFAULT="..." line of GRUB_DEFAULTS;
# fails when there is none, more than one, or it is not a plain quoted value.
grub_line() {
    local lines
    lines=$(grep -E '^[[:space:]]*(export[[:space:]]+)?GRUB_CMDLINE_LINUX_DEFAULT\+?=' "$GRUB_DEFAULTS") || return 1
    [[ $lines =~ ^GRUB_CMDLINE_LINUX_DEFAULT=(\"[^\"\$\`\\]*\"|\'[^\']*\')[[:space:]]*$ && $lines != *$'\n'* ]] || return 1
    printf '%s\n' "$lines"
}
# edited FILE LOADER: FILE with the options added.
edited() {
    local line value quote
    if [[ $2 == systemd-boot ]]; then
        [[ $(grep -c '[^[:space:]]' "$1") == 1 ]] || return 1
        with_si_options "$(grep '[^[:space:]]' "$1")"
    else
        line=$(grub_line) || return 1
        value=${line#*=}; quote=${value:0:1}
        value=${value#?}; value=${value%"$quote"*}
        line="GRUB_CMDLINE_LINUX_DEFAULT=$quote$(with_si_options "$value")$quote"
        # The new line comes from the environment: awk -v would read escapes in it.
        NEW_LINE=$line awk '/^GRUB_CMDLINE_LINUX_DEFAULT=/ { print ENVIRON["NEW_LINE"]; next } { print }' "$1"
    fi
}
# update_boot_loader LOADER: write its boot entries from the edited file.
update_boot_loader() {
    if [[ $1 == grub ]]; then
        run update-grub || return 1
        # Where proxmox-boot-tool manages the GRUB partitions, copy it there too.
        [[ ! -e ${BOOT_UUIDS:-/etc/kernel/proxmox-boot-uuids} ]] || run proxmox-boot-tool refresh || return 1
        # A file in /etc/default/grub.d can override the setting.
        (( dry_run )) || has_si_options "$(grep -m1 -E '^[[:space:]]*linux[[:space:]]' "$GRUB_CFG" 2>/dev/null)" ||
            { printf '%s does not have the options after update-grub; does a file in /etc/default/grub.d set GRUB_CMDLINE_LINUX_DEFAULT?\n' "$GRUB_CFG" >&2; return 1; }
    else
        run proxmox-boot-tool refresh
    fi
}
# set_si_options LOADER: back up the loader's file, add the options and update
# the loader; puts the file back when that fails.
set_si_options() {
    local loader=$1 file=$GRUB_DEFAULTS text backup
    [[ $loader != systemd-boot ]] || file=$KERNEL_CMDLINE
    text=$(edited "$file" "$loader") ||
        { printf '%s is not in the form this script can edit safely.\n' "$file" >&2; return 1; }
    printf 'New kernel options in %s:\n' "$file"
    { diff "$file" - <<< "$text" || true; } | sed -n 's/^</  -/p; s/^>/  +/p'
    if (( dry_run )); then update_boot_loader "$loader"; return; fi
    backup=$file.osr-$(date +%Y%m%d-%H%M%S)
    cp -p -- "$file" "$backup" && cp -p -- "$file" "$file.osr-new" && printf '%s\n' "$text" > "$file.osr-new" &&
        mv -f -- "$file.osr-new" "$file" || { printf 'Cannot write %s.\n' "$file" >&2; return 1; }
    printf 'The previous file is kept as %s.\n' "$backup"
    update_boot_loader "$loader" && return 0
    printf 'Updating the boot loader failed; putting %s back.\n' "$file" >&2
    cp -p -- "$backup" "$file"
    if [[ $loader == grub ]]; then update-grub || true; else proxmox-boot-tool refresh || true; fi
    return 1
}
# offer_reboot: ask before restarting the host, which stops every guest on it.
# Unattended runs never reboot, nor do runs under the OSR installer, which goes on
# with its other CTs. The CT is made by the next run: exit status 2.
offer_reboot() {
    local guests answer=''
    guests=$( { pct list 2>/dev/null; qm list 2>/dev/null; } | grep -cw running || true)
    printf '\nThe host must reboot before the cards can use amdgpu.\n' >&2
    if [[ ${PVE_ACCEPT_DEFAULTS:-false} == true ]]; then
        printf 'Let the OSR installer finish first, then reboot the host and install this target again. No TrashCanAI CT was created.\n' >&2
        exit 2
    fi
    if pve_interactive; then
        printf 'Reboot this host now? Its %s running guests (CTs and VMs) are shut down. [y/N]: ' "$guests" >&2
        IFS= read -r answer || answer=''
    fi
    if [[ ${answer,,} =~ ^(y|yes)$ ]]; then
        printf 'Rebooting. Run this script again afterwards to create the CT.\n' >&2
        run systemctl reboot || die 'The reboot did not start; reboot the host yourself, then run this again.'
    else
        printf 'Reboot the host when it suits you, then run this script again to create the CT. Nothing was created.\n' >&2
    fi
    exit 2
}
# fix_host_driver CARDS: the cards (amd_cards lines) that amdgpu does not drive.
# Sets the kernel options with consent and offers the reboot; never returns.
fix_host_driver() {
    local node driver board vram address id loader listed='' blocked answer=''
    local -a loaders=()
    while read -r node driver board vram address id; do
        listed+="${listed:+, }$address (driver: $driver)"
        si_card "$id" && [[ $driver == radeon || $driver == - ]] || blocked=1
    done <<< "$1"
    printf 'The host does not drive these AMD cards with amdgpu: %s.\n' "$listed" >&2
    [[ -z ${blocked:-} ]] ||
        die "The kernel options are only for FirePro D300/D500/D700 and other GCN 1.0 cards on the radeon driver or on none. Release a card held by another driver (vfio-pci reserves it for a VM), or choose TRASHCANAI_BACKEND=cpu. Nothing was created."
    if blocked=$(grep -lsE '^[[:space:]]*(blacklist[[:space:]]+amdgpu|install[[:space:]]+amdgpu[[:space:]]+/bin/(false|true))([[:space:]]|$)' "$MODPROBE_DIR"/*.conf); then
        die "amdgpu is blacklisted in ${blocked//$'\n'/, } (often for VM passthrough). Remove that line, run update-initramfs -u -k all, reboot and run this again. Nothing was created."
    fi
    if has_si_options "$(cat -- "$PROC_CMDLINE" 2>/dev/null)"; then
        die "This boot already has $SI_OPTIONS, but amdgpu did not take the cards. See why with: journalctl -k -b | grep -iE 'amdgpu|radeon'. Nothing was created."
    fi
    mapfile -t loaders < <(boot_loaders)
    (( ${#loaders[@]} > 0 )) || die "Cannot tell how this host boots (proxmox-boot-tool status). $manual_fix. Nothing was created."
    printf 'The host boots with %s.\n' "$(printf '%s\n' "${loaders[@]}" | paste -sd, - | sed 's/,/ and /')" >&2
    if (( ! dry_run )); then
        if [[ $TRASHCANAI_HOST_FIX == ask ]] && pve_interactive; then
            printf 'Add %s to its kernel options? [Y/n]: ' "$SI_OPTIONS" >&2
            IFS= read -r answer || answer=no
            [[ ${answer,,} =~ ^(|y|yes)$ ]] && TRASHCANAI_HOST_FIX=yes || TRASHCANAI_HOST_FIX=no
        fi
        [[ $TRASHCANAI_HOST_FIX == yes ]] || die "$manual_fix. An unattended run does this with TRASHCANAI_HOST_FIX=yes. Nothing was changed or created."
        (( ${EUID_OVERRIDE:-$EUID} == 0 )) || die 'Run as root on the PVE host.'
    fi
    for loader in "${loaders[@]}"; do
        set_si_options "$loader" || die "The kernel options were not set for $loader. $manual_fix. Nothing was created."
    done
    if (( dry_run )); then
        printf 'A real run asks first, then needs a reboot of the host before it can create the CT. Nothing was changed or created.\n' >&2
        exit 2
    fi
    offer_reboot
}
# End host driver helpers.

# --- The CT's RAM ------------------------------------------------------------
# Presets that keep their model in RAM on every backend (all of them do on the
# CPU backend). The same list is in install-target.sh.
ram_presets=' trash-deep trash-heavy trash-moe-qwen trash-moe-gemma '
# host_ram: this host's total and available RAM in MiB, or nothing when they
# cannot be read. HOST_MEMINFO overrides /proc/meminfo (tests).
host_ram() {
    awk '$1 == "MemTotal:" { t = $2 } $1 == "MemAvailable:" { a = $2 }
         END { if (t && a) printf "%d %d\n", t / 1024, a / 1024 }' "${HOST_MEMINFO:-/proc/meminfo}" 2>/dev/null || true
}
# ram_budget TOTAL AVAILABLE: what a new CT may take. A tenth of the host's RAM,
# at least 2 GiB, stays free for the host.
ram_budget() {
    local reserve=$(( $1 / 10 ))
    (( reserve >= 2048 )) || reserve=2048
    echo $(( $2 > reserve ? $2 - reserve : 0 ))
}
# preset_ram LIST: "least best" MiB of CT RAM for the most demanding preset of
# LIST (one is loaded at a time). A model on the CPU has to fit in RAM whole:
# least is install-target.sh's own check, best adds room for the build, the
# server and the context (256 KiB a token, the most a preset takes: trash-heavy).
# A model on the cards only passes through the page cache.
preset_ram() {
    local preset size want_least want_best least=4096 best=8192 context=$TRASHCANAI_CONTEXT
    [[ $context != auto ]] || context=8192
    for preset in ${1//,/ }; do
        size=$(awk -v p="$preset" '$1 == p { s += $3 } END { print int(s / 1048576) }' "$source_dir/trashcanai-weights.txt")
        (( size > 0 )) || die "trashcanai-weights.txt has no files for $preset."
        want_least=4096
        want_best=$(( size + 4096 ))
        if [[ $TRASHCANAI_BACKEND == cpu || $ram_presets == *" $preset "* ]]; then
            want_least=$(( size + 2048 ))
            want_best=$(( size + 4096 + context / 4 ))
        fi
        (( want_least <= least )) || least=$want_least
        (( want_best <= best )) || best=$want_best
    done
    echo "$least $(( (best + 1023) / 1024 * 1024 ))"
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
CT_HOSTNAME=${CT_HOSTNAME:-trashcanai-target}
BRIDGE=${BRIDGE:-vmbr0}
CORES=${CORES:-12}
MEMORY_MB=${MEMORY_MB:-}
SWAP_MB=${SWAP_MB:-0}
ROOTFS_GB=${ROOTFS_GB:-64}
ONBOOT=${ONBOOT:-1}
NAMESERVER=${NAMESERVER:-}
VLAN_TAG=${VLAN_TAG:-}
SSH_PUBLIC_KEY=${SSH_PUBLIC_KEY:-}
GPU_DEVICES=${GPU_DEVICES:-}
# The service runs as an unprivileged account that joins this group, so the
# nodes must not be root's group inside the CT.
GPU_GID=${GPU_GID:-44}
source_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ROUTER_CT_ID=${ROUTER_CT_ID:-}
[[ -z $ROUTER_CT_ID || $ROUTER_CT_ID == none || $ROUTER_CT_ID =~ ^[1-9][0-9]{2,8}$ ]] ||
    die 'ROUTER_CT_ID must be the router CT ID, or none.'
deploy_files=(install-target.sh trashcanai.service trashcanai-weights.txt upstream-commit.txt llama-commit.txt)
for file in "${deploy_files[@]}"; do
    [[ -r $source_dir/$file ]] || die "Missing deployment file: $source_dir/$file"
done
default_commit=$(< "$source_dir/upstream-commit.txt")
[[ $default_commit =~ ^[0-9a-f]{40}$ ]] || die 'Invalid upstream-commit.txt.'
if [[ -z ${TRASHCANAI_REF:-} && -z ${TRASHCANAI_COMMIT:-} ]]; then TRASHCANAI_COMMIT=$default_commit; fi
TRASHCANAI_REF=${TRASHCANAI_REF:-main}
TRASHCANAI_COMMIT=${TRASHCANAI_COMMIT:-}
TRASHCANAI_LLAMA_COMMIT=${TRASHCANAI_LLAMA_COMMIT:-$(< "$source_dir/llama-commit.txt")}
TRASHCANAI_BACKEND=${TRASHCANAI_BACKEND:-auto}
TRASHCANAI_HOST_FIX=${TRASHCANAI_HOST_FIX:-ask}
TRASHCANAI_MODELS=${TRASHCANAI_MODELS:-}
TRASHCANAI_PORT=${TRASHCANAI_PORT:-8080}
TRASHCANAI_CONTEXT=${TRASHCANAI_CONTEXT:-auto}
TRASHCANAI_THREADS=${TRASHCANAI_THREADS:-auto}
TRASHCANAI_VERIFY=${TRASHCANAI_VERIFY:-true}
TRASHCANAI_BUILD_JOBS=${TRASHCANAI_BUILD_JOBS:-auto}
TRASHCANAI_READY_TIMEOUT=${TRASHCANAI_READY_TIMEOUT:-1800}

# The backend and the cards: from GPU_DEVICES when given, else from the host.
[[ $TRASHCANAI_BACKEND =~ ^(auto|vulkan|cpu)$ ]] || die 'TRASHCANAI_BACKEND must be auto, vulkan or cpu.'
[[ $TRASHCANAI_HOST_FIX =~ ^(ask|yes|no)$ ]] || die 'TRASHCANAI_HOST_FIX must be ask, yes or no.'
[[ $TRASHCANAI_BACKEND != cpu || -z $GPU_DEVICES ]] || die 'GPU_DEVICES is for TRASHCANAI_BACKEND=vulkan; the CPU backend gets no GPU.'
gpu_note=''
if [[ -n $GPU_DEVICES ]]; then
    # Chosen cards need the driver too.
    unbound=$(amd_cards | awk -v chosen=" $GPU_DEVICES " '$2 != "amdgpu" && index(chosen, " " $1 " ")')
    [[ -z $unbound ]] || fix_host_driver "$unbound"
elif [[ $TRASHCANAI_BACKEND != cpu ]]; then
    cards=$(amd_cards)
    # A Mac Pro's FirePro cards carry Apple's board vendor ID; take those only.
    apple=$(awk '$3 == "0x106b"' <<< "$cards")
    [[ -z $apple ]] || cards=$apple
    # A card on radeon has a render node too, but no Vulkan driver.
    unbound=$(awk 'NF && $2 != "amdgpu"' <<< "$cards")
    if [[ -n $unbound && ( -n $apple || $TRASHCANAI_BACKEND == vulkan ) ]]; then
        fix_host_driver "$unbound"
    fi
    mapfile -t nodes < <(awk '$2 == "amdgpu" && $1 != "-" { print $1 }' <<< "$cards")
    (( ${#nodes[@]} <= 2 )) || die "This host has ${#nodes[@]} AMD cards (${nodes[*]}); choose one or two with GPU_DEVICES."
    if (( ${#nodes[@]} > 0 )); then
        GPU_DEVICES=${nodes[*]}
        gpu_note="$(awk '$2 == "amdgpu" && $1 != "-" { m += $4 } END { print m + 0 }' <<< "$cards") MiB together, on amdgpu"
    elif [[ $TRASHCANAI_BACKEND == vulkan ]]; then
        if (( dry_run )); then
            printf 'Note: this host has no AMD render node; a real run stops here. The plan assumes /dev/dri/renderD128 and renderD129.\n' >&2
            GPU_DEVICES='/dev/dri/renderD128 /dev/dri/renderD129'
        else
            die 'This host has no AMD card with a render node; use TRASHCANAI_BACKEND=cpu.'
        fi
    fi
fi
if [[ $TRASHCANAI_BACKEND == auto ]]; then
    if [[ -n $GPU_DEVICES ]]; then TRASHCANAI_BACKEND=vulkan
    else
        printf 'Note: this host has no AMD render node; TrashCanAI runs on the CPU (TRASHCANAI_BACKEND=cpu).\n' >&2
        TRASHCANAI_BACKEND=cpu
    fi
fi
devices=()
if [[ $TRASHCANAI_BACKEND == vulkan ]]; then
    read -r -a devices <<< "$GPU_DEVICES"
    (( ${#devices[@]} >= 1 && ${#devices[@]} <= 2 )) || die 'GPU_DEVICES must list one or two render nodes (the presets split a model over at most two cards).'
    for device in "${devices[@]}"; do
        [[ $device =~ ^/dev/dri/renderD[0-9]{3}$ ]] || die "Invalid GPU render node: $device (expected /dev/dri/renderDNNN)."
        if (( ! dry_run )); then [[ -c $device ]] || die "GPU device is missing on the PVE host: $device"; fi
    done
    (( ${#devices[@]} == 1 )) || [[ ${devices[0]} != "${devices[1]}" ]] || die "Duplicate GPU device path: ${devices[0]}"
fi

if [[ $TRASHCANAI_BACKEND == vulkan ]]; then
    template_re='^[A-Za-z0-9][A-Za-z0-9._-]*:vztmpl/debian-13-[A-Za-z0-9._-]+_amd64\.tar\.(zst|xz|gz)$'
    template_names='Debian 13 (its Mesa and shader compiler; TRASHCANAI_BACKEND=vulkan)'
else
    template_re='^[A-Za-z0-9][A-Za-z0-9._-]*:vztmpl/(ubuntu-24\.04|debian-(12|13))-[A-Za-z0-9._-]+_amd64\.tar\.(zst|xz|gz)$'
    template_names='Debian 12/13 or Ubuntu 24.04'
fi

# --- Questions: the container, one section ----------------------------------
valid_template_volume() { [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9._-]*:vztmpl/[A-Za-z0-9._-]+$ ]]; }
valid_storage_id() { [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; }
pve_ask_new_ct TrashCanAI
[[ $CT_ID =~ ^[1-9][0-9]{2,8}$ ]] || die 'CT_ID must be an unused numeric ID of 100 or more.'
if pve_interactive && (( ! dry_run )); then _pve_heading; fi
pve_select_template TEMPLATE "$template_re"
positive_int ROOTFS_GB "$ROOTFS_GB"
pve_select_storage STORAGE rootdir "$ROOTFS_GB"
pve_suggest TEMPLATE 'Template (storage:vztmpl/...)' '' valid_template_volume 'Use a downloaded LXC template volume (storage:vztmpl/...).'
pve_suggest STORAGE 'Root disk storage' '' valid_storage_id
pve_ask_network TrashCanAI dhcp
preset_ids=' trash-qwen35-9b trash-qwen35-code trash-qwen35-fast trash-maple trash-gemma4-e2b trash-gemma4-e4b trash-moe-qwen trash-moe-gemma trash-fast trash-social trash-code trash-deep trash-heavy trash-vision '
# valid_models LIST: auto, or known presets separated by commas, none twice.
valid_models() {
    local preset seen=' '
    [[ $1 == auto ]] && return 0
    [[ $1 =~ ^[a-z0-9-]+(,[a-z0-9-]+)*$ ]] || return 1
    for preset in ${1//,/ }; do
        [[ $preset_ids == *" $preset "* && $seen != *" $preset "* ]] || return 1
        seen+="$preset "
    done
}
target_model_select TRASHCANAI_MODELS TrashCanAI auto valid_models "$(printf '%s\n' \
    'auto|the Qwen3.5 preset that fits the cards (on the CPU, one that fits the host'\''s RAM)' \
    'trash-qwen35-9b|Qwen3.5 9B, 5.7 GB; both D500 cards' \
    'trash-qwen35-code|Qwen3.5 4B, 2.7 GB' \
    'trash-qwen35-fast|Qwen3.5 2B, 1.3 GB' \
    'trash-maple|Maple preview, ternary 20B, 5.0 GB' \
    'trash-gemma4-e2b|Gemma 4 E2B, 3.1 GB' \
    'trash-gemma4-e4b|Gemma 4 E4B, 5.0 GB' \
    'trash-moe-qwen|Qwen3.6 35B-A3B, 22 GB, on the CPU; needs 24 GB of CT RAM' \
    'trash-moe-gemma|Gemma 4 26B-A4B, 17 GB, on the CPU; needs 19 GB of CT RAM' \
    'trash-fast|Qwen2.5-Coder 1.5B, 1.9 GB' \
    'trash-social|Qwen2.5 3B, 2.1 GB' \
    'trash-code|Qwen2.5-Coder 7B, 4.7 GB' \
    'trash-deep|Qwen2.5-Coder 14B, 9.0 GB, half on the CPU' \
    'trash-heavy|Qwen2.5-Coder 32B, 20 GB, on the CPU; needs 21 GB of CT RAM' \
    'trash-vision|moondream2 image descriptions, 3.7 GB')" preset || die 'Model selection cancelled.'
[[ $TEMPLATE =~ $template_re ]] || die "TEMPLATE must be a downloaded $template_names amd64 LXC template."
[[ $STORAGE =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die 'STORAGE must be a Proxmox rootdir storage ID.'
valid_ip_cidr "$IP_CIDR" || die 'IP_CIDR must be dhcp or a valid IPv4 address/CIDR.'
if [[ $IP_CIDR != dhcp ]]; then ipv4 "$GATEWAY" || die 'GATEWAY must be a valid IPv4 address for a static IP.'; fi
[[ $CT_HOSTNAME =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]] || die 'CT_HOSTNAME must be a DNS label.'
[[ $BRIDGE =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die 'Invalid BRIDGE.'
for name in CORES ROOTFS_GB; do positive_int "$name" "${!name}"; done
# The build tree (~3 GB while it builds), the packages, the rollback snapshot,
# the smallest preset and the OS; install-target.sh checks the models' own need.
(( ROOTFS_GB >= 16 )) || die 'ROOTFS_GB must be at least 16 for the build and a small preset.'
[[ $SWAP_MB =~ ^(0|[1-9][0-9]{0,8})$ ]] || die 'SWAP_MB must be a nonnegative integer.'
[[ $ONBOOT =~ ^[01]$ ]] || die 'ONBOOT must be 0 or 1.'
[[ -z $NAMESERVER ]] || ipv4 "$NAMESERVER" || die 'NAMESERVER must be one IPv4 address.'
if [[ -n $VLAN_TAG ]]; then positive_int VLAN_TAG "$VLAN_TAG"; (( VLAN_TAG <= 4094 )) || die 'VLAN_TAG must be 1..4094.'; fi
[[ -z $SSH_PUBLIC_KEY || -r $SSH_PUBLIC_KEY ]] || die 'SSH_PUBLIC_KEY must be a readable file.'
[[ $GPU_GID =~ ^[1-9][0-9]{0,4}$ ]] && (( GPU_GID <= 65535 )) || die 'GPU_GID must be a non-root group ID (1..65535).'
[[ $TRASHCANAI_REF =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ && $TRASHCANAI_REF != HEAD && $TRASHCANAI_REF != *..* ]] || die 'TRASHCANAI_REF must be a branch or a tag name.'
[[ -z $TRASHCANAI_COMMIT || $TRASHCANAI_COMMIT =~ ^[0-9a-fA-F]{40}$ ]] || die 'TRASHCANAI_COMMIT must be a full 40-digit SHA-1.'
[[ $TRASHCANAI_LLAMA_COMMIT =~ ^[0-9a-fA-F]{40}$ ]] || die 'TRASHCANAI_LLAMA_COMMIT must be a full 40-digit SHA-1.'
valid_models "$TRASHCANAI_MODELS" || die "TRASHCANAI_MODELS must be auto or a comma-separated list, without repeats, of:$preset_ids"
[[ $TRASHCANAI_PORT =~ ^[1-9][0-9]{0,4}$ ]] && (( TRASHCANAI_PORT <= 65535 )) || die 'TRASHCANAI_PORT must be 1..65535.'
[[ $TRASHCANAI_CONTEXT == auto || ( $TRASHCANAI_CONTEXT =~ ^[1-9][0-9]{3,5}$ && $TRASHCANAI_CONTEXT -ge 1024 && $TRASHCANAI_CONTEXT -le 262144 ) ]] ||
    die 'TRASHCANAI_CONTEXT must be auto or 1024..262144 tokens.'
[[ $TRASHCANAI_THREADS == auto || ( $TRASHCANAI_THREADS =~ ^[1-9][0-9]{0,2}$ && $TRASHCANAI_THREADS -le 512 ) ]] ||
    die 'TRASHCANAI_THREADS must be auto or 1..512.'
[[ $TRASHCANAI_VERIFY =~ ^(true|false)$ ]] || die 'TRASHCANAI_VERIFY must be true or false.'
[[ $TRASHCANAI_BUILD_JOBS == auto || $TRASHCANAI_BUILD_JOBS =~ ^[1-9][0-9]{0,2}$ ]] || die 'TRASHCANAI_BUILD_JOBS must be auto or 1..999.'
[[ $TRASHCANAI_READY_TIMEOUT =~ ^[1-9][0-9]{0,5}$ ]] || die 'TRASHCANAI_READY_TIMEOUT must be a positive number of seconds.'

# The CT's RAM: MEMORY_MB when given, else for the presets and this host.
host_total='' host_available='' budget='' memory_note=''
read -r host_total host_available <<< "$(host_ram)" || true
if [[ -n $host_available ]]; then
    budget=$(ram_budget "$host_total" "$host_available")
    memory_note="; the host has $host_available of $host_total MiB available"
fi
if [[ -n $MEMORY_MB ]]; then
    positive_int MEMORY_MB "$MEMORY_MB"
    # llama.cpp's build wants about 1.5 GB per job, and the smallest preset 3 GB.
    (( MEMORY_MB >= 4096 )) || die 'MEMORY_MB must be at least 4096 for TrashCanAI.'
    # With auto, install-target.sh picks a preset that fits MEMORY_MB.
    if [[ $TRASHCANAI_MODELS != auto ]]; then
        read -r ram_least _ <<< "$(preset_ram "$TRASHCANAI_MODELS")"
        (( MEMORY_MB >= ram_least )) || die "MEMORY_MB=$MEMORY_MB is too little for $TRASHCANAI_MODELS, which needs $ram_least MiB. Nothing was created."
    fi
    [[ -z $budget ]] || (( MEMORY_MB <= budget )) ||
        printf 'Warning: MEMORY_MB=%s is more than the %s MiB this host can spare now (%s of %s MiB available).\n' \
            "$MEMORY_MB" "$budget" "$host_available" "$host_total" >&2
else
    # auto on the cards: the largest preset install-target.sh may pick for them.
    # On the CPU the host's RAM decides, with the presets of its auto_models.
    ram_models=$TRASHCANAI_MODELS
    if [[ $ram_models == auto && $TRASHCANAI_BACKEND == vulkan ]]; then
        ram_models=trash-qwen35-9b
    elif [[ $ram_models == auto ]]; then
        for ram_models in trash-moe-qwen trash-qwen35-code trash-qwen35-fast; do
            read -r _ ram_best <<< "$(preset_ram "$ram_models")"
            # Unknown host RAM: the small preset.
            if [[ -n $budget ]] && (( ram_best <= budget )); then break; fi
        done
        TRASHCANAI_MODELS=$ram_models
    fi
    read -r ram_least MEMORY_MB <<< "$(preset_ram "$ram_models")"
    if [[ -z $budget ]]; then
        printf "Note: cannot read this host's RAM; the CT gets the %s MiB that suit %s.\n" "$MEMORY_MB" "$ram_models" >&2
    elif (( budget < ram_least )); then
        shortage="$ram_models needs a CT with $ram_least MiB of RAM, and this host can spare $budget MiB ($host_available of $host_total MiB available, less a reserve for the host)"
        (( dry_run )) || die "$shortage. Stop something, choose a smaller preset with TRASHCANAI_MODELS, or set MEMORY_MB. Nothing was created."
        printf 'Note: %s; a real run stops here.\n' "$shortage" >&2
    elif (( budget < MEMORY_MB )); then
        printf 'Note: %s would like %s MiB of RAM; the CT gets the %s MiB this host can spare.\n' "$ram_models" "$MEMORY_MB" "$budget" >&2
        MEMORY_MB=$budget
    fi
fi

if (( ! dry_run )); then
    [[ $EUID -eq 0 ]] || die 'Run as root on the PVE host.'
    for command_name in pveversion pct pvesh pvesm; do
        command -v "$command_name" >/dev/null || die "Missing PVE command: $command_name"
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
fi

ostype=debian
[[ $TEMPLATE == *:vztmpl/ubuntu-* ]] && ostype=ubuntu
net="name=eth0,bridge=$BRIDGE,ip=$IP_CIDR,firewall=1"
[[ -z $GATEWAY || $IP_CIDR == dhcp ]] || net+=",gw=$GATEWAY"
[[ -z $VLAN_TAG ]] || net+=",tag=$VLAN_TAG"
create=(pct create "$CT_ID" "$TEMPLATE" --hostname "$CT_HOSTNAME" --ostype "$ostype"
    --unprivileged 1 --features nesting=1 --cores "$CORES" --memory "$MEMORY_MB" --swap "$SWAP_MB"
    --rootfs "$STORAGE:$ROOTFS_GB" --net0 "$net" --onboot "$ONBOOT" --tags 'ai;ai-model;osr-target;trashcanai'
    --description "TrashCanAI inference target (llama.cpp, $TRASHCANAI_BACKEND); OpenAI API on TCP $TRASHCANAI_PORT")
[[ -z $NAMESERVER ]] || create+=(--nameserver "$NAMESERVER")
[[ -z $SSH_PUBLIC_KEY ]] || create+=(--ssh-public-keys "$SSH_PUBLIC_KEY")
for i in "${!devices[@]}"; do create+=("--dev$i" "path=${devices[$i]},gid=$GPU_GID,mode=0660"); done

trap 'printf "Provisioning stopped at line %s. CT %s is kept for inspection.\n" "$LINENO" "$CT_ID" >&2' ERR
pve_summary "TrashCanAI: create"
pve_row 'TrashCanAI CT' "$CT_ID ($CT_HOSTNAME), $CORES cores, ${ROOTFS_GB} GiB on $STORAGE"
pve_row 'RAM' "${MEMORY_MB} MiB$memory_note"
pve_row 'Template' "$TEMPLATE"
pve_row 'Network' "$IP_CIDR${GATEWAY:+ via $GATEWAY} on $BRIDGE${VLAN_TAG:+ (VLAN $VLAN_TAG)}"
pve_row 'Engine' "llama.cpp, $TRASHCANAI_BACKEND${GPU_DEVICES:+ ($GPU_DEVICES${gpu_note:+; $gpu_note})}"
pve_row 'Presets' "$TRASHCANAI_MODELS (context $TRASHCANAI_CONTEXT, port $TRASHCANAI_PORT)"
pve_row 'Router read timeout' "$([[ $ROUTER_CT_ID == none ]] && echo 'left as it is' ||
    echo "raised to fit the measured speed, if too short (restarts the router${ROUTER_CT_ID:+ in CT $ROUTER_CT_ID})")"
pve_confirm "Create TrashCanAI CT $CT_ID?"
(umask 022; run "${create[@]}")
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
            online=1; break
        fi
        sleep 3
    done
    (( online )) || die "CT $CT_ID has no default route or DNS after 180 seconds; check network settings."
fi
run pct exec "$CT_ID" -- install -d -m 0700 /root/trashcanai-target-deploy
run pct push "$CT_ID" "$source_dir/install-target.sh" /root/trashcanai-target-deploy/install-target.sh --perms 0755
for file in trashcanai.service trashcanai-weights.txt upstream-commit.txt llama-commit.txt; do
    run pct push "$CT_ID" "$source_dir/$file" "/root/trashcanai-target-deploy/$file" --perms 0644
done
run pct exec "$CT_ID" -- env "TRASHCANAI_REF=$TRASHCANAI_REF" "TRASHCANAI_COMMIT=$TRASHCANAI_COMMIT" \
    "TRASHCANAI_LLAMA_COMMIT=$TRASHCANAI_LLAMA_COMMIT" "TRASHCANAI_BACKEND=$TRASHCANAI_BACKEND" \
    "TRASHCANAI_MODELS=$TRASHCANAI_MODELS" "TRASHCANAI_PORT=$TRASHCANAI_PORT" "TRASHCANAI_CONTEXT=$TRASHCANAI_CONTEXT" \
    "TRASHCANAI_THREADS=$TRASHCANAI_THREADS" "TRASHCANAI_VERIFY=$TRASHCANAI_VERIFY" \
    "TRASHCANAI_BUILD_JOBS=$TRASHCANAI_BUILD_JOBS" "TRASHCANAI_READY_TIMEOUT=$TRASHCANAI_READY_TIMEOUT" \
    bash /root/trashcanai-target-deploy/install-target.sh

# The CT works by now: a router that is missing or cannot be changed is no failure.
timeout_tool=$source_dir/set-router-timeout.sh
if [[ $ROUTER_CT_ID == none ]]; then
    :
elif (( dry_run )); then
    printf "+ measure CT %s's prompt speed and raise the router's read_timeout_seconds to fit (%s)\n" "$CT_ID" "$timeout_tool"
else
    printf "\nFitting the router's read timeout to this CT.\n"
    CT_ID=$CT_ID ROUTER_CT_ID=$ROUTER_CT_ID bash "$timeout_tool" ||
        printf 'Warning: the read timeout of the router was not changed (see above). Later: CT_ID=%s bash %s\n' "$CT_ID" "$timeout_tool" >&2
fi

printf '\nTrashCanAI target CT %s: API port %s (%s). Read its generated key with:\n' "$CT_ID" "$TRASHCANAI_PORT" "$TRASHCANAI_BACKEND"
printf '  pct exec %s -- cat /etc/trashcanai-target/api-key\n' "$CT_ID"
printf 'Then on the router, set the TrashCanAI key and add trashcanai://<CT address>:%s.\n' "$TRASHCANAI_PORT"
printf 'Service logs: pct exec %s -- journalctl -u trashcanai -f\n' "$CT_ID"
printf 'Upgrade later: push the current install-target.sh, trashcanai.service, trashcanai-weights.txt,\n'
printf '  upstream-commit.txt and llama-commit.txt to /root/trashcanai-target-deploy in the CT, then run it there with --upgrade.\n'
