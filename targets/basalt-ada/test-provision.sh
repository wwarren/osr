#!/usr/bin/env bash
# Check the provisioning plan without Proxmox, a GPU, root or downloads.
set -Eeuo pipefail
exec </dev/null
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
provision=$here/provision-lxc.sh
guest=$here/install-target.sh
source "$here/model-select.sh"
common=(CT_ID=250 TEMPLATE=local:vztmpl/ubuntu-24.04-standard_24.04-2_amd64.tar.zst
        STORAGE=local-lvm IP_CIDR=192.0.2.80/24 GATEWAY=192.0.2.1)

has() { [[ $output == *"$1"* ]] || { printf 'FAIL missing %s\n%s\n' "$1" "$output" >&2; exit 1; }; }
lacks() { [[ $output != *"$1"* ]] || { printf 'FAIL unexpected %s\n%s\n' "$1" "$output" >&2; exit 1; }; }
# A fake /proc/driver/nvidia: the Blackwell card at 01:00.0 is /dev/nvidia0,
# the Ada card at 05:00.0 is /dev/nvidia1, and 09:00.0 has no NVIDIA driver.
nvproc=$(mktemp -d "${TMPDIR:-/tmp}/basalt-ada-nvproc.XXXXXX")
trap 'rm -rf -- "$nvproc"' EXIT
mkdir -p "$nvproc/gpus/0000:01:00.0" "$nvproc/gpus/0000:05:00.0"
printf 'Model: \t\t NVIDIA GeForce RTX 5090\nDevice Minor: \t 0\n' > "$nvproc/gpus/0000:01:00.0/information"
printf 'Model: \t\t NVIDIA GeForce RTX 4070\nDevice Minor: \t 1\n' > "$nvproc/gpus/0000:05:00.0/information"
common+=("BASALT_NVIDIA_PROC=$nvproc")
plan() { output=$(env -i "PATH=$PATH" "${common[@]}" "$@" bash "$provision" --dry-run 2>&1); }
reject() {
    local reason=$1; shift
    if output=$(env -i "PATH=$PATH" "${common[@]}" "$@" bash "$provision" --dry-run 2>&1); then
        printf 'FAIL accepted invalid setting\n%s\n' "$output" >&2; exit 1
    fi
    has "$reason"
    lacks '+ pct create '
}

# The defaults: a dry run takes the card as 12 GB and suggests its STQ pack,
# with that pack's repository and the qwen4-35b-a3b alias; KV int8.
plan
has '--unprivileged 1'
has '--tags ai\;ai-model\;osr-target\;basalt-ada'
has '--hostname basalt-ada-target'
has '--features nesting=1'
has '--memory 49152'
has '--rootfs local-lvm:100'
has 'lxc.prlimit.memlock: unlimited'
has 'path=/dev/nvidia0\,gid=44\,mode=0660'
has 'GPU                        /dev/nvidia0'
has 'write /etc/basalt-target/gpu.env in CT 250 (CUDA_VISIBLE_DEVICES=<UUID of /dev/nvidia0>; engine --gpu 0)'
has 'BASALT_ADA_GPUS=0 '
has 'cuda-toolkit.sh'
has 'nvidia-guest-install.sh lxc'
has 'DRIVER_VERSION='; has 'confirm CT 250 sees host NVIDIA driver'
has 'bash /root/basalt-ada-target-deploy/install-target.sh'
has 'BASALT_ADA_URL=https://github.com/KurrynDev13/Basalt-Ada.git'
has 'BASALT_ADA_MODEL=Qwen4-35B-A3B-STQ-2.750bpw-12GB.basalt'
has 'BASALT_ADA_HF_REPO=https://huggingface.co/florian862-art/Qwen4-35B-A3B-STQ-Basalt'
has 'BASALT_ADA_ALIAS=qwen4-35b-a3b'
has 'BASALT_ADA_BUILD_MODELS=qwen4exp '
has 'BASALT_ADA_CONTEXT=65536'
has 'BASALT_ADA_PARALLEL=1'
has 'BASALT_ADA_KV=int8'
has 'BASALT_ADA_KV_RESIDENT=0'
has 'BASALT_ADA_VRAM_RESERVE_MIB=700'
has 'API key                    generated in the CT'
lacks 'api-key in CT'
has 'Router registration: set the Basalt key, then add basalt://<CT-address>'
plan NVIDIA_DRIVER_VERSION=590.48.01
has 'DRIVER_VERSION=590.48.01'
reject 'CUDA 13 needs NVIDIA driver 580 or newer' NVIDIA_DRIVER_VERSION=575.64.05

plan BASALT_ADA_PORT=11434 IP_CIDR=dhcp GATEWAY=
has 'BASALT_ADA_PORT=11434'
lacks 'gw='

# BASALT_ADA_GPUS names host cards; the CT's service sees only them (by UUID),
# so the engine numbers them from 0.
plan BASALT_ADA_GPUS=1 GPU_DEVICES='/dev/nvidia1 /dev/nvidiactl /dev/nvidia-uvm'
has 'path=/dev/nvidia1\,gid=44\,mode=0660'
has 'BASALT_ADA_GPUS=0 '
plan BASALT_ADA_GPUS=1
has 'path=/dev/nvidia1\,gid=44\,mode=0660'
lacks 'path=/dev/nvidia0'
has 'CUDA_VISIBLE_DEVICES=<UUID of /dev/nvidia1>; engine --gpu 0'

