#!/usr/bin/env bash
# Check the provisioning plan without Proxmox, a GPU, root or downloads.
set -Eeuo pipefail
exec </dev/null
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
provision=$here/provision-lxc.sh
guest=$here/install-target.sh
source "$here/model-select.sh"
common=(CT_ID=250 TEMPLATE=local:vztmpl/debian-13-standard_13.1-2_amd64.tar.zst CUDA_VERSION=13.1
        STORAGE=local-lvm IP_CIDR=192.0.2.80/24 GATEWAY=192.0.2.1)

has() { [[ $output == *"$1"* ]] || { printf 'FAIL missing %s\n%s\n' "$1" "$output" >&2; exit 1; }; }
lacks() { [[ $output != *"$1"* ]] || { printf 'FAIL unexpected %s\n%s\n' "$1" "$output" >&2; exit 1; }; }
plan() { output=$(env -i "PATH=$PATH" "${common[@]}" "$@" bash "$provision" --dry-run 2>&1); }
reject() {
    local reason=$1; shift
    if output=$(env -i "PATH=$PATH" "${common[@]}" "$@" bash "$provision" --dry-run 2>&1); then
        printf 'FAIL accepted invalid setting\n%s\n' "$output" >&2; exit 1
    fi
    has "$reason"
    lacks '+ pct create '
}

plan
has '--unprivileged 1'
has '--tags ai\;ai-model\;osr-target\;basalt'
has '--features nesting=1'
has '--memory 131072'
has '--rootfs local-lvm:200'
has 'lxc.prlimit.memlock: unlimited'
has 'path=/dev/nvidia0\,gid=44\,mode=0660'
has 'cuda-toolkit.sh'
has 'nvidia-guest-install.sh lxc'
has 'DRIVER_VERSION='; has 'confirm CT 250 sees host NVIDIA driver'
has 'bash /root/basalt-target-deploy/install-target.sh'
has 'BASALT_MODEL=Qwen3.8-FN-UD-IQ3_XXS.basalt'
has 'BASALT_CONTEXT=65536'
has 'BASALT_PARALLEL=1'
has 'BASALT_KV=fp16'
has 'BASALT_KV_RESIDENT=0'
has 'BASALT_VRAM_RESERVE_MIB=700'
has 'Router registration: set the Basalt key, then add basalt://<CT-address>'
plan BASALT_API_KEY=0123456789abcdef0123456789abcdef
has 'write the given BASALT_API_KEY to /etc/basalt-target/api-key in CT 250'
lacks '0123456789abcdef0123456789abcdef'
reject 'BASALT_API_KEY must be 16 to 256 characters' BASALT_API_KEY=short
reject 'BASALT_API_KEY and BASALT_ALLOW_NO_KEY=true contradict' BASALT_API_KEY=0123456789abcdef BASALT_ALLOW_NO_KEY=true
plan NVIDIA_DRIVER_VERSION=590.48.01
has 'DRIVER_VERSION=590.48.01'
reject 'CUDA 13 needs NVIDIA driver 580 or newer' NVIDIA_DRIVER_VERSION=575.64.05

plan BASALT_PORT=11434 CUDA_VERSION=13.1 IP_CIDR=dhcp GATEWAY=
has 'BASALT_PORT=11434'
has 'CUDA_VERSION=13.1'
lacks 'gw='

