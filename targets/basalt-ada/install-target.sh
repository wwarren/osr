#!/usr/bin/env bash
# Runs inside the dedicated Basalt-Ada LXC after host-matched NVIDIA user-space
# and a CUDA 13.0+ toolkit are available.
#
#   bash install-target.sh             install or update Basalt-Ada and start it
#   bash install-target.sh --upgrade   move to BASALT_ADA_COMMIT or the tip of
#                                      BASALT_ADA_REF; roll back on failure
#   bash install-target.sh --dry-run   print the plan; change nothing
#
# Basalt-Ada (github.com/KurrynDev13/Basalt-Ada) is the Ada Lovelace fork of
# Basalt: the same server, flags and .basalt packs, with sm_89 kernels. Inside
# the CT it keeps Basalt's layout (the basalt account and service, /opt/basalt,
# /etc/basalt-target), so the router treats it as any basalt:// server; the
# origin check keeps targets/basalt's installer from running on this checkout
# and the other way round. Its build is fixed and documented: a CMake build for
# compute capability 8.9 (CMAKE_CUDA_ARCHITECTURES=89; the fork's CMake still
# defaults to 12.0) on CUDA 13.0+, the server's Python venv (.venv:
# pyproject.toml and uv.lock, which the build syncs with uv; requirements.txt
# for older commits), a model download from Hugging Face, and a launcher that
# runs `serve.server` with the built `bin/basalt` engine. Nothing here is
# guessed; a missing required piece fails with an explanation.
set -Eeuo pipefail
# Upgrade signal guard
# upgrade_guard on|rollback|off: a signal (Ctrl-C, a closed SSH session,
# kill) during an upgrade must not stop this script before it can roll back.
# on: a signal is recorded in upgrade_interrupted; the upgrade's subshell dies
# from it, so its failure takes the rollback path. rollback: further signals
# are ignored while the previous release is restored. off: the defaults are
# back. After a hangup the output goes to OSR_INTERRUPT_LOG, so writes to the
# closed terminal cannot fail the rollback.
# Every copy matches targets/upgrade-guard.sh (tests/test-signal-rollback.sh).
upgrade_interrupted=''
upgrade_hangup() {
    upgrade_interrupted=${upgrade_interrupted:-129}
    exec >>"${OSR_INTERRUPT_LOG:-/var/log/osr-install-interrupted.log}" 2>&1 || exec >/dev/null 2>&1
}
upgrade_guard() {
    case $1 in
        on)
            upgrade_interrupted=''
            trap 'upgrade_interrupted=${upgrade_interrupted:-130}' INT
            trap 'upgrade_interrupted=${upgrade_interrupted:-143}' TERM
            trap upgrade_hangup HUP ;;
        rollback) trap '' INT TERM HUP ;;
        off) trap - INT TERM HUP ;;
    esac
}
# End upgrade signal guard.

BASALT_ADA_URL=${BASALT_ADA_URL:-https://github.com/KurrynDev13/Basalt-Ada.git}
# Paths are overridable for tests only; the unit file uses the defaults.
BASALT_ADA_DIR=${BASALT_ADA_DIR:-/opt/basalt}
BASALT_ADA_DATA_DIR=${BASALT_ADA_DATA_DIR:-/var/lib/basalt}
BASALT_ADA_ETC_DIR=${BASALT_ADA_ETC_DIR:-/etc/basalt-target}
# Root-only scratch for the pre-upgrade runtime snapshot (removed after use).
BASALT_ADA_STATE_DIR=${BASALT_ADA_STATE_DIR:-/var/lib/basalt-target}
UNIT_DIR=${UNIT_DIR:-/etc/systemd/system}
SERVICE_USER=${SERVICE_USER:-basalt}
# GPU device nodes whose group the service user joins (glob-expanded).
GPU_NODES=${GPU_NODES:-'/dev/nvidia[0-9]* /dev/nvidiactl /dev/nvidia-uvm'}

# CUDA toolkit installer that runs beside this one in the CT.
CUDA_TOOLKIT_SH=${CUDA_TOOLKIT_SH:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/cuda-toolkit.sh}

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
note() { printf '%s\n' "$*" >&2; }
run() {
    printf '+'; printf ' %q' "$@"; printf '\n'
    if (( ! dry_run )); then "$@"; fi
}
usage() {
    cat <<'USAGE'
Usage: bash install-target.sh [--dry-run] [--upgrade]
Installs Basalt-Ada from https://github.com/KurrynDev13/Basalt-Ada.git as the
"basalt" service account, builds the engine for compute capability 8.9 (Ada
Lovelace: RTX 40, RTX 6000 Ada, L4, L40) on CUDA 13.0+, downloads the model
from Hugging Face, and starts the hardened basalt systemd service. Re-running fetches BASALT_ADA_COMMIT or the latest
BASALT_ADA_REF (main by default) before stopping anything: when the commit,
settings, model and unit are unchanged and Basalt-Ada is healthy it does nothing;
otherwise it upgrades with rollback to the previous commit on failure.

--upgrade moves an existing install to BASALT_ADA_COMMIT (or the current tip of
BASALT_ADA_REF), rebuilds, restarts and health-checks the service, and returns to
the previous commit if any step fails. The model is not downloaded twice.

Reruns, with or without --upgrade, keep the settings of the existing installation
(installed-env, or the installed-settings fingerprint); explicit, non-empty
environment values override them. A fresh install uses the defaults below.

Environment:
  BASALT_ADA_URL=https://github.com/KurrynDev13/Basalt-Ada.git
  BASALT_ADA_REF=main, BASALT_ADA_COMMIT=<optional full SHA-1 pin>
  BASALT_ADA_MODEL=Qwen4-35B-A3B-NVFP4.basalt  (a file in BASALT_ADA_HF_REPO)
  BASALT_ADA_HF_REPO=https://huggingface.co/jesdga/Qwen4-35B-A3B-Basalt
  BASALT_ADA_ALIAS=qwen4-35b-a3b        (the served model name)
  BASALT_ADA_BUILD_MODELS=qwen4exp      (architectures compiled into the engine: Basalt
                                     ids separated by ; or , such as qwen4exp,qwen35moe,
                                     or all; qwen4exp is Qwen4-35B-A3B and Flash-Next,
                                     qwen35moe Qwen3.6-35B-A3B, qwen35 Qwen3.8-27B,
                                     gemma4 Gemma 4, inkling2 Inkling 2 Mini, mistral5
                                     Mistral 5 Nano, ernie55 ERNIE-5.5-Flash, deepseek41
                                     DeepSeek-V4.1-Flash, hy4flash Hy4-flash, glm5next
                                     GLM-5.3-Flash)
  BASALT_ADA_GPUS=0                     (--gpu list as the CT sees it, e.g. 0 or 0,1;
                                     provision-lxc.sh pins the cards by UUID in gpu.env)
  BASALT_ADA_GPU_MODE=auto              (several cards: peer, split or tensor, as the model takes;
                                     auto is peer)
  BASALT_ADA_CONTEXT=65536              (maximum context tokens, up to 999999)
  BASALT_ADA_PARALLEL=1                 (most concurrent requests, 1 to 64; 1 leaves it to Basalt)
  BASALT_ADA_MTP=auto                   (drafting: auto uses the pack's drafter (MTP, DFlash2, DSpark or
                                     DFly), as Basalt does by default; off passes --spec 0 and drafts
                                     nothing, at the price of speed)
  BASALT_ADA_DRAFTER=auto               (which drafter a Qwen4 pack uses: auto, mtp, dflash2 or dmtp, if
                                     the pack holds it (--drafter); other packs take auto only)
  BASALT_ADA_KV=int8                    (fp16, fp8, int8, nvfp4, k8v4 or k8v5, as the model takes;
                                     fp16 passes no --kv: the model's own default; int8 is
                                     upstream's recommendation for Qwen4-35B-A3B)
  BASALT_ADA_KV_RESIDENT=0              (KV cells kept in VRAM; 0 disables RAM streaming.
                                     Basalt-Ada streams k8v4 too, for long context on
                                     8 to 16 GB cards)
  BASALT_ADA_VRAM_RESERVE_MIB=700       (VRAM left for graphs and other allocations)
  BASALT_ADA_PORT=8080
  BASALT_ADA_READY_TIMEOUT=3600         (seconds; the model load is long)
  BASALT_ADA_ALLOW_NO_KEY=false         (true: accept an unauthenticated API)
  CUDA_VERSION=13.0                 (the toolkit floor; see cuda-toolkit.sh)
USAGE
}

# Install helpers (sourced by test-install.sh) ---------------------------------

# basalt_slot_flag: the flag that caps concurrent requests in the checked-out
# Basalt. From 2026-12-01 the engine takes --max-running, and a model whose
# slots come from its KV pool (Flash-Next, Qwen4) refuses --parallel, which
# 2026-12-03 removed; an older checkout only knows --parallel. Read from the
# checkout itself, so a pinned or older commit still gets the flag it takes:
# since 2026-12-12 one table, data/flags.toml, declares every flag (a
# `max-running.flag = ...` row) and the engine's C++ no longer spells them;
# before that the parser named "--max-running" in src/.
basalt_slot_flag() {
    if grep -qs '^max-running\.flag[[:space:]]*=' "$BASALT_ADA_DIR/data/flags.toml" ||
            grep -rqs --include='*.cpp' -- '"--max-running"' "$BASALT_ADA_DIR/src"; then
        printf '%s\n' --max-running
    else
        printf '%s\n' --parallel
    fi
}

# basalt_has_gpu_mode: whether the checked-out Basalt knows --gpu-mode: a row of
# data/flags.toml, or before that table the server's own arguments.
basalt_has_gpu_mode() {
    grep -qs '^gpu-mode\.flag[[:space:]]*=' "$BASALT_ADA_DIR/data/flags.toml" ||
        grep -rqs --include='*.py' -- '"--gpu-mode"' "$BASALT_ADA_DIR/serve"
}

# generate_run_script: the exact launcher the service runs. One line, like
# Strata's. The API key lives only in this file (0700, owned by the service
# user), never in the unit, EnvironmentFile or installer output.
generate_run_script() {
    local -a args=( --model "$model_path"
                    --engine-bin "$BASALT_ADA_DIR/bin/basalt"
                    --host 0.0.0.0 --port "$BASALT_ADA_PORT"
                    --max-context "$BASALT_ADA_CONTEXT" )
    if [[ -n $BASALT_ADA_ALIAS ]]; then args+=( --alias "$BASALT_ADA_ALIAS" ); fi
    (( BASALT_ADA_PARALLEL == 1 )) || args+=( "$(basalt_slot_flag)" "$BASALT_ADA_PARALLEL" )
    args+=( --gpu "$BASALT_ADA_GPUS" )
    # Several cards need a mode. An automatic one is left out for a checkout
    # from before the flag (0.5.7), which picked the cards' roles itself.
    local gpu_mode
    gpu_mode=$(basalt_gpu_mode)
    if [[ -n $gpu_mode ]] && { [[ $BASALT_ADA_GPU_MODE != auto ]] || basalt_has_gpu_mode; }; then
        args+=( --gpu-mode "$gpu_mode" )
    fi
    [[ $BASALT_ADA_KV == fp16 ]] || args+=( --kv "$BASALT_ADA_KV" )
    (( BASALT_ADA_KV_RESIDENT == 0 )) || args+=( --kv-resident "$BASALT_ADA_KV_RESIDENT" )
    [[ $BASALT_ADA_VRAM_RESERVE_MIB == 700 ]] || args+=( --vram-reserve-mib "$BASALT_ADA_VRAM_RESERVE_MIB" )
    # Drafting: --spec below 2 drafts nothing on every architecture; a Qwen4
    # pack's --drafter picks one of the drafters it holds.
    [[ $BASALT_ADA_MTP != off ]] || args+=( --spec 0 )
    [[ $BASALT_ADA_DRAFTER == auto ]] || args+=( --drafter "$BASALT_ADA_DRAFTER" )
    if [[ $BASALT_ADA_ALLOW_NO_KEY != true ]]; then args+=( --api-key "$api_key" ); fi
    local part
    {
        printf '#!/bin/sh\n'
        printf '# Generated by basalt-ada install-target.sh; do not edit (re-run install-target.sh).\n'
        printf '# The API key is read only from this file (0700, owned by %s).\n' "$SERVICE_USER"
        printf '# serve.server resolves the serve/ package from the checkout, so cd there first.\n'
        printf 'cd %q\n' "$BASALT_ADA_DIR"
        printf 'exec %s -m serve.server' "$BASALT_ADA_DIR/.venv/bin/python"
        for part in "${args[@]}"; do printf ' %q' "$part"; done
        printf '\n'
    } > "$run_script"
    chmod 0700 "$run_script"
    chown "$SERVICE_USER:$SERVICE_USER" "$run_script"
}

# start_env: the EnvironmentFile the unit expands into ExecStart.
start_env() {
    printf '# Written by install-target.sh for this Basalt-Ada checkout; do not edit.\n'
    printf 'BASALT_ADA_RUN_SCRIPT=%s\n' "$run_script"
}

# settings_fingerprint: what the running service was set up with. A re-run that
# finds the same commit, these settings, the model and the unit does nothing.
settings_fingerprint() {
    local key_hash
    key_hash=$(printf '%s' "${api_key:-}" | sha256sum | cut -d' ' -f1) || return 1
    printf 'model=%s\nhf_repo=%s\nalias=%s\nbuild_models=%s\ngpus=%s\ncontext=%s\nparallel=%s\n' \
        "$BASALT_ADA_MODEL" "$BASALT_ADA_HF_REPO" "$BASALT_ADA_ALIAS" "$BASALT_ADA_BUILD_MODELS" \
        "$BASALT_ADA_GPUS" "$BASALT_ADA_CONTEXT" "$BASALT_ADA_PARALLEL"
    printf 'kv=%s\nkv_resident=%s\nvram_reserve_mib=%s\nmtp=%s\ndrafter=%s\n' \
        "$BASALT_ADA_KV" "$BASALT_ADA_KV_RESIDENT" "$BASALT_ADA_VRAM_RESERVE_MIB" "$BASALT_ADA_MTP" "$BASALT_ADA_DRAFTER"
    printf 'port=%s\ndata_dir=%s\ncuda_version=%s\nallow_no_key=%s\nkey_sha256=%s\n' \
        "$BASALT_ADA_PORT" "$BASALT_ADA_DATA_DIR" "$CUDA_VERSION" "$BASALT_ADA_ALLOW_NO_KEY" "$key_hash"
    # Several cards add their mode, also an automatic one: an install from
    # before the setting has none in its launcher and is re-applied once.
    # One card adds nothing and keeps its fingerprint.
    if [[ $BASALT_ADA_GPUS == *,* ]]; then printf 'gpu_mode=%s\n' "$BASALT_ADA_GPU_MODE"; fi
}

# The settings that decide how Basalt-Ada is built and launched. save_settings
# records them after every successful install or upgrade, so a failed upgrade
# can roll back to what last worked rather than relaunching with the settings
# that failed (including another model).
SETTING_KEYS=(BASALT_ADA_MODEL BASALT_ADA_HF_REPO BASALT_ADA_ALIAS BASALT_ADA_BUILD_MODELS BASALT_ADA_GPUS BASALT_ADA_GPU_MODE BASALT_ADA_CONTEXT BASALT_ADA_PARALLEL BASALT_ADA_KV BASALT_ADA_KV_RESIDENT BASALT_ADA_VRAM_RESERVE_MIB BASALT_ADA_MTP BASALT_ADA_DRAFTER BASALT_ADA_PORT BASALT_ADA_ALLOW_NO_KEY CUDA_VERSION)

# The pack's architecture and what Basalt-Ada takes for it; model-select.sh
# holds an identical copy (test-provision.sh checks it).
# BEGIN shared pack architecture
# basalt_pack_arch MODEL: the Basalt architecture id an official pack needs in
# the engine, from its file name; nothing for a name this script does not know.
basalt_pack_arch() {
    case $1 in
        Qwen3.8-FN-*|Qwen4-35B-A3B*|Swift-Qwen4-*) echo qwen4exp ;;
        Qwen3.6-35B-A3B*) echo qwen35moe ;;
        Qwen3.8-27B*) echo qwen35 ;;
        DeepSeek-V4.1-Flash*) echo deepseek41 ;;
        Hy4-flash*) echo hy4flash ;;
        Inkling-2-Mini*) echo inkling2 ;;
        ERNIE-5.5-Flash*) echo ernie55 ;;
        Gemma-4-*) echo gemma4 ;;
        Mistral-5-Nano*) echo mistral5 ;;
        GLM5.3-Flash*|GLM-5.3-Flash*) echo glm5next ;;
    esac
}

