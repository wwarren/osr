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

# card HOST SLOT NODE DRIVER BOARD-VENDOR VRAM-MIB [VENDOR [CLASS]]: one PCI
# device in HOST's fake sysfs (NODE or DRIVER - for none).
card() {
    local dev=$scratch/$1/$2
    mkdir -p "$dev" "$scratch/drivers/$4"
    printf '%s\n' "${7:-0x1002}" > "$dev/vendor"; printf '%s\n' "${8:-0x030000}" > "$dev/class"
    printf '%s\n' "$5" > "$dev/subsystem_vendor"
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
host=radeon
reject 'amdgpu.si_support=1 radeon.si_support=0'
has '0000:02:00.0 (driver: radeon), 0000:06:00.0 (driver: -)'
has 'Nothing was created'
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

host=macpro
reject 'TEMPLATE must be a downloaded Debian 13' TEMPLATE=local:vztmpl/debian-12-standard_12.7-1_amd64.tar.zst
reject 'TEMPLATE must be a downloaded Debian 13' TEMPLATE=local:vztmpl/ubuntu-24.04-standard_24.04-2_amd64.tar.zst
reject 'TRASHCANAI_BACKEND must be' TRASHCANAI_BACKEND=cuda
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
