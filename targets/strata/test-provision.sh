#!/usr/bin/env bash
# Plans only: no Proxmox, GPU, download, or root privileges are required.
set -Eeuo pipefail
exec </dev/null
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
provision=$here/provision-lxc.sh
guest=$here/install-target.sh
fake=$(mktemp -d "${TMPDIR:-/tmp}/strata-provision-test.XXXXXX")
installed=''
trap 'rm -rf -- "$fake" ${installed:+"$installed"}' EXIT
mkdir -p "$fake/bin" "$fake/none" "$fake/proc/gpus/0000:01:00.0" "$fake/proc/gpus/0000:02:00.0"
printf 'Model: \t\t NVIDIA RTX PRO 2000 Blackwell\nDevice Minor: \t 0\n' > "$fake/proc/gpus/0000:01:00.0/information"
printf 'Model: \t\t NVIDIA RTX 5090\nDevice Minor: \t 1\n' > "$fake/proc/gpus/0000:02:00.0/information"
cat > "$fake/bin/nvidia-smi" <<'SMI'
#!/bin/sh
printf '00000000:01:00.0, %s\n00000000:02:00.0, 32607\n' "${FAKE_VRAM_MIB:-16311}"
SMI
chmod +x "$fake/bin/nvidia-smi"
gpu=("PATH=$fake/bin:$PATH" "NVIDIA_PROC=$fake/proc")
common=(CT_ID=280 TEMPLATE=local:vztmpl/ubuntu-24.04-standard_24.04-2_amd64.tar.zst
        STORAGE=local-lvm IP_CIDR=192.0.2.80/24 GATEWAY=192.0.2.1 "NVIDIA_PROC=$fake/none")
pin=$(sed -n 's/^PIN = "\([0-9a-f]\{40\}\)"$/\1/p' "$here/test-pinned-run-script.py")
[[ $pin =~ ^[0-9a-f]{40}$ ]] || { echo 'FAIL missing Strata test pin' >&2; exit 1; }
passed=0

has() { [[ $output == *"$1"* ]] || { printf 'FAIL missing %s\n%s\n' "$1" "$output" >&2; exit 1; }; }
lacks() { [[ $output != *"$1"* ]] || { printf 'FAIL unexpected %s\n%s\n' "$1" "$output" >&2; exit 1; }; }
plan() {
    output=$(env -i "PATH=$PATH" "${common[@]}" "$@" bash "$provision" --dry-run 2>&1) || {
        printf 'FAIL plan\n%s\n' "$output" >&2; exit 1;
    }
    passed=$((passed + 1))
}
reject() {
    local reason=$1; shift
    if output=$(env -i "PATH=$PATH" "${common[@]}" "$@" bash "$provision" --dry-run 2>&1); then
        printf 'FAIL accepted invalid setting\n%s\n' "$output" >&2; exit 1
    fi
    has "$reason"
    lacks '+ pct create '
    passed=$((passed + 1))
}

plan
has '+ pct create 280 '
has '--unprivileged 1'
has '--tags ai\;ai-model\;osr-target\;strata'
has '--features nesting=1'
has '--memory 65536'
has '--rootfs local-lvm:160'
has 'lxc.prlimit.memlock: unlimited'
has 'path=/dev/nvidia0\,gid=44\,mode=0660'
has 'path=/dev/nvidia-uvm\,gid=44\,mode=0660'
lacks 'gid=0\,'
has 'STRATA_READY_TIMEOUT=900'
has 'nvidia-guest-install.sh lxc'
has 'DRIVER_VERSION='; has 'confirm CT 280 sees host NVIDIA driver'
has 'bash /root/strata-target-deploy/install-target.sh'
has 'STRATA_PORT=8080'
has "STRATA_COMMIT=$pin"
lacks 'https://github.com/Niko1221/Strata.git'  # cloning happens inside the CT
plan NVIDIA_DRIVER_VERSION=590.48.01
has 'DRIVER_VERSION=590.48.01'
reject 'CUDA 13 needs NVIDIA driver 580 or newer' NVIDIA_DRIVER_VERSION=575.64.05