# basalt_arch_limits ARCH: what Basalt-Ada's flag table and adapters
# (2026-12-20) give ARCH, as KV formats|KV formats that stream
# (--kv-resident)|several requests|most context tokens (empty: the installer's
# own limit)|most GPUs (empty: no limit here). fp16 passes no --kv, so a model
# whose own default is fp8 (DeepSeek, ERNIE, Mistral 5) keeps it. Basalt-Ada
# streams k8v4 on Qwen4 and Flash-Next, which upstream Basalt refuses; the
# Qwen3.x stacks stream fp16 and int8 only. ERNIE-5.5-Flash and GLM-5.3-Flash
# run one sequence (no --max-running).
basalt_arch_limits() {
    case $1 in
        qwen4exp) echo 'fp16 int8 nvfp4 k8v4 k8v5|fp16 int8 nvfp4 k8v4 k8v5|yes||' ;;
        qwen35) echo 'fp16 int8 nvfp4 k8v5|fp16 int8|yes|262144|' ;;
        qwen35moe) echo 'fp16 int8 nvfp4 k8v5|fp16 int8|yes|262144|1' ;;
        deepseek41) echo 'fp16 fp8||yes||' ;;
        hy4flash) echo 'fp16 fp8||yes||' ;;
        inkling2) echo 'fp16 fp8 int8 nvfp4||yes||' ;;
        ernie55) echo 'fp16 fp8||no||' ;;
        gemma4) echo 'fp16 fp8||yes|262144|1' ;;
        mistral5) echo 'fp16 fp8 int8||yes||' ;;
        glm5next) echo 'fp16||no||' ;;
    esac
}

# basalt_settings_problem MODEL: why the BASALT_ADA_* settings do not suit
# MODEL's architecture, as one line; nothing when they do or MODEL is not
# recognised.
basalt_settings_problem() {
    local arch kv stream slots most gpus own=''
    arch=$(basalt_pack_arch "$1")
    [[ -n $arch ]] || return 0
    if [[ $BASALT_ADA_BUILD_MODELS != all && ";$BASALT_ADA_BUILD_MODELS;" != *";$arch;"* ]]; then
        echo "$1 needs the $arch architecture: add it to BASALT_ADA_BUILD_MODELS (e.g. BASALT_ADA_BUILD_MODELS=${BASALT_ADA_BUILD_MODELS//;/,},$arch)."
        return 0
    fi
    IFS='|' read -r kv stream slots most gpus <<< "$(basalt_arch_limits "$arch")"
    # Community STQ and local EXL3 packs run on one card (peer and split are refused).
    case $1 in *-STQ-*|*-EXL3-*) gpus=1 ;; esac
    case $arch in deepseek41|ernie55|mistral5) own=' (fp16 passes no --kv, which keeps its own fp8 cache)' ;; esac
    if [[ $BASALT_ADA_KV == q4_0 ]]; then
        echo "Basalt no longer has a q4_0 KV cache (removed 2026-12-12): set BASALT_ADA_KV to one of ${kv// /, } (nvfp4 takes the memory q4_0 did)."
    elif [[ " $kv " != *" $BASALT_ADA_KV "* ]]; then
        echo "$1 takes no BASALT_ADA_KV=$BASALT_ADA_KV: use ${kv// / or }$own."
    elif (( BASALT_ADA_KV_RESIDENT > 0 )) && [[ -z $stream ]]; then
        echo "$1 does not stream its KV cache: set BASALT_ADA_KV_RESIDENT=0."
    elif (( BASALT_ADA_KV_RESIDENT > 0 )) && [[ " $stream " != *" $BASALT_ADA_KV "* ]]; then
        echo "$1 streams only a ${stream// / or } KV cache: set BASALT_ADA_KV_RESIDENT=0 or BASALT_ADA_KV to one of them."
    elif [[ $slots == no ]] && (( BASALT_ADA_PARALLEL != 1 )); then
        echo "$1 runs one request at a time: set BASALT_ADA_PARALLEL=1."
    elif [[ -n $most ]] && (( BASALT_ADA_CONTEXT > most )); then
        echo "$1 takes at most $most context tokens: lower BASALT_ADA_CONTEXT."
    elif [[ $gpus == 1 && $BASALT_ADA_GPUS == *,* ]]; then
        echo "$1 runs on one GPU: set BASALT_ADA_GPUS to a single card."
    elif [[ ${BASALT_ADA_DRAFTER:-auto} != auto && $arch != qwen4exp ]]; then
        # Only Qwen4 (qwen4exp) packs can hold several drafters (--drafter).
        echo "$1 drafts with its pack's own drafter only: set BASALT_ADA_DRAFTER=auto (BASALT_ADA_MTP=off drafts nothing)."
    fi
}