reject 'CT_ID' CT_ID=99
reject 'BASALT_GPUS' BASALT_GPUS=none
reject 'BASALT_MODEL' BASALT_MODEL='../wrong.basalt'
reject 'BASALT_CONTEXT' BASALT_CONTEXT=0
reject 'at most 999999 tokens' BASALT_CONTEXT=1000000
plan BASALT_MODEL=UD-IQ3_XXS BASALT_CONTEXT=999999
has 'BASALT_CONTEXT=999999'
reject 'BASALT_KV' BASALT_KV=bad
reject 'BASALT_PARALLEL must be 1 to 64' BASALT_PARALLEL=65
reject 'BASALT_PARALLEL must be 1 to 64' BASALT_PARALLEL=0
# Current Basalt serves slots in every KV format, each with the whole context.
plan BASALT_PARALLEL=64
has 'BASALT_PARALLEL=64'
plan BASALT_PARALLEL=4
has 'BASALT_PARALLEL=4'
has 'BASALT_KV=fp16'
reject 'no greater than BASALT_CONTEXT' BASALT_CONTEXT=32768 BASALT_PARALLEL=4 BASALT_KV=int8 BASALT_KV_RESIDENT=65536
plan BASALT_CONTEXT=65536 BASALT_PARALLEL=4 BASALT_KV=int8 BASALT_KV_RESIDENT=32768
has 'BASALT_KV_RESIDENT=32768'
# Each streamed slot pins its own copy of the whole context: 4 x 3.4 GiB.
plan BASALT_MODEL=UD-IQ3_XXS BASALT_CONTEXT=262144 BASALT_PARALLEL=4 BASALT_KV=int8 BASALT_KV_RESIDENT=32768
has 'BASALT_PARALLEL=4'
has 'cells in VRAM in each of 4 slots; about 13.4 GiB pinned RAM'
lacks 'Warning: the streamed KV cache'
plan BASALT_MODEL=UD-IQ3_XXS MEMORY_MB=65536 BASALT_CONTEXT=262144 BASALT_PARALLEL=4 BASALT_KV=int8 BASALT_KV_RESIDENT=32768
has 'Warning: the streamed KV cache pins about 13.4 GiB of RAM'
reject 'BASALT_KV_RESIDENT' BASALT_KV_RESIDENT=1000
reject 'BASALT_VRAM_RESERVE_MIB' BASALT_VRAM_RESERVE_MIB=127
plan BASALT_VRAM_RESERVE_MIB=2048
has 'BASALT_VRAM_RESERVE_MIB=2048'
reject 'cannot be combined' BASALT_KV=k8v4 BASALT_KV_RESIDENT=32768
# Basalt's Qwen KV formats since 2026-12-12: nvfp4 and k8v5 stream; q4_0 is gone.
plan BASALT_MODEL=UD-IQ3_XXS BASALT_KV=nvfp4 BASALT_KV_RESIDENT=32768 BASALT_CONTEXT=262144
has 'BASALT_KV=nvfp4'
plan BASALT_MODEL=UD-IQ3_XXS BASALT_KV=k8v5 BASALT_KV_RESIDENT=32768 BASALT_CONTEXT=262144
has 'BASALT_KV=k8v5'
reject 'Basalt no longer has a q4_0 KV cache (removed 2026-12-12): set BASALT_KV=nvfp4' BASALT_KV=q4_0

# The engine build list: qwen4exp by default; DeepSeek-V4.1-Flash needs
# deepseek41, its own fp8 cache (BASALT_KV=fp16) and no streaming.
plan BASALT_MODEL=UD-IQ3_XXS
has 'Engine models'
has 'BASALT_BUILD_MODELS=qwen4exp'
deepseek=(BASALT_HF_REPO=https://huggingface.co/jesdga/DeepSeek-V4.1-Flash-1017-Basalt
          BASALT_MODEL=DeepSeek-V4.1-Flash-1017-UD-IQ1_M.basalt BASALT_ALIAS=deepseek-v4.1-flash)
plan "${deepseek[@]}" BASALT_BUILD_MODELS=qwen4exp,deepseek41 ROOTFS_GB=300
has 'qwen4exp, deepseek41'
has 'BASALT_MODEL=DeepSeek-V4.1-Flash-1017-UD-IQ1_M.basalt'
has 'deepseek41'
lacks 'Warning: DeepSeek'
plan "${deepseek[@]}" BASALT_BUILD_MODELS=all ROOTFS_GB=300
has 'BASALT_BUILD_MODELS=all'
reject 'needs the deepseek41 architecture' "${deepseek[@]}" ROOTFS_GB=300
has 'BASALT_BUILD_MODELS=qwen4exp,deepseek41'
reject 'needs the qwen4exp architecture' BASALT_BUILD_MODELS=deepseek41
reject 'takes no BASALT_KV=int8' "${deepseek[@]}" BASALT_BUILD_MODELS=deepseek41 BASALT_KV=int8 ROOTFS_GB=300
reject 'does not stream its KV cache' "${deepseek[@]}" BASALT_BUILD_MODELS=deepseek41 BASALT_KV_RESIDENT=32768 BASALT_CONTEXT=65536 ROOTFS_GB=300
reject 'BASALT_BUILD_MODELS must be' BASALT_BUILD_MODELS='Qwen4exp'
reject 'BASALT_BUILD_MODELS must be' BASALT_BUILD_MODELS='qwen4exp;;deepseek41'
# Hy4-flash: fp16 or fp8, several requests, no streaming.
# shellcheck disable=SC2054  # BASALT_BUILD_MODELS's value is a comma list, one element
hy4=(BASALT_HF_REPO=https://huggingface.co/jesdga/Hy4-flash-Basalt BASALT_MODEL=Hy4-flash-NVFP4.basalt
     BASALT_ALIAS=hy4-flash BASALT_BUILD_MODELS=qwen4exp,hy4flash)