# GPU_CARD (from the router installer): the PCI address gives the node.
plan GPU_CARD=05:00.0
has 'path=/dev/nvidia1\,gid=44\,mode=0660'
lacks 'path=/dev/nvidia0'
has 'GPU                        /dev/nvidia1 (0000:05:00.0)'
has 'BASALT_ADA_GPUS=0 '
plan GPU_CARD=0000:05:00.0 BASALT_ADA_GPUS=1
has 'path=/dev/nvidia1\,gid=44\,mode=0660'
plan GPU_CARD=0000:05:00.0 GPU_DEVICES='/dev/nvidia1 /dev/nvidiactl /dev/nvidia-uvm /dev/nvidia-uvm-tools'
has 'path=/dev/nvidia-uvm-tools'
reject 'GPU_CARD 0000:05:00.0 is /dev/nvidia1, but BASALT_ADA_GPUS selects 0' GPU_CARD=0000:05:00.0 BASALT_ADA_GPUS=0
reject 'does not pass through /dev/nvidia1' GPU_CARD=0000:05:00.0 GPU_DEVICES='/dev/nvidia0 /dev/nvidiactl /dev/nvidia-uvm'
reject 'no /dev/nvidia device for the GPU at 0000:09:00.0' GPU_CARD=0000:09:00.0
reject 'GPU_CARD must be a PCI address' GPU_CARD=gpu1

# Basalt needs GCC 13: Ubuntu 22.04 and Debian 12 are refused.
reject 'Ubuntu 24.04/26.04 or Debian 13' TEMPLATE=local:vztmpl/ubuntu-22.04-standard_22.04-1_amd64.tar.zst
reject 'Ubuntu 24.04/26.04 or Debian 13' TEMPLATE=local:vztmpl/debian-12-standard_12.7-1_amd64.tar.zst
reject 'cannot be installed in a debian13 CT' TEMPLATE=local:vztmpl/debian-13-standard_13.1-2_amd64.tar.zst
plan TEMPLATE=local:vztmpl/debian-13-standard_13.1-2_amd64.tar.zst CUDA_VERSION=13.1
has 'CUDA 13.1 is available for debian13'
has 'CUDA_VERSION=13.1'
has '--ostype debian'
reject 'cannot be installed in a ubuntu2604 CT' TEMPLATE=local:vztmpl/ubuntu-26.04-standard_26.04-1_amd64.tar.zst
plan TEMPLATE=local:vztmpl/ubuntu-26.04-standard_26.04-1_amd64.tar.zst CUDA_VERSION=13.3
has 'CUDA 13.3 is available for ubuntu2604'
has '--ostype ubuntu'
reject 'CUDA_VERSION' CUDA_VERSION=12.9

reject 'CT_ID' CT_ID=99
reject 'MEMORY_MB must be at least 32768' MEMORY_MB=16384
reject 'ROOTFS_GB must be at least 80' ROOTFS_GB=60
reject 'BASALT_ADA_GPUS' BASALT_ADA_GPUS=none
reject 'BASALT_ADA_MODEL' BASALT_ADA_MODEL='../wrong.basalt'
reject 'BASALT_ADA_CONTEXT' BASALT_ADA_CONTEXT=0
reject 'at most 999999 tokens' BASALT_ADA_CONTEXT=1000000
plan BASALT_ADA_MODEL=NVFP4 BASALT_ADA_CONTEXT=999999
has 'BASALT_ADA_CONTEXT=999999'
reject 'BASALT_ADA_KV' BASALT_ADA_KV=bad
reject 'BASALT_ADA_PARALLEL must be 1 to 64' BASALT_ADA_PARALLEL=65
reject 'BASALT_ADA_PARALLEL must be 1 to 64' BASALT_ADA_PARALLEL=0
plan BASALT_ADA_PARALLEL=64
has 'BASALT_ADA_PARALLEL=64'
reject 'no greater than BASALT_ADA_CONTEXT' BASALT_ADA_CONTEXT=32768 BASALT_ADA_KV_RESIDENT=65536
reject 'BASALT_ADA_KV_RESIDENT' BASALT_ADA_KV_RESIDENT=1000
reject 'BASALT_ADA_VRAM_RESERVE_MIB' BASALT_ADA_VRAM_RESERVE_MIB=127
plan BASALT_ADA_VRAM_RESERVE_MIB=2048
has 'BASALT_ADA_VRAM_RESERVE_MIB=2048'
reject 'Basalt no longer has a q4_0 KV cache' BASALT_ADA_KV=q4_0
reject 'BASALT_ADA_KV must be' BASALT_ADA_KV=fp4

