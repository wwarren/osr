#!/usr/bin/env bash
# Focused local checks; no model, GPU, network or system service is required.
# Helpers are sourced from install-target.sh; the variables below are read by them.
# shellcheck disable=SC1090,SC2034
set -Eeuo pipefail
exec </dev/null
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
target=$here/install-target.sh
tmp=$(mktemp -d "${TMPDIR:-/tmp}/basalt-ada-target-test.XXXXXX")
cleanup() {
    [[ $tmp == "${TMPDIR:-/tmp}"/basalt-ada-target-test.* ]] || return
    rm -rf -- "$tmp"
}
trap cleanup EXIT

# Exercise the real download helper, with only the service-user wrapper and
# network command replaced. A failed curl must leave an incomplete .part file.
source <(sed -n '/^download_model() {/,/^}/p' "$target")
source <(sed -n '/^generate_run_script() {/,/^}/p' "$target")
source <(sed -n '/^basalt_slot_flag() {/,/^}/p' "$target")
source <(sed -n '/^basalt_has_gpu_mode() {/,/^}/p; /^basalt_gpu_mode() {/,/^}/p; /^settings_fingerprint() {/,/^}/p; /^fingerprint_env() {/,/^}/p' "$target")
source <(sed -n '/^start_env() {/,/^}/p' "$target")
source <(sed -n '/^saved_settings() {/,/^}/p' "$target")
source <(sed -n '/^ensure_service_user() {/,/^}/p' "$target")
for helper in basalt_kv_cell_bytes basalt_kv_host_mib basalt_gib basalt_kv_ram_warning basalt_pack_experts_mib kv_ram_check; do
    source <(sed -n "/^$helper() {/,/^}/p" "$target")
    declare -F "$helper" >/dev/null || { echo "FAIL $helper not found in install-target.sh" >&2; exit 1; }
done
die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
note() { printf '%s\n' "$*" >&2; }
as_service() { "$@"; }
install() { mkdir -p "${@: -1}"; }
chown() { :; }
BASALT_ADA_DATA_DIR=$tmp/data
BASALT_ADA_MODEL=fixture.basalt
BASALT_ADA_HF_REPO=https://huggingface.co/example/model
SERVICE_USER=basalt
dry_run=0
mkdir -p "$BASALT_ADA_DATA_DIR/models" "$tmp/bin"
BASALT_ADA_DIR=$tmp/source
BASALT_ADA_PORT=8080 BASALT_ADA_ALIAS=qwen4-35b-a3b BASALT_ADA_GPUS=0 BASALT_ADA_GPU_MODE=auto
BASALT_ADA_CONTEXT=32768 BASALT_ADA_PARALLEL=1 BASALT_ADA_KV=fp16 BASALT_ADA_KV_RESIDENT=0 BASALT_ADA_VRAM_RESERVE_MIB=700 BASALT_ADA_MTP=auto BASALT_ADA_DRAFTER=auto BASALT_ADA_ALLOW_NO_KEY=false api_key=secret-for-test

# A named drafter is a choice for one pack, even when another pack has the
# same Qwen4 architecture. A same-model rerun and an explicit new choice keep it.
(
    SETTING_KEYS=(BASALT_ADA_MODEL BASALT_ADA_DRAFTER)
    BASALT_ADA_ETC_DIR=$tmp/recorded
    mkdir -p "$BASALT_ADA_ETC_DIR"
    : > "$BASALT_ADA_ETC_DIR/installed-env"
    load_settings() { BASALT_ADA_MODEL=old-qwen4.basalt BASALT_ADA_DRAFTER=dflash2; }
    BASALT_ADA_MODEL=new-qwen4.basalt BASALT_ADA_DRAFTER=''
    saved_settings
    [[ $BASALT_ADA_DRAFTER == auto ]] || { echo 'FAIL a new Qwen4 pack kept the old drafter' >&2; exit 1; }
    BASALT_ADA_MODEL=old-qwen4.basalt BASALT_ADA_DRAFTER=''
    saved_settings
    [[ $BASALT_ADA_DRAFTER == dflash2 ]] || { echo 'FAIL a same-pack rerun lost its drafter' >&2; exit 1; }
    BASALT_ADA_MODEL=new-qwen4.basalt BASALT_ADA_DRAFTER=dmtp
    saved_settings
    [[ $BASALT_ADA_DRAFTER == dmtp ]] || { echo 'FAIL an explicit new-pack drafter was lost' >&2; exit 1; }
)