plan "${hy4[@]}" BASALT_KV=fp8 BASALT_PARALLEL=4
has 'qwen4exp, hy4flash'
has 'BASALT_KV=fp8'
has 'BASALT_PARALLEL=4'
lacks 'Warning: Hy4'
reject 'takes no BASALT_KV=int8: use fp16 or fp8' "${hy4[@]}" BASALT_KV=int8
reject 'does not stream its KV cache' "${hy4[@]}" BASALT_CONTEXT=65536 BASALT_KV_RESIDENT=32768
reject 'needs the hy4flash architecture' "${hy4[@]}" BASALT_BUILD_MODELS=qwen4exp
# Gemma 4: fp16 or fp8, up to 262,144 tokens.
gemma=(BASALT_HF_REPO=https://huggingface.co/jesdga/Gemma-4-Basalt BASALT_MODEL=Gemma-4-26B-A4B-it-NVFP4-F8.basalt
       BASALT_ALIAS=gemma-4-26b-a4b BASALT_BUILD_MODELS=gemma4)
plan "${gemma[@]}" BASALT_KV=fp8 BASALT_CONTEXT=262144
has 'BASALT_CONTEXT=262144'
has 'BASALT_BUILD_MODELS=gemma4'
reject 'takes at most 262144 context tokens' "${gemma[@]}" BASALT_CONTEXT=262145
reject 'takes no BASALT_KV=k8v5' "${gemma[@]}" BASALT_KV=k8v5
# Inkling 2 Mini: fp16, fp8, int8 or nvfp4, several requests, no streaming.
inkling=(BASALT_HF_REPO=https://huggingface.co/jesdga/Inkling-2-Mini-Basalt BASALT_MODEL=Inkling-2-Mini-NVFP4-MX8.basalt
         BASALT_ALIAS=inkling-2-mini BASALT_BUILD_MODELS=inkling2)
plan "${inkling[@]}" BASALT_KV=nvfp4 BASALT_PARALLEL=4 BASALT_CONTEXT=999999
has 'BASALT_BUILD_MODELS=inkling2'
has 'BASALT_MODEL=Inkling-2-Mini-NVFP4-MX8.basalt'
has 'BASALT_KV=nvfp4'
has 'BASALT_PARALLEL=4'
lacks 'Warning: Inkling'
plan "${inkling[@]}" BASALT_KV=int8
plan "${inkling[@]}" BASALT_KV=fp8
reject 'takes no BASALT_KV=k8v4: use fp16 or fp8 or int8 or nvfp4' "${inkling[@]}" BASALT_KV=k8v4
reject 'does not stream its KV cache' "${inkling[@]}" BASALT_KV_RESIDENT=32768
reject 'needs the inkling2 architecture' "${inkling[@]}" BASALT_BUILD_MODELS=qwen4exp
reject "drafts with its pack's own drafter only" "${inkling[@]}" BASALT_DRAFTER=dflash2
# Mistral 5 Nano: its own fp8 (BASALT_KV=fp16 passes none), fp8 or int8; it has
# no fp16 or nvfp4 cache and streams only as --kv-resident host.
mistral=(BASALT_HF_REPO=https://huggingface.co/jesdga/Mistral-5-Nano-Basalt BASALT_MODEL=Mistral-5-Nano-Preview-MXFP4.basalt
         BASALT_ALIAS=mistral-5-nano-95b BASALT_BUILD_MODELS=mistral5)
plan "${mistral[@]}" BASALT_PARALLEL=4 BASALT_MTP=off
has 'BASALT_BUILD_MODELS=mistral5'
has 'BASALT_MODEL=Mistral-5-Nano-Preview-MXFP4.basalt'
has 'BASALT_MTP=off'
lacks 'Warning: Mistral'
plan "${mistral[@]}" BASALT_KV=int8
has 'BASALT_KV=int8'
reject 'takes no BASALT_KV=nvfp4: use fp16 or fp8 or int8 (fp16 passes no --kv, which keeps its own fp8 cache)' "${mistral[@]}" BASALT_KV=nvfp4
reject 'does not stream its KV cache' "${mistral[@]}" BASALT_KV_RESIDENT=32768
reject 'needs the mistral5 architecture' "${mistral[@]}" BASALT_BUILD_MODELS=qwen4exp
# Drafting: auto by default; off for any pack; a named drafter for Qwen4 packs only.
plan
has 'draft layer auto, drafter auto'
has 'BASALT_MTP=auto'
has 'BASALT_DRAFTER=auto'
plan BASALT_DRAFTER=dflash2
has 'draft layer auto, drafter dflash2'
has 'BASALT_DRAFTER=dflash2'
plan "${gemma[@]}" BASALT_MTP=off
has 'BASALT_MTP=off'
reject 'BASALT_MTP must be auto or off' BASALT_MTP=on
reject 'BASALT_DRAFTER must be auto, mtp, dflash2 or dmtp' BASALT_DRAFTER=dfly2
reject 'BASALT_MTP=off drafts nothing' BASALT_MTP=off BASALT_DRAFTER=mtp
reject "drafts with its pack's own drafter only" "${gemma[@]}" BASALT_DRAFTER=mtp
# GLM-5.3-Flash (converted locally): fp16 only, one request at a time.
glm=(BASALT_HF_REPO=https://huggingface.co/example/glm-local BASALT_MODEL=GLM5.3-Flash-UD-IQ1_S.basalt
     BASALT_ALIAS=glm-5.3-flash BASALT_BUILD_MODELS=glm5next)
