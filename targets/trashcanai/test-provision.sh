#!/usr/bin/env bash
# Plans only: no Proxmox, GPU, download, or root privileges are required.
set -Eeuo pipefail
exec </dev/null
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
provision=$here/provision-lxc.sh
common=(CT_ID=284 TEMPLATE=local:vztmpl/debian-13-standard_13.1-2_amd64.tar.zst
        STORAGE=local-lvm IP_CIDR=192.0.2.84/24 GATEWAY=192.0.2.1)
passed=0
scratch=$(mktemp -d "${TMPDIR:-/tmp}/trashcanai-provision-test.XXXXXX")
trap 'rm -rf -- "$scratch"' EXIT

# card HOST SLOT NODE DRIVER BOARD-VENDOR VRAM-MIB [VENDOR [CLASS [ID]]]: one PCI
# device in HOST's fake sysfs (NODE or DRIVER - for none).
card() {
    local dev=$scratch/$1/$2
    mkdir -p "$dev" "$scratch/drivers/$4"
    printf '%s\n' "${7:-0x1002}" > "$dev/vendor"; printf '%s\n' "${8:-0x030000}" > "$dev/class"
    printf '%s\n' "$5" > "$dev/subsystem_vendor"; printf '%s\n' "${9:-0x6798}" > "$dev/device"
    [[ $4 == - ]] || ln -s "$scratch/drivers/$4" "$dev/driver"
    [[ $3 == - ]] || mkdir -p "$dev/drm/$3"
    [[ $4 != amdgpu ]] || printf '%s\n' "$(( $6 * 1048576 ))" > "$dev/mem_info_vram_total"
}
mkdir -p "$scratch/none"
card none 0000:01:00.0 renderD128 nvidia 0x1043 8192 0x10de
card none 0000:02:00.0 - snd_hda_intel 0x106b 0 0x1002 0x040300     # a Radeon's audio function
card macpro 0000:02:00.0 renderD128 amdgpu 0x106b 3072
card macpro 0000:06:00.0 renderD129 amdgpu 0x106b 3072
card macpro 0000:09:00.0 renderD130 amdgpu 0x1da2 16384              # an external card
card radeon 0000:02:00.0 renderD128 radeon 0x106b 3072
card radeon 0000:06:00.0 - - 0x106b 3072
card single 0000:03:00.0 renderD128 amdgpu 0x1da2 8192
for i in 1 2 3; do card many "0000:0$i:00.0" "renderD$((127 + i))" amdgpu 0x1da2 8192; done
card vfio 0000:02:00.0 - vfio-pci 0x106b 3072
card newer 0000:02:00.0 - - 0x106b 3072 0x1002 0x030000 0x67df        # Polaris
card old 0000:03:00.0 renderD128 radeon 0x1da2 2048
host=macpro
# meminfo NAME TOTAL AVAILABLE: a host with that much RAM, in MiB.
meminfo() { printf 'MemTotal: %s kB\nMemFree: 1024 kB\nMemAvailable: %s kB\n' "$(( $2 * 1024 ))" "$(( $3 * 1024 ))" > "$scratch/meminfo-$1"; }
meminfo 64g 64300 60000     # a 2013 Mac Pro with 64 GB
meminfo busy 64300 30000    # the same with other guests running
meminfo 32g 32000 29000
meminfo 12g 12000 10500
ram=64g

has() { [[ $output == *"$1"* ]] || { printf 'FAIL missing %s\n%s\n' "$1" "$output" >&2; exit 1; }; }
lacks() { [[ $output != *"$1"* ]] || { printf 'FAIL unexpected %s\n%s\n' "$1" "$output" >&2; exit 1; }; }
plan() {
    output=$(env -i "PATH=$PATH" "PCI_SYSFS=$scratch/$host" "HOST_MEMINFO=$scratch/meminfo-$ram" "${common[@]}" "$@" bash "$provision" --dry-run 2>&1) || {
        printf 'FAIL plan\n%s\n' "$output" >&2; exit 1;
    }
    passed=$((passed + 1))
}
reject() {
    local reason=$1; shift
    if output=$(env -i "PATH=$PATH" "PCI_SYSFS=$scratch/$host" "HOST_MEMINFO=$scratch/meminfo-$ram" "${common[@]}" "$@" bash "$provision" --dry-run 2>&1); then
        printf 'FAIL accepted invalid setting\n%s\n' "$output" >&2; exit 1
    fi
    has "$reason"
    lacks '+ pct create '
    passed=$((passed + 1))
}