plan STRATA_REF=v0.1.40
has 'STRATA_REF=v0.1.40'
has 'STRATA_COMMIT='
plan STRATA_COMMIT=
has 'STRATA_REF=main'
has 'STRATA_COMMIT='

plan STRATA_PORT=11434 IP_CIDR=dhcp GATEWAY= STRATA_MODEL=IQ3_S
has 'STRATA_PORT=11434'
has 'STRATA_MODEL=IQ3_S'
has 'ip=dhcp\,firewall=1'
lacks 'gw='

plan STRATA_FAMILY=coder
has 'STRATA_MODEL=IQ1_M'

plan STRATA_FAMILY=unsloth
has 'STRATA_FAMILY=unsloth'
has 'STRATA_MODEL=UD-IQ4_XS'

reject 'CT_ID' CT_ID=99
reject 'Set CT_ID for unattended provisioning' CT_ID=
reject 'Set TEMPLATE for unattended provisioning' TEMPLATE=
reject 'Set STORAGE for unattended provisioning' STORAGE=
reject 'Set IP_CIDR for unattended provisioning' IP_CIDR=
reject 'Set GATEWAY for unattended provisioning' GATEWAY=
reject 'IP_CIDR' IP_CIDR=192.0.2.999/24
reject 'TEMPLATE' TEMPLATE=local:vztmpl/alpine-3.20-standard_amd64.tar.zst
reject 'Duplicate GPU device' GPU_DEVICES='/dev/nvidia0 /dev/nvidiactl /dev/nvidia0'
reject 'STRATA_PORT' STRATA_PORT=70000
reject 'MEMORY_MB' MEMORY_MB=8192
reject 'STRATA_COMMIT' STRATA_COMMIT=bad
reject 'GPU_GID' GPU_GID=0

# The KV cache. From a 64K context, when the CT's RAM holds the model, the
# 8-bit cache and 1 GB, Strata keeps the cache in RAM (a 32K window on the
# GPU): int8 is suggested on any card. Otherwise by the card: k8v4 under 24 GB,
# int8 from 24 GB or for an unknown card. A preset is kept; up to 8192 tokens
# nothing is asked. Unattended runs take the suggestion.
plan
has 'STRATA_KV=int8'; has 'KV cache int8'
plan "${gpu[@]}" FAKE_VRAM_MIB=16311          # 64K, 64 GiB, IQ2_XS: streamed
has 'STRATA_KV=int8'; has 'context 65536, parallel 1, KV cache int8, message cache false, port 8080'
plan "${gpu[@]}" STRATA_PARALLEL=4
has 'STRATA_PARALLEL=4'
reject 'STRATA_PARALLEL' STRATA_PARALLEL=9
plan "${gpu[@]}" FAKE_VRAM_MIB=16311 STRATA_MODEL=IQ3_S STRATA_CONTEXT=262144 MEMORY_MB=90112
has 'STRATA_KV=int8'                          # 96 GB host: IQ3_S at 256K in an 88 GiB CT
plan "${gpu[@]}" FAKE_VRAM_MIB=16311 STRATA_MODEL=IQ3_XXS STRATA_CONTEXT=131072 MEMORY_MB=61440
has 'STRATA_KV=k8v4'                          # 60 GiB: IQ3_XXS's 128K cache stays on the GPU
plan "${gpu[@]}" FAKE_VRAM_MIB=16311 STRATA_MODEL=IQ3_S STRATA_CONTEXT=262144
has 'STRATA_KV=k8v4'                          # 64 GiB is short of 62 + 3.6 + 1 GB
plan "${gpu[@]}" FAKE_VRAM_MIB=16311 STRATA_MODEL=Q9_X STRATA_CONTEXT=262144 MEMORY_MB=131072
has 'STRATA_KV=k8v4'                          # an unknown model: by the card
for ram_case in '12282 k8v4' '16311 k8v4' '24564 int8' '32607 int8'; do
    read -r mib kv <<< "$ram_case"
    plan "${gpu[@]}" FAKE_VRAM_MIB="$mib" STRATA_CONTEXT=32768   # below 64K: never streamed
    has "STRATA_KV=$kv"