# The listed packs: a key or a file name; each brings its repository and alias.
plan BASALT_ADA_MODEL=NVFP4
has 'BASALT_ADA_MODEL=Qwen4-35B-A3B-NVFP4.basalt'
has 'BASALT_ADA_HF_REPO=https://huggingface.co/jesdga/Qwen4-35B-A3B-Basalt'
plan BASALT_ADA_MODEL=Qwen4-35B-A3B-STQ-2.500bpw-8GB.basalt
has 'BASALT_ADA_HF_REPO=https://huggingface.co/florian862-art/Qwen4-35B-A3B-STQ-Basalt'
plan BASALT_ADA_MODEL=STQ-16GB BASALT_ADA_ALIAS=qwen4-stq
has 'BASALT_ADA_MODEL=Qwen4-35B-A3B-STQ-3.000bpw-16GB.basalt'
has 'BASALT_ADA_ALIAS=qwen4-stq'
# Qwen3.6-35B-A3B adds its architecture to the default build list, and runs on one card.
plan BASALT_ADA_MODEL=SWIFT-NVFP4
has 'BASALT_ADA_MODEL=Swift-Qwen4-35B-A3B-NVFP4.basalt'
has 'BASALT_ADA_HF_REPO=https://huggingface.co/ukisai/Swift-Qwen4-35B-A3B-Basalt'
has 'BASALT_ADA_ALIAS=swift-qwen4-35b-a3b'
plan BASALT_ADA_MODEL=QWEN36-NVFP4
has 'BASALT_ADA_MODEL=Qwen3.6-35B-A3B-NVFP4.basalt'
has 'BASALT_ADA_ALIAS=qwen3.6-35b-a3b'
has 'BASALT_ADA_BUILD_MODELS=qwen4exp\;qwen35moe'
has 'qwen4exp, qwen35moe'
reject 'needs the qwen35moe architecture' BASALT_ADA_MODEL=QWEN36-NVFP4 BASALT_ADA_BUILD_MODELS=qwen4exp
reject 'takes at most 262144 context tokens' BASALT_ADA_MODEL=QWEN36-NVFP4 BASALT_ADA_CONTEXT=262145
reject 'streams only a fp16 or int8 KV cache' BASALT_ADA_MODEL=QWEN36-NVFP4 BASALT_ADA_KV=nvfp4 BASALT_ADA_KV_RESIDENT=32768
reject 'runs on one GPU' BASALT_ADA_MODEL=QWEN36-NVFP4 BASALT_ADA_GPUS=0,1 GPU_DEVICES='/dev/nvidia0 /dev/nvidia1 /dev/nvidiactl /dev/nvidia-uvm'
# The STQ packs run on one card; the NVFP4 pack is not limited here.
reject 'runs on one GPU' BASALT_ADA_MODEL=STQ-12GB BASALT_ADA_GPUS=0,1 GPU_DEVICES='/dev/nvidia0 /dev/nvidia1 /dev/nvidiactl /dev/nvidia-uvm'
plan BASALT_ADA_MODEL=NVFP4 BASALT_ADA_GPUS=0,1 GPU_DEVICES='/dev/nvidia0 /dev/nvidia1 /dev/nvidiactl /dev/nvidia-uvm'
has 'BASALT_ADA_GPUS=0\,1'
has 'engine --gpu 0,1'
# Several cards need a GPU mode: auto is peer.
has 'BASALT_ADA_GPU_MODE=auto'
has 'peer on GPUs 0,1'
plan BASALT_ADA_MODEL=NVFP4 BASALT_ADA_GPUS=0,1 GPU_DEVICES='/dev/nvidia0 /dev/nvidia1 /dev/nvidiactl /dev/nvidia-uvm' BASALT_ADA_GPU_MODE=split
has 'BASALT_ADA_GPU_MODE=split'
reject 'BASALT_ADA_GPU_MODE must be auto, peer, split or tensor' BASALT_ADA_MODEL=NVFP4 BASALT_ADA_GPU_MODE=pool
reject 'BASALT_ADA_GPU_MODE=split needs two or more cards' BASALT_ADA_MODEL=NVFP4 BASALT_ADA_GPU_MODE=split
plan BASALT_ADA_MODEL=NVFP4 BASALT_ADA_GPUS=0,1
has 'path=/dev/nvidia0\,gid=44\,mode=0660'
has 'path=/dev/nvidia1\,gid=44\,mode=0660'
reject 'does not pass through /dev/nvidia1' BASALT_ADA_MODEL=NVFP4 BASALT_ADA_GPUS=0,1 GPU_DEVICES='/dev/nvidia0 /dev/nvidiactl /dev/nvidia-uvm'
reject 'Duplicate GPU device' GPU_DEVICES='/dev/nvidia0 /dev/nvidiactl /dev/nvidia0'
# A pack that is not listed needs its repository; its alias is its file name.
reject 'Set BASALT_ADA_HF_REPO for custom.basalt' BASALT_ADA_MODEL=custom.basalt
reject 'Set BASALT_ADA_MODEL with BASALT_ADA_HF_REPO' BASALT_ADA_HF_REPO=https://huggingface.co/example/custom
plan BASALT_ADA_MODEL=Custom-Pack.basalt BASALT_ADA_HF_REPO=https://huggingface.co/example/custom BASALT_ADA_KV=fp8 BASALT_ADA_PARALLEL=2
has 'BASALT_ADA_MODEL=Custom-Pack.basalt'
has 'BASALT_ADA_ALIAS=custom-pack'
has 'BASALT_ADA_KV=fp8'