plan "${glm[@]}"
has 'BASALT_MODEL=GLM5.3-Flash-UD-IQ1_S.basalt'
has 'glm5next'
reject 'runs one request at a time: set BASALT_PARALLEL=1' "${glm[@]}" BASALT_PARALLEL=2
reject 'takes no BASALT_KV=fp8: use fp16' "${glm[@]}" BASALT_KV=fp8
# fp8 is for the models that take it; an unrecognised pack is not checked.
reject 'takes no BASALT_KV=fp8: use fp16 or int8 or nvfp4 or k8v4 or k8v5' BASALT_MODEL=UD-IQ3_XXS BASALT_KV=fp8
plan BASALT_MODEL=custom.basalt BASALT_HF_REPO=https://huggingface.co/example/custom BASALT_KV=fp8 BASALT_PARALLEL=2
has 'BASALT_KV=fp8'
reject 'BASALT_KV must be' BASALT_KV=fp4

# A pack larger than the planned disk is a warning, not a refusal.
plan "${deepseek[@]}" BASALT_BUILD_MODELS=deepseek41
has 'Warning: DeepSeek-V4.1-Flash-1017-UD-IQ1_M.basalt is about 243 GiB'
has 'ROOTFS_GB of at least 273'
has 'pct create'
plan BASALT_CONTEXT=131072 BASALT_KV=int8 BASALT_KV_RESIDENT=32768
has 'BASALT_KV=int8'
has 'BASALT_KV_RESIDENT=32768'
has 'KV streaming'
has 'about 1.6 GiB pinned RAM'
lacks 'Warning: the streamed KV cache'
# The CT at its 64 GiB floor cannot hold the UD-IQ3_XXS experts, 16 GiB and
# the pinned cache: a warning, not a refusal.
plan BASALT_MODEL=UD-IQ3_XXS MEMORY_MB=65536 BASALT_CONTEXT=131072 BASALT_KV=int8 BASALT_KV_RESIDENT=32768
has "Warning: the streamed KV cache pins about 1.6 GiB of RAM; with the pack's 46.8 GiB of routed experts"
has "more than the CT's RAM (MEMORY_MB) (64.0 GiB)"
has 'pct create'
plan BASALT_MODEL=UD-IQ3_XXS MEMORY_MB=65536
lacks 'KV streaming'
lacks 'Warning: the streamed KV cache'
reject 'Set BASALT_MODEL when BASALT_HF_REPO is a custom repository' BASALT_HF_REPO=https://huggingface.co/example/custom
plan BASALT_MODEL=UD-IQ2_XS
has 'BASALT_MODEL=Qwen3.8-FN-UD-IQ2_XS.basalt'
plan BASALT_MODEL=custom.basalt
has 'BASALT_MODEL=custom.basalt'
reject 'CUDA_VERSION' CUDA_VERSION=12.9
reject 'cannot be installed in a debian13 CT' TEMPLATE=local:vztmpl/debian-13-standard_13.1-2_amd64.tar.zst CUDA_VERSION=13.0
plan TEMPLATE=local:vztmpl/debian-13-standard_13.1-2_amd64.tar.zst CUDA_VERSION=13.1
has 'CUDA 13.1 is available for debian13'
has 'CUDA_VERSION=13.1'
has '--ostype debian'
# Only Debian 13 and Ubuntu 26.04: GCC 13+ and long-term support.
for old in debian-12-standard_12.7-1 ubuntu-22.04-standard_22.04-1 ubuntu-24.04-standard_24.04-2; do
    reject 'Debian 13 or Ubuntu 26.04' TEMPLATE=local:vztmpl/${old}_amd64.tar.zst CUDA_VERSION=13.0