done
plan "${gpu[@]}" GPU_DEVICES='/dev/nvidia1 /dev/nvidiactl /dev/nvidia-uvm' STRATA_CONTEXT=32768
has 'STRATA_KV=int8'   # minor 1 is the 32 GB card, not GPU 0
plan "${gpu[@]}" STRATA_KV=q4_0
has 'STRATA_KV=q4_0'
plan "${gpu[@]}" STRATA_CONTEXT=8192
has 'STRATA_KV=int8'; has 'STRATA_MESSAGE_CACHE=false'
reject 'STRATA_KV=q8 does not fit the qwen family; choose one of: int8, k8v4, q4_0.' STRATA_KV=q8

# The message cache: off unless chosen; a preset is passed on.
plan
has 'STRATA_MESSAGE_CACHE=false'
plan STRATA_MESSAGE_CACHE=true
has 'STRATA_MESSAGE_CACHE=true'; has 'message cache true'
reject 'STRATA_MESSAGE_CACHE must be true or false' STRATA_MESSAGE_CACHE=yes

# Interactive: each question shows its suggestion; Enter takes it, a bad answer
# is asked again.
ask() {
    local input=$1; shift
    output=$(printf '%b' "$input" | env -i "PATH=$fake/bin:$PATH" "${common[@]}" "NVIDIA_PROC=$fake/proc" \
        PVE_INTERACTIVE=true FAKE_VRAM_MIB=16311 "$@" bash "$provision" --dry-run 2>&1) || {
        printf 'FAIL interactive plan\n%s\n' "$output" >&2; exit 1;
    }
    passed=$((passed + 1))
}
ask '\n\n\n\n' STRATA_CONTEXT=32768
has '== Strata model family =='
has '1) qwen - Qwen3.8-Flash-Next'
has '12) qwen4-35b-a3b - Qwen4-35B-A3B, its own engine'
has 'Strata family [Enter: qwen]:'
has '== Strata qwen size =='
has '2) IQ2_XS - about 48 GB of RAM'
has 'Strata size [Enter: IQ2_XS]:'
has 'STRATA_FAMILY=qwen'; has 'STRATA_MODEL=IQ2_XS'
has '== Strata settings =='
has 'Suggested: k8v4 for 12 GB and 16 GB cards, int8 for 24 GB and 32 GB cards;'
has "int8 on any card when the cache fits in the CT's RAM (from a 64K context)."
has 'This CT: k8v4 (its 16311 MiB GPU'
has 'KV cache (int8, k8v4 or q4_0) [k8v4]:'
has 'Message cache for agents that rewrite their last message [y/N]:'
has 'STRATA_KV=k8v4'; has 'STRATA_MESSAGE_CACHE=false'
ask '\n\nq8\nint8\ny\n' STRATA_CONTEXT=32768
has 'Choose int8, k8v4 or q4_0.'
has 'STRATA_KV=int8'; has 'STRATA_MESSAGE_CACHE=true'
ask '\n1\n\n\n' STRATA_CONTEXT=32768
has 'STRATA_MODEL=Q2_0'
ask '\n\n\n' STRATA_MODEL=IQ3_S STRATA_CONTEXT=262144 MEMORY_MB=90112
has "This CT: int8 (at this context the cache is kept in the CT's RAM with only a 32K window on the GPU)."
has 'KV cache (int8, k8v4 or q4_0) [int8]:'