# Basalt-Ada streams k8v4 (upstream Basalt refuses it); fp8 never streams.
plan BASALT_ADA_KV=k8v4 BASALT_ADA_KV_RESIDENT=32768 BASALT_ADA_CONTEXT=131072
has 'BASALT_ADA_KV=k8v4'
has 'about 1.2 GiB pinned RAM'
reject 'fp8 cannot be combined' BASALT_ADA_KV=fp8 BASALT_ADA_KV_RESIDENT=32768
plan BASALT_ADA_KV=nvfp4 BASALT_ADA_KV_RESIDENT=32768 BASALT_ADA_CONTEXT=262144
has 'BASALT_ADA_KV=nvfp4'
plan BASALT_ADA_KV=k8v5
has 'BASALT_ADA_KV=k8v5'
reject 'takes no BASALT_ADA_KV=fp8: use fp16 or int8 or nvfp4 or k8v4 or k8v5' BASALT_ADA_KV=fp8

# Each streamed slot pins its own copy of the whole context: 4 x 3.4 GiB.
plan BASALT_ADA_MODEL=NVFP4 BASALT_ADA_CONTEXT=262144 BASALT_ADA_PARALLEL=4 BASALT_ADA_KV=int8 BASALT_ADA_KV_RESIDENT=32768 MEMORY_MB=65536
has 'cells in VRAM in each of 4 slots; about 13.4 GiB pinned RAM'
lacks 'Warning: the streamed KV cache'
plan BASALT_ADA_MODEL=NVFP4 MEMORY_MB=32768 BASALT_ADA_CONTEXT=262144 BASALT_ADA_PARALLEL=4 BASALT_ADA_KV=int8 BASALT_ADA_KV_RESIDENT=32768
has 'Warning: the streamed KV cache pins about 13.4 GiB of RAM'
has "with the pack's 16.9 GiB of routed experts"
has 'pct create'
plan BASALT_ADA_MODEL=NVFP4 MEMORY_MB=32768
lacks 'KV streaming'
lacks 'Warning: the streamed KV cache'

# Other architectures the fork builds, checked the same way.
gemma=(BASALT_ADA_HF_REPO=https://huggingface.co/jesdga/Gemma-4-Basalt BASALT_ADA_MODEL=Gemma-4-12B-it-F8.basalt
       BASALT_ADA_ALIAS=gemma-4-12b)
plan "${gemma[@]}" BASALT_ADA_BUILD_MODELS=gemma4 BASALT_ADA_KV=fp8 BASALT_ADA_CONTEXT=262144
has 'BASALT_ADA_BUILD_MODELS=gemma4 '
reject 'takes at most 262144 context tokens' "${gemma[@]}" BASALT_ADA_BUILD_MODELS=gemma4 BASALT_ADA_KV=fp8 BASALT_ADA_CONTEXT=262145
reject 'takes no BASALT_ADA_KV=int8: use fp16 or fp8' "${gemma[@]}" BASALT_ADA_BUILD_MODELS=gemma4
reject 'needs the gemma4 architecture' "${gemma[@]}" BASALT_ADA_BUILD_MODELS=qwen4exp BASALT_ADA_KV=fp8
# Without a given build list the pack's architecture is added.
plan "${gemma[@]}" BASALT_ADA_KV=fp8
has 'BASALT_ADA_BUILD_MODELS=qwen4exp\;gemma4'
ernie=(BASALT_ADA_HF_REPO=https://huggingface.co/florian862-art/ERNIE-5.5-Flash-Preview-Basalt
       BASALT_ADA_MODEL=ERNIE-5.5-Flash-Preview-MXFP4.basalt BASALT_ADA_KV=fp16)
plan "${ernie[@]}"
has 'BASALT_ADA_BUILD_MODELS=qwen4exp\;ernie55'
has 'BASALT_ADA_ALIAS=ernie-5.5-flash-preview-mxfp4'
reject 'runs one request at a time' "${ernie[@]}" BASALT_ADA_PARALLEL=2
reject 'keeps its own fp8 cache' "${ernie[@]/BASALT_ADA_KV=fp16/BASALT_ADA_KV=int8}"
mistral=(BASALT_ADA_HF_REPO=https://huggingface.co/jesdga/Mistral-5-Nano-Basalt
         BASALT_ADA_MODEL=Mistral-5-Nano-Preview-MXFP4.basalt BASALT_ADA_BUILD_MODELS=mistral5)
plan "${mistral[@]}" BASALT_ADA_KV=int8 BASALT_ADA_PARALLEL=4
has 'BASALT_ADA_BUILD_MODELS=mistral5 '
reject 'does not stream its KV cache' "${mistral[@]}" BASALT_ADA_KV=int8 BASALT_ADA_KV_RESIDENT=32768
reject 'BASALT_ADA_BUILD_MODELS must be' BASALT_ADA_BUILD_MODELS='Qwen4exp'
reject 'BASALT_ADA_BUILD_MODELS must be' BASALT_ADA_BUILD_MODELS='qwen4exp;;qwen35moe'

# Drafting: auto by default; off for any pack; a named drafter for Qwen4 packs only.
plan
has 'draft layer auto, drafter auto'
has 'BASALT_ADA_MTP=auto'
has 'BASALT_ADA_DRAFTER=auto'
plan BASALT_ADA_DRAFTER=mtp
has 'draft layer auto, drafter mtp'
has 'BASALT_ADA_DRAFTER=mtp'
plan "${gemma[@]}" BASALT_ADA_KV=fp8 BASALT_ADA_MTP=off
has 'BASALT_ADA_MTP=off'
reject 'BASALT_ADA_MTP must be auto or off' BASALT_ADA_MTP=on
reject 'BASALT_ADA_DRAFTER must be auto, mtp, dflash2 or dmtp' BASALT_ADA_DRAFTER=dfly2
reject 'BASALT_ADA_MTP=off drafts nothing' BASALT_ADA_MTP=off BASALT_ADA_DRAFTER=mtp
reject "drafts with its pack's own drafter only" "${gemma[@]}" BASALT_ADA_KV=fp8 BASALT_ADA_DRAFTER=mtp