# A root-group device is usable when the service account can open it. Reject
# an inaccessible node and verify that the service account can use the GPU.
touch "$tmp/nvidia0"
gpu_access_case() (
    local fake_gid=$1 fake_access=$2 fake_smi=$3
    SERVICE_USER=basalt GPU_NODES="$tmp/nvidia0"
    getent() { return 0; }
    id() { return 0; }
    stat() { [[ $2 == %g ]] && printf '%s\n' "$fake_gid" || printf '%s\n' video; }
    usermod() { printf 'joined %s\n' "$2"; }
    as_service() {
        case $1 in
            test) [[ $fake_access == yes ]] ;;
            nvidia-smi) [[ $fake_smi == yes ]] ;;
            *) return 1 ;;
        esac
    }
    ensure_service_user
)
out=$(gpu_access_case 0 yes yes 2>&1) || { echo 'FAIL accessible root-group GPU node was rejected' >&2; exit 1; }
[[ $out == *'group root'* && $out == *'joined video'* && $out != *'joined root'* ]] ||
    { printf 'FAIL root-group access decision: %s\n' "$out" >&2; exit 1; }
out=$(gpu_access_case 0 no yes 2>&1) && { echo 'FAIL inaccessible root-group GPU node was accepted' >&2; exit 1; }
[[ $out == *'gid=44,mode=0660'* ]] || { printf 'FAIL repair message: %s\n' "$out" >&2; exit 1; }
out=$(gpu_access_case 44 yes yes 2>&1) || { echo 'FAIL video-group GPU node was rejected' >&2; exit 1; }
[[ $out == *'joined video'* ]] || { printf 'FAIL video group not joined: %s\n' "$out" >&2; exit 1; }
out=$(gpu_access_case 44 no yes 2>&1) && { echo 'FAIL inaccessible video-group GPU node was accepted' >&2; exit 1; }
[[ $out == *'cannot read and write'* ]] || { printf 'FAIL video-group error: %s\n' "$out" >&2; exit 1; }
out=$(gpu_access_case 44 yes no 2>&1) && { echo 'FAIL service-user nvidia-smi failure was ignored' >&2; exit 1; }
[[ $out == *'cannot use the NVIDIA GPU'* ]] || { printf 'FAIL GPU probe message: %s\n' "$out" >&2; exit 1; }
model_path=$BASALT_ADA_DATA_DIR/models/$BASALT_ADA_MODEL
run_script=$tmp/run-basalt.sh
generate_run_script
sh -n "$run_script"
grep -q -- '--max-context 32768' "$run_script"
! grep -q -- '--kv ' "$run_script"
! grep -q -- '--parallel ' "$run_script"
! grep -q -- '--kv-resident' "$run_script"
! grep -q -- '--vram-reserve-mib' "$run_script"
grep -q -- '--api-key secret-for-test' "$run_script"
BASALT_ADA_KV=fp8
generate_run_script
grep -q -- '--kv fp8' "$run_script" || { echo 'FAIL BASALT_ADA_KV=fp8 did not reach the launcher' >&2; exit 1; }
for kv in nvfp4 k8v5; do
    BASALT_ADA_KV=$kv
    generate_run_script
    grep -q -- "--kv $kv" "$run_script" || { echo "FAIL BASALT_ADA_KV=$kv did not reach the launcher" >&2; exit 1; }