# The other families (families.sh): a family menu, then its sizes; their own
# KV formats with auto as the default, nothing asked where the engine has none,
# and no message cache (a Flash-Next engine setting).
ask '12\n\n\n'
has '== Strata qwen4-35b-a3b size =='
has '14) GSQ-RCO-IQ3_S - about 39 GB of RAM'
has 'KV cache (auto, int8, k8v4, q4_0, fp8, fp16) [auto]:'
lacks 'Message cache for agents'
has 'STRATA_FAMILY=qwen4-35b-a3b'; has 'STRATA_MODEL=Compact'; has 'STRATA_KV=auto'; has 'STRATA_MESSAGE_CACHE=false'
ask 'inkling-2-mini\n3\nk8v8\n'
has 'STRATA_MODEL=SQ-10'; has 'STRATA_KV=k8v8'
ask 'ling-3.2-air\n\n'
lacks 'KV cache ('
has 'STRATA_MODEL=SQ-96'; has 'STRATA_KV=auto'
plan STRATA_FAMILY=qwen4-35b-a3b
has 'STRATA_FAMILY=qwen4-35b-a3b'; has 'STRATA_MODEL=Compact'; has 'STRATA_KV=auto'; has 'STRATA_MESSAGE_CACHE=false'
has 'qwen4-35b-a3b Compact (Qwen4-35B-A3B), about 27 GB of RAM'
lacks 'Warning:'
plan STRATA_FAMILY=qwen36 STRATA_KV=fp8
has 'STRATA_MODEL=UD-Q4_K_XL'; has 'STRATA_KV=fp8'
plan "${gpu[@]}" STRATA_FAMILY=hy4-flash STRATA_CONTEXT=262144 MEMORY_MB=131072
has 'STRATA_MODEL=SQ-64'; has 'STRATA_KV=auto'   # not the Flash-Next streaming rule
plan STRATA_FAMILY=hy4-flash STRATA_MODEL=Q4_K_M_MTP_Q8_0 ROOTFS_GB=120
has 'wants about 128 GB of RAM'
has 'set ROOTFS_GB to at least 158'
plan STRATA_FAMILY=unsloth STRATA_MODEL=Q8_0 ROOTFS_GB=200
has 'unsloth Q8_0 wants about 136 GB of RAM by setup'"'"'s estimate and the CT gets 65536 MiB'
lacks 'set ROOTFS_GB'
plan STRATA_FAMILY=ling-3.2-air
has 'STRATA_MODEL=SQ-96'; has 'STRATA_FAMILY=ling-3.2-air'
plan STRATA_FAMILY=newer-family STRATA_MODEL=X1
has 'STRATA_KV=int8'; has 'newer-family X1 (not in families.sh)'
reject 'families.sh has no sizes for STRATA_FAMILY=newer-family' STRATA_FAMILY=newer-family
reject 'STRATA_KV=k8v4 does not fit the qwen36 family; choose one of: auto, fp16, fp8.' STRATA_FAMILY=qwen36 STRATA_KV=k8v4
reject 'STRATA_KV=auto does not fit the qwen family' STRATA_KV=auto
reject 'is a Qwen3.8-Flash-Next engine setting' STRATA_FAMILY=qwen36 STRATA_MESSAGE_CACHE=true
# Drafting and the drafter: not asked, auto by default, checked against the
# family (and hy4-flash's size), shown in the summary and passed to the guest.
plan
has 'STRATA_MTP=auto'; has 'STRATA_DRAFTER=auto'; has 'draft layer auto, drafter auto'
plan STRATA_MTP=off
has 'STRATA_MTP=off'; has 'draft layer off, drafter auto'
plan STRATA_FAMILY=qwen4-35b-a3b STRATA_DRAFTER=dflash2
has 'STRATA_DRAFTER=dflash2'
plan STRATA_DRAFTER=dflash2
has 'STRATA_DRAFTER=dflash2'
plan STRATA_FAMILY=hy4-flash STRATA_DRAFTER=dfly2
has 'STRATA_DRAFTER=dfly2'
plan STRATA_FAMILY=hy4-flash STRATA_MODEL=Q4_K_M_MTP_Q8_0 STRATA_DRAFTER=mtp MEMORY_MB=163840 ROOTFS_GB=300
has 'STRATA_DRAFTER=mtp'
reject 'STRATA_DRAFTER=dflash2 does not fit swift IQ2_XS; choose one of: auto mtp.' STRATA_FAMILY=swift STRATA_DRAFTER=dflash2
reject 'STRATA_DRAFTER=mtp does not fit hy4-flash SQ-64; choose one of: auto dfly2.' STRATA_FAMILY=hy4-flash STRATA_DRAFTER=mtp
reject 'STRATA_MTP=maybe does not fit the qwen family; choose one of: auto on off.' STRATA_MTP=maybe
reject 'needs drafting on: STRATA_MTP=off starts without any drafter' STRATA_MTP=off STRATA_DRAFTER=mtp
plan
has 'families.sh /root/strata-target-deploy/families.sh'