done
reject 'cannot be installed in a ubuntu2604 CT' TEMPLATE=local:vztmpl/ubuntu-26.04-standard_26.04-1_amd64.tar.zst
plan TEMPLATE=local:vztmpl/ubuntu-26.04-standard_26.04-1_amd64.tar.zst CUDA_VERSION=13.3
has 'CUDA 13.3 is available for ubuntu2604'
has '--ostype ubuntu'
reject 'Duplicate GPU device' GPU_DEVICES='/dev/nvidia0 /dev/nvidiactl /dev/nvidia0'
reject 'does not pass through /dev/nvidia1' BASALT_GPUS=0,1
plan BASALT_GPUS=0,1 GPU_DEVICES='/dev/nvidia0 /dev/nvidia1 /dev/nvidiactl /dev/nvidia-uvm'
has 'BASALT_GPUS=0\,1'
# Several cards need a GPU mode: auto is peer; the others as the model takes them.
has 'BASALT_GPU_MODE=auto'
has 'peer on GPUs 0,1'
two=(BASALT_GPUS=0,1 GPU_DEVICES='/dev/nvidia0 /dev/nvidia1 /dev/nvidiactl /dev/nvidia-uvm')
three=(BASALT_GPUS=0,1,2 GPU_DEVICES='/dev/nvidia0 /dev/nvidia1 /dev/nvidia2 /dev/nvidiactl /dev/nvidia-uvm')
plan "${three[@]}" BASALT_GPU_MODE=split
has 'split on GPUs 0,1,2'
has 'BASALT_GPU_MODE=split'
plan "${mistral[@]}" "${two[@]}" BASALT_GPU_MODE=tensor
has 'BASALT_GPU_MODE=tensor'
plan "${inkling[@]}" "${two[@]}"
plan BASALT_MODEL=Qwen4-35B-A3B-NVFP4.basalt "${two[@]}" BASALT_GPU_MODE=tensor
reject 'BASALT_GPU_MODE must be auto, peer, split or tensor' "${two[@]}" BASALT_GPU_MODE=pool
reject 'BASALT_GPU_MODE=peer needs two or more cards' BASALT_GPU_MODE=peer
reject 'takes no BASALT_GPU_MODE=tensor: use peer or split' "${two[@]}" BASALT_GPU_MODE=tensor
reject 'takes no BASALT_GPU_MODE=split: use peer or tensor' "${mistral[@]}" "${two[@]}" BASALT_GPU_MODE=split
reject 'BASALT_GPU_MODE=tensor takes two cards, not 3' "${mistral[@]}" "${three[@]}" BASALT_GPU_MODE=tensor
reject 'one request at a time with BASALT_GPU_MODE=tensor' "${mistral[@]}" "${two[@]}" BASALT_GPU_MODE=tensor BASALT_PARALLEL=2
reject 'takes at most 2 cards with BASALT_GPU_MODE=peer' "${inkling[@]}" "${three[@]}"
reject 'runs on one GPU: set BASALT_GPUS to a single card' "${gemma[@]}" "${two[@]}"
reject 'BASALT_DRAFTER=dmtp does not run with BASALT_GPU_MODE=split' "${two[@]}" BASALT_GPU_MODE=split BASALT_DRAFTER=dmtp

# The recommendation uses GPU VRAM, available host RAM and planned CT RAM/disk.
nvidia-smi() { case $2 in 0) echo 16384 ;; 1) echo 24576 ;; *) return 1 ;; esac; }
[[ $(basalt_gpu_vram_mib 0,1) == 40960 ]] || { echo 'FAIL selected GPU VRAM total' >&2; exit 1; }
unset -f nvidia-smi
[[ $(basalt_model_recommendation 16384 131072 131072 200) == UD-IQ3_XXS ]] || { echo 'FAIL 16 GiB GPU recommendation' >&2; exit 1; }
[[ $(basalt_model_recommendation 24576 131072 131072 200) == UD-IQ4_XS ]] || { echo 'FAIL 24 GiB GPU recommendation' >&2; exit 1; }
[[ $(basalt_model_recommendation 32768 131072 131072 200) == UD-Q4_K_XL ]] || { echo 'FAIL 32 GiB GPU recommendation' >&2; exit 1; }
[[ $(basalt_model_recommendation 16384 59392 65536 120) == UD-IQ2_XS ]] || { echo 'FAIL host RAM recommendation' >&2; exit 1; }
[[ $(basalt_model_recommendation 16384 131072 131072 100) == UD-IQ1_M ]] || { echo 'FAIL disk recommendation' >&2; exit 1; }
[[ -z $(basalt_model_recommendation 16384 40000 65536 120) ]] || { echo 'FAIL insufficient host RAM recommendation' >&2; exit 1; }

output=$(printf 'UD-IQ2_XS\n' | env -i "PATH=$PATH" PVE_INTERACTIVE=true "${common[@]}" bash "$provision" --dry-run 2>&1)
has '== Basalt model =='
has 'Suggested: UD-IQ3_XXS'
has 'BASALT_MODEL=Qwen3.8-FN-UD-IQ2_XS.basalt'