done
# Basalt-Ada streams k8v4, which upstream Basalt refuses.
BASALT_ADA_KV=k8v4 BASALT_ADA_KV_RESIDENT=32768
generate_run_script
grep -q -- '--kv k8v4 --kv-resident 32768' "$run_script" || { echo 'FAIL k8v4 streaming did not reach the launcher' >&2; exit 1; }
BASALT_ADA_KV=int8 BASALT_ADA_KV_RESIDENT=32768 BASALT_ADA_VRAM_RESERVE_MIB=2048
generate_run_script
grep -q -- '--kv int8 --kv-resident 32768' "$run_script"
grep -q -- '--vram-reserve-mib 2048' "$run_script"
# The slot cap follows the checkout: current Basalt's engine takes
# --max-running (and refuses --parallel); an older checkout only --parallel.
BASALT_ADA_CONTEXT=262144 BASALT_ADA_PARALLEL=4
mkdir -p "$BASALT_ADA_DIR/src/program/cli"
printf 'else if (a == "--parallel") o.batch = 1;\n' > "$BASALT_ADA_DIR/src/program/cli/arguments.cpp"
generate_run_script
grep -q -- '--parallel 4 --gpu 0 --kv int8 --kv-resident 32768' "$run_script" ||
    { printf 'FAIL an older checkout did not get --parallel\n%s\n' "$(cat "$run_script")" >&2; exit 1; }
printf 'else if (a == "--max-running" && batches) o.max_running = 1;\n' > "$BASALT_ADA_DIR/src/program/cli/arguments.cpp"
generate_run_script
grep -q -- '--max-running 4 --gpu 0 --kv int8 --kv-resident 32768' "$run_script" ||
    { printf 'FAIL a current checkout did not get --max-running\n%s\n' "$(cat "$run_script")" >&2; exit 1; }
! grep -q -- '--parallel' "$run_script" || { echo 'FAIL a current checkout still got --parallel' >&2; exit 1; }
# Basalt since 2026-12-12: data/flags.toml declares the flags, and no .cpp in
# src/ spells "--max-running" any more.
printf 'else if (a == "--parallel") o.batch = 1;\n' > "$BASALT_ADA_DIR/src/program/cli/arguments.cpp"
mkdir -p "$BASALT_ADA_DIR/data"
printf 'max-running.flag = {value = "N", type = "int", min = 0, default = 0}\n' > "$BASALT_ADA_DIR/data/flags.toml"
generate_run_script
grep -q -- '--max-running 4 --gpu 0' "$run_script" ||
    { printf 'FAIL a flags.toml checkout did not get --max-running\n%s\n' "$(cat "$run_script")" >&2; exit 1; }