# basalt_gpu_mode: the --gpu-mode two or more cards start with; nothing for one
# card, which takes none. Basalt (0.5.7 on) refuses several cards without a mode
# and never picks one; auto is peer, its replacement for the old automatic use
# of a second card.
basalt_gpu_mode() {
    [[ $BASALT_ADA_GPUS == *,* ]] || return 0
    if [[ $BASALT_ADA_GPU_MODE == auto ]]; then echo peer; else echo "$BASALT_ADA_GPU_MODE"; fi
}

# basalt_arch_modes ARCH: the GPU modes ARCH takes and the most cards of each
# (upstream's docs/configuration/gpus.md, 2026-12-31); nothing when it runs on
# one card only. Of qwen4exp, only Qwen4-35B-A3B takes tensor.
basalt_arch_modes() {
    case $1 in
        qwen4exp) echo 'peer:4 split:8 tensor:2' ;;
        qwen35) echo 'peer:2 split:8' ;;
        deepseek41) echo 'peer:5 split:2' ;;
        hy4flash) echo 'peer:4 split:2' ;;
        inkling2) echo 'peer:2 split:2' ;;
        ernie55) echo 'peer:6 split:2' ;;
        mistral5) echo 'peer:6 tensor:2' ;;
        glm5next) echo 'peer:2' ;;
    esac
}