# The CT installer carries the host's KV RAM estimate; the copies must match,
# and so must its expert table.
shared_block() { sed -n '/^# BEGIN shared KV RAM estimate$/,/^# END shared KV RAM estimate$/p' "$1"; }
# The pack architecture table and its checks are the same in both scripts.
arch_block() { sed -n '/^# BEGIN shared pack architecture$/,/^# END shared pack architecture$/p' "$1"; }
[[ -n $(arch_block "$here/model-select.sh") && $(arch_block "$here/model-select.sh") == "$(arch_block "$guest")" ]] ||
    { echo 'FAIL the pack architecture block differs between model-select.sh and install-target.sh' >&2; exit 1; }
for case in 'Qwen3.8-FN-UD-IQ3_XXS.basalt qwen4exp' 'Qwen4-35B-A3B.basalt qwen4exp' \
            'Swift-Qwen4-35B-A3B-NVFP4.basalt qwen4exp' \
            'DeepSeek-V4.1-Flash-1017-UD-IQ1_M.basalt deepseek41' 'Hy4-flash-NVFP4.basalt hy4flash' \
            'Hy4-flash-Hybrid-Q5_K-Q4_K.basalt hy4flash' 'Gemma-4-26B-A4B-it-NVFP4-F8.basalt gemma4' \
            'Gemma-4-12B-it-F8.basalt gemma4' 'GLM5.3-Flash-UD-IQ1_S.basalt glm5next' \
            'Inkling-2-Mini-NVFP4-MX8.basalt inkling2' 'Mistral-5-Nano-Preview-MXFP4.basalt mistral5' \
            'GLM-5.3-Flash-NVFP4.basalt glm5next' 'custom.basalt '; do
    [[ $(basalt_pack_arch "${case%% *}") == "${case#* }" ]] || { echo "FAIL architecture of ${case%% *}" >&2; exit 1; }
done
[[ $(basalt_pack_file_gib UD-IQ3_XXS) == 82 && $(basalt_pack_file_gib Qwen3.8-FN-Q8_0.basalt) == 179 &&
   $(basalt_pack_file_gib DeepSeek-V4.1-Flash-1017-NVFP4.basalt) == 399 && $(basalt_pack_file_gib Hy4-flash-NVFP4.basalt) == 148 &&
   $(basalt_pack_file_gib Swift-Qwen4-35B-A3B-NVFP4.basalt) == 33 &&
   $(basalt_pack_file_gib Inkling-2-Mini-NVFP4-MX8.basalt) == 19 &&
   $(basalt_pack_file_gib Mistral-5-Nano-Preview-MXFP4.basalt) == 56 &&
   $(basalt_pack_file_gib Gemma-4-31B-it-NVFP4-F8.basalt) == 25 && -z $(basalt_pack_file_gib custom.basalt) ]] ||
    { echo 'FAIL pack file sizes' >&2; exit 1; }
[[ -n $(shared_block "$here/model-select.sh") && $(shared_block "$here/model-select.sh") == "$(shared_block "$guest")" ]] ||
    { echo 'FAIL the KV RAM estimate in install-target.sh differs from model-select.sh' >&2; exit 1; }
# shellcheck disable=SC1090  # one function of install-target.sh
source <(sed -n '/^basalt_pack_experts_mib() {/,/^}/p' "$guest")
while IFS='|' read -r suffix _ _; do
    [[ $(basalt_pack_experts_mib "$(basalt_model_file "$suffix")") == "$(basalt_model_experts_mib "$suffix")" ]] ||
        { echo "FAIL install-target.sh expert size for $suffix" >&2; exit 1; }
done < <(basalt_model_rows)
[[ -z $(basalt_pack_experts_mib custom.basalt) ]] || { echo 'FAIL expert size for a custom pack' >&2; exit 1; }
# Bytes per cell from upstream's geometry (Basalt's docs: int8 1,056 per layer).
[[ $(basalt_kv_host_mib 131072 int8 32768) == 1716 ]] || { echo 'FAIL int8 KV RAM' >&2; exit 1; }
[[ $(basalt_kv_host_mib 131072 fp16 32768) == 3328 ]] || { echo 'FAIL fp16 KV RAM' >&2; exit 1; }
[[ $(basalt_kv_host_mib 131072 nvfp4 32768) == 936 ]] || { echo 'FAIL nvfp4 KV RAM' >&2; exit 1; }
[[ $(basalt_kv_host_mib 131072 k8v5 32768) == 1508 ]] || { echo 'FAIL k8v5 KV RAM' >&2; exit 1; }
[[ $(basalt_kv_host_mib 131072 q4_0 32768) == 0 ]] || { echo 'FAIL q4_0 still has a KV size' >&2; exit 1; }
[[ $(basalt_kv_host_mib 131072 int8 0) == 0 && $(basalt_kv_host_mib 131072 int8 131072) == 0 ]] ||
    { echo 'FAIL KV RAM without streaming' >&2; exit 1; }