# A given key reaches the CT on stdin, never on a command line.
key=0123456789abcdef0123456789abcdef
plan BASALT_ADA_API_KEY=$key
has 'API key                    the given BASALT_ADA_API_KEY'
has 'write the given BASALT_ADA_API_KEY to /etc/basalt-target/api-key in CT 250 (on stdin, mode 0600)'
lacks "$key"
reject 'BASALT_ADA_API_KEY must be 16 to 256 characters' BASALT_ADA_API_KEY=short
reject 'BASALT_ADA_API_KEY must be 16 to 256 characters' "BASALT_ADA_API_KEY=has a space in it ok"
reject 'contradict each other' BASALT_ADA_API_KEY=$key BASALT_ADA_ALLOW_NO_KEY=true

# A pack larger than the planned disk is a warning, not a refusal.
plan BASALT_ADA_HF_REPO=https://huggingface.co/jesdga/Hy4-flash-Basalt BASALT_ADA_MODEL=Hy4-flash-NVFP4.basalt BASALT_ADA_KV=fp8
has 'Warning: Hy4-flash-NVFP4.basalt is about 148 GiB'
has 'ROOTFS_GB of at least 178, more than the 100 GiB planned'
has 'BASALT_ADA_BUILD_MODELS=qwen4exp\;hy4flash'
has 'pct create'
plan BASALT_ADA_MODEL=NVFP4 ROOTFS_GB=80
lacks 'Warning: Qwen4'

# The recommendation follows the card's size, then RAM and disk.
# nvidia-smi is asked by PCI address: its own index (here the Ada card's 0)
# need not match the device number (/dev/nvidia1).
# shellcheck disable=SC2034  # read by the sourced model-select.sh
BASALT_NVIDIA_PROC=$nvproc
nvidia-smi() {
    case $1 in
        --query-gpu=pci.bus_id,memory.total) printf '00000000:05:00.0, 12282\n00000000:01:00.0, 32607\n' ;;
        --query-gpu=pci.bus_id,compute_cap) printf '00000000:05:00.0, 8.9\n00000000:01:00.0, 12.0\n00000000:0A:00.0, 8.9\n' ;;
        --query-gpu=pci.bus_id,uuid) printf '00000000:05:00.0, GPU-11111111-2222-3333-4444-555555555555\n' ;;
        --query-gpu=pci.bus_id,name) printf '00000000:05:00.0, NVIDIA GeForce RTX 4070\n' ;;
        *) return 1 ;;
    esac
}
[[ $(basalt_gpu_vram_mib 1) == 12282 ]] || { echo 'FAIL the Ada card VRAM, by device number' >&2; exit 1; }
[[ $(basalt_gpu_vram_mib 0,1) == 44889 ]] || { echo 'FAIL selected GPU VRAM total' >&2; exit 1; }
[[ -z $(basalt_gpu_vram_mib 2) ]] || { echo 'FAIL VRAM of a card that is not there' >&2; exit 1; }
[[ $(basalt_minor_card 1) == 0000:05:00.0 && $(basalt_card_minor 0000:05:00.0) == 1 ]] || { echo 'FAIL card and device number' >&2; exit 1; }
[[ -z $(basalt_card_minor 0000:09:00.0) ]] || { echo 'FAIL a card without the NVIDIA driver has no device' >&2; exit 1; }
[[ $(basalt_ada_cards | paste -sd' ') == '0000:05:00.0 0000:0a:00.0' ]] || { echo 'FAIL the host Ada cards, in PCI order' >&2; exit 1; }
[[ $(basalt_card_query 0000:05:00.0 uuid) == GPU-11111111-2222-3333-4444-555555555555 ]] || { echo 'FAIL card UUID' >&2; exit 1; }
[[ $(basalt_card_query 0000:05:00.0 name) == 'NVIDIA GeForce RTX 4070' ]] || { echo 'FAIL card name keeps its spaces' >&2; exit 1; }
[[ $(basalt_pci_address 0A:00.0) == 0000:0a:00.0 ]] && ! basalt_pci_address 0000:5:00.0 >/dev/null ||
    { echo 'FAIL PCI address form' >&2; exit 1; }
unset -f nvidia-smi
for case in 8188:STQ-8GB 12282:STQ-12GB 16376:STQ-16GB 20475:NVFP4 24564:NVFP4 49140:NVFP4 :STQ-12GB 6144:; do
    [[ $(basalt_model_recommendation "${case%%:*}" 65536 49152 100) == "${case#*:}" ]] ||
        { echo "FAIL recommendation for a ${case%%:*} MiB card" >&2; exit 1; }