# basalt_gpu_mode_problem MODEL: why the cards and GPU mode do not suit MODEL,
# as one line; nothing when they do. Not part of basalt_settings_problem, which
# also judges saved records: an old record must still load so it can be changed.
basalt_gpu_mode_problem() {
    local arch mode modes entry most='' names='' cards
    mode=$(basalt_gpu_mode)
    if [[ -z $mode ]]; then
        [[ $BASALT_ADA_GPU_MODE == auto ]] ||
            echo "BASALT_ADA_GPU_MODE=$BASALT_ADA_GPU_MODE needs two or more cards in BASALT_ADA_GPUS: add a card, or set BASALT_ADA_GPU_MODE=auto."
        return 0
    fi
    cards=${BASALT_ADA_GPUS//[^,]/}
    cards=$(( ${#cards} + 1 ))
    if [[ $mode == tensor ]] && (( cards != 2 )); then
        echo "BASALT_ADA_GPU_MODE=tensor takes two cards, not $cards: change BASALT_ADA_GPUS."
        return 0
    fi
    arch=$(basalt_pack_arch "$1")
    [[ -n $arch ]] || return 0
    modes=$(basalt_arch_modes "$arch")
    [[ $arch != qwen4exp || $1 == *Qwen4-35B-A3B* ]] || modes=${modes% tensor:2}
    if [[ -z $modes ]]; then
        echo "$1 runs on one GPU: set BASALT_ADA_GPUS to a single card."
        return 0
    fi
    for entry in $modes; do
        names+="${names:+ or }${entry%:*}"
        [[ ${entry%:*} != "$mode" ]] || most=${entry#*:}
    done
    if [[ -z $most ]]; then
        echo "$1 takes no BASALT_ADA_GPU_MODE=$mode: use $names."
    elif (( cards > most )); then
        echo "$1 takes at most $most cards with BASALT_ADA_GPU_MODE=$mode: list fewer in BASALT_ADA_GPUS."
    elif [[ $arch == mistral5 && $mode == tensor ]] && (( BASALT_ADA_PARALLEL != 1 )); then
        echo "$1 runs one request at a time with BASALT_ADA_GPU_MODE=tensor: set BASALT_ADA_PARALLEL=1."
    elif [[ $mode != peer && ${BASALT_ADA_DRAFTER:-auto} == dmtp ]]; then
        echo "BASALT_ADA_DRAFTER=dmtp does not run with BASALT_ADA_GPU_MODE=$mode: use peer, or another drafter."
    fi
}
# END shared pack architecture

# validate_settings: die unless every setting has a value this script accepts.
validate_settings() {
    [[ $BASALT_ADA_MODEL =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ && $BASALT_ADA_MODEL == *.basalt ]] || die 'Invalid BASALT_ADA_MODEL (a .basalt file name).'
    [[ $BASALT_ADA_HF_REPO =~ ^https://[A-Za-z0-9._/-]+$ ]] || die 'Invalid BASALT_ADA_HF_REPO (must be an https URL).'
    [[ $BASALT_ADA_ALIAS =~ ^[A-Za-z0-9._:-]{1,128}$ ]] || die 'Invalid BASALT_ADA_ALIAS.'
    [[ $BASALT_ADA_BUILD_MODELS =~ ^(all|[a-z0-9]+(;[a-z0-9]+)*)$ ]] ||
        die 'Invalid BASALT_ADA_BUILD_MODELS (Basalt architecture ids such as qwen4exp,qwen35moe, or all).'
    [[ $BASALT_ADA_GPUS =~ ^[0-9]+(,[0-9]+)*$ ]] || die 'Invalid BASALT_ADA_GPUS (e.g. 0 or 0,1).'
    [[ $BASALT_ADA_GPU_MODE =~ ^(auto|peer|split|tensor)$ ]] || die 'BASALT_ADA_GPU_MODE must be auto, peer, split or tensor.'
    [[ $BASALT_ADA_CONTEXT =~ ^[1-9][0-9]{0,5}$ ]] || die 'Invalid BASALT_ADA_CONTEXT (1 to 999999 tokens).'
    [[ $BASALT_ADA_PARALLEL =~ ^([1-9]|[1-5][0-9]|6[0-4])$ ]] || die 'BASALT_ADA_PARALLEL must be 1 to 64.'
    [[ $BASALT_ADA_KV != q4_0 ]] ||
        die 'Basalt no longer has a q4_0 KV cache (removed 2026-12-12): set BASALT_ADA_KV=nvfp4, which takes the same memory.'
    [[ $BASALT_ADA_KV =~ ^(fp16|fp8|int8|nvfp4|k8v4|k8v5)$ ]] || die 'Invalid BASALT_ADA_KV (fp16, fp8, int8, nvfp4, k8v4 or k8v5).'
    [[ $BASALT_ADA_KV_RESIDENT =~ ^(0|[1-9][0-9]{0,5})$ ]] || die 'Invalid BASALT_ADA_KV_RESIDENT.'
    [[ $BASALT_ADA_MTP =~ ^(auto|off)$ ]] || die 'BASALT_ADA_MTP must be auto or off.'
    [[ $BASALT_ADA_DRAFTER =~ ^(auto|mtp|dflash2|dmtp)$ ]] || die 'BASALT_ADA_DRAFTER must be auto, mtp, dflash2 or dmtp.'
    [[ $BASALT_ADA_MTP != off || $BASALT_ADA_DRAFTER == auto ]] ||
        die "BASALT_ADA_DRAFTER=$BASALT_ADA_DRAFTER needs drafting: BASALT_ADA_MTP=off drafts nothing. Set one of them back to auto."
    if (( BASALT_ADA_KV_RESIDENT > 0 )); then
        # Basalt-Ada streams k8v4 as well (upstream Basalt does not); which
        # formats a recognised pack streams is checked below.
        (( BASALT_ADA_KV_RESIDENT >= 20480 && BASALT_ADA_KV_RESIDENT <= BASALT_ADA_CONTEXT )) ||
            die 'BASALT_ADA_KV_RESIDENT must be at least 20480 and no greater than BASALT_ADA_CONTEXT.'
        [[ $BASALT_ADA_KV != fp8 ]] || die 'BASALT_ADA_KV=fp8 cannot be combined with BASALT_ADA_KV_RESIDENT.'
    fi
    # A recognised pack's architecture must be built and take these settings.
    local problem
    problem=$(basalt_settings_problem "$BASALT_ADA_MODEL")
    [[ -z $problem ]] || die "$problem"
    [[ $BASALT_ADA_VRAM_RESERVE_MIB =~ ^[1-9][0-9]{0,4}$ ]] && (( BASALT_ADA_VRAM_RESERVE_MIB >= 128 )) ||
        die 'BASALT_ADA_VRAM_RESERVE_MIB must be at least 128 MiB (Linux minimum).'
    [[ $BASALT_ADA_PORT =~ ^[1-9][0-9]{0,4}$ ]] && (( BASALT_ADA_PORT <= 65535 )) || die 'Invalid BASALT_ADA_PORT.'
    [[ $BASALT_ADA_ALLOW_NO_KEY =~ ^(true|false)$ ]] || die 'BASALT_ADA_ALLOW_NO_KEY must be true or false.'
    [[ $CUDA_VERSION =~ ^[0-9]+\.[0-9]+$ ]] || die 'Invalid CUDA_VERSION.'
}

# settings_env: the settings as KEY=value lines (no secrets).
settings_env() {
    local key
    for key in "${SETTING_KEYS[@]}"; do printf '%s=%s\n' "$key" "${!key}" || return 1; done
}

# load_settings FILE: set the recorded settings from FILE. The file is parsed,
# never sourced: only the known keys are read, and nothing is changed unless
# every key is present and valid. Returns 1 otherwise.
load_settings() {
    local file=$1 line key
    local -A found=()
    [[ -r $file ]] || return 1
    while IFS= read -r line; do
        [[ $line =~ ^([A-Z][A-Z_]*)=(.*)$ ]] || continue
        [[ " ${SETTING_KEYS[*]} " == *" ${BASH_REMATCH[1]} "* ]] || continue
        found[${BASH_REMATCH[1]}]=${BASH_REMATCH[2]}
    done < "$file"
    # Records from before this setting (2027-01) hold no GPU mode.
    [[ -v found[BASALT_ADA_GPU_MODE] ]] || found[BASALT_ADA_GPU_MODE]=auto
    for key in "${SETTING_KEYS[@]}"; do [[ -v found[$key] ]] || return 1; done
    # Validate in a subshell first: validate_settings dies on a bad value.
    (
        for key in "${SETTING_KEYS[@]}"; do printf -v "$key" '%s' "${found[$key]}"; done
        validate_settings
    ) >/dev/null 2>&1 || return 1
    for key in "${SETTING_KEYS[@]}"; do printf -v "$key" '%s' "${found[$key]}"; done
    # Paths derived from the settings follow them.
    model_path="$BASALT_ADA_DATA_DIR/models/$BASALT_ADA_MODEL"
}

# fingerprint_env FILE: the installed-settings fingerprint as the KEY=value
# lines load_settings reads: the fallback when installed-env has been lost.
fingerprint_env() {
    sed -n -e 's/^model=/BASALT_ADA_MODEL=/p' \
        -e 's/^hf_repo=/BASALT_ADA_HF_REPO=/p' \
        -e 's/^alias=/BASALT_ADA_ALIAS=/p' \
        -e 's/^build_models=/BASALT_ADA_BUILD_MODELS=/p' \
        -e 's/^gpus=/BASALT_ADA_GPUS=/p' \
        -e 's/^gpu_mode=/BASALT_ADA_GPU_MODE=/p' \
        -e 's/^context=/BASALT_ADA_CONTEXT=/p' \
        -e 's/^parallel=/BASALT_ADA_PARALLEL=/p' \
        -e 's/^kv=/BASALT_ADA_KV=/p' \
        -e 's/^kv_resident=/BASALT_ADA_KV_RESIDENT=/p' \
        -e 's/^vram_reserve_mib=/BASALT_ADA_VRAM_RESERVE_MIB=/p' \
        -e 's/^mtp=/BASALT_ADA_MTP=/p' \
        -e 's/^drafter=/BASALT_ADA_DRAFTER=/p' \
        -e 's/^port=/BASALT_ADA_PORT=/p' \
        -e 's/^cuda_version=/CUDA_VERSION=/p' \
        -e 's/^allow_no_key=/BASALT_ADA_ALLOW_NO_KEY=/p' "$1"
}

# saved_settings: an existing installation keeps its settings on every rerun,
# with or without --upgrade: the record of its last good install, or when that
# record is gone, its installed-settings fingerprint.
# Explicit, non-empty environment values win. Only a fresh install with no
# checkout, unit or settings record uses the defaults below.
saved_settings() {
    local key
    local -A overrides=()
    for key in "${SETTING_KEYS[@]}"; do
        if [[ -n ${!key-} ]]; then overrides[$key]=${!key}; fi
    done
    if [[ -e $BASALT_ADA_ETC_DIR/installed-env ]]; then
        load_settings "$BASALT_ADA_ETC_DIR/installed-env" ||
            die "Invalid or incomplete $BASALT_ADA_ETC_DIR/installed-env. Fix it, or remove it to fall back to installed-settings; explicit settings in the environment still win."
    elif [[ -e $BASALT_ADA_ETC_DIR/installed-settings || -L $BASALT_ADA_ETC_DIR/installed-settings ||
            -e $BASALT_ADA_ETC_DIR/pending-env || -L $BASALT_ADA_ETC_DIR/pending-env ||
            -e $BASALT_ADA_DIR/.git || -L $BASALT_ADA_DIR/.git ||
            -e $UNIT_DIR/basalt.service || -L $UNIT_DIR/basalt.service ]]; then
        # A checkout or unit still identifies an existing installation when
        # its records have been lost. Never apply fresh defaults to it.
        if [[ -f $BASALT_ADA_ETC_DIR/installed-settings && -r $BASALT_ADA_ETC_DIR/installed-settings ]] &&
                load_settings <(fingerprint_env "$BASALT_ADA_ETC_DIR/installed-settings"); then
            note "Using the settings recorded in $BASALT_ADA_ETC_DIR/installed-settings (installed-env is missing)."
        elif [[ ! -e $BASALT_ADA_ETC_DIR/installed-settings && ! -L $BASALT_ADA_ETC_DIR/installed-settings &&
                -f $BASALT_ADA_ETC_DIR/pending-env && -r $BASALT_ADA_ETC_DIR/pending-env ]] &&
                load_settings "$BASALT_ADA_ETC_DIR/pending-env"; then
            # A first install that stopped part-way resumes with the settings it
            # was started with, never with the defaults.
            note "Resuming an interrupted install with the settings it was started with ($BASALT_ADA_ETC_DIR/pending-env)."
        else
            local missing
            if [[ -e $BASALT_ADA_ETC_DIR/installed-settings || -L $BASALT_ADA_ETC_DIR/installed-settings ]]; then
                missing="Cannot read this installation's settings from $BASALT_ADA_ETC_DIR/installed-settings"
            else
                missing="Found an existing Basalt-Ada installation (checkout, unit or pending-env) but no readable settings record (installed-env, installed-settings or pending-env in $BASALT_ADA_ETC_DIR)"
            fi
            for key in "${SETTING_KEYS[@]}"; do
                [[ -v overrides[$key] ]] ||
                    die "$missing; set ${SETTING_KEYS[*]} explicitly, or restore a record."
            done
        fi
    fi
    # A drafter belongs to its pack. A new pack, including another Qwen4 pack,
    # starts with its own drafter unless one is explicitly chosen for it.
    if [[ -v overrides[BASALT_ADA_MODEL] && ! -v overrides[BASALT_ADA_DRAFTER] &&
          ${overrides[BASALT_ADA_MODEL]} != "${BASALT_ADA_MODEL:-}" ]]; then
        BASALT_ADA_DRAFTER=auto
    fi
    for key in "${!overrides[@]}"; do printf -v "$key" '%s' "${overrides[$key]}"; done
}

# --- Streamed KV cache RAM (the same estimate as model-select.sh) --------------
# This script runs alone inside the CT, so it carries its own copy of the
# host's estimate; test-provision.sh checks that the copies match.
# BEGIN shared KV RAM estimate
# basalt_kv_cell_bytes KV: bytes per context cell in the pinned RAM copy of a
# streamed cache: 12 QSA layers and the MTP drafter's, each 2 KV heads of 256
# dims (upstream qsa_real_shapes and kv_block_bytes): fp16 2048, int8 1056,
# k8v5 928 (Q8_0 keys and Q5_1 values), k8v4 816 (int8 keys and Q4_0 values,
# which Basalt-Ada streams) and nvfp4 576 (E2M1 codes with an E4M3 scale per 16
# values). The Flash-Next/Qwen4 geometry: an estimate for the other packs.
basalt_kv_cell_bytes() {
    case $1 in
        fp16) echo $((13 * 2048)) ;;
        int8) echo $((13 * 1056)) ;;
        k8v5) echo $((13 * 928)) ;;
        k8v4) echo $((13 * 816)) ;;
        nvfp4) echo $((13 * 576)) ;;
        *) echo 0 ;;
    esac
}

# basalt_kv_host_mib CONTEXT KV RESIDENT: MiB of RAM Basalt pins for a streamed
# KV cache, or 0 when the whole cache stays in VRAM. The RAM copy holds every
# cell of the context, not only those past RESIDENT, in pages of 4 cells.
basalt_kv_host_mib() {
    local pages=$(( ($1 + 3) / 4 )) resident_pages=$(( ($3 + 3) / 4 ))
    if (( $3 <= 0 || resident_pages >= pages )); then echo 0; return 0; fi
    echo $(( (pages * 4 * $(basalt_kv_cell_bytes "$2") + 1048575) / 1048576 ))
}

# basalt_gib MIB: MIB as GiB with one decimal.
basalt_gib() { printf '%d.%d' $(( $1 / 1024 )) $(( $1 % 1024 * 10 / 1024 )); }

# basalt_kv_ram_warning KV_MIB EXPERTS_MIB LIMIT_MIB LIMIT: a warning line when
# the pinned KV cache, the pack's routed experts (EXPERTS_MIB; empty when not
# known) and 16 GiB for the server, buffers and checkpoints exceed LIMIT_MIB,
# described as LIMIT. Nothing when it fits, nothing streams or LIMIT_MIB is not
# known. The budget is the model recommendation's, so it is conservative:
# Basalt can keep some experts in VRAM, but the pinned cache cannot move.
basalt_kv_ram_warning() {
    local kv=$1 experts=$2 limit=$3 what=$4 need with
    [[ $kv =~ ^[0-9]+$ && $limit =~ ^[0-9]+$ ]] && (( kv > 0 )) || return 0
    need=$(( kv + ${experts:-0} + 16384 ))
    (( need > limit )) || return 0
    if [[ -n $experts ]]; then
        with="the pack's $(basalt_gib "$experts") GiB of routed experts and 16 GiB for the server"
    else
        with="16 GiB for the server (and the routed experts of this pack, whose size is not known)"
    fi
    printf 'Warning: the streamed KV cache pins about %s GiB of RAM; with %s that is about %s GiB, more than %s (%s GiB). Basalt-Ada may fail to pin the cache or start with fewer experts in RAM. Add RAM, lower BASALT_ADA_CONTEXT, choose a smaller BASALT_ADA_KV (int8 is half of fp16, nvfp4 about half of int8), or set BASALT_ADA_KV_RESIDENT=0 to keep the cache in VRAM.\n' \
        "$(basalt_gib "$kv")" "$with" "$(basalt_gib "$need")" "$what" "$(basalt_gib "$limit")"
}
# END shared KV RAM estimate

# basalt_pack_experts_mib FILE: the routed expert set (MiB) of a pack in
# model-select.sh's table; nothing for another file.
basalt_pack_experts_mib() {
    local tenths
    case $1 in
        Qwen4-35B-A3B-STQ-2.500bpw-8GB.basalt) tenths=95 ;;
        Qwen4-35B-A3B-STQ-2.750bpw-12GB.basalt) tenths=105 ;;
        Qwen4-35B-A3B-STQ-3.000bpw-16GB.basalt) tenths=114 ;;
        Qwen4-35B-A3B-NVFP4.basalt|Swift-Qwen4-35B-A3B-NVFP4.basalt) tenths=169 ;;
        *) return 0 ;;
    esac
    printf '%s\n' "$(( (tenths * 1024 + 9) / 10 ))"
}