# A Mac Pro: both of its own cards, not the external one.
plan
has '+ pct create 284 '
has '--hostname trashcanai-target'
has '--unprivileged 1'
has '--features nesting=1'
has '--tags ai\;ai-model\;osr-target\;trashcanai'
has '--cores 12 --memory 10240'
has '60000 of 64300 MiB available'
has '--rootfs local-lvm:64'
has 'ip=192.0.2.84/24\,firewall=1\,gw=192.0.2.1'
has '--dev0 path=/dev/dri/renderD128\,gid=44\,mode=0660'
has '--dev1 path=/dev/dri/renderD129\,gid=44\,mode=0660'
lacks '--dev2'
lacks renderD130
has '6144 MiB together'
has 'TRASHCANAI_BACKEND=vulkan'
has 'TRASHCANAI_MODELS=auto'
has "TRASHCANAI_COMMIT=$(< "$here/upstream-commit.txt")"
has "TRASHCANAI_LLAMA_COMMIT=$(< "$here/llama-commit.txt")"
has 'add trashcanai://<CT address>:8080'
has "+ measure CT 284's prompt speed and raise the router's read_timeout_seconds"
has 'Router read timeout        raised to fit'
plan ROUTER_CT_ID=none
lacks 'read_timeout_seconds'
has 'Router read timeout        left as it is'
plan ROUTER_CT_ID=280
has 'the router in CT 280'
reject 'ROUTER_CT_ID must be' ROUTER_CT_ID=router
plan
for file in install-target.sh trashcanai.service trashcanai-weights.txt upstream-commit.txt llama-commit.txt; do
    has "/root/trashcanai-target-deploy/$file"
done
plan TRASHCANAI_BACKEND=cpu TEMPLATE=local:vztmpl/debian-12-standard_12.7-1_amd64.tar.zst
lacks '--dev0'
has 'TRASHCANAI_BACKEND=cpu'
plan GPU_DEVICES=/dev/dri/renderD130 GPU_GID=993
has '--dev0 path=/dev/dri/renderD130\,gid=993\,mode=0660'
lacks '--dev1'
plan TRASHCANAI_MODELS=trash-qwen35-9b,trash-moe-qwen TRASHCANAI_CONTEXT=8192 TRASHCANAI_PORT=8090 VLAN_TAG=20 MEMORY_MB=49152
has 'TRASHCANAI_MODELS=trash-qwen35-9b\,trash-moe-qwen'
has 'TRASHCANAI_CONTEXT=8192'
has 'OpenAI\ API\ on\ TCP\ 8090'
has 'tag=20'

# The CT's RAM follows the presets: the most demanding one of a list, since one
# is loaded at a time.
ram_is() { local want=$1; shift; plan "$@"; has "--memory $want "; }
ram_is 8192 TRASHCANAI_MODELS=trash-qwen35-fast
ram_is 27648 TRASHCANAI_MODELS=trash-moe-qwen
ram_is 27648 TRASHCANAI_MODELS=trash-qwen35-fast,trash-moe-qwen
ram_is 25600 TRASHCANAI_MODELS=trash-heavy
ram_is 31744 TRASHCANAI_MODELS=trash-heavy TRASHCANAI_CONTEXT=32768
ram_is 10240 TRASHCANAI_MODELS=trash-qwen35-9b TRASHCANAI_CONTEXT=32768
ram_is 12288 TRASHCANAI_MODELS=trash-qwen35-9b TRASHCANAI_BACKEND=cpu
# auto on the CPU: the preset the host has room for, passed on by name.
ram_is 27648 TRASHCANAI_BACKEND=cpu
has 'TRASHCANAI_MODELS=trash-moe-qwen'
ram=32g ram_is 9216 TRASHCANAI_BACKEND=cpu
has 'TRASHCANAI_MODELS=trash-qwen35-code'
ram=12g ram_is 8192 TRASHCANAI_BACKEND=cpu
has 'TRASHCANAI_MODELS=trash-qwen35-fast'
# A busy host: what it can spare (a tenth of its RAM stays free) ...
ram=busy ram_is 23570 TRASHCANAI_MODELS=trash-moe-qwen
has 'would like 27648 MiB'
# ... but never less than the model needs.
ram=12g plan TRASHCANAI_MODELS=trash-moe-qwen
has 'needs a CT with 23157 MiB of RAM, and this host can spare 8452 MiB'
has 'a real run stops here'
# A host whose RAM cannot be read, and an explicit MEMORY_MB.
ram=missing ram_is 10240
has "cannot read this host's RAM"
ram=missing ram_is 8192 TRASHCANAI_BACKEND=cpu
has 'TRASHCANAI_MODELS=trash-qwen35-fast'
ram_is 20000 MEMORY_MB=20000
has 'TRASHCANAI_MODELS=auto'
lacks Warning
ram=12g ram_is 20000 MEMORY_MB=20000
has 'Warning: MEMORY_MB=20000 is more than the 8452 MiB this host can spare'
reject 'needs 23157 MiB. Nothing was created' TRASHCANAI_MODELS=trash-moe-qwen MEMORY_MB=16384
reject 'MEMORY_MB must be a positive integer' MEMORY_MB=16G