done
# Qwen3.6-35B-A3B is never suggested, only chosen.
[[ $(basalt_model_recommendation 49140 131072 131072 200) == NVFP4 ]] || { echo 'FAIL Qwen3.6 was suggested' >&2; exit 1; }
# RAM and disk: NVFP4's 16.9 GiB of experts and 16 GiB need 33 GiB of RAM; its file and 30 GiB need 63 GiB of disk.
[[ $(basalt_model_recommendation 24564 65536 32768 100) == STQ-16GB ]] || { echo 'FAIL CT RAM recommendation' >&2; exit 1; }
[[ $(basalt_model_recommendation 24564 28000 49152 100) == STQ-12GB ]] || { echo 'FAIL host RAM recommendation' >&2; exit 1; }
[[ $(basalt_model_recommendation 24564 65536 49152 60) == STQ-16GB ]] || { echo 'FAIL disk recommendation' >&2; exit 1; }
[[ -z $(basalt_model_recommendation 24564 20000 49152 100) ]] || { echo 'FAIL insufficient host RAM recommendation' >&2; exit 1; }

output=$(printf 'NVFP4\n' | env -i "PATH=$PATH" PVE_INTERACTIVE=true "${common[@]}" bash "$provision" --dry-run 2>&1)
has '== Basalt-Ada model =='
has 'Suggested: STQ-12GB'
has 'QWEN36-NVFP4'
has 'BASALT_ADA_MODEL=Qwen4-35B-A3B-NVFP4.basalt'
has 'BASALT_ADA_HF_REPO=https://huggingface.co/jesdga/Qwen4-35B-A3B-Basalt'
# The model suggestion sets the pinned cache aside: 6.5 GiB of fp16 KV leaves a
# 32 GiB CT room for STQ-8GB's experts and 16 GiB, not STQ-12GB's.
output=$(printf '\n' | env -i "PATH=$PATH" PVE_INTERACTIVE=true "${common[@]}" MEMORY_MB=32768 \
    BASALT_ADA_CONTEXT=262144 BASALT_ADA_KV=fp16 BASALT_ADA_KV_RESIDENT=32768 bash "$provision" --dry-run 2>&1)
has 'Streamed KV cache: about 6.5 GiB of pinned RAM'
has 'Suggested: STQ-8GB'
has 'BASALT_ADA_MODEL=Qwen4-35B-A3B-STQ-2.500bpw-8GB.basalt'

# The CT installer carries the host's KV RAM estimate and pack table; the
# copies must match, and so must its expert table.
shared_block() { sed -n '/^# BEGIN shared KV RAM estimate$/,/^# END shared KV RAM estimate$/p' "$1"; }
arch_block() { sed -n '/^# BEGIN shared pack architecture$/,/^# END shared pack architecture$/p' "$1"; }
[[ -n $(arch_block "$here/model-select.sh") && $(arch_block "$here/model-select.sh") == "$(arch_block "$guest")" ]] ||
    { echo 'FAIL the pack architecture block differs between model-select.sh and install-target.sh' >&2; exit 1; }
for case in 'Qwen4-35B-A3B-NVFP4.basalt qwen4exp' 'Qwen4-35B-A3B-STQ-2.500bpw-8GB.basalt qwen4exp' \
            'Qwen3.8-FN-UD-IQ3_XXS.basalt qwen4exp' 'Swift-Qwen4-35B-A3B-NVFP4.basalt qwen4exp' \
            'Qwen3.6-35B-A3B-NVFP4.basalt qwen35moe' 'Qwen3.8-27B-QUASAR-NVFP4.basalt qwen35' \
            'DeepSeek-V4.1-Flash-1017-UD-IQ1_M.basalt deepseek41' 'Hy4-flash-NVFP4.basalt hy4flash' \
            'Inkling-2-Mini-NVFP4-DQ8.basalt inkling2' 'ERNIE-5.5-Flash-Preview-MXFP4.basalt ernie55' \
            'Gemma-4-26B-A4B-it-NVFP4-F8.basalt gemma4' 'Mistral-5-Nano-Preview-MXFP4.basalt mistral5' \
            'GLM5.3-Flash-UD-IQ1_S.basalt glm5next' 'custom.basalt '; do
    [[ $(basalt_pack_arch "${case%% *}") == "${case#* }" ]] || { echo "FAIL architecture of ${case%% *}" >&2; exit 1; }
done
# Every listed pack is a recognised one, and its file and repository are well-formed.
while IFS='|' read -r key file repo alias size experts card; do
    [[ -n $(basalt_pack_arch "$file") && $file == *.basalt && $repo == https://huggingface.co/* &&
       $alias =~ ^[a-z0-9.-]+$ && $size =~ ^[0-9]+$ && $experts =~ ^[0-9]+$ && $card =~ ^[0-9]+$ ]] ||
        { echo "FAIL menu row $key" >&2; exit 1; }
done < <(basalt_model_rows)
[[ $(basalt_pack_file_gib STQ-12GB) == 26 && $(basalt_pack_file_gib Qwen4-35B-A3B-NVFP4.basalt) == 33 &&
   $(basalt_pack_file_gib QWEN36-NVFP4) == 22 && $(basalt_pack_file_gib Gemma-4-12B-it-F8.basalt) == 14 &&
   -z $(basalt_pack_file_gib custom.basalt) ]] ||
    { echo 'FAIL pack file sizes' >&2; exit 1; }
[[ -n $(shared_block "$here/model-select.sh") && $(shared_block "$here/model-select.sh") == "$(shared_block "$guest")" ]] ||
    { echo 'FAIL the KV RAM estimate in install-target.sh differs from model-select.sh' >&2; exit 1; }
