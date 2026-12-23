#!/usr/bin/env bash
# Plans only: no Proxmox, GPU, download or root privileges are required.
set -Eeuo pipefail
exec </dev/null
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
provision=$here/provision-lxc.sh
fake=$(mktemp -d "${TMPDIR:-/tmp}/magnitude-provision-test.XXXXXX")
trap 'rm -rf -- "$fake"' EXIT
mkdir -p "$fake/bin"
# tools/setup-host-gpu.sh as the provisioner calls it without GPU_DEVICES.
cat > "$fake/setup-host-gpu.sh" <<'TOOL'
printf '%s\n' "$*" > "$FAKE_GPU_LOG"
case ${FAKE_GPU:-absent} in
    nvidia) printf 'GPU_STATE=ready\nGPU_VENDOR=nvidia\nGPU_CUDA_ARCH=%s\nGPU_PCI=0000:01:00.0\nGPU_NVIDIA_MINOR=1\n' "${FAKE_ARCH:-120}" ;;
    amd) printf 'GPU_STATE=ready\nGPU_VENDOR=amd\nGPU_RENDER_NODE=/dev/dri/renderD129\nGPU_PCI=0000:03:00.0\n' ;;
    reboot) exit 2 ;;
    *) [[ "$*" != *'--need required'* ]] || exit 1; printf 'GPU_STATE=absent\nGPU_VENDOR=\n' ;;
esac
TOOL
version=$(sed -n 's/^version=//p' "$here/magnitude-release.txt")
common=(CT_ID=280 TEMPLATE=local:vztmpl/debian-13-standard_13.1-1_amd64.tar.zst
        STORAGE=local-lvm IP_CIDR=192.0.2.80/24 GATEWAY=192.0.2.1)
passed=0
has()   { [[ $output == *"$1"* ]] || { printf 'FAIL missing %s\n%s\n' "$1" "$output" >&2; exit 1; }; }
lacks() { [[ $output != *"$1"* ]] || { printf 'FAIL unexpected %s\n%s\n' "$1" "$output" >&2; exit 1; }; }
go() { : > "$fake/gpu.log"; env -i "PATH=$fake/bin:$PATH" "HOST_GPU_TOOL=$fake/setup-host-gpu.sh" "FAKE_GPU_LOG=$fake/gpu.log" "${common[@]}" "$@" 2>&1; }
plan() { output=$(go "$@" bash "$provision" --dry-run) || { printf 'FAIL plan %s\n%s\n' "$*" "$output" >&2; exit 1; }; passed=$((passed + 1)); }
reject() {
    local reason=$1; shift
    if output=$(go "$@" bash "$provision" --dry-run); then printf 'FAIL accepted %s\n%s\n' "$*" "$output" >&2; exit 1; fi
    has "$reason"; lacks '+ pct create '; passed=$((passed + 1))
}

# --- a CPU container --------------------------------------------------------------
plan
has '+ pct create 280 '; has '--unprivileged 1'; has '--memory 65536'; has '--rootfs local-lvm:160'
has '--tags ai\;ai-model\;osr-target\;magnitude'; has 'lxc.prlimit.memlock: unlimited'
has 'firewall=1'; lacks '--dev0'; lacks 'nvidia-guest-install.sh lxc'
has "MAGNITUDE_VERSION=$version"; has 'MAGNITUDE_PORT=10100'; has 'MAGNITUDE_IDLE_MINUTES=never'; has 'MAGNITUDE_WEB_APP=false'
has 'MAGNITUDE_MODEL=none'; has 'no model is downloaded unattended'; has 'counts this server as down until it has one'
for file in 'install-target.sh --perms 0755' 'magnitude.service --perms 0644' 'magnitude-release.txt --perms 0644' 'model-select.sh --perms 0644'; do
    has "/root/magnitude-target-deploy/$file"
done
has 'set-magnitude-token'; has 'add magnitude://<CT address>:10100'
[[ $(< "$fake/gpu.log") == *'--need optional --vendors nvidia,amd,intel --for Magnitude --amd-render-only'* ]] || { echo 'FAIL GPU tool arguments' >&2; exit 1; }
plan MAGNITUDE_BACKEND=cpu FAKE_GPU=nvidia
lacks '--dev0'; [[ ! -s $fake/gpu.log ]] || { echo 'FAIL cpu looked for a GPU' >&2; exit 1; }