# FirePro cards on the radeon driver, or on none: the fix, and no CT.
# The dry run shows the change for this host's boot loader and makes none.
mkdir -p "$scratch/hostbin" "$scratch/boot"
printf '#!/bin/sh\n[ "$1" = status ] && echo "$FAKE_BOOT"; [ "$1" = status ] || echo "ran $0 $*" >> "%s"\n' "$scratch/ran" > "$scratch/hostbin/proxmox-boot-tool"
printf '#!/bin/sh\necho "ran $0" >> "%s"\n' "$scratch/ran" > "$scratch/hostbin/update-grub"
chmod +x "$scratch/hostbin/"*
printf 'GRUB_DEFAULT=0\nGRUB_CMDLINE_LINUX_DEFAULT="quiet"\n' > "$scratch/boot/grub"
printf 'root=ZFS=rpool/ROOT/pve-1 boot=zfs\n' > "$scratch/boot/cmdline"
echo 'BOOT_IMAGE=/vmlinuz quiet' > "$scratch/boot/proc"
common+=("PATH=$scratch/hostbin:$PATH" "GRUB_DEFAULTS=$scratch/boot/grub" "KERNEL_CMDLINE=$scratch/boot/cmdline"
         "PROC_CMDLINE=$scratch/boot/proc" "MODPROBE_DIR=$scratch/boot" "BOOT_UUIDS=$scratch/boot/none")
host=radeon
reject 'amdgpu.si_support=1 radeon.si_support=0'
has '0000:02:00.0 (driver: radeon), 0000:06:00.0 (driver: -)'
has 'The host boots with grub.'
has '+ GRUB_CMDLINE_LINUX_DEFAULT="quiet amdgpu.si_support=1 radeon.si_support=0"'
has '+ update-grub'
has 'Nothing was changed or created'
reject 'The host boots with systemd-boot.' 'FAKE_BOOT=A1B2 is configured with: uefi (versions: 6.17.2-1-pve)'
has '+ root=ZFS=rpool/ROOT/pve-1 boot=zfs amdgpu.si_support=1 radeon.si_support=0'
has '+ proxmox-boot-tool refresh'
reject '0000:02:00.0 (driver: radeon)' GPU_DEVICES=/dev/dri/renderD128
[[ ! -e $scratch/ran && $(< "$scratch/boot/cmdline") == 'root=ZFS=rpool/ROOT/pve-1 boot=zfs' ]] || { echo 'FAIL a dry run changed the host' >&2; exit 1; }
plan TRASHCANAI_BACKEND=cpu
lacks '--dev0'

# Other hosts.
host=none
plan
has 'runs on the CPU (TRASHCANAI_BACKEND=cpu)'
lacks '--dev0'
plan TRASHCANAI_BACKEND=vulkan
has 'a real run stops here'
host=single
plan
has '--dev0 path=/dev/dri/renderD128'
lacks '--dev1'
host=many
reject 'has 3 AMD cards'
plan GPU_DEVICES='/dev/dri/renderD128 /dev/dri/renderD130'
has '--dev1 path=/dev/dri/renderD130'
host=old
plan
has 'TRASHCANAI_BACKEND=cpu'
reject 'does not drive these AMD cards with amdgpu' TRASHCANAI_BACKEND=vulkan
host=vfio
reject 'vfio-pci reserves it for a VM'
host=newer
reject 'only for FirePro D300/D500/D700'