rm -rf "$BASALT_ADA_DIR/data"
BASALT_ADA_PARALLEL=1
generate_run_script
! grep -Eq -- '--max-running|--parallel' "$run_script" || { echo 'FAIL BASALT_ADA_PARALLEL=1 passed a slot flag' >&2; exit 1; }
rm -rf "$BASALT_ADA_DIR/src"
# Drafting: auto passes nothing, off asks for no draft tokens (--spec 0 on
# every pack architecture) and a named drafter reaches qwen4exp's --drafter.
generate_run_script
! grep -Eq -- '--spec |--drafter' "$run_script" || { echo 'FAIL default drafting passed a flag' >&2; exit 1; }
BASALT_ADA_MTP=off
generate_run_script
grep -q -- '--spec 0' "$run_script" || { echo 'FAIL BASALT_ADA_MTP=off did not pass --spec 0' >&2; exit 1; }
! grep -q -- '--drafter' "$run_script" || { echo 'FAIL BASALT_ADA_MTP=off passed a drafter' >&2; exit 1; }
BASALT_ADA_MTP=auto BASALT_ADA_DRAFTER=dflash2
generate_run_script
grep -q -- '--drafter dflash2' "$run_script" || { echo 'FAIL BASALT_ADA_DRAFTER did not reach the launcher' >&2; exit 1; }
! grep -q -- '--spec ' "$run_script" || { echo 'FAIL a named drafter passed --spec' >&2; exit 1; }
sh -n "$run_script"
BASALT_ADA_DRAFTER=auto
# Several cards: Basalt refuses them without --gpu-mode, so auto passes peer. A
# checkout from before the flag gets none, unless a mode is named.
mode_case() { # cards mode expected
    BASALT_ADA_GPUS=$1 BASALT_ADA_GPU_MODE=$2
    generate_run_script
    if [[ -n $3 ]]; then
        grep -Fq -- "--gpu $(printf %q "$1") --gpu-mode $3" "$run_script"
    else
        ! grep -q -- '--gpu-mode' "$run_script"
    fi || { printf 'FAIL launcher for GPUs %s, mode %s\n%s\n' "$1" "$2" "$(cat "$run_script")" >&2; exit 1; }
}
mode_case 0,1 auto ''
mode_case 0,1 split split
mkdir -p "$BASALT_ADA_DIR/serve"
printf 'p.add_argument("--gpu-mode")\n' > "$BASALT_ADA_DIR/serve/server.py"
mode_case 0,1 auto peer
rm -rf "$BASALT_ADA_DIR/serve"
mkdir -p "$BASALT_ADA_DIR/data"
printf 'gpu-mode.flag = {value = "MODE", type = "string"}\n' > "$BASALT_ADA_DIR/data/flags.toml"
mode_case 0 auto ''
mode_case 0,1 auto peer
mode_case 0,1,2 split split
mode_case 0,1 tensor tensor
rm -rf "$BASALT_ADA_DIR/data"
# One card keeps its fingerprint; several add the mode, so an install from
# before the setting is re-applied. The mode survives the record.
(
    CUDA_VERSION=13.0 BASALT_ADA_BUILD_MODELS=qwen4exp
    BASALT_ADA_GPUS=0 BASALT_ADA_GPU_MODE=auto
    settings_fingerprint > "$tmp/fingerprint"
    ! grep -q '^gpu_mode=' "$tmp/fingerprint" || { echo 'FAIL one card recorded a GPU mode' >&2; exit 1; }
    BASALT_ADA_GPUS=0,1
    settings_fingerprint > "$tmp/fingerprint"
    grep -qx 'gpu_mode=auto' "$tmp/fingerprint" || { echo 'FAIL two cards kept the old fingerprint' >&2; exit 1; }
    BASALT_ADA_GPU_MODE=split
    settings_fingerprint > "$tmp/fingerprint"
    fingerprint_env "$tmp/fingerprint" | grep -qx 'BASALT_ADA_GPU_MODE=split' || { echo 'FAIL the GPU mode was lost from the record' >&2; exit 1; }
)
# A record from before the setting still loads, as auto.
(
    source <(sed -n '/^load_settings() {/,/^}/p; /^SETTING_KEYS=(/p' "$target")
    validate_settings() { :; }
    for key in "${SETTING_KEYS[@]}"; do
        [[ $key == BASALT_ADA_GPU_MODE ]] || printf '%s=x\n' "$key"
    done > "$tmp/old-record"
    BASALT_ADA_GPU_MODE=unset
    load_settings "$tmp/old-record" && [[ $BASALT_ADA_GPU_MODE == auto ]] ||
        { echo 'FAIL a record without a GPU mode did not load as auto' >&2; exit 1; }
)
BASALT_ADA_GPUS=0 BASALT_ADA_GPU_MODE=auto
BASALT_ADA_CONTEXT=32768
if [[ $(uname -s) == Linux ]]; then
    [[ $(stat -c %a "$run_script") == 700 ]] || { echo 'FAIL launcher permissions' >&2; exit 1; }
fi
[[ $(start_env) != *secret-for-test* ]] || { echo 'FAIL key leaked into EnvironmentFile' >&2; exit 1; }
cat > "$tmp/bin/curl" <<'CURL'
#!/bin/sh
printf 'partial' > "${BASALT_ADA_MODEL}.part"
exit 22
CURL
chmod +x "$tmp/bin/curl"
export PATH="$tmp/bin:$PATH"
if (download_model) > "$tmp/download.log" 2>&1; then
    printf 'FAIL failed transfer was accepted\n' >&2; exit 1
fi
[[ -f $BASALT_ADA_DATA_DIR/models/fixture.basalt.part ]] || {
    printf 'FAIL missing .part\n%s\n' "$(cat "$tmp/download.log")" >&2; exit 1;
}
[[ ! -e $BASALT_ADA_DATA_DIR/models/fixture.basalt ]] || { echo 'FAIL incomplete model promoted' >&2; exit 1; }
grep -Fq 'Model download failed: https://huggingface.co/example/model/resolve/main/fixture.basalt?download=true' "$tmp/download.log" || {
    printf 'FAIL missing download URL in error\n%s\n' "$(cat "$tmp/download.log")" >&2; exit 1;
}

# A stale truncated final file must not be accepted as a valid model either.
printf 'truncated' > "$BASALT_ADA_DATA_DIR/models/fixture.basalt"
if (download_model) > "$tmp/existing.log" 2>&1; then
    printf 'FAIL truncated existing model was accepted\n' >&2; exit 1