[[ -z $(basalt_kv_ram_warning 1716 47923 131072 x) && -n $(basalt_kv_ram_warning 1716 47923 65536 x) ]] ||
    { echo 'FAIL KV RAM warning threshold' >&2; exit 1; }
[[ -z $(basalt_kv_ram_warning 1716 47923 '' x) ]] || { echo 'FAIL KV RAM warning with an unknown limit' >&2; exit 1; }

# The model suggestion sets the pinned cache aside: 6.5 GiB of fp16 KV leaves a
# 64 GiB CT room for UD-IQ2_XS rather than UD-IQ3_XXS.
output=$(printf '\n' | env -i "PATH=$PATH" PVE_INTERACTIVE=true "${common[@]}" MEMORY_MB=65536 ROOTFS_GB=120 bash "$provision" --dry-run 2>&1)
has 'Suggested: UD-IQ3_XXS'
output=$(printf '\n' | env -i "PATH=$PATH" PVE_INTERACTIVE=true "${common[@]}" MEMORY_MB=65536 ROOTFS_GB=120 \
    BASALT_CONTEXT=262144 BASALT_KV=fp16 BASALT_KV_RESIDENT=32768 bash "$provision" --dry-run 2>&1)
has 'Streamed KV cache: about 6.5 GiB of pinned RAM'
has 'Suggested: UD-IQ2_XS'
has 'BASALT_MODEL=Qwen3.8-FN-UD-IQ2_XS.basalt'

output=$(env -i "PATH=$PATH" bash "$guest" --dry-run 2>&1)
has 'git fetch --depth 1 https://github.com/jesdga95/basalt.git main into /opt/basalt'
has 'cmake build of qwen4exp for sm_120 on CUDA 13.0+'
has 'systemctl enable basalt.service'
has '/health to report loaded=true'