host=macpro
reject 'TEMPLATE must be a downloaded Debian 13' TEMPLATE=local:vztmpl/debian-12-standard_12.7-1_amd64.tar.zst
reject 'TEMPLATE must be a downloaded Debian 13' TEMPLATE=local:vztmpl/ubuntu-24.04-standard_24.04-2_amd64.tar.zst
reject 'TRASHCANAI_BACKEND must be' TRASHCANAI_BACKEND=cuda
reject 'TRASHCANAI_HOST_FIX must be' TRASHCANAI_HOST_FIX=maybe
reject 'GPU_DEVICES is for' TRASHCANAI_BACKEND=cpu GPU_DEVICES=/dev/dri/renderD128
reject 'Invalid GPU render node' GPU_DEVICES=/dev/nvidia0
reject 'Invalid GPU render node' GPU_DEVICES='/dev/dri/renderD128 /dev/dri/../mem'
reject 'Duplicate GPU device' GPU_DEVICES='/dev/dri/renderD128 /dev/dri/renderD128'
reject 'one or two render nodes' GPU_DEVICES='/dev/dri/renderD128 /dev/dri/renderD129 /dev/dri/renderD130'
reject 'TRASHCANAI_MODELS must be' TRASHCANAI_MODELS=trash-fast,trash-fast
reject 'TRASHCANAI_MODELS must be' TRASHCANAI_MODELS='trash-fast;id'
reject 'TRASHCANAI_COMMIT must be' TRASHCANAI_COMMIT=main
reject 'TRASHCANAI_LLAMA_COMMIT must be' TRASHCANAI_LLAMA_COMMIT=v1.2.0
reject 'TRASHCANAI_REF must be' TRASHCANAI_REF=../x
reject 'TRASHCANAI_PORT must be' TRASHCANAI_PORT=0
reject 'TRASHCANAI_CONTEXT must be' TRASHCANAI_CONTEXT=100
reject 'TRASHCANAI_THREADS must be' TRASHCANAI_THREADS=x
reject 'MEMORY_MB must be at least 4096' MEMORY_MB=2048
reject 'ROOTFS_GB must be at least 16' ROOTFS_GB=8
reject 'IP_CIDR must be' IP_CIDR=300.1.1.1/24
reject 'GPU_GID must be a non-root' GPU_GID=0
reject 'CT_ID must be' CT_ID=99

# --- The host's driver, for real, on files here and with stubbed commands ---------
fixes=$scratch/fixes.sh
{
    cat <<'STUBS'
set -Eeuo pipefail
die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
run() { printf '+ %s\n' "$*"; (( dry_run )) || "$@"; }
pve_interactive() { [[ $TTY == 1 ]]; }
date() { echo STAMP; }
pct() { printf 'VMID Status Name\n101 running a\n102 stopped b\n'; }
qm() { printf ' VMID NAME STATUS\n 200 vm running\n'; }
update-grub() {
    echo update-grub >> "$LOG"
    [[ $GRUB_FAILS != 1 ]] || return 1
    local options; options=$(. "$GRUB_DEFAULTS"; echo "$GRUB_CMDLINE_LINUX_DEFAULT")
    [[ -z $OVERRIDE ]] || options=$OVERRIDE
    printf 'menuentry pve {\n\tlinux\t/boot/vmlinuz root=/dev/x ro %s\n}\n' "$options" > "$GRUB_CFG"
}
proxmox-boot-tool() {
    if [[ $1 == status ]]; then printf '%s\n' "$FAKE_BOOT"; [[ $FAKE_BOOT != E:* ]]; return; fi
    echo "proxmox-boot-tool $*" >> "$LOG"; [[ $REFRESH_FAILS != 1 ]]
}
systemctl() { echo "systemctl $*" >> "$LOG"; }
STUBS
    sed -n '/^# Host driver helpers/,/^# End host driver helpers/p' "$provision"
    echo 'fix_host_driver "$CARDS"'
} > "$fixes"
boot=$scratch/host
new_boot() {  # a fresh host: GRUB defaults, systemd-boot command line, nothing pending
    mkdir -p "$boot/modprobe"
    printf '# comment\nGRUB_DEFAULT=0\nGRUB_CMDLINE_LINUX_DEFAULT="quiet intel_iommu=on"\nGRUB_CMDLINE_LINUX=""\n' > "$boot/grub"
    echo 'root=ZFS=rpool/ROOT/pve-1 boot=zfs' > "$boot/cmdline"
    echo 'BOOT_IMAGE=/vmlinuz quiet' > "$boot/proc"
    rm -f -- "$boot/grub.cfg" "$boot/log" "$boot/modprobe/x.conf" "$boot/grub.osr-STAMP" "$boot/cmdline.osr-STAMP"
    : > "$boot/log"
}
two='/dev/dri/renderD128 radeon 0x106b 0 0000:02:00.0 0x6798
- - 0x106b 0 0000:06:00.0 0x6798'
unmanaged='E: /etc/kernel/proxmox-boot-uuids does not exist.'
fix() {  # STATUS ANSWERS [NAME=VALUE...]: run the fix; its exit status must be STATUS
    local want=$1 answers=$2 got=0; shift 2
    output=$(env dry_run=0 TTY=1 EUID_OVERRIDE=0 TRASHCANAI_HOST_FIX=ask "CARDS=$two" "FAKE_BOOT=$unmanaged" GRUB_FAILS=0 REFRESH_FAILS=0 OVERRIDE= \
        "LOG=$boot/log" "GRUB_DEFAULTS=$boot/grub" "GRUB_CFG=$boot/grub.cfg" "KERNEL_CMDLINE=$boot/cmdline" "PROC_CMDLINE=$boot/proc" \
        "MODPROBE_DIR=$boot/modprobe" "BOOT_UUIDS=$boot/none" "$@" bash "$fixes" 2>&1 <<< "$answers") || got=$?
    [[ $got == "$want" ]] || { printf 'FAIL exit status %s, not %s\n%s\n' "$got" "$want" "$output" >&2; exit 1; }
    passed=$((passed + 1))
}
same() { [[ $1 == "$2" ]] || { printf 'FAIL %s\n got: %s\nwant: %s\n%s\n' "$3" "$1" "$2" "$output" >&2; exit 1; }; }
grub_now() { grep '^GRUB_CMDLINE_LINUX_DEFAULT=' "$boot/grub"; }
fixed='GRUB_CMDLINE_LINUX_DEFAULT="quiet intel_iommu=on amdgpu.si_support=1 radeon.si_support=0"'
original='GRUB_CMDLINE_LINUX_DEFAULT="quiet intel_iommu=on"'