# --- GPUs ---------------------------------------------------------------------------
plan FAKE_GPU=nvidia
has 'path=/dev/nvidia1\,gid=44\,mode=0660'; has 'path=/dev/nvidia-uvm'; has 'nvidia-guest-install.sh lxc'; lacks 'older than Ampere'
plan FAKE_GPU=nvidia FAKE_ARCH=75; has 'older than Ampere'
plan FAKE_GPU=amd; has 'path=/dev/dri/renderD129\,gid=44'; lacks 'nvidia-guest-install.sh lxc'
plan GPU_DEVICES='/dev/nvidia0 /dev/nvidiactl /dev/nvidia-uvm' NVIDIA_DRIVER_VERSION=550.54.14; has 'DRIVER_VERSION=550.54.14'
reject 'needs NVIDIA driver 525 or newer' GPU_DEVICES='/dev/nvidia0 /dev/nvidiactl /dev/nvidia-uvm' NVIDIA_DRIVER_VERSION=515.65.01
reject "The host's GPU is not ready" MAGNITUDE_BACKEND=gpu
reject 'Reboot this host' FAKE_GPU=reboot
reject 'must include /dev/nvidiaN' GPU_DEVICES=/dev/nvidia0
reject "one vendor's" GPU_DEVICES='/dev/nvidia0 /dev/nvidiactl /dev/nvidia-uvm /dev/dri/renderD128'

# --- models and settings ----------------------------------------------------------------
plan MAGNITUDE_MODEL=qwen3.6-35b-a3b MAGNITUDE_CONTEXT=64k MAGNITUDE_DRAFTER=none
has 'Qwen3.6 35B-A3B'; has 'MAGNITUDE_MODEL=qwen3.6-35b-a3b MAGNITUDE_CONTEXT=64k MAGNITUDE_DRAFTER=none'
plan MAGNITUDE_MODEL=auto; has 'first recommendation for this CT'
plan MAGNITUDE_WEB_APP=true MAGNITUDE_PORT=8080; has 'http://<CT>:8080/, signed in'
reject 'MAGNITUDE_MODEL must be' MAGNITUDE_MODEL=qwen
reject 'does not fit the CT' MAGNITUDE_MODEL=deepseek-v4.1-flash
plan MAGNITUDE_MODEL=deepseek-v4.1-flash ROOTFS_GB=400
reject 'MEMORY_MB must be at least 8192' MEMORY_MB=4096
reject 'ROOTFS_GB must be at least 20' ROOTFS_GB=10
reject 'TEMPLATE must be' TEMPLATE=local:vztmpl/ubuntu-20.04-standard_20.04-1_amd64.tar.gz
for v in MAGNITUDE_PORT=80 MAGNITUDE_BACKEND=cuda MAGNITUDE_IDLE_MINUTES=0 MAGNITUDE_WEB_APP=1 MAGNITUDE_ALLOWED_HOSTS='a b' MAGNITUDE_VERSION=main MAGNITUDE_CONTEXT=x; do
    reject "${v%%=*} must be" "$v"
done

# --- --reconfigure -----------------------------------------------------------------------
cat > "$fake/bin/pct" <<'PCT'
#!/bin/sh
case "$*" in
    'status 280') echo "status: ${FAKE_STATUS:-running}" ;;
    *'df -PB1 /var/lib/magnitude') printf 'F B U A P M\nx 0 0 %s 0 /\n' "${FAKE_FREE:-90000000000}" ;;
    *'test -x /opt/magnitude/cli/current/magnitude') exit 0 ;;
    *) echo "CHANGED $*"; exit 1 ;;
esac
PCT
chmod +x "$fake/bin/pct"
reconf() { output=$(go "$@" bash "$provision" --reconfigure --dry-run); }
reconf MAGNITUDE_MODEL=qwen3.5-4b; lacks CHANGED
has 'Qwen3.5 4B'; has '+ pct exec 280 -- env MAGNITUDE_MODEL=qwen3.5-4b '; has 'install-target.sh --model'; lacks 'pct create'
reconf; has 'Nothing to change.'; lacks '+ pct'
! reconf MAGNITUDE_MODEL=glm-5.3-flash FAKE_FREE=9000000000; has 'does not fit'
! reconf MAGNITUDE_MODEL=auto FAKE_STATUS=stopped; has 'is not running'
passed=$((passed + 4))
printf 'Magnitude provision: %s cases passed.\n' "$passed"