fi
grep -q 'Existing model is too small' "$tmp/existing.log" || {
    printf 'FAIL unexpected existing-model result\n%s\n' "$(cat "$tmp/existing.log")" >&2; exit 1;
}

if output=$(CUDA_VERSION=13.1 CUDA_TOOLKIT_PKG=cuda-toolkit-13-0 bash "$here/cuda-toolkit.sh" 2>&1); then
    printf 'FAIL mismatched CUDA package was accepted\n' >&2; exit 1
fi
[[ $output == *'does not match CUDA_VERSION=13.1'* ]] || {
    printf 'FAIL unexpected CUDA error: %s\n' "$output" >&2; exit 1;
}

# The streamed KV cache's RAM: reported with streaming, silent without it,
# and a warning when the CT cannot also hold the pack's experts.
kv_case() (
    BASALT_ADA_CONTEXT=$1 BASALT_ADA_KV=$2 BASALT_ADA_KV_RESIDENT=$3 BASALT_ADA_MODEL=$4 fake_ct_mib=$5 BASALT_ADA_PARALLEL=${6:-1}
    ct_memory_mib() { [[ -z $fake_ct_mib ]] || printf '%s\n' "$fake_ct_mib"; }
    kv_ram_check
)
pack=Qwen4-35B-A3B-NVFP4.basalt
out=$(kv_case 131072 int8 0 $pack 32768 2>&1)
[[ -z $out ]] || { printf 'FAIL KV check without streaming: %s\n' "$out" >&2; exit 1; }
out=$(kv_case 131072 int8 131072 $pack 32768 2>&1)
[[ -z $out ]] || { printf 'FAIL KV check with every cell resident: %s\n' "$out" >&2; exit 1; }
out=$(kv_case 131072 int8 32768 $pack 49152 2>&1)
[[ $out == *'about 1.6 GiB of pinned RAM'* && $out != *Warning* ]] ||
    { printf 'FAIL KV streaming report in a large CT: %s\n' "$out" >&2; exit 1; }
out=$(kv_case 131072 int8 32768 $pack 32768 2>&1)
[[ $out == *'Warning: the streamed KV cache pins about 1.6 GiB'* && $out == *'16.9 GiB of routed experts'* &&
   $out == *"more than this CT's memory (32.0 GiB)"* ]] ||
    { printf 'FAIL KV RAM warning in a small CT: %s\n' "$out" >&2; exit 1; }
out=$(kv_case 262144 fp16 32768 custom.basalt 20480 2>&1)
[[ $out == *'Warning:'* && $out == *'whose size is not known'* ]] ||
    { printf 'FAIL KV RAM warning for a custom pack: %s\n' "$out" >&2; exit 1; }
# Every slot pins its own copy of the whole context.
out=$(kv_case 131072 int8 32768 $pack 49152 4 2>&1)
[[ $out == *'in each of 4 slots'* && $out == *'about 6.7 GiB of pinned RAM'* && $out != *Warning* ]] ||
    { printf 'FAIL KV streaming report with 4 slots: %s\n' "$out" >&2; exit 1; }
out=$(kv_case 262144 int8 32768 $pack 32768 4 2>&1)
[[ $out == *'Warning: the streamed KV cache pins about 13.4 GiB'* ]] ||
    { printf 'FAIL KV RAM warning with 4 slots: %s\n' "$out" >&2; exit 1; }
out=$(kv_case 131072 int8 32768 $pack '' 2>&1)
# Basalt-Ada streams k8v4 (816 bytes a cell per layer): 1.2 GiB at 131,072 tokens.
out=$(kv_case 131072 k8v4 32768 $pack 49152 2>&1)
[[ $out == *'the whole k8v4 cache takes about 1.2 GiB of pinned RAM'* && $out != *Warning* ]] ||
    { printf 'FAIL k8v4 KV streaming report: %s\n' "$out" >&2; exit 1; }
out=$(kv_case 131072 int8 32768 $pack '' 2>&1)
[[ $out == *'was not checked'* ]] || { printf 'FAIL unreadable CT memory: %s\n' "$out" >&2; exit 1; }

printf 'Basalt-Ada GPU access, KV cache RAM, model transfer failure and CUDA package validation passed.\n'