plan GPU_GID=1000
has 'path=/dev/nvidia0\,gid=1000\,mode=0660'
plan GPU_DEVICES='/dev/nvidia1 /dev/nvidiactl /dev/nvidia-uvm /dev/nvidia-uvm-tools'
has '--dev3 path=/dev/nvidia-uvm-tools'

output=$(env -i "PATH=$PATH" bash "$guest" --dry-run 2>&1)
has "git fetch --depth 1 https://github.com/Niko1221/Strata.git $pin into /opt/strata (as strata)"
has '[--kv int8]'
has 'setup.sh --help: keep only the options this checkout supports'
has '--setup --no-start --yes'
has '--host 0.0.0.0 --port 8080'
has '--api-key [redacted]'
has 'STRATA_RUN_SCRIPT'
has 'systemctl enable strata.service'
has 'systemctl restart strata.service'
has '/health to report loaded=true (up to 900s)'
lacks 'api-key [generated inside CT]'
lacks 'sudo'
passed=$((passed + 1))

installed=$(mktemp -d "${TMPDIR:-/tmp}/strata-rerun-test.XXXXXX")
mkdir -p "$installed/opt/strata/.git" "$installed/etc/systemd/system" "$installed/etc/strata-target"
: > "$installed/etc/systemd/system/strata.service"
# An installed target has a settings record; a rerun plans from it.
printf 'STRATA_FAMILY=qwen\nSTRATA_MODEL=IQ2_XS\nSTRATA_CONTEXT=32768\nSTRATA_VISION=no\nSTRATA_PORT=8123\nSTRATA_ALLOW_NO_KEY=false\n' > "$installed/etc/strata-target/installed-env"
rerun_plan() {
    env -i "PATH=$PATH" STRATA_DIR="$installed/opt/strata" STRATA_ETC_DIR="$installed/etc/strata-target" \
        UNIT_DIR="$installed/etc/systemd/system" bash "$guest" --dry-run 2>&1
}
output=$(rerun_plan)   # a record from before STRATA_KV: still complete
has "git fetch --depth 1 https://github.com/Niko1221/Strata.git $pin (before anything is stopped"
has 'nothing to do'
has 'record the current commit; systemctl stop strata.service'
has 'previous commit locally (no network)'
passed=$((passed + 1))

# Without any settings record the same checkout is refused, not planned with
# fresh-install defaults.
rm "$installed/etc/strata-target/installed-env"
if output=$(rerun_plan); then
    printf 'FAIL a checkout without a settings record was planned\n%s\n' "$output" >&2; exit 1
fi
has 'Found an existing'
has 'no readable settings record'
passed=$((passed + 1))

output=$(env -i "PATH=$PATH" STRATA_PORT=11434 STRATA_REF=v0.1.40 bash "$guest" --dry-run 2>&1)
has 'Strata.git v0.1.40 into'
has '--port 11434'
passed=$((passed + 1))

output=$(env -i "PATH=$PATH" STRATA_COMMIT= bash "$guest" --dry-run 2>&1)
has 'Strata.git main into'
passed=$((passed + 1))