# ct_memory_mib: this CT's memory limit in MiB (LXCFS shows it as MemTotal; a
# numeric cgroup memory.max that is lower wins), or nothing when unreadable.
ct_memory_mib() {
    local mib='' max=''
    if [[ -r /proc/meminfo ]]; then
        mib=$(awk '/^MemTotal:/ { printf "%d", $2 / 1024; exit }' /proc/meminfo)
    fi
    if [[ -r /sys/fs/cgroup/memory.max ]]; then max=$(< /sys/fs/cgroup/memory.max); fi
    if [[ $max =~ ^[0-9]+$ ]] && { [[ ! $mib =~ ^[0-9]+$ ]] || (( max / 1048576 < mib )); }; then
        mib=$(( max / 1048576 ))
    fi
    [[ ! $mib =~ ^[0-9]+$ ]] || printf '%s\n' "$mib"
}

# kv_ram_check: with KV streaming, report the RAM the cache pins and warn when
# this CT cannot also hold the pack's experts. Every slot holds the whole
# context and its own pinned copy of it. A warning only: the estimate is
# conservative, and the CT's memory can be raised with pct set --memory.
kv_ram_check() {
    local kv_mib limit slots=''
    kv_mib=$(basalt_kv_host_mib "$BASALT_ADA_CONTEXT" "$BASALT_ADA_KV" "$BASALT_ADA_KV_RESIDENT")
    (( kv_mib > 0 )) || return 0
    kv_mib=$(( kv_mib * BASALT_ADA_PARALLEL ))
    (( BASALT_ADA_PARALLEL == 1 )) || slots=" in each of $BASALT_ADA_PARALLEL slots"
    note "KV streaming: $BASALT_ADA_KV_RESIDENT of $BASALT_ADA_CONTEXT cells stay in VRAM$slots; the whole $BASALT_ADA_KV cache takes about $(basalt_gib "$kv_mib") GiB of pinned RAM."
    limit=$(ct_memory_mib)
    if [[ -z $limit ]]; then
        note 'Warning: could not read this CT'"'"'s memory limit, so the RAM for the streamed KV cache was not checked.'
        return 0
    fi
    basalt_kv_ram_warning "$kv_mib" "$(basalt_pack_experts_mib "$BASALT_ADA_MODEL")" "$limit" "this CT's memory" >&2
}

# End install helpers. ----------------------------------------------------------

# as_service CMD...: run CMD as the service account. The installer lock's
# descriptor is closed for it, so nothing it leaves running in the background
# (git's detached housekeeping, an upstream script's helper) holds the lock
# after the installer has exited.
as_service() {
    if [[ -n ${install_lock_fd:-} ]]; then
        runuser -u "$SERVICE_USER" -- env HOME="$BASALT_ADA_DATA_DIR" "$@" {install_lock_fd}>&-
    else
        runuser -u "$SERVICE_USER" -- env HOME="$BASALT_ADA_DATA_DIR" "$@"
    fi
}
git_root() { git -c safe.directory="$BASALT_ADA_DIR" -C "$BASALT_ADA_DIR" "$@"; }
verify_source_origin() {
    local origin
    origin=$(git_root remote get-url origin)
    [[ $origin == "$BASALT_ADA_URL" ]] || die "Existing $BASALT_ADA_DIR origin does not match BASALT_ADA_URL: $origin"
}

# Fetch BASALT_ADA_COMMIT (or the tip of BASALT_ADA_REF) into FETCH_HEAD without
# touching the checkout, and print the fetched commit.
fetch_target() {
    local fetched
    if [[ ! -d $BASALT_ADA_DIR/.git ]]; then
        as_service git init -q "$BASALT_ADA_DIR"
        as_service git -C "$BASALT_ADA_DIR" remote add origin "$BASALT_ADA_URL"
    fi
    as_service git -c gc.autoDetach=false -c maintenance.autoDetach=false -C "$BASALT_ADA_DIR" fetch -q --depth 1 origin "${BASALT_ADA_COMMIT:-$BASALT_ADA_REF}" >&2 || return 1
    fetched=$(git_root rev-parse FETCH_HEAD) || return 1
    if [[ -n $BASALT_ADA_COMMIT && ${fetched,,} != "${BASALT_ADA_COMMIT,,}" ]]; then
        note "Fetched $fetched; expected $BASALT_ADA_COMMIT."
        return 1
    fi
    printf '%s\n' "$fetched"
}

# Check out a commit that is already in the local repository (no network).
checkout_local() {
    as_service git -C "$BASALT_ADA_DIR" checkout -q --detach "$1"
    printf 'Basalt-Ada source commit: %s\n' "$(git_root rev-parse HEAD)"
}