new_boot; fix 2 $'y\nn'
same "$(grub_now)" "$fixed" 'GRUB: the options are added'
same "$(grep -c . "$boot/grub")" 4 'GRUB: the other lines are kept'
same "$(grep '^GRUB_CMDLINE_LINUX_DEFAULT=' "$boot/grub.osr-STAMP")" "$original" 'GRUB: the old file is kept'
same "$(< "$boot/log")" update-grub 'GRUB: updated once, not rebooted'
has 'Its 2 running guests'; has 'run this script again'
# Before the reboot, a second run changes no option again and asks again.
fix 2 $'\ny'
same "$(grub_now)" "$fixed" 'a second run adds nothing twice'
same "$(tail -n1 "$boot/log")" 'systemctl reboot' 'a yes reboots'
new_boot; fix 2 $'\n'
same "$(< "$boot/log")" update-grub 'Enter does not reboot'
new_boot; fix 1 n
same "$(grub_now)" "$original" 'a no changes nothing'; same "$(< "$boot/log")" '' 'and runs nothing'

new_boot; fix 2 $'y\nn' 'FAKE_BOOT=System currently booted with uefi
A1B2-C3D4 is configured with: uefi (versions: 6.17.2-1-pve)'
same "$(< "$boot/cmdline")" 'root=ZFS=rpool/ROOT/pve-1 boot=zfs amdgpu.si_support=1 radeon.si_support=0' 'systemd-boot: one line'
same "$(< "$boot/log")" 'proxmox-boot-tool refresh' 'systemd-boot: refreshed'
same "$(grub_now)" "$original" 'systemd-boot: GRUB is left alone'
new_boot; touch "$boot/uuids"; fix 2 $'y\nn' "BOOT_UUIDS=$boot/uuids" 'FAKE_BOOT=A1B2-C3D4 is configured with: grub (versions: 6.17.2-1-pve)'
same "$(paste -sd, "$boot/log")" 'update-grub,proxmox-boot-tool refresh' 'GRUB on partitions proxmox-boot-tool manages'