commit=0123456789abcdef0123456789abcdef01234567
output=$(env -i "PATH=$PATH" STRATA_COMMIT=$commit bash "$guest" --dry-run 2>&1)
has "Strata.git $commit into"   # fetched by commit, not cloned at a branch tip
passed=$((passed + 1))

output=$(env -i "PATH=$PATH" STRATA_KV=k8v4 bash "$guest" --dry-run 2>&1)
has '[--kv k8v4]'
if output=$(env -i "PATH=$PATH" STRATA_KV=q8 bash "$guest" --dry-run 2>&1); then
    printf 'FAIL accepted STRATA_KV=q8\n' >&2; exit 1
fi
has 'STRATA_KV must be one of: int8 auto k8v4 q4_0 fp16 fp8 k8v8 bf16 q8_0'
passed=$((passed + 1))

output=$(env -i "PATH=$PATH" STRATA_FAMILY=qwen4-35b-a3b bash "$guest" --dry-run 2>&1)
has '[--family qwen4-35b-a3b] --model Compact [--context 65536] [--vision no]'   # auto: no --kv
output=$(env -i "PATH=$PATH" STRATA_FAMILY=ling-3.2-air bash "$guest" --dry-run 2>&1)
has '[--family ling-3.2-air] --model SQ-96'
output=$(env -i "PATH=$PATH" STRATA_FAMILY=inkling-2-mini STRATA_KV=fp8 bash "$guest" --dry-run 2>&1)
has '[--family inkling-2-mini] --model SQ-20 [--context 65536] [--kv fp8]'
if output=$(env -i "PATH=$PATH" STRATA_FAMILY=newer-family bash "$guest" --dry-run 2>&1); then
    printf 'FAIL a family families.sh does not list was planned without STRATA_MODEL\n' >&2; exit 1
fi
has 'families.sh has no default size for STRATA_FAMILY=newer-family; set STRATA_MODEL too.'
passed=$((passed + 1))

output=$(env -i "PATH=$PATH" STRATA_FAMILY=coder bash "$guest" --dry-run 2>&1)
has '[--family coder] --model IQ1_M'
output=$(env -i "PATH=$PATH" STRATA_FAMILY=unsloth bash "$guest" --dry-run 2>&1)
has '[--family unsloth] --model UD-IQ4_XS'
if output=$(env -i "PATH=$PATH" STRATA_FAMILY='Qwen;x' bash "$guest" --dry-run 2>&1); then
    printf 'FAIL accepted a malformed STRATA_FAMILY\n' >&2; exit 1
fi
has 'Invalid STRATA_FAMILY'
passed=$((passed + 1))

output=$(env -i "PATH=$PATH" bash "$guest" --dry-run --upgrade 2>&1)
has 'on failure: check out the previous commit'
passed=$((passed + 1))

if output=$(env -i "PATH=$PATH" STRATA_REF='a..b' bash "$guest" --dry-run 2>&1); then
    printf 'FAIL accepted STRATA_REF with ..\n' >&2; exit 1
fi
has 'Invalid STRATA_REF'
passed=$((passed + 1))

unit=$here/strata.service
grep -Fqx 'ExecStart=/bin/sh ${STRATA_RUN_SCRIPT}' "$unit"
grep -q '^EnvironmentFile=/etc/strata-target/strata.env$' "$unit"
grep -q '^User=strata$' "$unit"
grep -q '^ProtectSystem=strict$' "$unit"
grep -q '^CapabilityBoundingSet=$' "$unit"
grep -q '^ReadWritePaths=/opt/strata /var/lib/strata$' "$unit"
grep -q '^PrivateDevices=false$' "$unit"   # the GPU nodes must stay visible
grep -q '^LimitMEMLOCK=infinity$' "$unit"
passed=$((passed + 1))

bash -n "$provision"
bash -n "$guest"
printf '%s Strata dry-run cases and shell syntax checks passed. No CT was created.\n' "$passed"