output=$(env -i "PATH=$PATH" BASALT_URL=https://example.com/custom.git bash "$guest" --dry-run 2>&1)
has 'https://example.com/custom.git main into /opt/basalt'

installed=$(mktemp -d "${TMPDIR:-/tmp}/basalt-rerun-test.XXXXXX")
trap 'rm -rf -- "$installed"' EXIT
mkdir -p "$installed/opt/basalt/.git" "$installed/etc/systemd/system" "$installed/etc/basalt-target"
: > "$installed/etc/systemd/system/basalt.service"
# An installed target has a settings record; a rerun plans from it.
printf 'BASALT_MODEL=Qwen3.8-FN-GSQ-RCO-IQ3_S.basalt\nBASALT_HF_REPO=https://huggingface.co/jesdga/Qwen3.8-Flash-Next-Basalt\nBASALT_ALIAS=qwen3.8-flash-next\nBASALT_GPUS=0\nBASALT_CONTEXT=32768\nBASALT_PORT=8123\nBASALT_ALLOW_NO_KEY=false\nCUDA_VERSION=13.0\n' > "$installed/etc/basalt-target/installed-env"
rerun_plan() {
    env -i "PATH=$PATH" BASALT_DIR="$installed/opt/basalt" BASALT_ETC_DIR="$installed/etc/basalt-target" \
        UNIT_DIR="$installed/etc/systemd/system" "$@" bash "$guest" --dry-run 2>&1
}
output=$(rerun_plan)
has 'before anything is stopped'
has 'systemctl stop basalt.service'
has 'previous commit locally (no network)'

# A failed first install keeps its old choice in pending-env. An explicit
# replacement must win when resuming that checkout.
mv "$installed/etc/basalt-target/installed-env" "$installed/etc/basalt-target/pending-env"
rm "$installed/etc/systemd/system/basalt.service"
output=$(rerun_plan BASALT_MODEL=Qwen3.8-FN-UD-IQ3_XXS.basalt)
has 'download Qwen3.8-FN-UD-IQ3_XXS.basalt'
lacks 'download Qwen3.8-FN-GSQ-RCO-IQ3_S.basalt'

# Without any settings record the same checkout is refused, not planned with
# fresh-install defaults.
rm "$installed/etc/basalt-target/pending-env"
if output=$(rerun_plan); then
    printf 'FAIL a checkout without a settings record was planned\n%s\n' "$output" >&2; exit 1
fi
has 'Found an existing'
has 'no readable settings record'

unit=$here/basalt.service
grep -Fqx 'ExecStart=/bin/sh ${BASALT_RUN_SCRIPT}' "$unit"
grep -q '^User=basalt$' "$unit"
grep -q '^ProtectSystem=strict$' "$unit"
grep -q '^CapabilityBoundingSet=$' "$unit"
grep -q '^PrivateDevices=false$' "$unit"
grep -q '^LimitMEMLOCK=infinity$' "$unit"

# The CT installer checks the other architectures the same way.
output=$(env -i "PATH=$PATH" BASALT_MODEL=Gemma-4-12B-it-F8.basalt BASALT_BUILD_MODELS=gemma4 BASALT_KV=fp8 bash "$guest" --dry-run 2>&1)
has 'cmake build of gemma4 for sm_120'
if output=$(env -i "PATH=$PATH" BASALT_MODEL=GLM5.3-Flash-UD-IQ1_S.basalt BASALT_BUILD_MODELS=glm5next BASALT_PARALLEL=2 bash "$guest" --dry-run 2>&1); then
    printf 'FAIL the guest accepted GLM with BASALT_PARALLEL=2\n%s\n' "$output" >&2; exit 1
fi
has 'runs one request at a time'

output=$(env -i "PATH=$PATH" BASALT_MODEL=Inkling-2-Mini-NVFP4-MX8.basalt BASALT_BUILD_MODELS=inkling2 BASALT_KV=nvfp4 bash "$guest" --dry-run 2>&1)
has 'cmake build of inkling2 for sm_120'
output=$(env -i "PATH=$PATH" BASALT_MODEL=Mistral-5-Nano-Preview-MXFP4.basalt BASALT_BUILD_MODELS=mistral5 BASALT_KV=int8 bash "$guest" --dry-run 2>&1)
has 'cmake build of mistral5 for sm_120'
if output=$(env -i "PATH=$PATH" BASALT_MODEL=Mistral-5-Nano-Preview-MXFP4.basalt BASALT_BUILD_MODELS=mistral5 BASALT_KV=nvfp4 bash "$guest" --dry-run 2>&1); then
    printf 'FAIL the guest accepted Mistral 5 Nano with BASALT_KV=nvfp4\n%s\n' "$output" >&2; exit 1
fi
has 'takes no BASALT_KV=nvfp4'

if output=$(env -i "PATH=$PATH" BASALT_MODEL=Gemma-4-12B-it-F8.basalt BASALT_BUILD_MODELS=gemma4 BASALT_GPUS=0,1 bash "$guest" --dry-run 2>&1); then
    printf 'FAIL the guest accepted Gemma 4 on two cards\n%s\n' "$output" >&2; exit 1
fi
has 'runs on one GPU'

# The CT installer builds the list it is given and checks DeepSeek's limits.
output=$(env -i "PATH=$PATH" BASALT_MODEL=DeepSeek-V4.1-Flash-1017-UD-IQ1_M.basalt BASALT_BUILD_MODELS=qwen4exp,deepseek41 bash "$guest" --dry-run 2>&1)
has 'cmake build of qwen4exp;deepseek41 for sm_120'
for bad in 'BASALT_BUILD_MODELS=qwen4exp|needs the deepseek41 architecture' \
           'BASALT_BUILD_MODELS=deepseek41 BASALT_KV=int8|takes no BASALT_KV=int8' \
           'BASALT_BUILD_MODELS=qwen4exp,deepseek41 BASALT_KV=q4_0|no longer has a q4_0 KV cache'; do
    # shellcheck disable=SC2086  # the case's settings, split on purpose
    if output=$(env -i "PATH=$PATH" BASALT_MODEL=DeepSeek-V4.1-Flash-1017-UD-IQ1_M.basalt ${bad%%|*} bash "$guest" --dry-run 2>&1); then
        printf 'FAIL the guest accepted %s\n%s\n' "${bad%%|*}" "$output" >&2; exit 1
    fi
    has "${bad#*|}"
done

# The CT installer: six-digit context, and a KV streaming report on a rerun
# that turns it on (its warning depends on this machine's memory).
if output=$(env -i "PATH=$PATH" BASALT_CONTEXT=1000000 bash "$guest" --dry-run 2>&1); then
    printf 'FAIL the guest accepted a seven-digit context\n%s\n' "$output" >&2; exit 1
fi
has '1 to 999999 tokens'
output=$(env -i "PATH=$PATH" BASALT_CONTEXT=131072 BASALT_KV=int8 BASALT_KV_RESIDENT=32768 bash "$guest" --dry-run 2>&1)
has 'KV streaming: 32768 of 131072 cells stay in VRAM; the whole int8 cache takes about 1.6 GiB of pinned RAM.'

bash -n "$provision"
bash -n "$guest"
bash -n "$here/model-select.sh"
bash -n "$here/cuda-toolkit.sh"
printf 'Basalt dry-run plans, validation and shell syntax passed. No CT was created.\n'