# Contrary settings are replaced; other quotes work.
new_boot; sed -i "s/^GRUB_CMDLINE_LINUX_DEFAULT=.*/GRUB_CMDLINE_LINUX_DEFAULT='amdgpu.si_support=0 radeon.si_support=1 quiet'/" "$boot/grub"; fix 2 $'y\nn'
same "$(grub_now)" "GRUB_CMDLINE_LINUX_DEFAULT='quiet amdgpu.si_support=1 radeon.si_support=0'" 'contrary settings are replaced'
new_boot; sed -i 's/^GRUB_CMDLINE_LINUX_DEFAULT=.*/GRUB_CMDLINE_LINUX_DEFAULT=""/' "$boot/grub"; fix 2 $'y\nn'
same "$(grub_now)" 'GRUB_CMDLINE_LINUX_DEFAULT="amdgpu.si_support=1 radeon.si_support=0"' 'an empty setting'

# Unattended: only when told to, and never a reboot.
new_boot; fix 1 '' TTY=0; has 'TRASHCANAI_HOST_FIX=yes'; same "$(grub_now)" "$original" 'unattended: unchanged'
fix 2 '' TTY=0 TRASHCANAI_HOST_FIX=yes; same "$(grub_now)" "$fixed" 'unattended with consent'
same "$(< "$boot/log")" update-grub 'unattended: no reboot'
new_boot; fix 1 y TRASHCANAI_HOST_FIX=no; same "$(grub_now)" "$original" 'TRASHCANAI_HOST_FIX=no'
fix 1 y EUID_OVERRIDE=1000; has 'Run as root'

# Under the OSR installer: it asks for the options, not for a reboot in mid-install.
new_boot; fix 2 $'y\ny' PVE_ACCEPT_DEFAULTS=true
has 'Let the OSR installer finish first'; lacks 'Reboot this host now'
same "$(< "$boot/log")" update-grub 'under the installer: no reboot'

# Failures put the file back.
new_boot; fix 1 y GRUB_FAILS=1; has 'putting'; same "$(grub_now)" "$original" 'a failed update-grub'
new_boot; fix 1 y OVERRIDE=quiet; has '/etc/default/grub.d'; same "$(grub_now)" "$original" 'an override in grub.d'
new_boot; fix 1 y REFRESH_FAILS=1 'FAKE_BOOT=A1B2 is configured with: uefi (versions: x)'
same "$(< "$boot/cmdline")" 'root=ZFS=rpool/ROOT/pve-1 boot=zfs' 'a failed refresh'
# Files it does not understand, and causes the options cannot cure.
for line in 'GRUB_CMDLINE_LINUX_DEFAULT="$X quiet"' 'GRUB_CMDLINE_LINUX_DEFAULT=quiet' '#none'; do
    new_boot; sed -i "s/^GRUB_CMDLINE_LINUX_DEFAULT=.*/$line/" "$boot/grub"; cp "$boot/grub" "$boot/before"; fix 1 y
    has 'not in the form'; cmp -s "$boot/grub" "$boot/before" || { echo 'FAIL an odd file was edited' >&2; exit 1; }
done
new_boot; echo 'x y' >> "$boot/cmdline"; fix 1 y 'FAKE_BOOT=A1B2 is configured with: uefi (versions: x)'; has 'not in the form'
new_boot; rm -f -- "$boot/grub"; fix 1 y; has 'Cannot tell how this host boots'
new_boot; echo 'blacklist amdgpu' > "$boot/modprobe/x.conf"; fix 1 y; has 'amdgpu is blacklisted in'; same "$(< "$boot/log")" '' 'a blacklist: nothing run'
new_boot; echo 'quiet amdgpu.si_support=1 radeon.si_support=0' > "$boot/proc"; fix 1 y; has 'This boot already has'

# The provisioner's and the guest installer's preset lists are the same.
ids() { sed -n "/^$1/,/[')]\$/p" "$2" | grep -oE 'trash-[a-z0-9-]+' | paste -sd' '; }
[[ -n $(ids PRESET_IDS= "$here/install-target.sh") &&
   $(ids PRESET_IDS= "$here/install-target.sh") == "$(ids preset_ids= "$provision")" ]] ||
    { echo 'FAIL the two preset lists differ' >&2; exit 1; }
grep -qF "$(sed -n "s/^ram_presets='\(.*\)'\$/\1/p" "$provision")" "$here/install-target.sh" ||
    { echo 'FAIL the two lists of presets that need RAM differ' >&2; exit 1; }
cmp -s "$here/pve-select.sh" "$here/../pve-select.sh" || { echo 'FAIL pve-select.sh differs from targets/pve-select.sh' >&2; exit 1; }
passed=$((passed + 3))
printf '%s provisioning cases passed.\n' "$passed"