# ensure_build_deps: the host-side packages the build and the venv need.
ensure_build_deps() {
    if (( dry_run )); then
        printf '+ apt-get install ca-certificates curl git openssl python3 python3-venv python3-pip cmake g++ make\n'
        printf '+ bash cuda-toolkit.sh (CUDA >= %s toolkit, user-space only)\n' "$CUDA_VERSION"
        return 0
    fi
    local missing=()
    local tool package
    for tool in curl git openssl python3 cmake g++ make; do
        command -v "$tool" >/dev/null 2>&1 || missing+=("$tool")
    done
    for package in ca-certificates python3-venv; do
        [[ $(dpkg-query -W -f='${Status}' "$package" 2>/dev/null) == 'install ok installed' ]] || missing+=("$package")
    done
    if [[ ${#missing[@]} -gt 0 ]]; then
        export DEBIAN_FRONTEND=noninteractive
        apt-get update
        apt-get install -y ca-certificates curl git openssl \
            python3 python3-venv python3-pip cmake g++ make
    fi
    command -v python3 >/dev/null 2>&1 || die 'python3 is required to build and run Basalt-Ada.'
    # Basalt's configure stops on GCC older than 13 (cmake/requirements.cmake):
    # Ubuntu 22.04 ships 11 and Debian 12 ships 12. Say so before anything stops.
    local gcc_major
    gcc_major=$(g++ -dumpversion 2>/dev/null | cut -d. -f1)
    [[ $gcc_major =~ ^[0-9]+$ ]] && (( gcc_major >= 13 )) ||
        die "Basalt-Ada needs GCC 13 or newer; this CT's g++ is ${gcc_major:-missing}. Use an Ubuntu 24.04/26.04 or Debian 13 CT."
}

# install_cuda_toolkit: a CUDA 13.0+ toolkit (nvcc + runtime), user-space only.
install_cuda_toolkit() {
    if (( dry_run )); then
        printf '+ bash %s (CUDA toolkit >= %s)\n' "$CUDA_TOOLKIT_SH" "$CUDA_VERSION"
        return 0
    fi
    [[ -r $CUDA_TOOLKIT_SH ]] || die "Missing CUDA toolkit installer: $CUDA_TOOLKIT_SH"
    CUDA_VERSION="$CUDA_VERSION" bash "$CUDA_TOOLKIT_SH"
    # After the install, nvcc must be reachable for the build.
    command -v nvcc >/dev/null 2>&1 || [[ -x /usr/local/cuda/bin/nvcc ]] || \
        die 'CUDA toolkit install did not expose nvcc; inspect the cuda-toolkit.sh output.'
}

# The engine is built with -DCMAKE_CUDA_ARCHITECTURES=89 (Ada Lovelace; the
# fork's CMake defaults to 12.0, Blackwell, when none is named) and
# -DBASALT_MODELS="$BASALT_ADA_BUILD_MODELS". The default, qwen4exp, covers
# Qwen4-35B-A3B and Qwen3.8-Flash-Next and skips the other models' sources and
# kernels; qwen35moe adds Qwen3.6-35B-A3B. An id the checkout lacks stops its
# configure.

# The server's Python packages. Up to 2026-12-11 Basalt listed them in
# requirements.txt, installed here into .venv with pip. Since then
# pyproject.toml and uv.lock pin them, and the build's python_env target (on by
# default) runs `uv sync --locked --inexact`, making .venv in the checkout:
# with the uv on PATH, or a pinned uv release the configure downloads from
# GitHub and checks against its SHA256. uv also fetches a Python 3.12+ where
# the CT has none. Either way the launcher runs .venv/bin/python. A cmake too
# old for Basalt (before 3.24) is replaced by one pip installs into a venv of
# its own under the service user's home, never into .venv, which uv may
# recreate during the build.

# build_engine: install the Python deps (or leave them to the build's uv
# sync), and build the engine for compute capability 8.9 on CUDA 13.0+. Run
# as the service user so the venv, build tree and bin/basalt are owned by it.
build_engine() {
    if (( dry_run )); then
        printf '+ (as %s) requirements.txt: python3 -m venv .venv; pip install -r requirements.txt (pyproject.toml + uv.lock: the build runs uv sync into .venv)\n' "$SERVICE_USER"
        printf '+ (as %s) cmake -S . -B build -DCMAKE_BUILD_TYPE=Release -DCMAKE_CUDA_ARCHITECTURES=89 -DBUILD_TESTING=OFF -DBASALT_MODELS=%s\n' \
            "$SERVICE_USER" "$BASALT_ADA_BUILD_MODELS"
        printf '+ (as %s) cmake --build build --parallel <nproc>\n' "$SERVICE_USER"
        return 0
    fi
    as_service bash -c '
        set -euo pipefail
        cd -- "$1"
        if [[ -f requirements.txt ]]; then
            python3 -m venv .venv
            ./.venv/bin/python -m pip install --upgrade pip
            ./.venv/bin/pip install -r requirements.txt
        elif [[ -f pyproject.toml && -f uv.lock ]]; then
            echo "Python packages: pyproject.toml and uv.lock; the build syncs .venv with uv."
        else
            echo "This Basalt checkout has neither requirements.txt nor pyproject.toml with uv.lock; its Python packages cannot be installed." >&2
            exit 1
        fi
        nvcc_bin=
        for candidate in "/usr/local/cuda-$2/bin/nvcc" /usr/local/cuda/bin/nvcc \
                         "$(command -v nvcc || true)" /usr/local/cuda-13*/bin/nvcc; do
            [[ -x $candidate ]] || continue
            nvcc_version=$("$candidate" --version | sed -nE "s/.*release ([0-9]+\.[0-9]+).*/\1/p" | head -n1)
            [[ -n $nvcc_version ]] || continue
            if [[ $(printf "%s\n" "$2" "$nvcc_version" | sort -V | head -n1) == "$2" ]]; then
                nvcc_bin=$candidate
                break
            fi
        done
        [[ -n $nvcc_bin ]] || { echo "CUDA $2 or newer nvcc was not found" >&2; exit 1; }
        cmake_bin=cmake
        cmake_version=$(cmake --version | sed -nE "1s/.* ([0-9]+\.[0-9]+\.[0-9]+).*/\1/p")
        if [[ -z $cmake_version ]] || [[ $(printf "%s\n" 3.24.0 "$cmake_version" | sort -V | head -n1) != 3.24.0 ]]; then
            tools="$HOME/.cache/basalt-build-tools"
            python3 -m venv "$tools"
            "$tools/bin/python" -m pip install "cmake>=3.24,<4"
            cmake_bin=$tools/bin/cmake
        fi
        "$cmake_bin" -S . -B build \
            -DCMAKE_BUILD_TYPE=Release \
            -DCMAKE_CUDA_ARCHITECTURES=89 \
            -DBUILD_TESTING=OFF \
            -DBASALT_MODELS="$3" \
            -DCMAKE_CUDA_COMPILER="$nvcc_bin"
        "$cmake_bin" --build build --parallel "$(nproc)"
    ' _ "$BASALT_ADA_DIR" "$CUDA_VERSION" "$BASALT_ADA_BUILD_MODELS"
    [[ -x $BASALT_ADA_DIR/bin/basalt ]] || die 'The build did not produce an executable bin/basalt.'
    [[ -x $BASALT_ADA_DIR/.venv/bin/python ]] ||
        die "The build left no $BASALT_ADA_DIR/.venv/bin/python for the launcher (the uv sync of the python_env target did not run or failed)."
    note "Engine built: $BASALT_ADA_DIR/bin/basalt"
}

# download_model: fetch BASALT_ADA_MODEL from Hugging Face (resumable), into the
# data dir, owned by the service user. Skipped when the file is already there.
download_model() {
    local model_path="$BASALT_ADA_DATA_DIR/models/$BASALT_ADA_MODEL"
    if [[ -f $model_path ]]; then
        if (( $(stat -c %s "$model_path") > 1000000000 )); then
            note "Model already present: $model_path"
            return 0
        fi
        die "Existing model is too small: $model_path. Inspect or remove it before retrying."
    fi
    if (( dry_run )); then
        printf '+ download %s from %s into %s (resumable; tens of GiB)\n' \
            "$BASALT_ADA_MODEL" "$BASALT_ADA_HF_REPO" "$model_path"
        return 0
    fi
    install -d -m 0750 -o "$SERVICE_USER" -g "$SERVICE_USER" "$BASALT_ADA_DATA_DIR/models"
    local url="$BASALT_ADA_HF_REPO/resolve/main/$BASALT_ADA_MODEL?download=true"
    note "Downloading $BASALT_ADA_MODEL to $model_path (this is tens of GiB and can take a long time)..."
    as_service env "BASALT_ADA_MODEL=$BASALT_ADA_MODEL" "BASALT_ADA_HF_REPO=$BASALT_ADA_HF_REPO" "BASALT_ADA_MODEL_URL=$url" "BASALT_ADA_MODEL_PATH=$model_path" bash -c '
        set -euo pipefail
        cd "$(dirname "$BASALT_ADA_MODEL_PATH")"
        if [[ ! -f "$BASALT_ADA_MODEL" ]]; then
            # Keep a failed or interrupted transfer as .part; never serve it.
            if ! curl -fL --retry 5 --retry-delay 2 --continue-at - -o "${BASALT_ADA_MODEL}.part" "$BASALT_ADA_MODEL_URL"; then
                echo "Model download failed: $BASALT_ADA_MODEL_URL. Check BASALT_ADA_MODEL against the files in BASALT_ADA_HF_REPO; retry with an explicit BASALT_ADA_MODEL if the pack was removed." >&2
                exit 1
            fi
            size=$(stat -c %s "${BASALT_ADA_MODEL}.part")
            (( size > 1000000000 )) || { echo "model download is only $size bytes" >&2; exit 1; }
            mv -f "${BASALT_ADA_MODEL}.part" "$BASALT_ADA_MODEL"
        fi
        size=$(stat -c %s "$BASALT_ADA_MODEL")
        (( size > 1000000000 )) || { echo "model $BASALT_ADA_MODEL is only $size bytes; the download looks wrong" >&2; exit 1; }
        chmod 0640 "$BASALT_ADA_MODEL"
        echo "Model ready: $BASALT_ADA_MODEL ($size bytes)"
    '
}

# Unchanged since the last successful install or upgrade, and serving?
nothing_to_do() {
    [[ -f $BASALT_ADA_ETC_DIR/installed-settings ]] &&
        [[ $(settings_fingerprint) == "$(< "$BASALT_ADA_ETC_DIR/installed-settings")" ]] &&
        cmp -s "$source_dir/basalt.service" "$UNIT_DIR/basalt.service" &&
        [[ -f $BASALT_ADA_DATA_DIR/models/$BASALT_ADA_MODEL ]] &&
        systemctl is-active --quiet basalt.service &&
        probe_health
}

write_unit() {
    start_env > "$BASALT_ADA_ETC_DIR/basalt.env"
    chmod 0644 "$BASALT_ADA_ETC_DIR/basalt.env"
    install -m 0644 "$source_dir/basalt.service" "$UNIT_DIR/basalt.service"
    systemctl daemon-reload
}

# Upstream answers /health without a key. A 200 alone is insufficient: the
# response reports loaded=false while the engine is still coming up.
probe_health() {
    curl -fsS --max-time 5 "http://127.0.0.1:${BASALT_ADA_PORT}/health" 2>/dev/null |
        python3 -c 'import json,sys; h=json.load(sys.stdin); sys.exit(0 if h.get("status") == "ok" and h.get("loaded") is True else 1)' \
            >/dev/null 2>&1
}

# restart_service: (re)start basalt.service. A start that failed several times
# in a row (an upgrade's new engine, retried by Restart=on-failure) leaves the
# unit at its start limit, where systemd refuses every further start for
# StartLimitIntervalSec; clear that first, so a rollback can start the old
# runtime at once.
restart_service() {
    systemctl reset-failed basalt.service 2>/dev/null || true
    systemctl restart basalt.service
}

wait_ready() {
    local deadline=$(( SECONDS + BASALT_ADA_READY_TIMEOUT ))
    while (( SECONDS < deadline )); do
        probe_health && return 0
        if systemctl is-failed --quiet basalt.service; then
            note "basalt.service failed; see journalctl -u basalt."
            return 1
        fi
        sleep 5
    done
    note "Basalt-Ada has not answered on port $BASALT_ADA_PORT within ${BASALT_ADA_READY_TIMEOUT}s; see journalctl -u basalt."
    return 1
}

ensure_service_user() {
    local node group gid
    getent group "$SERVICE_USER" >/dev/null || groupadd --system "$SERVICE_USER"
    id -u "$SERVICE_USER" >/dev/null 2>&1 ||
        useradd --system --gid "$SERVICE_USER" --home-dir "$BASALT_ADA_DATA_DIR" \
            --no-create-home --shell /usr/sbin/nologin "$SERVICE_USER"
    # Join each node's non-root group. A node may appear as root:root inside
    # the CT despite the --devN mapping; accept it only if the service account
    # can already read and write it. Never add the account to group root.
    # Join video when available so a later corrected gid=44 mapping still works.
    # shellcheck disable=SC2086  # GPU_NODES is a glob list by design
    for node in $GPU_NODES; do
        [[ -e $node ]] || continue
        gid=$(stat -c %g "$node")
        if [[ $gid == 0 ]]; then
            if as_service test -r "$node" && as_service test -w "$node"; then
                note "WARNING: $node is group root, but $SERVICE_USER can read and write it. Check its actual permissions against the PVE --devN setting; mode 0666 exposes the GPU to all CT users."
                if getent group video >/dev/null; then
                    usermod -aG video "$SERVICE_USER"
                fi
                continue
            fi
            die "$node is group root and $SERVICE_USER cannot read and write it. On the PVE host compare 'pct config <CT_ID>' with the node's actual CT permissions. If its --devN mapping is missing or wrong, set path=$node,gid=44,mode=0660 (44 is video), reboot the CT, and retry; otherwise investigate the device mount and NVIDIA setup."
        fi
        group=$(stat -c %G "$node")
        usermod -aG "$group" "$SERVICE_USER"
        as_service test -r "$node" && as_service test -w "$node" ||
            die "$SERVICE_USER cannot read and write $node after joining group $group (gid $gid); check its CT mode and Proxmox --devN mapping."
    done
    as_service nvidia-smi -L >/dev/null ||
        die "$SERVICE_USER cannot use the NVIDIA GPU even though the device nodes are visible; inspect the CT's --devN mappings and permissions."
}

do_install() {
    if [[ -d $BASALT_ADA_DIR/.git && -f $UNIT_DIR/basalt.service ]]; then
        do_upgrade
        return
    fi
    write_pending
    if (( dry_run )); then
        printf '+ apt-get install ca-certificates curl git openssl python3 python3-venv python3-pip cmake g++ make\n'
        printf '+ bash cuda-toolkit.sh (CUDA >= %s toolkit, user-space only)\n' "$CUDA_VERSION"
        printf '+ create the %s service account; add it to the groups of %s\n' "$SERVICE_USER" "$GPU_NODES"
        printf '+ git fetch --depth 1 %s %s into %s (as %s)\n' "$BASALT_ADA_URL" "${BASALT_ADA_COMMIT:-$BASALT_ADA_REF}" "$BASALT_ADA_DIR" "$SERVICE_USER"
        printf '+ (as %s) Python packages into .venv (pip, or uv in the build); cmake build of %s for sm_89 on CUDA 13.0+\n' \
            "$SERVICE_USER" "$BASALT_ADA_BUILD_MODELS"
        printf '+ download %s from %s into %s (resumable)\n' "$BASALT_ADA_MODEL" "$BASALT_ADA_HF_REPO" "$BASALT_ADA_DATA_DIR/models"
        printf '+ generate %s (the serve.server launcher, holding the API key)\n' "$run_script"
        printf '+ write %s/basalt.env (BASALT_ADA_RUN_SCRIPT) and %s/basalt.service\n' "$BASALT_ADA_ETC_DIR" "$UNIT_DIR"
        run systemctl enable basalt.service
        run systemctl restart basalt.service
        printf '+ wait for http://127.0.0.1:%s/health to report loaded=true (up to %ss)\n' "$BASALT_ADA_PORT" "$BASALT_ADA_READY_TIMEOUT"
        return 0
    fi
    ensure_build_deps
    install_cuda_toolkit
    ensure_api_key
    ensure_service_user
    install -d -m 0700 "$BASALT_ADA_ETC_DIR"
    install -d -o "$SERVICE_USER" -g "$SERVICE_USER" -m 0750 "$BASALT_ADA_DATA_DIR"
    if [[ -d $BASALT_ADA_DIR/.git ]]; then
        verify_source_origin
        chown -R "$SERVICE_USER:$SERVICE_USER" "$BASALT_ADA_DIR" "$BASALT_ADA_DATA_DIR"
        printf 'Resuming the incomplete Basalt-Ada checkout at %s.\n' "$BASALT_ADA_DIR"
    else
        install -d -o "$SERVICE_USER" -g "$SERVICE_USER" -m 0755 "$BASALT_ADA_DIR"
    fi
    local target
    target=$(fetch_target) || die "Could not fetch $BASALT_ADA_URL ${BASALT_ADA_COMMIT:-$BASALT_ADA_REF}."
    checkout_local "$target"
    build_engine
    download_model
    generate_run_script
    write_unit
    systemctl enable basalt.service
    restart_service
    wait_ready || die 'Basalt-Ada did not become ready.'
    save_settings
}

# Check out COMMIT (already local) and bring the service up on it. Runs in a
# subshell with errexit, so any failure returns non-zero to the caller.
apply_checkout() {
    set -e
    checkout_local "$1"
    build_engine
    download_model
    generate_run_script
    write_unit
    restart_service
    wait_ready
}

# Keep a complete runnable checkout at its original absolute path on rollback.
# Models in the separate data directory are not copied. Stop the service before
# taking this snapshot so configs, venv and binaries form one consistent state.
snapshot_runtime() {
    # Snapshots of an earlier revision lived in $BASALT_ADA_ETC_DIR.
    rm -f -- "$BASALT_ADA_ETC_DIR/rollback-runtime.tar" "$BASALT_ADA_ETC_DIR/rollback-runtime.tar.new" "$BASALT_ADA_ETC_DIR/rollback.service" "$BASALT_ADA_ETC_DIR/rollback.env"
    install -d -m 0700 "$BASALT_ADA_STATE_DIR"
    (umask 077
     tar -C "$BASALT_ADA_DIR" --exclude='./.git' -cpf "$BASALT_ADA_STATE_DIR/rollback-runtime.tar.new" . &&
     mv -f -- "$BASALT_ADA_STATE_DIR/rollback-runtime.tar.new" "$BASALT_ADA_STATE_DIR/rollback-runtime.tar") || {
        rm -f -- "$BASALT_ADA_STATE_DIR/rollback-runtime.tar.new"
        return 1
    }
    cp -p -- "$UNIT_DIR/basalt.service" "$BASALT_ADA_STATE_DIR/rollback.service" || return 1
    cp -p -- "$BASALT_ADA_ETC_DIR/basalt.env" "$BASALT_ADA_STATE_DIR/rollback.env"
}

# clear_snapshot: drop the snapshot once it is no longer needed (after a
# successful upgrade or rollback). A failed rollback keeps it for inspection.
clear_snapshot() {
    rm -f -- "$BASALT_ADA_STATE_DIR/rollback-runtime.tar" "$BASALT_ADA_STATE_DIR/rollback-runtime.tar.new" "$BASALT_ADA_STATE_DIR/rollback.service" "$BASALT_ADA_STATE_DIR/rollback.env"
}

# restore_probe_settings: the port from the fingerprint, for installs made
# before installed-env existed.
restore_probe_settings() {
    local port
    port=$(sed -n 's/^port=//p' "$BASALT_ADA_ETC_DIR/installed-settings" 2>/dev/null | tail -n1) || true
    if [[ $port =~ ^[1-9][0-9]{0,4}$ ]] && (( port <= 65535 )); then BASALT_ADA_PORT=$port; fi
}

# No setup, pip, compiler or model download is invoked on this path. The
# caller has set the settings the previous runtime ran with (wait_ready uses
# its port).
restore_runtime() {
    set -e
    [[ $BASALT_ADA_DIR != / && -d $BASALT_ADA_DIR/.git && -s $BASALT_ADA_STATE_DIR/rollback-runtime.tar ]]
    as_service git -C "$BASALT_ADA_DIR" reset -q --hard "$1"
    find "$BASALT_ADA_DIR" -mindepth 1 -maxdepth 1 ! -name .git -exec rm -rf -- {} +
    tar -C "$BASALT_ADA_DIR" -xpf "$BASALT_ADA_STATE_DIR/rollback-runtime.tar"
    install -m 0644 "$BASALT_ADA_STATE_DIR/rollback.service" "$UNIT_DIR/basalt.service"
    cp -p -- "$BASALT_ADA_STATE_DIR/rollback.env" "$BASALT_ADA_ETC_DIR/basalt.env"
    systemctl daemon-reload
    restart_service
    wait_ready
}

do_upgrade() {
    if (( dry_run )); then
        printf '+ git fetch --depth 1 %s %s (before anything is stopped; a failed fetch changes nothing)\n' \
            "$BASALT_ADA_URL" "${BASALT_ADA_COMMIT:-$BASALT_ADA_REF}"
        printf '+ same commit, settings, model and unit, and /health healthy: nothing to do\n'
        printf '+ otherwise: record the current commit; systemctl stop basalt.service; checkout; rebuild; (re)download model; restart; wait for /health loaded=true\n'
        printf '+ on failure: check out the previous commit locally (no network), restore its runnable checkout, launcher and unit without rebuilding or downloads (%s/rollback-runtime.tar, removed afterwards)\n' "$BASALT_ADA_STATE_DIR"
        return 0
    fi
    [[ -d $BASALT_ADA_DIR/.git && -f $UNIT_DIR/basalt.service ]] ||
        die "No Basalt-Ada installation at $BASALT_ADA_DIR; run without --upgrade first."
    verify_source_origin
    ensure_build_deps
    install_cuda_toolkit
    ensure_api_key
    ensure_service_user
    chown -R "$SERVICE_USER:$SERVICE_USER" "$BASALT_ADA_DIR" "$BASALT_ADA_DATA_DIR"
    local previous target
    previous=$(git_root rev-parse HEAD)
    # Keep the running commit reachable so rollback never needs the network.
    as_service git -C "$BASALT_ADA_DIR" update-ref refs/basalt/previous "$previous"
    target=$(fetch_target) ||
        die "Could not fetch $BASALT_ADA_URL ${BASALT_ADA_COMMIT:-$BASALT_ADA_REF}; Basalt-Ada was not stopped or changed."
    if [[ $previous == "$target" ]] && nothing_to_do; then
        # A matching fingerprint is enough to rewrite a lost installed-env.
        if [[ ! -f $BASALT_ADA_ETC_DIR/installed-env ]]; then
            save_settings
        fi
        note 'Basalt-Ada is up to date and healthy; nothing to do.'
        return 0
    fi
    if [[ $previous == "$target" ]]; then
        printf 'Re-applying Basalt-Ada %s (settings, unit or health changed).\n' "$previous"
    else
        printf 'Upgrading Basalt-Ada from %s to %s.\n' "$previous" "$target"
    fi
    # The snapshot below is what a failed upgrade returns to. When the service
    # is not healthy now, say so: that rollback would restore a runtime that
    # is not running either.
    if ! probe_health; then
        note "Note: Basalt-Ada is not healthy before this change (no loaded=true on port $BASALT_ADA_PORT; see journalctl -u basalt). If the new version fails too, the rollback returns to this runtime, which may not start either."
    fi
    upgrade_guard on
    systemctl stop basalt.service
    if ! snapshot_runtime; then
        note 'Could not snapshot the previous runtime; no upgrade was applied.'
        (load_settings "$BASALT_ADA_ETC_DIR/installed-env" || restore_probe_settings
         restart_service; wait_ready) ||
            die 'Snapshot failed and the previous service did not become ready.'
        die 'Runtime snapshot failed; the previous service is running again.'
    fi
    set +e
    ( apply_checkout "$target" )
    rc=$?
    set -e
    if (( rc == 0 )); then
        save_settings
        clear_snapshot
        printf 'Basalt-Ada is running %s.\n' "$(git_root rev-parse HEAD)"
        upgrade_guard off
        return 0
    fi
    note "Upgrade failed; returning to $previous."
    upgrade_guard rollback
    systemctl stop basalt.service || true
    # The settings the previous runtime ran with: the record of the last good
    # install (the fingerprint's port for older installs). wait_ready checks
    # the restored service on that port.
    if load_settings "$BASALT_ADA_ETC_DIR/installed-env"; then
        note "Restoring the settings it last ran with: $(settings_env | tr '\n' ' ')"
    else
        restore_probe_settings
        note 'No record of the previous settings; restoring the complete runtime snapshot.'
    fi
    set +e
    ( restore_runtime "$previous" )
    rc=$?
    set -e
    if (( rc != 0 )); then
        : > "$BASALT_ADA_STATE_DIR/rollback-failed" || true
        die "Rollback to $previous failed too; inspect journalctl -u basalt and $BASALT_ADA_DIR; the snapshot is kept in $BASALT_ADA_STATE_DIR."
    fi
    clear_snapshot
    die "Upgrade failed; Basalt-Ada is running $previous again."
}

# Serialize real runs before reading saved settings. Keep the descriptor open
# for the entire installer; never unlink the lock file while another run may
# be waiting on its inode. Dry runs do not write or take the lock.
acquire_install_lock() {
    (( dry_run )) && return 0
    [[ $EUID -eq 0 ]] || die 'Run as root inside the Basalt-Ada LXC.'
    [[ $BASALT_ADA_ETC_DIR =~ ^/[A-Za-z0-9._/-]+$ && $BASALT_ADA_ETC_DIR != *..* ]] || die 'Invalid BASALT_ADA_ETC_DIR.'
    local previous_umask lock_directory
    lock_directory=$(realpath -m -- "$BASALT_ADA_ETC_DIR") || return 1
    previous_umask=$(umask)
    umask 077
    exec {install_lock_fd}>>"$lock_directory.lock"
    umask "$previous_umask"
    flock -n "$install_lock_fd" || die 'Another Basalt-Ada installer is already running (or a process it started still holds the lock).'
}

# A rename is durable only after its containing directory has been flushed.
# In save_settings this also orders settings publication before the fingerprint.
publish_record() {
    local temporary=$1 destination=$2
    mv -fT -- "$temporary" "$destination" || return 1
    sync -- "${destination%/*}"
}

# Stage a complete, private record beside its destination. Only rename it
# after the writer succeeds, so a failed write cannot truncate a good record.
stage_record() {
    local destination=$1 temporary
    shift
    # A run killed while staging leaves its mktemp file behind (an api-key one
    # holds the key); drop such leftovers before staging a new one.
    rm -f -- "$destination".?????? || return 1
    temporary=$(mktemp "$destination.XXXXXX") || return 1
    # Flush the contents before the caller renames the file into place, so a
    # power loss cannot leave the new name pointing at an empty file.
    if ! "$@" > "$temporary" || ! sync -- "$temporary"; then
        rm -f -- "$temporary"
        return 1
    fi
    printf '%s\n' "$temporary"
}

# write_pending: record the settings a fresh (or resumed) install runs with
# before it changes anything, so an interrupted first install resumes with
# them instead of the defaults. save_settings removes it.
write_pending() {
    (( dry_run )) && return 0
    install -d -m 0700 "$BASALT_ADA_ETC_DIR"
    # Persist a newly created record directory before relying on its checkpoint.
    sync -- "$BASALT_ADA_ETC_DIR/.." || return 1
    local temporary
    temporary=$(stage_record "$BASALT_ADA_ETC_DIR/pending-env" settings_env) || return 1
    if ! publish_record "$temporary" "$BASALT_ADA_ETC_DIR/pending-env"; then
        rm -f -- "$temporary"
        return 1
    fi
}

save_settings() {
    local fingerprint_temporary env_temporary
    fingerprint_temporary=$(stage_record "$BASALT_ADA_ETC_DIR/installed-settings" settings_fingerprint) || return 1
    if ! env_temporary=$(stage_record "$BASALT_ADA_ETC_DIR/installed-env" settings_env); then
        rm -f -- "$fingerprint_temporary"
        return 1
    fi
    # Prepare both records before publishing either. Each rename publishes a
    # complete record. installed-env (the settings every rerun starts from) goes
    # first and the fingerprint (the "nothing to do" marker) last: interrupted
    # between the two, the next run has the new settings and an old marker, so
    # it re-applies them once instead of reverting to the previous settings.
    if ! publish_record "$env_temporary" "$BASALT_ADA_ETC_DIR/installed-env" ||
        ! publish_record "$fingerprint_temporary" "$BASALT_ADA_ETC_DIR/installed-settings"; then
        rm -f -- "$fingerprint_temporary" "$env_temporary"
        return 1
    fi
    # installed.service was written by an earlier revision and is not used.
    rm -f -- "$BASALT_ADA_ETC_DIR/installed.service" "$BASALT_ADA_ETC_DIR/pending-env" || return 1
    sync -- "$BASALT_ADA_ETC_DIR"
}

generate_api_key() {
    # 256 bits of CSPRNG from /dev/urandom, hex-encoded using coreutils.
    od -An -v -N 32 -tx1 /dev/urandom | tr -d '[:space:]'
}

ensure_api_key() {
    install -d -m 0700 "$BASALT_ADA_ETC_DIR"
    # A key write killed mid-way leaves its staging file (holding a key) even
    # when a key is in place by now; never keep such copies around.
    rm -f -- "$BASALT_ADA_ETC_DIR/api-key".?????? || return 1
    if [[ ! -s $BASALT_ADA_ETC_DIR/api-key ]]; then
        local temporary
        temporary=$(stage_record "$BASALT_ADA_ETC_DIR/api-key" generate_api_key) || return 1
        if ! publish_record "$temporary" "$BASALT_ADA_ETC_DIR/api-key"; then
            rm -f -- "$temporary"
            return 1
        fi
    fi
    chmod 0600 "$BASALT_ADA_ETC_DIR/api-key"
    sync -- "$BASALT_ADA_ETC_DIR/api-key" "$BASALT_ADA_ETC_DIR" || return 1
    api_key=$(< "$BASALT_ADA_ETC_DIR/api-key")
}

# --- argument parsing and validation -----------------------------------------
dry_run=0
mode=install
while (( $# )); do
    case $1 in
        --dry-run) dry_run=1 ;;
        --upgrade) mode=upgrade ;;
        --help|-h) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
    shift
done
acquire_install_lock
saved_settings
# A failed rollback keeps the last good runtime in $BASALT_ADA_STATE_DIR; an upgrade
# would snapshot over it and an unchanged run would hide it, so stop until
# someone has looked (see the README).
if (( ! dry_run )) && [[ -e $BASALT_ADA_STATE_DIR/rollback-failed ]]; then
    die "A rollback failed earlier; the previous runtime is kept in $BASALT_ADA_STATE_DIR. Inspect or restore it, then delete $BASALT_ADA_STATE_DIR/rollback-failed and rerun."
fi
BASALT_ADA_REF=${BASALT_ADA_REF:-main}
BASALT_ADA_COMMIT=${BASALT_ADA_COMMIT:-}
BASALT_ADA_HF_REPO=${BASALT_ADA_HF_REPO:-https://huggingface.co/jesdga/Qwen4-35B-A3B-Basalt}
BASALT_ADA_MODEL=${BASALT_ADA_MODEL:-Qwen4-35B-A3B-NVFP4.basalt}
BASALT_ADA_ALIAS=${BASALT_ADA_ALIAS:-qwen4-35b-a3b}
BASALT_ADA_BUILD_MODELS=${BASALT_ADA_BUILD_MODELS:-qwen4exp}
# cmake lists are ;-separated; a comma list is easier to pass through env.
BASALT_ADA_BUILD_MODELS=${BASALT_ADA_BUILD_MODELS//,/;}
BASALT_ADA_GPUS=${BASALT_ADA_GPUS:-0}
BASALT_ADA_GPU_MODE=${BASALT_ADA_GPU_MODE:-auto}
BASALT_ADA_CONTEXT=${BASALT_ADA_CONTEXT:-65536}
BASALT_ADA_PARALLEL=${BASALT_ADA_PARALLEL:-1}
BASALT_ADA_KV=${BASALT_ADA_KV:-int8}
BASALT_ADA_KV_RESIDENT=${BASALT_ADA_KV_RESIDENT:-0}
BASALT_ADA_VRAM_RESERVE_MIB=${BASALT_ADA_VRAM_RESERVE_MIB:-700}
BASALT_ADA_MTP=${BASALT_ADA_MTP:-auto}
BASALT_ADA_DRAFTER=${BASALT_ADA_DRAFTER:-auto}
BASALT_ADA_PORT=${BASALT_ADA_PORT:-8080}
BASALT_ADA_READY_TIMEOUT=${BASALT_ADA_READY_TIMEOUT:-3600}
BASALT_ADA_ALLOW_NO_KEY=${BASALT_ADA_ALLOW_NO_KEY:-false}
CUDA_VERSION=${CUDA_VERSION:-13.0}
[[ $BASALT_ADA_REF =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ && $BASALT_ADA_REF != HEAD && $BASALT_ADA_REF != *..* ]] || die 'Invalid BASALT_ADA_REF.'
[[ $BASALT_ADA_URL =~ ^https://[A-Za-z0-9._/-]+$ ]] || die 'Invalid BASALT_ADA_URL (must be an https URL).'
[[ -z $BASALT_ADA_COMMIT || $BASALT_ADA_COMMIT =~ ^[0-9a-fA-F]{40}$ ]] || die 'Invalid BASALT_ADA_COMMIT.'
validate_settings
gpu_mode_problem=$(basalt_gpu_mode_problem "$BASALT_ADA_MODEL")
[[ -z $gpu_mode_problem ]] || die "$gpu_mode_problem"
[[ $BASALT_ADA_READY_TIMEOUT =~ ^[1-9][0-9]{0,6}$ ]] || die 'Invalid BASALT_ADA_READY_TIMEOUT.'
for path_var in BASALT_ADA_DIR BASALT_ADA_DATA_DIR BASALT_ADA_ETC_DIR BASALT_ADA_STATE_DIR UNIT_DIR; do
    [[ ${!path_var} =~ ^/[A-Za-z0-9._/-]+$ && ${!path_var} != *..* ]] || die "Invalid $path_var."
done
[[ $SERVICE_USER =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die 'Invalid SERVICE_USER.'
kv_ram_check

source_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
[[ -r $source_dir/basalt.service ]] || die "Missing $source_dir/basalt.service"
run_script="$BASALT_ADA_DIR/run-basalt.sh"
api_key='[generated inside CT]'
model_path="$BASALT_ADA_DATA_DIR/models/$BASALT_ADA_MODEL"
if (( ! dry_run )); then
    [[ $EUID -eq 0 ]] || die 'Run as root inside the Basalt-Ada LXC.'
    if [[ -e $BASALT_ADA_DIR && ! -d $BASALT_ADA_DIR/.git ]] && [[ -n $(ls -A "$BASALT_ADA_DIR" 2>/dev/null) ]]; then
        die "$BASALT_ADA_DIR exists but is not a Git checkout; inspect it before continuing."
    fi
    # Before anything is installed or stopped: is a toolkit that meets
    # CUDA_VERSION already here, or can this distro's NVIDIA repository provide it?
    [[ -r $CUDA_TOOLKIT_SH ]] || die "Missing CUDA toolkit installer: $CUDA_TOOLKIT_SH"
    CUDA_VERSION="$CUDA_VERSION" bash "$CUDA_TOOLKIT_SH" --check ||
        die "CUDA $CUDA_VERSION is not available for this CT's distribution (see above)."
    command -v nvidia-smi >/dev/null || die 'nvidia-smi is missing; install host-matched guest NVIDIA userspace first.'
    nvidia-smi -L || die 'NVIDIA GPU is not accessible inside the CT.'
fi

if [[ $mode == upgrade ]]; then
    do_upgrade
else
    do_install
fi
printf 'Basalt-Ada is configured on TCP %s; API key: %s/api-key\n' "$BASALT_ADA_PORT" "$BASALT_ADA_ETC_DIR"