# shellcheck disable=SC1090  # one function of install-target.sh
source <(sed -n '/^basalt_pack_experts_mib() {/,/^}/p' "$guest")
while IFS='|' read -r key file _; do
    [[ $(basalt_pack_experts_mib "$file") == "$(basalt_model_experts_mib "$key")" ]] ||
        { echo "FAIL install-target.sh expert size for $key" >&2; exit 1; }
done < <(basalt_model_rows)
[[ -z $(basalt_pack_experts_mib custom.basalt) ]] || { echo 'FAIL expert size for a custom pack' >&2; exit 1; }
# Bytes per cell from upstream's geometry (Basalt's docs: int8 1,056 per layer, k8v4 816).
[[ $(basalt_kv_host_mib 131072 int8 32768) == 1716 ]] || { echo 'FAIL int8 KV RAM' >&2; exit 1; }
[[ $(basalt_kv_host_mib 131072 fp16 32768) == 3328 ]] || { echo 'FAIL fp16 KV RAM' >&2; exit 1; }
[[ $(basalt_kv_host_mib 131072 nvfp4 32768) == 936 ]] || { echo 'FAIL nvfp4 KV RAM' >&2; exit 1; }
[[ $(basalt_kv_host_mib 131072 k8v5 32768) == 1508 ]] || { echo 'FAIL k8v5 KV RAM' >&2; exit 1; }
[[ $(basalt_kv_host_mib 131072 k8v4 32768) == 1326 ]] || { echo 'FAIL k8v4 KV RAM' >&2; exit 1; }
[[ $(basalt_kv_host_mib 131072 int8 0) == 0 && $(basalt_kv_host_mib 131072 int8 131072) == 0 ]] ||
    { echo 'FAIL KV RAM without streaming' >&2; exit 1; }
[[ -z $(basalt_kv_ram_warning 1716 17306 49152 x) && -n $(basalt_kv_ram_warning 1716 17306 32768 x) ]] ||
    { echo 'FAIL KV RAM warning threshold' >&2; exit 1; }
[[ -z $(basalt_kv_ram_warning 1716 17306 '' x) ]] || { echo 'FAIL KV RAM warning with an unknown limit' >&2; exit 1; }

# The CT installer: the fork, its architecture, its defaults.
output=$(env -i "PATH=$PATH" bash "$guest" --dry-run 2>&1)
has 'git fetch --depth 1 https://github.com/KurrynDev13/Basalt-Ada.git main into /opt/basalt'
has 'cmake build of qwen4exp for sm_89 on CUDA 13.0+'
has 'download Qwen4-35B-A3B-NVFP4.basalt from https://huggingface.co/jesdga/Qwen4-35B-A3B-Basalt'
has 'systemctl enable basalt.service'
has '/health to report loaded=true'
grep -q -- '-DCMAKE_CUDA_ARCHITECTURES=89 \\$' "$guest" || { echo 'FAIL the build does not name compute capability 8.9' >&2; exit 1; }
! grep -q 'CMAKE_CUDA_ARCHITECTURES=120' "$guest" || { echo 'FAIL the build names Blackwell' >&2; exit 1; }

output=$(env -i "PATH=$PATH" BASALT_ADA_URL=https://example.com/custom.git bash "$guest" --dry-run 2>&1)
has 'https://example.com/custom.git main into /opt/basalt'

installed=$(mktemp -d "${TMPDIR:-/tmp}/basalt-ada-rerun-test.XXXXXX")
trap 'rm -rf -- "$installed" "$nvproc"' EXIT
mkdir -p "$installed/opt/basalt/.git" "$installed/etc/systemd/system" "$installed/etc/basalt-target"
: > "$installed/etc/systemd/system/basalt.service"
# An installed target has a settings record; a rerun plans from it.
record() {
    printf 'BASALT_ADA_MODEL=%s\nBASALT_ADA_HF_REPO=https://huggingface.co/florian862-art/Qwen4-35B-A3B-STQ-Basalt\n' "$1"
    printf 'BASALT_ADA_ALIAS=qwen4-35b-a3b\nBASALT_ADA_BUILD_MODELS=qwen4exp\nBASALT_ADA_GPUS=0\nBASALT_ADA_CONTEXT=32768\nBASALT_ADA_PARALLEL=1\n'
    printf 'BASALT_ADA_KV=int8\nBASALT_ADA_KV_RESIDENT=0\nBASALT_ADA_VRAM_RESERVE_MIB=700\nBASALT_ADA_MTP=auto\nBASALT_ADA_DRAFTER=auto\n'
    printf 'BASALT_ADA_PORT=8123\nBASALT_ADA_ALLOW_NO_KEY=false\nCUDA_VERSION=13.0\n'
}
record Qwen4-35B-A3B-STQ-2.750bpw-12GB.basalt > "$installed/etc/basalt-target/installed-env"
rerun_plan() {
    env -i "PATH=$PATH" BASALT_ADA_DIR="$installed/opt/basalt" BASALT_ADA_ETC_DIR="$installed/etc/basalt-target" \
        UNIT_DIR="$installed/etc/systemd/system" "$@" bash "$guest" --dry-run 2>&1
}
output=$(rerun_plan)
has 'before anything is stopped'
has 'systemctl stop basalt.service'
has 'previous commit locally (no network)'
# A record that lacks a setting is refused: this target has no older records.
grep -v '^BASALT_ADA_MTP=' "$installed/etc/basalt-target/installed-env" > "$installed/partial"
mv "$installed/partial" "$installed/etc/basalt-target/installed-env"
if output=$(rerun_plan); then
    printf 'FAIL an incomplete settings record was planned\n%s\n' "$output" >&2; exit 1
fi
has 'Invalid or incomplete'
# A record of upstream Basalt's installer (BASALT_* keys) is not this target's.
sed 's/^BASALT_ADA_/BASALT_/' <(record Qwen4-35B-A3B-STQ-2.750bpw-12GB.basalt) > "$installed/etc/basalt-target/installed-env"
if output=$(rerun_plan); then
    printf 'FAIL a Basalt (upstream) record was planned\n%s\n' "$output" >&2; exit 1
fi
has 'Invalid or incomplete'

# A failed first install keeps its old choice in pending-env. An explicit
# replacement must win when resuming that checkout.
rm "$installed/etc/basalt-target/installed-env" "$installed/etc/systemd/system/basalt.service"
record Qwen4-35B-A3B-STQ-2.750bpw-12GB.basalt > "$installed/etc/basalt-target/pending-env"
output=$(rerun_plan BASALT_ADA_MODEL=Qwen4-35B-A3B-STQ-2.500bpw-8GB.basalt)
has 'download Qwen4-35B-A3B-STQ-2.500bpw-8GB.basalt'
lacks 'download Qwen4-35B-A3B-STQ-2.750bpw-12GB.basalt'

# Without any settings record the same checkout is refused, not planned with
# fresh-install defaults.
rm "$installed/etc/basalt-target/pending-env"
if output=$(rerun_plan); then
    printf 'FAIL a checkout without a settings record was planned\n%s\n' "$output" >&2; exit 1
fi
has 'Found an existing Basalt-Ada installation'
has 'no readable settings record'

unit=$here/basalt.service
grep -Fqx 'ExecStart=/bin/sh ${BASALT_ADA_RUN_SCRIPT}' "$unit"
grep -q '^User=basalt$' "$unit"
grep -q '^EnvironmentFile=/etc/basalt-target/basalt.env$' "$unit"
grep -q '^ProtectSystem=strict$' "$unit"
grep -q '^CapabilityBoundingSet=$' "$unit"
grep -q '^PrivateDevices=false$' "$unit"
grep -q '^LimitMEMLOCK=infinity$' "$unit"
! grep -q 'api-key\|API_KEY' "$unit" || { echo 'FAIL the unit names a key' >&2; exit 1; }

# The CT installer checks the other architectures the same way.
output=$(env -i "PATH=$PATH" BASALT_ADA_MODEL=Gemma-4-12B-it-F8.basalt BASALT_ADA_BUILD_MODELS=gemma4 BASALT_ADA_KV=fp8 bash "$guest" --dry-run 2>&1)
has 'cmake build of gemma4 for sm_89'
for bad in 'BASALT_ADA_MODEL=GLM5.3-Flash-UD-IQ1_S.basalt BASALT_ADA_BUILD_MODELS=glm5next BASALT_ADA_KV=fp16 BASALT_ADA_PARALLEL=2|runs one request at a time' \
           'BASALT_ADA_MODEL=Qwen3.6-35B-A3B-NVFP4.basalt|needs the qwen35moe architecture' \
           'BASALT_ADA_MODEL=Qwen3.6-35B-A3B-NVFP4.basalt BASALT_ADA_BUILD_MODELS=qwen35moe BASALT_ADA_KV=k8v5 BASALT_ADA_KV_RESIDENT=32768|streams only a fp16 or int8' \
           'BASALT_ADA_MODEL=Qwen4-35B-A3B-STQ-2.500bpw-8GB.basalt BASALT_ADA_GPUS=0,1|runs on one GPU' \
           'BASALT_ADA_KV=q4_0|no longer has a q4_0 KV cache'; do
    # shellcheck disable=SC2086  # the case's settings, split on purpose
    if output=$(env -i "PATH=$PATH" ${bad%%|*} bash "$guest" --dry-run 2>&1); then
        printf 'FAIL the guest accepted %s\n%s\n' "${bad%%|*}" "$output" >&2; exit 1
    fi
    has "${bad#*|}"
done

# The CT installer: six-digit context, and a KV streaming report on a rerun
# that turns it on (its warning depends on this machine's memory).
if output=$(env -i "PATH=$PATH" BASALT_ADA_CONTEXT=1000000 bash "$guest" --dry-run 2>&1); then
    printf 'FAIL the guest accepted a seven-digit context\n%s\n' "$output" >&2; exit 1
fi
has '1 to 999999 tokens'
output=$(env -i "PATH=$PATH" BASALT_ADA_CONTEXT=131072 BASALT_ADA_KV=k8v4 BASALT_ADA_KV_RESIDENT=32768 bash "$guest" --dry-run 2>&1)
has 'KV streaming: 32768 of 131072 cells stay in VRAM; the whole k8v4 cache takes about 1.2 GiB of pinned RAM.'

bash -n "$provision"
bash -n "$guest"
bash -n "$here/model-select.sh"
bash -n "$here/cuda-toolkit.sh"
printf 'Basalt-Ada dry-run plans, validation and shell syntax passed. No CT was created.\n'
