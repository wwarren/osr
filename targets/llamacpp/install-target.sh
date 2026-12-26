#!/usr/bin/env bash
# Run INSIDE a dedicated Debian inference-target LXC (Debian 12 or 13 for CUDA
# and CPU builds, Debian 13 for Vulkan), never on the router or PVE host.
set -Eeuo pipefail
# Signal rollback helper
# A signal (Ctrl-C, a closed SSH session, kill) runs the same rollback as a
# failure: whatever the ERR trap holds at that moment, so a half-applied
# upgrade is undone; outside a rollback window it just stops the run. Further
# signals are ignored meanwhile, and after a hangup the output goes to
# OSR_INTERRUPT_LOG, so writes to the closed terminal cannot fail the rollback.
# Every copy matches targets/signal-rollback.sh (tests/test-signal-rollback.sh).
on_signal() {
    local status=$1 handler action
    local -a parts=()
    trap '' INT TERM HUP
    if [[ $status == 129 ]]; then
        exec >>"${OSR_INTERRUPT_LOG:-/var/log/osr-install-interrupted.log}" 2>&1 || exec >/dev/null 2>&1
    fi
    printf '%s: stopped by a signal (status %s).\n' "${0##*/}" "$status" >&2
    handler=$(trap -p ERR)
    if [[ -n $handler ]]; then
        eval "parts=($handler)"
        action=${parts[2]}
        # The rollback handlers end in "exit 1": keep the signal's status.
        [[ $action != *'; exit 1' ]] || action="${action%exit 1}exit $status"
        trap - ERR
        eval "$action"
    fi
    exit "$status"
}
trap 'on_signal 130' INT
trap 'on_signal 143' TERM
trap 'on_signal 129' HUP
# End signal rollback helper.
umask 027

# Official release reviewed for CUDA 13.0 (Debian 12) and 13.1 (Debian 13, whose
# NVIDIA repository starts there) / SM 86, 89 and 120, and for Debian 13's
# Vulkan 1.4 on RDNA 3/4 and Arc A/B.
# https://github.com/ggml-org/llama.cpp/releases/tag/v1.2.0
# Release commit: 7b923e60af99239b876f33c192b736623ab573cf
# Keep this fixed until a newer release has been reviewed; never resolve "latest".
readonly LLAMA_CPP_DEFAULT_REF=v1.2.0
LLAMA_CPP_REF=${LLAMA_CPP_REF:-$LLAMA_CPP_DEFAULT_REF}

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
usage() {
    cat <<USAGE
Usage: bash install-target.sh                 # prompt for model and storage
       MODEL_ALIAS=<name:tag> \\
       MODEL_PATH=/var/lib/llama-target/models/model.gguf bash install-target.sh
       MODEL_ALIAS=<name:tag> \\
       MODEL_DOWNLOAD_URL=https://huggingface.co/org/repo/resolve/revision/model.gguf bash install-target.sh

With no mode flag: fresh installations only. Missing model settings are prompted on a terminal.
MODEL_ALIAS accepts a model name or name:tag (a bare name gets :latest).
Set MODEL_PATH, or MODEL_DIR plus MODEL_FILE, to skip the storage prompts.
MODEL_DIR defaults to /var/lib/llama-target/models; MODEL_FILE is a GGUF basename.
MODEL_DOWNLOAD_URL optionally fetches one public GGUF from a Hugging Face
/resolve/ download URL or /blob/ browser URL. Valid /blob/ URLs are converted
to /resolve/ before download.
NONINTERACTIVE=true disables prompts and requires MODEL_ALIAS plus a GGUF file
setting or a valid MODEL_DOWNLOAD_URL.
The llama.cpp Monitor Dashboard is installed too (llama-dashboard.service,
TCP 8082): a read-only page of tokens per second, slots and hardware use.
Optional: LLAMA_CPP_REF=<release-tag-or-full-commit> ($LLAMA_CPP_DEFAULT_REF),
          BACKEND=cuda|vulkan|cpu (cuda), BUILD_JOBS=4, CONTEXT_SIZE=65536,
          PARALLEL_SLOTS=1, THREADS=4, GPU_LAYERS=auto (0 for cpu),
          MODEL_PARAMETER_SIZE=unknown, MODEL_FAMILY=unknown,
          MODEL_QUANTIZATION=unknown, MODEL_CAPABILITIES=auto (tools and
          vision as llama-server finds them in the GGUF; or a list of completion,
          tools, vision, embedding),
          CUDA_ARCHITECTURES=auto (or native, or 86;89;120), CUDA_COMPILER=<nvcc-path>
          (auto-detected when unset), LLAMA_EXTRA_ARGS="<extra llama-server flags>",
          CPU_TARGET=auto|native|portable (auto),
          LLAMA_MTP=auto|on|off (auto: speculative decoding with the GGUF's MTP
          layer when it has one; on requires a drafter; off: none, llama-server's
          default), LLAMA_DRAFTER=auto|mtp|draft|dflash2 (mtp: the GGUF's MTP layer, or an
          MTP sidecar GGUF as LLAMA_DRAFT_MODEL; draft: LLAMA_DRAFT_MODEL, a smaller
          model with the same tokenizer or a DFlash/DSpark draft GGUF; dflash2:
          LLAMA_DRAFT_MODEL, a DFlash2 drafter GGUF, drafting its whole block),
          LLAMA_DRAFT_MODEL=<absolute .gguf path>, LLAMA_DRAFT_MODEL_URL=<Hugging
          Face GGUF URL, downloaded beside the model>. The installer reads the
          GGUFs' headers and writes the planned flags as LLAMA_SPEC_ARGS; the
          service checks the current GGUF again at each start.
          Targets installed before these settings keep LLAMA_MTP=off.

CPU_TARGET sets the x86 instruction sets llama-server is built for. native
tunes for this CPU (llama.cpp's default). portable uses only the AVX, F16C,
FMA, AVX2 and BMI2 that this CPU reports, and nothing newer. auto, the
default, is native on a CPU with all five and portable otherwise: a native
build on an AVX-only CPU (e.g. Xeon E3 v2) dies with SIGILL at start.
CUDA_ARCHITECTURES=auto, the default, builds for the compute capability of
each GPU nvidia-smi sees in this CT (8.9 -> 89). Every CUDA build is checked
for code this CT's GPU can run.

Rebuild for this host after moving the CT to other hardware (offline, same
llama.cpp commit, model and settings):
       bash install-target.sh --rebuild
Detects this host's CPU and GPU again, and rebuilds llama-server only when
they need a different build than the installed one (FORCE_REBUILD=true to
force). Checks the GPU first and says what to fix on the host when the CT
cannot use it. Running services are restarted and health-checked; on failure
the previous llama-server is restored.

Upgrade an installed target in place (same model and settings):
       LLAMA_CPP_REF=<tag-or-commit> bash install-target.sh --upgrade
Rebuilds llama.cpp only when the ref resolves to a different commit
(FORCE_REBUILD=true to force), always refreshes bridge.py, its venv, the
monitor dashboard and the units, restarts services that were running and waits
for them to be healthy. A target without the dashboard gets it (enabled, and
started when the target was running); a dashboard you disabled stays disabled.
A target from before MODEL_CAPABILITIES=auto that still has the old default,
completion, is switched to auto once; any other value stays.
Everything replaced is kept as *.prev and restored if the upgrade fails; a
dashboard this run added is removed again.

Reconfigure an installed target's model and runtime settings:
       CONTEXT_SIZE=32768 bash install-target.sh --reconfigure
Omitted settings keep their installed values. MODEL_ALIAS, MODEL_PATH,
MODEL_DOWNLOAD_URL, CONTEXT_SIZE, PARALLEL_SLOTS, THREADS, GPU_LAYERS,
MODEL_PARAMETER_SIZE, MODEL_FAMILY, MODEL_QUANTIZATION, MODEL_CAPABILITIES,
REQUEST_TIMEOUT_SECONDS, LLAMA_EXTRA_ARGS, LLAMA_MTP, LLAMA_DRAFTER,
LLAMA_DRAFT_MODEL and LLAMA_DRAFT_MODEL_URL may be changed (LLAMA_DRAFT_MODEL=
none removes the draft model). The GGUF must be
readable by llama-target, or MODEL_DOWNLOAD_URL may fetch it. A new alias or
GGUF resets the size, family and quantization to unknown and the capabilities
to auto unless they are given too. Running (or failed) services are restarted
and checked; if the target does not become ready, the previous settings are
restored and checked in turn. Stopped services stay stopped. Use --upgrade to
change the llama.cpp build or backend.

CUDA requires host-matched userspace driver libraries inside the CT, with GPU
devices passed through. If nvcc is missing, the CUDA toolkit is installed from
NVIDIA's repository for the guest: 13.0 on Debian 12, 13.1 on Debian 13 (that
repository starts at 13.1). No NVIDIA drivers are installed.
Vulkan (AMD Radeon RDNA 3/4, Intel Arc A/B) needs Debian 13 and the card's
render node passed through; Mesa's Vulkan driver, the Vulkan headers and glslc
come from Debian. A backend switch must stay on its Debian release (Vulkan: 13;
CUDA and CPU: either).
Services are enabled but are NOT started by this script.
USAGE
}

# Model configuration helpers (no filesystem mutations).
valid_model_alias() {
    [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*(:[A-Za-z0-9][A-Za-z0-9._-]*)?$ ]]
}
valid_model_dir() {
    local resolved
    [[ $1 =~ ^/[A-Za-z0-9_./-]+$ && $1 != *'/../'* && $1 != */.. && $1 != *'/./'* && $1 != */. ]] || return 1
    resolved=$(realpath -m -- "$1") || return 1
    [[ $resolved =~ ^/[A-Za-z0-9_./-]+$ ]] || return 1
    # Both services hide home and temporary directories with systemd sandboxing.
    case "$resolved" in
        /|/root|/root/*|/home|/home/*|/run/user|/run/user/*|/tmp|/tmp/*|/var/tmp|/var/tmp/*) return 1 ;;
    esac
}
valid_model_file() {
    [[ $1 =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*\.gguf$ ]]
}
normalize_huggingface_gguf_url() {
    local url=$1 path
    [[ $url != *[[:space:]]* && $url != *'#'* ]] || return 1
    path=${url%%\?*}
    [[ $path != *'/../'* && $path != */.. && $path != *'/./'* && $path != */. ]] || return 1
    [[ $url =~ ^https://huggingface\.co/[^/?#]+/[^/?#]+/(resolve|blob)/[^?#]+\.gguf(\?[^#[:space:]]*)?$ ]] || return 1
    printf '%s\n' "${url/\/blob\//\/resolve\/}"
}
valid_huggingface_gguf_url() {
    normalize_huggingface_gguf_url "$1" >/dev/null
}
huggingface_gguf_filename() {
    local normalized path filename
    normalized=$(normalize_huggingface_gguf_url "$1") || return 1
    path=${normalized%%\?*}
    filename=${path##*/}
    valid_model_file "$filename" || return 1
    printf '%s\n' "$filename"
}
model_prompt_available() {
    [[ $NONINTERACTIVE == false && -t 0 ]]
}
prompt_model_setting() {
    local name=$1 label=$2 default=$3 validator=$4 guidance=$5 value
    if [[ -n ${!name:-} ]]; then
        "$validator" "${!name}" || die "$name: $guidance"
        return
    fi
    if ! model_prompt_available; then
        [[ -n $default ]] || die "Set $name for unattended installation, or run interactively in the target CT."
        value=$default
        "$validator" "$value" || die "$name: $guidance"
        printf -v "$name" '%s' "$value"
        return
    fi
    while true; do
        printf '%s' "$label" >&2
        [[ -z $default ]] || printf ' [%s]' "$default" >&2
        printf ': ' >&2
        IFS= read -r value || die "Input ended while reading $name."
        value=${value:-$default}
        if "$validator" "$value"; then
            printf -v "$name" '%s' "$value"
            return
        fi
        printf '%s\n' "$guidance" >&2
    done
}
prompt_optional_model_setting() {
    local name=$1 label=$2 validator=$3 guidance=$4 value
    if [[ -v $name ]]; then
        value=${!name}
        [[ -z $value ]] || "$validator" "$value" || die "$name: $guidance"
        return
    fi
    if ! model_prompt_available; then
        printf -v "$name" '%s' ''
        return
    fi
    while true; do
        printf '%s (leave blank to skip): ' "$label" >&2
        IFS= read -r value || die "Input ended while reading $name."
        if [[ -z $value ]] || "$validator" "$value"; then
            printf -v "$name" '%s' "$value"
            return
        fi
        printf '%s\n' "$guidance" >&2
    done
}
list_model_storage_volumes() {
    local target source fstype options resolved candidate
    command -v findmnt >/dev/null 2>&1 || return 0
    while read -r target source fstype options; do
        [[ -n $target && -n $source && -n $fstype && -n $options ]] || continue
        case ",$options," in *,ro,*) continue ;; esac
        case "$fstype" in
            autofs|cgroup|cgroup2|configfs|debugfs|devpts|devtmpfs|fusectl|mqueue|nsfs|proc|pstore|rpc_pipefs|securityfs|sysfs|tmpfs|tracefs) continue ;;
        esac
        resolved=$(realpath -m -- "$target") || continue
        [[ $resolved != / ]] || continue
        case "$resolved" in /dev|/dev/*|/proc|/proc/*|/run|/run/*|/sys|/sys/*) continue ;; esac
        valid_model_dir "$resolved" || continue
        case "$resolved" in /var/lib/llama-target|/var/lib/llama-target/*) continue ;; esac
        candidate=$(realpath -m -- "$resolved/llama-target/models") || continue
        [[ $candidate != /var/lib/llama-target/models ]] || continue
        printf '%s\t%s on %s (%s)\n' "$resolved" "$resolved" "$source" "$fstype"
    done < <(findmnt -rn -o TARGET,SOURCE,FSTYPE,OPTIONS 2>/dev/null || true)
}
select_model_storage() {
    local default_dir=/var/lib/llama-target/models choice selection directory label
    local -a mountpoints=() labels=()
    [[ -z ${MODEL_PATH:-} && -z ${MODEL_DIR:-} ]] || return 0
    if ! model_prompt_available; then
        MODEL_DIR=$default_dir
        return
    fi
    while IFS=$'\t' read -r directory label; do
        [[ -n $directory && -n $label ]] || continue
        mountpoints+=("$directory")
        labels+=("$label")
    done < <(list_model_storage_volumes)
    printf '\nModel storage volumes visible in this container:\n' >&2
    printf '  1) %s (default model store)\n' "$default_dir" >&2
    for selection in "${!mountpoints[@]}"; do
        printf '  %s) %s\n' "$((selection + 2))" "${labels[selection]}" >&2
    done
    printf '  m) Enter a directory manually\n' >&2
    while true; do
        printf 'Select model storage [1]: ' >&2
        IFS= read -r choice || die 'Input ended while selecting model storage.'
        choice=${choice:-1}
        case "$choice" in
            m|M)
                prompt_model_setting MODEL_DIR 'Directory containing or storing GGUF models' '' valid_model_dir \
                    'Use an absolute model directory without spaces or traversal components, outside home and temporary directories.'
                return
                ;;
            *)
                if [[ $choice =~ ^[1-9][0-9]*$ ]]; then
                    selection=$((10#$choice))
                    if (( selection == 1 )); then
                        MODEL_DIR=$default_dir
                        return
                    fi
                    if (( selection >= 2 && selection < ${#mountpoints[@]} + 2 )); then
                        MODEL_DIR=$(realpath -m -- "${mountpoints[selection - 2]}/llama-target/models")
                        valid_model_dir "$MODEL_DIR" || die 'Selected model storage resolves to an unsafe directory.'
                        return
                    fi
                fi
                printf 'Choose a displayed number or m for a custom directory.\n' >&2
                ;;
        esac
    done
}
configure_model() {
    NONINTERACTIVE=${NONINTERACTIVE:-false}
    [[ $NONINTERACTIVE == true || $NONINTERACTIVE == false ]] || die 'NONINTERACTIVE must be true or false.'
    MODEL_ALIAS=${MODEL_ALIAS:-}
    MODEL_DIR=${MODEL_DIR:-}
    MODEL_FILE=${MODEL_FILE:-}
    MODEL_PATH=${MODEL_PATH:-}
    prompt_model_setting MODEL_ALIAS 'Model name or API tag (e.g. qwen3:8b)' '' valid_model_alias \
        'Enter a model name or name:tag using letters, numbers, dots, underscores, hyphens or namespace slashes.'
    [[ $MODEL_ALIAS == *:* ]] || MODEL_ALIAS+=:latest
    local directory_guidance='Use an absolute model directory without spaces or traversal components, outside home and temporary directories.'
    local file_default='' candidate download_filename=''
    prompt_optional_model_setting MODEL_DOWNLOAD_URL 'Hugging Face GGUF download URL' valid_huggingface_gguf_url \
        'Use an HTTPS huggingface.co GGUF file URL containing /resolve/ or /blob/, or leave it blank.'
    if [[ -n $MODEL_DOWNLOAD_URL ]]; then
        MODEL_DOWNLOAD_URL=$(normalize_huggingface_gguf_url "$MODEL_DOWNLOAD_URL") || die 'MODEL_DOWNLOAD_URL must be a supported Hugging Face GGUF file URL.'
        download_filename=$(huggingface_gguf_filename "$MODEL_DOWNLOAD_URL") || die 'MODEL_DOWNLOAD_URL must end with a supported .gguf filename.'
    fi
    if [[ -n $MODEL_PATH ]]; then
        [[ $MODEL_PATH == /* && $MODEL_PATH != */ ]] || die 'MODEL_PATH must be an absolute GGUF filename.'
        valid_model_dir "${MODEL_PATH%/*}" || die "MODEL_PATH: $directory_guidance"
        valid_model_file "${MODEL_PATH##*/}" || die 'MODEL_PATH must end with a .gguf filename.'
        if [[ -n $MODEL_DIR ]]; then
            valid_model_dir "$MODEL_DIR" || die "MODEL_DIR: $directory_guidance"
            [[ $(realpath -m -- "$MODEL_DIR") == "$(realpath -m -- "${MODEL_PATH%/*}")" ]] || die 'MODEL_DIR conflicts with MODEL_PATH.'
        fi
        [[ -z $MODEL_FILE || $MODEL_FILE == "${MODEL_PATH##*/}" ]] || die 'MODEL_FILE conflicts with MODEL_PATH.'
        MODEL_DIR=${MODEL_PATH%/*}
        MODEL_FILE=${MODEL_PATH##*/}
    else
        [[ -n $MODEL_DIR ]] || select_model_storage
        prompt_model_setting MODEL_DIR 'Directory containing or storing GGUF models' /var/lib/llama-target/models valid_model_dir "$directory_guidance"
        MODEL_DIR=$(realpath -m -- "$MODEL_DIR")
        file_default=$download_filename
        if [[ -z $MODEL_FILE ]] && model_prompt_available; then
            local -a candidates=()
            for candidate in "$MODEL_DIR"/*.gguf; do
                [[ -f $candidate ]] || continue
                valid_model_file "${candidate##*/}" || continue
                candidates+=("${candidate##*/}")
            done
            if (( ${#candidates[@]} )); then
                printf 'GGUF files in %s:\n' "$MODEL_DIR" >&2
                printf '  %s\n' "${candidates[@]}" >&2
                # Offer the only GGUF present as the default, unless a download
                # filename already supplied one. (Test strings with [[ ]]; inside
                # (( )) "-n" is arithmetic negation of a variable named n.)
                if (( ${#candidates[@]} == 1 )) && [[ -z $file_default ]]; then
                    file_default=${candidates[0]}
                fi
            fi
        fi
        prompt_model_setting MODEL_FILE 'GGUF filename to load or store (first part if split)' "$file_default" valid_model_file \
            'Enter a .gguf filename, not an Ollama tag or URL (no directory components or spaces).'
        MODEL_PATH=$MODEL_DIR/$MODEL_FILE
    fi
    # Resolve existing symlinks too, so a hidden /home or /tmp target is not accepted.
    MODEL_PATH=$(realpath -m -- "$MODEL_PATH")
    MODEL_DIR=${MODEL_PATH%/*}
    MODEL_FILE=${MODEL_PATH##*/}
    valid_model_dir "$MODEL_DIR" || die "MODEL_PATH resolves to an inaccessible location. $directory_guidance"
    valid_model_file "$MODEL_FILE" || die 'The resolved MODEL_PATH must end with a .gguf filename.'
    [[ ! -e $MODEL_DIR || -d $MODEL_DIR ]] || die 'MODEL_DIR already exists and is not a directory.'
    [[ ! -e $MODEL_PATH || -f $MODEL_PATH ]] || die 'MODEL_PATH already exists and is not a regular file.'
    printf '\nModel alias: %s\nModel directory: %s\nGGUF file: %s\n' "$MODEL_ALIAS" "$MODEL_DIR" "$MODEL_PATH"
    if [[ -n $MODEL_DOWNLOAD_URL ]]; then
        printf 'GGUF download URL: %s\n' "$MODEL_DOWNLOAD_URL"
        [[ -f $MODEL_PATH ]] || printf 'The installer will download the GGUF to this path before building llama.cpp.\n'
    else
        [[ -f $MODEL_PATH ]] || printf 'GGUF not present yet; place it at this path before starting the services.\n'
    fi
}
# End model configuration helpers.

download_requested_gguf() {
    [[ -n ${MODEL_DOWNLOAD_URL:-} ]] || return 0
    download_gguf "$MODEL_DOWNLOAD_URL" "$MODEL_PATH" MODEL_DOWNLOAD_URL
}
# download_gguf URL PATH SETTING: fetch one public GGUF to PATH (in a directory
# llama-target can write) as llama-target, unless PATH exists. SETTING names
# the URL's setting in messages.
download_gguf() {
    local url=$1 path=$2 setting=$3 partial header
    if [[ -f $path ]]; then
        printf 'Using the existing GGUF at %s; %s will not overwrite it.\n' "$path" "$setting"
        return
    fi
    partial="$path.part"
    [[ ! -e $partial && ! -L $partial ]] || die "A partial GGUF download already exists at $partial; inspect or remove it before retrying."
    runuser -u llama-target -- test -w "${path%/*}" || die "llama-target cannot write ${path%/*}; grant write access to download the GGUF."
    printf 'Downloading the requested GGUF to %s ...\n' "$path"
    runuser -u llama-target -- curl --disable --fail --location --show-error \
        --proto '=https' --proto-redir '=https' --max-redirs 5 \
        --retry 3 --retry-all-errors --connect-timeout 30 \
        --output "$partial" "$url"
    [[ -s $partial ]] || die "The downloaded GGUF is empty: $partial"
    header=$(head -c 4 -- "$partial")
    [[ $header == GGUF ]] || die "The downloaded file does not have a GGUF header: $partial"
    chown root:llama-target "$partial"
    chmod 0640 "$partial"
    [[ ! -e $path && ! -L $path ]] || die "Refusing to overwrite an existing GGUF: $path"
    mv -n -- "$partial" "$path"
    [[ -f $path && ! -e $partial ]] || die "Could not promote the downloaded GGUF to $path"
    runuser -u llama-target -- test -r "$path" || die "llama-target cannot read downloaded GGUF: $path"
    printf 'Downloaded GGUF is ready at %s.\n' "$path"
}
# download_draft_gguf: LLAMA_DRAFT_MODEL_URL to LLAMA_DRAFT_MODEL.
download_draft_gguf() {
    [[ -n ${LLAMA_DRAFT_MODEL_URL:-} ]] || return 0
    download_gguf "$LLAMA_DRAFT_MODEL_URL" "$LLAMA_DRAFT_MODEL" LLAMA_DRAFT_MODEL_URL
}
# resolve_draft_settings: check LLAMA_MTP, LLAMA_DRAFTER, LLAMA_DRAFT_MODEL and
# LLAMA_DRAFT_MODEL_URL (after MODEL_PATH is settled). A draft URL without a
# path downloads beside the model; LLAMA_DRAFT_MODEL=none clears the draft.
resolve_draft_settings() {
    local name
    valid_llama_mtp "$LLAMA_MTP" || die 'LLAMA_MTP must be auto, on or off.'
    valid_llama_drafter "$LLAMA_DRAFTER" || die 'LLAMA_DRAFTER must be auto, mtp, draft or dflash2.'
    [[ $LLAMA_MTP != off || $LLAMA_DRAFTER == auto ]] ||
        die "LLAMA_DRAFTER=$LLAMA_DRAFTER needs speculative decoding: LLAMA_MTP=off starts without a drafter. Set one of them back to auto."
    [[ $LLAMA_DRAFT_MODEL != none ]] || LLAMA_DRAFT_MODEL=''
    if [[ -n $LLAMA_DRAFT_MODEL_URL ]]; then
        LLAMA_DRAFT_MODEL_URL=$(normalize_huggingface_gguf_url "$LLAMA_DRAFT_MODEL_URL") ||
            die 'LLAMA_DRAFT_MODEL_URL must be an HTTPS huggingface.co GGUF file URL containing /resolve/ or /blob/.'
        if [[ -z $LLAMA_DRAFT_MODEL ]]; then
            name=$(huggingface_gguf_filename "$LLAMA_DRAFT_MODEL_URL") || die 'LLAMA_DRAFT_MODEL_URL must end with a .gguf filename.'
            LLAMA_DRAFT_MODEL=${MODEL_PATH%/*}/$name
        fi
    fi
    if [[ -n $LLAMA_DRAFT_MODEL ]]; then
        [[ $LLAMA_DRAFT_MODEL == /* ]] && valid_model_dir "${LLAMA_DRAFT_MODEL%/*}" && valid_model_file "${LLAMA_DRAFT_MODEL##*/}" ||
            die 'LLAMA_DRAFT_MODEL must be an absolute .gguf path in an allowed model directory (no spaces, outside home and temporary directories).'
        LLAMA_DRAFT_MODEL=$(realpath -m -- "$LLAMA_DRAFT_MODEL")
        valid_model_dir "${LLAMA_DRAFT_MODEL%/*}" || die 'LLAMA_DRAFT_MODEL resolves outside an allowed model directory.'
        [[ $LLAMA_DRAFT_MODEL != "$(realpath -m -- "$MODEL_PATH")" ]] || die 'LLAMA_DRAFT_MODEL must be another GGUF than MODEL_PATH.'
    fi
    [[ -z $LLAMA_DRAFT_MODEL || $LLAMA_MTP != off ]] ||
        printf 'Note: LLAMA_MTP=off: the draft model %s is kept but not used.\n' "$LLAMA_DRAFT_MODEL" >&2
    return 0
}
# prepare_draft_model: the draft model's directory, its download and access.
prepare_draft_model() {
    [[ -n $LLAMA_DRAFT_MODEL ]] || return 0
    if [[ ! -d ${LLAMA_DRAFT_MODEL%/*} ]]; then install -d -o llama-target -g llama-target -m 0750 "${LLAMA_DRAFT_MODEL%/*}"; fi
    download_draft_gguf
    [[ -f $LLAMA_DRAFT_MODEL ]] || die "The draft GGUF is missing: $LLAMA_DRAFT_MODEL (set LLAMA_DRAFT_MODEL_URL to download it)."
    runuser -u llama-target -- test -r "$LLAMA_DRAFT_MODEL" || die "llama-target cannot read $LLAMA_DRAFT_MODEL."
}

# CUDA compiler discovery helpers (no filesystem mutations).
# The CUDA release for this guest: NVIDIA's Debian 13 repository starts at
# 13.1; Debian 12 keeps the reviewed 13.0.
cuda_release() { if [[ ${VERSION_ID:-12} == 13 ]]; then echo 13.1; else echo 13.0; fi; }
cuda_repo_dist() { if [[ ${VERSION_ID:-12} == 13 ]]; then echo debian13; else echo debian12; fi; }
cuda_compiler_candidates() {
    local candidate
    candidate=$(command -v nvcc 2>/dev/null || true)
    [[ $candidate == /* ]] && printf '%s\n' "$candidate"
    for candidate in \
        /usr/local/cuda/bin/nvcc \
        "/usr/local/cuda-$(cuda_release)/bin/nvcc" \
        /usr/bin/nvcc \
        /usr/local/cuda-*/bin/nvcc; do
        [[ -e $candidate || -L $candidate ]] || continue
        printf '%s\n' "$candidate"
    done
}
cuda_compiler_missing() {
    local requested=${1:-}
    if [[ -n $requested ]]; then
        printf 'Configured CUDA compiler is not executable: %s\n' "$requested" >&2
    else
        printf 'No executable CUDA compiler (nvcc) was found inside this target CT.\n' >&2
    fi
    local release dist
    release=$(cuda_release); dist=$(cuda_repo_dist)
    cat >&2 <<GUIDANCE
The NVIDIA LXC user-space driver helper does not install the CUDA toolkit.
Install the toolkit inside this target, then rerun the installer:
  apt-get update
  apt-get install -y ca-certificates wget
  wget -O /tmp/cuda-keyring.deb https://developer.download.nvidia.com/compute/cuda/repos/$dist/x86_64/cuda-keyring_1.1-1_all.deb
  dpkg -i /tmp/cuda-keyring.deb
  apt-get update
  apt-get install --no-install-recommends -y cuda-toolkit-${release/./-}
  /usr/local/cuda-$release/bin/nvcc --version
Then unset CUDA_COMPILER and run install-target.sh again; it will discover nvcc.
GUIDANCE
    die "CUDA toolkit $release is required for BACKEND=cuda."
}
resolve_cuda_compiler() {
    local requested=${CUDA_COMPILER:-} candidate resolved=''
    if [[ -n $requested && -x $requested ]]; then
        CUDA_COMPILER=$(realpath -e -- "$requested")
        return 0
    fi
    while IFS= read -r candidate; do
        [[ $candidate == /* && -x $candidate ]] || continue
        resolved=$(realpath -e -- "$candidate") || continue
        break
    done < <(cuda_compiler_candidates)
    [[ -n $resolved ]] || return 1
    if [[ -n $requested ]]; then
        printf 'Configured CUDA compiler %s is unavailable; using detected compiler %s.\n' "$requested" "$resolved" >&2
    fi
    CUDA_COMPILER=$resolved
}
install_cuda_toolkit() {
    local release dist keyring_url
    release=$(cuda_release); dist=$(cuda_repo_dist)
    keyring_url=https://developer.download.nvidia.com/compute/cuda/repos/$dist/x86_64/cuda-keyring_1.1-1_all.deb
    printf 'CUDA compiler was not found; installing the CUDA %s toolkit inside this target CT.\n' "$release"
    apt-get update
    apt-get install -y ca-certificates wget
    wget --https-only -O /tmp/cuda-keyring.deb "$keyring_url"
    dpkg -i /tmp/cuda-keyring.deb
    apt-get update
    apt-get install --no-install-recommends -y "cuda-toolkit-${release/./-}"
    "/usr/local/cuda-$release/bin/nvcc" --version
}
ensure_cuda_compiler() {
    local requested=${CUDA_COMPILER:-}
    if resolve_cuda_compiler; then
        return 0
    fi
    install_cuda_toolkit
    resolve_cuda_compiler || cuda_compiler_missing "$requested"
}
# End CUDA compiler discovery helpers.

# Build and upgrade helpers (paths are overridable so tests can use a temp tree).
TARGET_ROOT=${TARGET_ROOT:-/opt/llama-target}
TARGET_ETC=${TARGET_ETC:-/etc/llama-target}
TARGET_UNITS=${TARGET_UNITS:-/etc/systemd/system}
TARGET_HEALTH_URL=${TARGET_HEALTH_URL:-http://127.0.0.1:11434/healthz}
# The monitor dashboard (llama-dashboard.service): dashboard.py and the pinned
# upstream monitor.html, served from $TARGET_ROOT/dashboard on the bridge venv.
DASHBOARD_FILES=(dashboard.py monitor.html)
TARGET_UNIT_FILES=(llama-server.service llama-ollama-bridge.service llama-dashboard.service)
# Extra llama-server flags (llama-server.env): e.g. "--flash-attn on
# --cache-type-k q8_0 --cache-type-v q8_0". Word-split by systemd.
valid_extra_args() {
    [[ $1 =~ ^[A-Za-z0-9\ ._,:=/+-]*$ ]]
}
# One key from build-info.txt (empty when absent).
build_info() {
    [[ -f $TARGET_ROOT/build-info.txt ]] || return 0
    sed -n "s/^$1=//p" "$TARGET_ROOT/build-info.txt" | head -n1
}
# x86 instruction sets a portable build may use, each only when the CPU has it.
readonly CPU_ISA_FLAGS='avx f16c fma avx2 bmi2'
valid_cpu_target() {
    [[ $1 == auto || $1 == native || $1 == portable ]]
}
# cpu_build TARGET: what CPU_TARGET means on this machine, "native" or
# "portable:<flags>" (the CPU_ISA_FLAGS that ${CPUINFO_FILE:-/proc/cpuinfo}
# lists). auto is portable whenever one of them is missing: llama.cpp's
# native build on an AVX-only Xeon E3 v2 died with SIGILL at start.
cpu_build() {
    local target=$1 file=${CPUINFO_FILE:-/proc/cpuinfo} line flag have=() missing=false
    valid_cpu_target "$target" || { printf 'CPU_TARGET must be auto, native or portable.\n' >&2; return 1; }
    if [[ $(uname -m) != x86_64 ]]; then
        if [[ $target == portable ]]; then
            printf 'CPU_TARGET=portable applies to x86_64 CPUs only.\n' >&2
            return 1
        fi
        printf 'native\n'
        return 0
    fi
    [[ -r $file ]] || { printf 'Cannot read %s to choose the CPU build.\n' "$file" >&2; return 1; }
    line=$(sed -n 's/^flags[[:space:]]*:[[:space:]]*//p' "$file" | head -n1)
    for flag in $CPU_ISA_FLAGS; do
        if [[ " $line " == *" $flag "* ]]; then have+=("$flag"); else missing=true; fi
    done
    if [[ $target == native ]] || [[ $target == auto && $missing == false ]]; then
        printf 'native\n'
        return 0
    fi
    (IFS=,; printf 'portable:%s\n' "${have[*]}")
}
# The CMake options for a cpu_build result, one per line. Native is set
# explicitly so that reconfiguring an existing build tree switches back.
cpu_cmake_args() {
    local spec=$1 flag
    [[ $spec == portable:* ]] || { printf '%s\n' -DGGML_NATIVE=ON; return 0; }
    printf '%s\n' -DGGML_NATIVE=OFF
    for flag in $CPU_ISA_FLAGS; do
        if [[ ,${spec#portable:}, == *",$flag,"* ]]; then
            printf -- '-DGGML_%s=ON\n' "${flag^^}"
        else
            printf -- '-DGGML_%s=OFF\n' "${flag^^}"
        fi
    done
    printf '%s\n' -DGGML_AVX_VNNI=OFF -DGGML_AVX512=OFF
}
valid_cuda_architectures() {
    [[ $1 == auto || $1 == native || $1 =~ ^[0-9]+(-real|-virtual)?(\;[0-9]+(-real|-virtual)?)*$ ]]
}
# The compute capabilities of the GPUs nvidia-smi sees here, as a CMake list
# (8.9 -> 89, several GPUs -> 86;89). Fails when no GPU answers.
detected_cuda_architectures() {
    local caps
    caps=$(nvidia-smi --query-gpu=compute_cap --format=csv,noheader 2>/dev/null) || return 1
    caps=$(printf '%s\n' "$caps" | tr -d ' .\r' | grep -E '^[0-9]{2,3}$' | sort -un | paste -sd ';') || true
    [[ -n $caps ]] || return 1
    printf '%s\n' "$caps"
}
# resolve_cuda_architectures SETTING: the CMake list to build for. auto is the
# detected GPUs; native leaves detection to CMake, which on this target has
# produced builds with no code for the GPU ("no kernel image is available").
resolve_cuda_architectures() {
    if [[ $1 == auto ]]; then
        detected_cuda_architectures && return 0
        printf 'CUDA_ARCHITECTURES=auto: nvidia-smi reports no GPU in this CT.\n' >&2
        return 1
    fi
    printf '%s\n' "$1"
}
# cuda_build_covers BINARY CAPS: print each GPU in CAPS (e.g. 89;120) that
# BINARY has no code for, and fail if there is one. Native code runs on the
# same major version with an equal or newer minor; PTX on any newer GPU.
# Unchecked when cuobjdump (next to nvcc) or the GPU list is missing.
cuda_build_covers() {
    local bin=$1 caps=$2 tool cap code elf ptx ok missing=''
    tool=$(dirname -- "${CUDA_COMPILER:-/usr/local/cuda/bin/nvcc}")/cuobjdump
    [[ -x $tool && -n $caps ]] || return 0
    elf=$("$tool" --list-elf "$bin" 2>/dev/null | grep -oE 'sm_[0-9]+' | sort -u) || true
    ptx=$("$tool" --list-ptx "$bin" 2>/dev/null | grep -oE 'sm_[0-9]+' | sort -u) || true
    for cap in ${caps//;/ }; do
        ok=false
        for code in $elf; do
            code=${code#sm_}
            if (( code / 10 == cap / 10 && code <= cap )); then ok=true; fi
        done
        for code in $ptx; do
            code=${code#sm_}
            if (( code <= cap )); then ok=true; fi
        done
        if [[ $ok == false ]]; then missing+="${missing:+ }sm_$cap"; fi
    done
    [[ -z $missing ]] && return 0
    printf '%s\n' "$missing"
    return 1
}
# The GPU architectures recorded for the installed CUDA build. Installs from
# before this record was kept were built with CMake's native detection.
installed_cuda_architectures() {
    local value
    value=$(build_info cuda_architectures)
    printf '%s\n' "${value:-native}"
}
# The CPU build recorded for the installed llama-server. Installs from before
# CPU_TARGET existed were built native.
installed_cpu_build() {
    local value
    value=$(build_info cpu_build)
    printf '%s\n' "${value:-native}"
}
# backend_debian_ok BACKEND: does this guest's Debian release suit BACKEND?
backend_debian_ok() {
    [[ ${ID:-} == debian ]] || return 1
    case $1 in
        cuda) [[ ${VERSION_ID:-} == 12 || ${VERSION_ID:-} == 13 ]] ;;
        vulkan) [[ ${VERSION_ID:-} == 13 ]] ;;
        cpu) [[ ${VERSION_ID:-} == 12 || ${VERSION_ID:-} == 13 ]] ;;
        *) return 1 ;;
    esac
}
require_backend_debian() {
    backend_debian_ok "$1" && return 0
    case $1 in
        cuda) die 'The CUDA build targets a Debian 12 or 13 guest.' ;;
        vulkan) die 'The Vulkan build targets a Debian 13 guest (Mesa 25 and Vulkan 1.4); provision a new CT with BACKEND=vulkan.' ;;
        *) die 'This target runs on a Debian 12 or 13 guest.' ;;
    esac
}
# Mesa's Vulkan driver, the Vulkan loader and headers. llama.cpp builds its own
# Shaderc (fetched from GitHub with python3); releases up to v0.5.0 need glslc
# and the SPIR-V headers, kept for LLAMA_CPP_REF.
readonly VULKAN_PACKAGES='mesa-vulkan-drivers libvulkan1 libvulkan-dev glslc spirv-headers vulkan-tools'
install_vulkan_packages() {
    # shellcheck disable=SC2086  # a list of package names
    apt-get install --no-install-recommends -y $VULKAN_PACKAGES
}
# vulkan_gpu_check USER: USER must see a discrete GPU through Vulkan (not only
# Mesa's CPU renderer), through a render node it can open.
vulkan_gpu_check() {
    local node usable=0 summary
    for node in "${DRI_DIR:-/dev/dri}"/renderD*; do
        [[ -e $node ]] || continue
        runuser -u "$1" -- test -r "$node" -a -w "$node" && usable=1
    done
    (( usable )) || die "$1 cannot open a GPU render node in ${DRI_DIR:-/dev/dri}; check the CT device (path=/dev/dri/renderD<n>,gid=993,mode=0660)."
    summary=$(runuser -u "$1" -- vulkaninfo --summary 2>&1) || die "vulkaninfo failed as $1: $summary"
    [[ $summary == *PHYSICAL_DEVICE_TYPE_DISCRETE_GPU* ]] ||
        die "Vulkan sees no discrete GPU (only: $(grep -o 'deviceName *= .*' <<< "$summary" | paste -sd, -)). Check the host driver (tools/setup-host-gpu.sh) and the passed-through render node."
    grep -m1 'deviceName' <<< "$(grep -B4 -A4 DISCRETE_GPU <<< "$summary")" || true
}
# Fetch LLAMA_CPP_REF into a fresh clone at $1; print the resolved commit.
fetch_llama_source() {
    local repo=$1
    rm -rf -- "$repo"
    git init -q "$repo"
    git -C "$repo" remote add origin https://github.com/ggml-org/llama.cpp.git
    if [[ $LLAMA_CPP_REF =~ ^[0-9a-fA-F]{40}$ ]]; then
        git -C "$repo" fetch -q --depth 1 origin "$LLAMA_CPP_REF"
    else
        # Fetch a tag explicitly so a branch with a similar name cannot move the build.
        git -C "$repo" fetch -q --depth 1 origin "refs/tags/$LLAMA_CPP_REF"
    fi
    git -C "$repo" checkout -q --detach FETCH_HEAD
    git -C "$repo" rev-parse HEAD
}
# Build llama-server from the clone at $1 and install it as $2, verified.
build_llama_server() {
    local repo=$1 dest=$2 dependencies
    local -a cpu_args=()
    local -a cmake_args=(-S "$repo" -B "$repo/build" -G Ninja -DCMAKE_BUILD_TYPE=Release
        -DBUILD_SHARED_LIBS=OFF -DLLAMA_BUILD_SERVER=ON -DLLAMA_BUILD_TESTS=OFF
        -DLLAMA_BUILD_EXAMPLES=OFF -DLLAMA_BUILD_APP=OFF -DLLAMA_OPENSSL=ON
        -DLLAMA_BUILD_UI=OFF -DLLAMA_USE_PREBUILT_UI=OFF)
    if [[ $LLAMA_CPP_REF =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        cmake_args+=(-DLLAMA_BUILD_IS_DEV=OFF)
    fi
    mapfile -t cpu_args < <(cpu_cmake_args "${CPU_BUILD:-native}")
    cmake_args+=(${cpu_args[@]+"${cpu_args[@]}"})
    if [[ $BACKEND == cuda ]]; then
        cmake_args+=(-DGGML_CUDA=ON "-DCMAKE_CUDA_COMPILER=$CUDA_COMPILER")
        [[ -z ${CUDA_ARCH_BUILD:-$CUDA_ARCHITECTURES} ]] ||
            cmake_args+=("-DCMAKE_CUDA_ARCHITECTURES=${CUDA_ARCH_BUILD:-$CUDA_ARCHITECTURES}")
    elif [[ $BACKEND == vulkan ]]; then
        cmake_args+=(-DGGML_CUDA=OFF -DGGML_VULKAN=ON)
    else
        cmake_args+=(-DGGML_CUDA=OFF)
    fi
    cmake "${cmake_args[@]}"
    cmake --build "$repo/build" --target llama-server --parallel "$BUILD_JOBS"
    install -o root -g root -m 0755 "$repo/build/bin/llama-server" "$dest"
    dependencies=$(ldd "$dest")
    printf '%s\n' "$dependencies"
    [[ $dependencies != *'not found'* ]] || die 'The built llama-server is missing a shared library. Check CUDA or Vulkan userspace paths/ldconfig inside this CT.'
    "$dest" --version
    if [[ $BACKEND == cuda ]]; then
        local gpus missing
        gpus=$(detected_cuda_architectures) || gpus=''
        missing=$(cuda_build_covers "$dest" "$gpus") ||
            die "The build has no GPU code this CT's GPU can run (needs $missing). Use CUDA_ARCHITECTURES=auto or include it."
    fi
}
# (Re)create the bridge venv and install bridge.py from $1.
install_bridge() {
    local src=$1
    # The service account must be able to traverse and read the root-owned venv.
    ( umask 022
      python3 -m venv "$TARGET_ROOT/venv"
      "$TARGET_ROOT/venv/bin/python" -m pip install -q --disable-pip-version-check -r "$src/requirements.txt"
      install -o root -g root -m 0644 "$src/bridge.py" "$src/requirements.txt" "$TARGET_ROOT/"
      "$TARGET_ROOT/venv/bin/python" -m py_compile "$TARGET_ROOT/bridge.py"
      "$TARGET_ROOT/venv/bin/python" -m pip freeze > "$TARGET_ROOT/python-packages.txt" )
}
# Install the dashboard from $1 (needs the venv that install_bridge creates).
install_dashboard() {
    local src=$1
    ( umask 022
      install -d -o root -g root -m 0755 "$TARGET_ROOT/dashboard"
      install -o root -g root -m 0644 "$src/dashboard.py" "$src/monitor.html" "$TARGET_ROOT/dashboard/"
      "$TARGET_ROOT/venv/bin/python" -m py_compile "$TARGET_ROOT/dashboard/dashboard.py" )
}
# The dashboard's port: DASHBOARD_PORT in dashboard.env, else 8082.
dashboard_port() {
    local port=''
    [[ ! -f $TARGET_ETC/dashboard.env ]] || port=$(env_key_value "$TARGET_ETC/dashboard.env" DASHBOARD_PORT)
    [[ $port =~ ^[1-9][0-9]{0,4}$ ]] || port=8082
    printf '%s\n' "$port"
}
# Wait up to $1 seconds (default 30) for the dashboard's /healthz.
dashboard_healthy() {
    local limit=${1:-30} waited=0 url
    url=${TARGET_DASHBOARD_URL:-http://127.0.0.1:$(dashboard_port)/healthz}
    while (( waited < limit )); do
        curl -fsS -o /dev/null --max-time 5 "$url" 2>/dev/null && return 0
        sleep 2
        waited=$((waited + 2))
    done
    return 1
}
write_build_info() {
    ( umask 022
      cat > "$TARGET_ROOT/build-info.txt" <<BUILDINFO
llama.cpp repository=https://github.com/ggml-org/llama.cpp.git
requested_ref=$LLAMA_CPP_REF
resolved_commit=$1
backend=$BACKEND
cpu_target=${CPU_TARGET:-auto}
cpu_build=${CPU_BUILD:-native}
BUILDINFO
      if [[ $BACKEND == cuda ]]; then
          printf 'cuda_target=%s\ncuda_architectures=%s\n' "${CUDA_ARCHITECTURES:-auto}" \
              "${CUDA_ARCH_BUILD:-$CUDA_ARCHITECTURES}" >> "$TARGET_ROOT/build-info.txt"
      fi
    )
}
# drafting_launcher_installed: does the installed llama-server.service start
# llama-server through llama-server-launch.sh, which applies LLAMA_MTP,
# LLAMA_DRAFTER and LLAMA_DRAFT_MODEL? A unit from before speculative decoding
# starts llama-server directly and ignores them; --upgrade installs the launcher.
drafting_launcher_installed() {
    [[ -x $TARGET_ROOT/bin/llama-server-launch.sh && -r $TARGET_ROOT/bin/speculative.sh ]] &&
        grep -q '^ExecStart=.*/llama-server-launch\.sh' "$TARGET_UNITS/llama-server.service" 2>/dev/null
}

# Does the installed bridge understand MODEL_CAPABILITIES=auto? An older one
# would report "auto" itself as the model's only capability.
bridge_detects_capabilities() {
    grep -q 'def detected_capabilities' "$TARGET_ROOT/bridge.py" 2>/dev/null
}
# Print what the running bridge reports for the model; nothing when it does not say.
print_reported_capabilities() {
    local alias setting reported
    alias=$(env_key_value "$TARGET_ETC/bridge.env" MODEL_ALIAS)
    setting=$(env_key_value "$TARGET_ETC/bridge.env" MODEL_CAPABILITIES)
    reported=$(curl -fsS --max-time 15 -H 'Content-Type: application/json' -d "{\"model\":\"$alias\"}" \
        "${TARGET_HEALTH_URL%/healthz}/api/show" 2>/dev/null |
        sed -n 's/.*"capabilities": *\[\([^]]*\)\].*/\1/p' | tr -d '" ') || reported=''
    [[ -z $reported ]] || printf 'Model capabilities reported to the router: %s (MODEL_CAPABILITIES=%s)\n' "$reported" "$setting"
}

# upgrade_unchanged COMMIT SOURCE_DIR: would --upgrade change nothing? The
# same llama.cpp commit, requested ref, backend and CPU build, the same bridge,
# requirements, dashboard and unit files, a venv, and every setting the upgrade
# adds already present. FORCE_REBUILD=true always counts as a change.
upgrade_unchanged() {
    local commit=$1 src=$2 unit file
    [[ ${FORCE_REBUILD:-false} != true ]] || return 1
    [[ $commit == "$(build_info resolved_commit)" && $LLAMA_CPP_REF == "$(build_info requested_ref)" &&
       $BACKEND == "$(build_info backend)" && ${CPU_BUILD:-native} == "$(installed_cpu_build)" ]] || return 1
    [[ $BACKEND != cuda || ${CUDA_ARCH_BUILD:-} == "$(installed_cuda_architectures)" ]] || return 1
    cmp -s "$src/bridge.py" "$TARGET_ROOT/bridge.py" || return 1
    cmp -s "$src/requirements.txt" "$TARGET_ROOT/requirements.txt" || return 1
    cmp -s "$src/speculative.sh" "$TARGET_ROOT/bin/speculative.sh" || return 1
    cmp -s "$src/llama-server-launch.sh" "$TARGET_ROOT/bin/llama-server-launch.sh" || return 1
    [[ -x $TARGET_ROOT/venv/bin/python ]] || return 1
    for file in "${DASHBOARD_FILES[@]}"; do
        cmp -s "$src/$file" "$TARGET_ROOT/dashboard/$file" || return 1
    done
    for unit in "${TARGET_UNIT_FILES[@]}"; do
        cmp -s "$src/$unit" "$TARGET_UNITS/$unit" || return 1
    done
    grep -q '^LLAMA_EXTRA_ARGS=' "$TARGET_ETC/llama-server.env" || return 1
    grep -q '^LLAMA_SPEC_ARGS=' "$TARGET_ETC/llama-server.env" || return 1
}
# Move $1 aside as $1.prev (replacing an older .prev); a no-op when absent.
set_aside() {
    [[ -e $1 || -L $1 ]] || return 0
    rm -rf -- "$1.prev"
    mv -- "$1" "$1.prev"
}
# Like set_aside, but leaves $1 in place to be edited (settings files).
copy_aside() {
    [[ -e $1 ]] || return 0
    rm -rf -- "$1.prev"
    cp -a -- "$1" "$1.prev"
}
# Undo set_aside: put $1.prev back in place of whatever is at $1.
restore_aside() {
    [[ -e $1.prev || -L $1.prev ]] || return 0
    rm -rf -- "$1"
    mv -- "$1.prev" "$1"
}
# Append KEY=value to an env file when the key is missing (never rewrites one).
ensure_env_key() {
    grep -q "^$2=" "$1" 2>/dev/null || printf '%s=%s\n' "$2" "$3" >> "$1"
}
# Set KEY=value in an env file: replace the first KEY= line (dropping any
# later duplicates) or append it. Rewritten in place, so mode and owner stay.
# Only for validated values (no newlines).
# env_key_value FILE KEY: the value systemd uses for KEY (the last assignment,
# leading whitespace and spaces around = allowed, surrounding quotes dropped).
env_key_value() {
    awk -v k="$2" '
        $0 ~ "^[[:space:]]*" k "[[:space:]]*=" {
            v = substr($0, index($0, "=") + 1)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
            if (v ~ /^".*"$/ || v ~ /^\047.*\047$/) v = substr(v, 2, length(v) - 2)
            value = v; found = 1
        }
        END { if (found) print value }' "$1"
}
set_env_key() {
    local updated
    updated=$(awk -v k="$2" -v v="$3" '
        $0 ~ "^[[:space:]]*" k "[[:space:]]*=" { if (!done) print k "=" v; done = 1; next }
        { print }
        END { if (!done) print k "=" v }' "$1")
    printf '%s\n' "$updated" > "$1"
}
# Wait up to $1 seconds (default 300: a large model takes a while to load) for
# the bridge to report the model ready.
target_healthy() {
    local limit=${1:-300} waited=0
    while (( waited < limit )); do
        curl -fsS -o /dev/null --max-time 5 "$TARGET_HEALTH_URL" 2>/dev/null && return 0
        sleep 5
        waited=$((waited + 5))
    done
    return 1
}
# End build and upgrade helpers.

MODE=install
case "${1:-}" in
    '') ;;
    --help) [[ $# -eq 1 ]] || { usage >&2; exit 2; }; usage; exit 0 ;;
    --upgrade) [[ $# -eq 1 ]] || { usage >&2; exit 2; }; MODE=upgrade ;;
    --reconfigure) [[ $# -eq 1 ]] || { usage >&2; exit 2; }; MODE=reconfigure ;;
    --rebuild) [[ $# -eq 1 ]] || { usage >&2; exit 2; }; MODE=rebuild ;;
    *) usage >&2; exit 2 ;;
esac
[[ ${EUID} -eq 0 ]] || die 'Run as root inside the dedicated target CT.'
[[ ! -d /etc/pve ]] || die 'This is a Proxmox host. Use provision-lxc.sh here instead.'
[[ -d ${SYSTEMD_RUN_DIR:-/run/systemd/system} ]] || die 'A running systemd environment is required.'
command -v systemd-detect-virt >/dev/null || die 'systemd-detect-virt is required.'
[[ $(systemd-detect-virt --container) == lxc ]] || die 'Install only in the dedicated inference-target LXC.'
# shellcheck disable=SC1090,SC1091
source "${OS_RELEASE_FILE:-/etc/os-release}"
[[ ${ID:-} == debian && ( ${VERSION_ID:-} == 12 || ${VERSION_ID:-} == 13 ) ]] ||
    die 'This target runs on a Debian 12 guest (CUDA, CPU) or a Debian 13 guest (CUDA, Vulkan, CPU).'
[[ ! -d /app/router ]] || die 'The smart-router installation is present. Install this stack in a separate inference-target CT.'
# osr-router was ollama-router before it was renamed.
[[ $(systemctl show osr-router.service -p LoadState --value) == not-found &&
   $(systemctl show ollama-router.service -p LoadState --value) == not-found ]] || die 'The smart-router service is present. Install this stack in a separate inference-target CT.'  # either name: pre-rename too

source_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# A rebuild uses only what is installed, so it also runs from a lone copy of this script.
for file in bridge.py requirements.txt llama-server.service llama-ollama-bridge.service speculative.sh; do
    [[ $MODE == rebuild || -r $source_dir/$file ]] || die "Missing deployment file: $source_dir/$file"
done
[[ $MODE == rebuild || $MODE == reconfigure || -r $source_dir/llama-server-launch.sh ]] ||
    die "Missing deployment file: $source_dir/llama-server-launch.sh"
# A reconfigure leaves the dashboard alone, so an older copy still runs it.
for file in "${DASHBOARD_FILES[@]}" llama-dashboard.service; do
    [[ $MODE == rebuild || $MODE == reconfigure || -r $source_dir/$file ]] || die "Missing deployment file: $source_dir/$file"
done
if [[ $MODE != rebuild ]]; then
    # shellcheck disable=SC1091
    source "$source_dir/speculative.sh"
fi

if [[ $MODE == reconfigure ]]; then
    server_env=$TARGET_ETC/llama-server.env
    bridge_env=$TARGET_ETC/bridge.env
    model_path_explicit=${MODEL_PATH+x}
    parameter_size_explicit=${MODEL_PARAMETER_SIZE+x}
    family_explicit=${MODEL_FAMILY+x}
    quantization_explicit=${MODEL_QUANTIZATION+x}
    capabilities_explicit=${MODEL_CAPABILITIES+x}
    [[ -x $TARGET_ROOT/bin/llama-server && -f $server_env && -f $bridge_env ]] ||
        die "No existing installation under $TARGET_ROOT and $TARGET_ETC; run without --reconfigure to install."
    getent passwd llama-target >/dev/null || die 'The llama-target user is missing.'
    current_backend=$(build_info backend)
    [[ -z ${BACKEND:-} || $BACKEND == "$current_backend" ]] ||
        die 'Changing BACKEND requires --upgrade and matching CT GPU devices.'
    for name in MODEL_ALIAS MODEL_PATH CONTEXT_SIZE PARALLEL_SLOTS; do
        if [[ ! -v $name ]]; then
            case $name in
                MODEL_ALIAS|MODEL_PATH) file=$bridge_env ;;
                *) file=$server_env ;;
            esac
            printf -v "$name" '%s' "$(env_key_value "$file" "$name")"
        fi
    done
    for name in THREADS GPU_LAYERS LLAMA_EXTRA_ARGS; do
        if [[ ! -v $name ]]; then printf -v "$name" '%s' "$(env_key_value "$server_env" "$name")"; fi
    done
    # Speculative decoding keeps its installed values unless given; an env
    # file from before these settings ran without it (off).
    for name in LLAMA_MTP LLAMA_DRAFTER LLAMA_DRAFT_MODEL; do
        if [[ -z ${!name:-} ]]; then printf -v "$name" '%s' "$(env_key_value "$server_env" "$name")"; fi
    done
    LLAMA_MTP=${LLAMA_MTP:-off}
    LLAMA_DRAFTER=${LLAMA_DRAFTER:-auto}
    LLAMA_DRAFT_MODEL_URL=${LLAMA_DRAFT_MODEL_URL:-}
    # A reconfigure installs no unit. On a target whose unit predates the
    # launcher, drafting would be recorded and then ignored at every start, so
    # it is refused here, before any download or write.
    if [[ $LLAMA_MTP != off ]] && ! drafting_launcher_installed; then
        die "This target's llama-server.service starts llama-server without the speculative-decoding launcher, so LLAMA_MTP=$LLAMA_MTP would be ignored. Run install-target.sh --upgrade first (it installs the launcher and keeps LLAMA_MTP=off), then this reconfigure."
    fi
    for name in MODEL_PARAMETER_SIZE MODEL_FAMILY MODEL_QUANTIZATION MODEL_CAPABILITIES REQUEST_TIMEOUT_SECONDS; do
        if [[ ! -v $name ]]; then printf -v "$name" '%s' "$(env_key_value "$bridge_env" "$name")"; fi
    done
    REQUEST_TIMEOUT_SECONDS=${REQUEST_TIMEOUT_SECONDS:-600}
    # A reconfigure does not replace bridge.py, so it may only write auto for
    # a bridge that knows it.
    default_capabilities=completion
    if bridge_detects_capabilities; then default_capabilities=auto; fi
    [[ $MODEL_CAPABILITIES != auto || $default_capabilities == auto ]] ||
        die "This target's bridge.py is from before MODEL_CAPABILITIES=auto. Run install-target.sh --upgrade first (it also switches the old default to auto), or list the capabilities."
    MODEL_CAPABILITIES=${MODEL_CAPABILITIES:-$default_capabilities}
    if [[ -n ${MODEL_DOWNLOAD_URL:-} && -z $model_path_explicit ]]; then
        download_filename=$(huggingface_gguf_filename "$MODEL_DOWNLOAD_URL") || die 'Invalid MODEL_DOWNLOAD_URL.'
        MODEL_PATH=${MODEL_PATH%/*}/$download_filename
    fi
    [[ -n $MODEL_ALIAS && -n $MODEL_PATH ]] || die 'The installed model alias or path is missing.'
    valid_model_alias "$MODEL_ALIAS" || die 'Invalid MODEL_ALIAS.'
    [[ $MODEL_ALIAS == *:* ]] || MODEL_ALIAS+=:latest
    [[ $MODEL_PATH == /* && $MODEL_PATH != */ ]] || die 'MODEL_PATH must be an absolute GGUF filename.'
    valid_model_dir "${MODEL_PATH%/*}" && valid_model_file "${MODEL_PATH##*/}" || die 'Invalid MODEL_PATH.'
    installed_alias=$(env_key_value "$bridge_env" MODEL_ALIAS)
    installed_path=$(env_key_value "$bridge_env" MODEL_PATH)
    # The same file counts as the same model however it is spelled; keep the
    # installed spelling then, so a path through a symlink is no change.
    resolved_path=$(realpath -m -- "$MODEL_PATH")
    if [[ -n $installed_path && $resolved_path == "$(realpath -m -- "$installed_path")" ]]; then
        MODEL_PATH=$installed_path
    else
        MODEL_PATH=$resolved_path
    fi
    MODEL_DIR=${MODEL_PATH%/*}
    valid_model_dir "${resolved_path%/*}" && valid_model_file "${resolved_path##*/}" || die 'MODEL_PATH resolves outside an allowed model directory.'
    if [[ $MODEL_ALIAS != "$installed_alias" || $MODEL_PATH != "$installed_path" ]]; then
        [[ -n $parameter_size_explicit ]] || MODEL_PARAMETER_SIZE=unknown
        [[ -n $family_explicit ]] || MODEL_FAMILY=unknown
        [[ -n $quantization_explicit ]] || MODEL_QUANTIZATION=unknown
        [[ -n $capabilities_explicit ]] || MODEL_CAPABILITIES=$default_capabilities
    fi
    for name in CONTEXT_SIZE PARALLEL_SLOTS THREADS; do
        [[ ${!name} =~ ^[1-9][0-9]{0,8}$ ]] || die "$name must be a positive integer."
    done
    [[ $GPU_LAYERS == auto || $GPU_LAYERS == all || $GPU_LAYERS =~ ^(0|[1-9][0-9]{0,5})$ ]] || die 'Invalid GPU_LAYERS.'
    [[ $current_backend != cpu || $GPU_LAYERS == 0 ]] || die 'A CPU build requires GPU_LAYERS=0.'
    valid_extra_args "$LLAMA_EXTRA_ARGS" || die 'Invalid LLAMA_EXTRA_ARGS.'
    for name in MODEL_PARAMETER_SIZE MODEL_FAMILY MODEL_QUANTIZATION; do
        [[ ${!name} =~ ^[A-Za-z0-9._-]+$ ]] || die "Invalid $name."
    done
    [[ $MODEL_CAPABILITIES =~ ^(auto|(completion|tools|vision|embedding)(,(completion|tools|vision|embedding))*)$ ]] || die 'Invalid MODEL_CAPABILITIES: use auto, or a list of completion,tools,vision,embedding.'
    [[ $REQUEST_TIMEOUT_SECONDS =~ ^[1-9][0-9]{0,8}$ ]] || die 'REQUEST_TIMEOUT_SECONDS must be a positive integer.'
    MODEL_DOWNLOAD_URL=${MODEL_DOWNLOAD_URL:-}
    if [[ -n $MODEL_DOWNLOAD_URL ]]; then
        MODEL_DOWNLOAD_URL=$(normalize_huggingface_gguf_url "$MODEL_DOWNLOAD_URL") || die 'Invalid MODEL_DOWNLOAD_URL.'
    fi
    [[ ! -e $MODEL_DIR || -d $MODEL_DIR ]] || die 'MODEL_PATH parent is not a directory.'
    if [[ ! -d $MODEL_DIR ]]; then install -d -o llama-target -g llama-target -m 0750 "$MODEL_DIR"; fi
    runuser -u llama-target -- test -x "$MODEL_DIR" || die "llama-target cannot traverse $MODEL_DIR."
    download_requested_gguf
    [[ -f $MODEL_PATH ]] || die "GGUF is missing: $MODEL_PATH"
    runuser -u llama-target -- test -r "$MODEL_PATH" || die "llama-target cannot read $MODEL_PATH."
    resolve_draft_settings
    prepare_draft_model
    LLAMA_SPEC_ARGS=$(llama_spec_args) || die 'The speculative decoding settings cannot be applied; see above.'
    printf 'Speculative decoding: %s\n' "${LLAMA_SPEC_ARGS:-none}"
    changed=false
    for name in MODEL_ALIAS MODEL_PATH CONTEXT_SIZE PARALLEL_SLOTS THREADS GPU_LAYERS LLAMA_EXTRA_ARGS \
            LLAMA_MTP LLAMA_DRAFTER LLAMA_DRAFT_MODEL LLAMA_SPEC_ARGS; do
        installed=$(env_key_value "$server_env" "$name")
        # An env file from before speculative decoding runs as off / auto / none.
        case $name in
            LLAMA_MTP) installed=${installed:-off} ;;
            LLAMA_DRAFTER) installed=${installed:-auto} ;;
        esac
        [[ ${!name} == "$installed" ]] || changed=true
    done
    for name in MODEL_ALIAS MODEL_PATH MODEL_PARAMETER_SIZE MODEL_FAMILY MODEL_QUANTIZATION MODEL_CAPABILITIES CONTEXT_SIZE PARALLEL_SLOTS REQUEST_TIMEOUT_SECONDS; do
        [[ ${!name} == "$(env_key_value "$bridge_env" "$name")" ]] || changed=true
    done
    if ! $changed; then printf 'llama.cpp settings are unchanged; nothing to do.\n'; exit 0; fi
    was_active=false
    [[ $(systemctl show llama-server.service -p ActiveState --value) == inactive ]] || was_active=true
    cp -a -- "$server_env" "$server_env.prev"
    cp -a -- "$bridge_env" "$bridge_env.prev"
    # A unit that crashed repeatedly is held by its start limit (5 starts in
    # 300 s), and systemd refuses even a manual restart until reset-failed.
    restart_target() {
        systemctl reset-failed llama-server.service llama-ollama-bridge.service 2>/dev/null || true
        systemctl restart llama-server.service llama-ollama-bridge.service
    }
    # Put both settings files back, then check that the target serves again.
    rollback_settings() {
        cp -a -- "$server_env.prev" "$server_env"
        cp -a -- "$bridge_env.prev" "$bridge_env"
        if ! $was_active; then
            printf 'Reconfigure failed; the previous settings are restored and the services stay stopped.\n' >&2
        elif restart_target && target_healthy "${UPGRADE_HEALTH_TIMEOUT:-300}"; then
            printf 'Reconfigure failed; the previous settings are restored and the target is running again.\n' >&2
        else
            printf 'Reconfigure failed, and the target did not become healthy on the previous settings either; see journalctl -u llama-server -u llama-ollama-bridge.\n' >&2
        fi
    }
    trap '[[ $BASHPID == "$$" ]] || exit 1; rollback_settings; exit 1' ERR
    for name in MODEL_PATH MODEL_ALIAS CONTEXT_SIZE PARALLEL_SLOTS THREADS GPU_LAYERS LLAMA_EXTRA_ARGS \
            LLAMA_MTP LLAMA_DRAFTER LLAMA_DRAFT_MODEL LLAMA_SPEC_ARGS; do
        set_env_key "$server_env" "$name" "${!name}"
    done
    for name in MODEL_ALIAS MODEL_PATH MODEL_PARAMETER_SIZE MODEL_FAMILY MODEL_QUANTIZATION MODEL_CAPABILITIES CONTEXT_SIZE PARALLEL_SLOTS REQUEST_TIMEOUT_SECONDS; do
        set_env_key "$bridge_env" "$name" "${!name}"
    done
    if $was_active; then
        restart_target
        printf 'Waiting for the target to report ready...\n'
        target_healthy "${UPGRADE_HEALTH_TIMEOUT:-300}" || false
        trap - ERR
        printf 'Reconfigured llama.cpp settings; the target is healthy. Previous files are kept as *.prev.\n'
        print_reported_capabilities
    else
        trap - ERR
        printf 'Reconfigured llama.cpp settings; the services were stopped and stay stopped. Previous files are kept as *.prev.\n'
    fi
    if [[ $MODEL_ALIAS != "$installed_alias" ]]; then
        printf 'The model is now served as %s (was %s). Point the router tiers at it, e.g.: manage-model-servers set-model <tier> %s --apply\n' \
            "$MODEL_ALIAS" "${installed_alias:-unknown}" "$MODEL_ALIAS"
    fi
    exit 0
fi

if [[ $MODE == upgrade ]]; then
    # Upgrade an existing target in place: new llama.cpp ref and/or new bridge
    # code, same model and settings. Every replaced piece is kept as *.prev and
    # put back automatically if the target does not come back healthy.
    [[ -x $TARGET_ROOT/bin/llama-server && -f $TARGET_ETC/llama-server.env && -f $TARGET_ETC/bridge.env ]] || \
        die "No existing installation under $TARGET_ROOT and $TARGET_ETC; run without --upgrade to install."
    getent passwd llama-target >/dev/null || die 'The llama-target user is missing; this is not an installed target.'
    BACKEND=${BACKEND:-$(build_info backend)}
    BACKEND=${BACKEND:-cuda}
    BUILD_JOBS=${BUILD_JOBS:-4}
    CUDA_ARCHITECTURES=${CUDA_ARCHITECTURES:-$(build_info cuda_target)}
    CUDA_ARCHITECTURES=${CUDA_ARCHITECTURES:-auto}
    CUDA_COMPILER=${CUDA_COMPILER:-}
    FORCE_REBUILD=${FORCE_REBUILD:-false}
    CPU_TARGET=${CPU_TARGET:-$(build_info cpu_target)}
    CPU_TARGET=${CPU_TARGET:-auto}
    valid_cpu_target "$CPU_TARGET" || die 'CPU_TARGET must be auto, native or portable.'
    CPU_BUILD=$(cpu_build "$CPU_TARGET") || die 'Cannot choose the CPU build; see the message above.'
    [[ $BACKEND == cpu || $BACKEND == cuda || $BACKEND == vulkan ]] || die 'BACKEND must be cpu, cuda or vulkan.'
    require_backend_debian "$BACKEND"
    # A backend switch also switches GPU_LAYERS, which the upgrade otherwise
    # never rewrites: a GPU build left at 0 would silently run on the CPU, and
    # a CPU build requires 0. GPU_LAYERS overrides the new backend's default.
    gpu_layers_new=''
    previous_backend=$(build_info backend)
    if [[ -n $previous_backend && $BACKEND != "$previous_backend" ]]; then
        if [[ $BACKEND != cpu && ( $previous_backend == cpu ) ]]; then gpu_layers_new=${GPU_LAYERS:-auto}
        elif [[ $BACKEND == cpu ]]; then gpu_layers_new=${GPU_LAYERS:-0}
        else gpu_layers_new=${GPU_LAYERS:-}; fi
        [[ -z $gpu_layers_new || $gpu_layers_new == auto || $gpu_layers_new == all || $gpu_layers_new =~ ^(0|[1-9][0-9]{0,5})$ ]] ||
            die 'GPU_LAYERS must be auto, all, or a nonnegative integer.'
        [[ $BACKEND != cpu || $gpu_layers_new == 0 ]] || die 'A CPU build requires GPU_LAYERS=0.'
    elif [[ -n ${GPU_LAYERS:-} ]]; then
        printf 'Note: GPU_LAYERS is applied by --upgrade only with a BACKEND change; edit %s/llama-server.env instead.\n' "$TARGET_ETC" >&2
    fi
    [[ $BUILD_JOBS =~ ^[1-9][0-9]{0,8}$ ]] || die 'BUILD_JOBS must be a positive integer.'
    [[ $LLAMA_CPP_REF =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die 'Use a release tag or full 40-character commit, without a refs/ prefix.'
    [[ $LLAMA_CPP_REF != HEAD && $LLAMA_CPP_REF != master && $LLAMA_CPP_REF != main ]] || die 'Choose a pinned release tag or commit, not a branch.'
    valid_cuda_architectures "$CUDA_ARCHITECTURES" || die 'Invalid CUDA_ARCHITECTURES.'
    [[ -z $CUDA_COMPILER || $CUDA_COMPILER =~ ^/[A-Za-z0-9_./-]+$ ]] || die 'CUDA_COMPILER must be an absolute executable path without spaces.'
    export DEBIAN_FRONTEND=noninteractive
    if [[ $BACKEND == cuda ]]; then
        ensure_cuda_compiler
        printf 'Using CUDA compiler: %s\n' "$CUDA_COMPILER"
        CUDA_ARCH_BUILD=$(resolve_cuda_architectures "$CUDA_ARCHITECTURES") || die 'Cannot choose the CUDA architectures; see the message above.'
        printf 'CUDA architectures: %s (installed: %s)\n' "$CUDA_ARCH_BUILD" "$(installed_cuda_architectures)"
    elif [[ $BACKEND == vulkan && $previous_backend != vulkan ]]; then
        apt-get -o Acquire::Retries=3 update
        install_vulkan_packages
        vulkan_gpu_check llama-target
    fi

    current_commit=$(build_info resolved_commit)
    printf 'Installed llama.cpp: %s (%s)\nRequested ref: %s\n' "${current_commit:-unknown}" "$(build_info requested_ref)" "$LLAMA_CPP_REF"
    printf 'CPU build: %s (installed: %s)\n' "$CPU_BUILD" "$(installed_cpu_build)"
    new_repo=$TARGET_ROOT/src/llama.cpp.new
    new_commit=$(fetch_llama_source "$new_repo")
    # Nothing to change: leave a healthy (or deliberately stopped) target alone.
    if upgrade_unchanged "$new_commit" "$source_dir"; then
        if [[ $(systemctl show llama-server.service -p ActiveState --value) == inactive ]]; then
            rm -rf -- "$new_repo"
            printf 'llama.cpp %s, the bridge, units and settings are unchanged; nothing to do (the services stay stopped).\n' "$new_commit"
            exit 0
        elif systemctl is-active --quiet llama-server.service && target_healthy 5; then
            rm -rf -- "$new_repo"
            printf 'llama.cpp %s, the bridge, units and settings are unchanged and the target is healthy; nothing to do.\n' "$new_commit"
            exit 0
        fi
        printf 'Nothing changed, but the target is not healthy; re-applying.\n'
    fi
    rebuild=false
    [[ $new_commit != "$current_commit" || $BACKEND != "$(build_info backend)" ||
       $CPU_BUILD != "$(installed_cpu_build)" || $FORCE_REBUILD == true ]] && rebuild=true
    [[ $BACKEND != cuda || $CUDA_ARCH_BUILD == "$(installed_cuda_architectures)" ]] || rebuild=true

    was_active=false
    [[ $(systemctl show llama-server.service -p ActiveState --value) != inactive ]] && was_active=true
    # A target installed before the dashboard existed gets it now. One that
    # is there keeps its state: running ones are restarted, disabled ones stay.
    dashboard_new=false dashboard_was_active=false
    [[ -e $TARGET_UNITS/llama-dashboard.service ]] || dashboard_new=true
    if ! $dashboard_new && systemctl is-active --quiet llama-dashboard.service; then dashboard_was_active=true; fi
    # Only what THIS run set aside is restored: a *.prev left by an earlier
    # upgrade must never be mistaken for the version to go back to. What it
    # adds (a first dashboard) is removed again.
    aside=() added=()
    stash() { set_aside "$1"; aside+=("$1"); }
    stash_copy() { copy_aside "$1"; aside+=("$1"); }
    stash_or_add() { if [[ -e $1 || -L $1 ]]; then stash "$1"; else added+=("$1"); fi; }
    # Put back everything this run replaced, code and settings alike, then
    # check that the previous installation really serves again.
    rollback() {
        local path
        printf 'Upgrade failed; restoring the previous installation...\n' >&2
        systemctl stop llama-dashboard.service llama-ollama-bridge.service llama-server.service 2>/dev/null || true
        rm -f -- "$TARGET_ROOT/bin/llama-server.new"
        if $dashboard_new; then systemctl disable llama-dashboard.service 2>/dev/null || true; fi
        for path in "${added[@]}"; do rm -rf -- "$path"; done
        for path in "${aside[@]}"; do restore_aside "$path"; done
        systemctl daemon-reload
        if ! $was_active; then
            printf 'Upgrade failed; the previous files are back, and the services stay stopped as they were.\n' >&2
        elif systemctl start llama-server.service llama-ollama-bridge.service &&
                target_healthy "${UPGRADE_HEALTH_TIMEOUT:-300}"; then
            printf 'Upgrade failed; the previous installation is running again.\n' >&2
        else
            printf 'Upgrade failed, and the previous installation did not become healthy either; see journalctl -u llama-server -u llama-ollama-bridge.\n' >&2
        fi
        if $dashboard_was_active; then systemctl start llama-dashboard.service 2>/dev/null || true; fi
    }
    # With set -E a failure inside a ( ... ) subshell fires this trap in the
    # subshell and again in the parent; only the main shell rolls back.
    trap '[[ $BASHPID == "$$" ]] || exit 1; rollback; exit 1' ERR

    if $rebuild; then
        printf 'Building llama.cpp %s (%s)...\n' "$LLAMA_CPP_REF" "$new_commit"
        build_llama_server "$new_repo" "$TARGET_ROOT/bin/llama-server.new"
        stash "$TARGET_ROOT/bin/llama-server"
        mv -- "$TARGET_ROOT/bin/llama-server.new" "$TARGET_ROOT/bin/llama-server"
        rm -rf -- "$TARGET_ROOT/src/llama.cpp"
        mv -- "$new_repo" "$TARGET_ROOT/src/llama.cpp"
    else
        printf 'llama.cpp is already at %s; not rebuilding (FORCE_REBUILD=true to force).\n' "$new_commit"
        rm -rf -- "$new_repo"
    fi
    capabilities_were_fixed=true
    if bridge_detects_capabilities; then capabilities_were_fixed=false; fi
    stash "$TARGET_ROOT/bridge.py"
    stash "$TARGET_ROOT/requirements.txt"
    stash "$TARGET_ROOT/venv"
    install_bridge "$source_dir"
    stash_or_add "$TARGET_ROOT/dashboard"
    install_dashboard "$source_dir"
    stash "$TARGET_ROOT/build-info.txt"
    write_build_info "$new_commit"
    stash_or_add "$TARGET_ROOT/bin/speculative.sh"
    stash_or_add "$TARGET_ROOT/bin/llama-server-launch.sh"
    install -o root -g root -m 0644 "$source_dir/speculative.sh" "$TARGET_ROOT/bin/speculative.sh"
    install -o root -g root -m 0755 "$source_dir/llama-server-launch.sh" "$TARGET_ROOT/bin/llama-server-launch.sh"
    for unit in "${TARGET_UNIT_FILES[@]}"; do
        stash_or_add "$TARGET_UNITS/$unit"
        install -o root -g root -m 0644 "$source_dir/$unit" "$TARGET_UNITS/$unit"
    done
    # New settings get their defaults; existing values are never rewritten.
    # The settings files are set aside too, so a rollback restores them.
    stash_copy "$TARGET_ETC/llama-server.env"
    stash_copy "$TARGET_ETC/bridge.env"
    ensure_env_key "$TARGET_ETC/llama-server.env" LLAMA_EXTRA_ARGS ''
    # Targets from before speculative decoding ran without it: LLAMA_MTP=off
    # keeps them so until a --reconfigure says otherwise.
    ensure_env_key "$TARGET_ETC/llama-server.env" LLAMA_MTP off
    ensure_env_key "$TARGET_ETC/llama-server.env" LLAMA_DRAFTER auto
    ensure_env_key "$TARGET_ETC/llama-server.env" LLAMA_DRAFT_MODEL ''
    ensure_env_key "$TARGET_ETC/llama-server.env" LLAMA_SPEC_ARGS ''
    ensure_env_key "$TARGET_ETC/bridge.env" CONTEXT_SIZE "$(env_key_value "$TARGET_ETC/llama-server.env" CONTEXT_SIZE)"
    ensure_env_key "$TARGET_ETC/bridge.env" PARALLEL_SLOTS "$(env_key_value "$TARGET_ETC/llama-server.env" PARALLEL_SLOTS)"
    ensure_env_key "$TARGET_ETC/bridge.env" MODEL_CAPABILITIES auto
    # completion was the default before the bridge could ask llama-server, so
    # tool-capable models were reported without tools. It moves to auto with
    # the first bridge that detects them, and never again: completion set
    # after that is a choice.
    if $capabilities_were_fixed && [[ $(env_key_value "$TARGET_ETC/bridge.env" MODEL_CAPABILITIES) == completion ]]; then
        set_env_key "$TARGET_ETC/bridge.env" MODEL_CAPABILITIES auto
        printf 'MODEL_CAPABILITIES: completion (the old default) -> auto; tools and vision are now reported when the model supports them.\n'
        printf 'To report chat only: MODEL_CAPABILITIES=completion bash install-target.sh --reconfigure\n'
    fi
    if [[ -n $gpu_layers_new ]]; then
        printf 'Backend %s -> %s: setting GPU_LAYERS=%s (was %s).\n' "$previous_backend" "$BACKEND" "$gpu_layers_new" \
            "$(env_key_value "$TARGET_ETC/llama-server.env" GPU_LAYERS)"
        set_env_key "$TARGET_ETC/llama-server.env" GPU_LAYERS "$gpu_layers_new"
    fi
    systemctl daemon-reload
    if $dashboard_new; then
        systemctl enable llama-dashboard.service
        printf 'Installed the llama.cpp Monitor Dashboard (llama-dashboard.service, TCP %s).\n' "$(dashboard_port)"
    fi

    if $was_active; then
        systemctl restart llama-server.service llama-ollama-bridge.service
        printf 'Waiting for the target to report ready...\n'
        target_healthy "${UPGRADE_HEALTH_TIMEOUT:-300}" || false
        printf 'Target is healthy on the upgraded build.\n'
        print_reported_capabilities
    else
        printf 'Services were stopped before the upgrade and are left stopped.\n'
    fi
    trap - ERR
    # The dashboard only reads from the target, so it never rolls back an
    # upgrade that serves: a problem with it is reported and left to fix.
    if $dashboard_was_active || { $dashboard_new && $was_active; }; then
        systemctl reset-failed llama-dashboard.service 2>/dev/null || true
        if systemctl restart llama-dashboard.service && dashboard_healthy "${DASHBOARD_HEALTH_TIMEOUT:-30}"; then
            printf 'Monitor dashboard: http://<this CT>:%s/\n' "$(dashboard_port)"
        else
            printf 'Warning: the monitor dashboard does not answer on TCP %s; inference is unaffected. See journalctl -u llama-dashboard.\n' "$(dashboard_port)" >&2
        fi
    elif $dashboard_new; then
        printf 'The dashboard starts with the other services: systemctl start llama-dashboard\n'
    elif ! systemctl is-enabled --quiet llama-dashboard.service 2>/dev/null; then
        printf 'The monitor dashboard is disabled and stays disabled (systemctl enable --now llama-dashboard to use it).\n'
    fi
    printf 'Upgrade complete: llama.cpp %s (%s). Previous files are kept as *.prev.\n' "$LLAMA_CPP_REF" "$new_commit"
    exit 0
fi

if [[ $MODE == rebuild ]]; then
    # Rebuild the installed llama.cpp commit for the CPU and GPU of the host
    # this CT runs on now (after a move to other hardware). Offline unless the
    # source tree or the CUDA compiler is missing. The model, settings, bridge
    # and units stay as they are.
    [[ -x $TARGET_ROOT/bin/llama-server && -f $TARGET_ETC/llama-server.env ]] ||
        die "No existing installation under $TARGET_ROOT and $TARGET_ETC; install first."
    getent passwd llama-target >/dev/null || die 'The llama-target user is missing; this is not an installed target.'
    BACKEND=$(build_info backend)
    BACKEND=${BACKEND:-cuda}
    LLAMA_CPP_REF=$(build_info requested_ref)
    LLAMA_CPP_REF=${LLAMA_CPP_REF:-$LLAMA_CPP_DEFAULT_REF}
    installed_commit=$(build_info resolved_commit)
    BUILD_JOBS=${BUILD_JOBS:-4}
    FORCE_REBUILD=${FORCE_REBUILD:-false}
    CPU_TARGET=${CPU_TARGET:-$(build_info cpu_target)}
    CPU_TARGET=${CPU_TARGET:-auto}
    CUDA_ARCHITECTURES=${CUDA_ARCHITECTURES:-$(build_info cuda_target)}
    CUDA_ARCHITECTURES=${CUDA_ARCHITECTURES:-auto}
    CUDA_COMPILER=${CUDA_COMPILER:-}
    [[ $BACKEND == cpu || $BACKEND == cuda || $BACKEND == vulkan ]] || die "Unknown backend in build-info.txt: $BACKEND"
    [[ $BUILD_JOBS =~ ^[1-9][0-9]{0,8}$ ]] || die 'BUILD_JOBS must be a positive integer.'
    valid_cpu_target "$CPU_TARGET" || die 'CPU_TARGET must be auto, native or portable.'
    valid_cuda_architectures "$CUDA_ARCHITECTURES" || die 'Invalid CUDA_ARCHITECTURES.'
    [[ -z $CUDA_COMPILER || $CUDA_COMPILER =~ ^/[A-Za-z0-9_./-]+$ ]] || die 'CUDA_COMPILER must be an absolute executable path without spaces.'
    require_backend_debian "$BACKEND"
    export DEBIAN_FRONTEND=noninteractive

    # The GPU must work in this CT before anything is built for it.
    host_driver=$(grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' "${NVIDIA_VERSION_FILE:-/proc/driver/nvidia/version}" 2>/dev/null | head -n1) || host_driver=''
    nvidia_fix="On the Proxmox host, run tools/update-gpu-drivers.sh (it brings every GPU CT to the host driver), or in this CT: DRIVER_VERSION=${host_driver:-<host driver version>} bash install-nvidia-driver.sh lxc"
    case $BACKEND in
        cuda)
            [[ -n $host_driver ]] || die 'This CT sees no NVIDIA driver on its host. Pass the NVIDIA devices into the CT on this host (provision-lxc.sh shows the devN entries), or switch backends with BACKEND=vulkan|cpu bash install-target.sh --upgrade.'
            command -v nvidia-smi >/dev/null || die "nvidia-smi is missing in this CT. $nvidia_fix"
            nvidia-smi -L >/dev/null 2>&1 ||
                die "nvidia-smi cannot use the GPU; the NVIDIA user-space in this CT probably does not match the host driver ${host_driver}. $nvidia_fix"
            runuser -u llama-target -- nvidia-smi -L >/dev/null 2>&1 ||
                die 'llama-target cannot open the GPU. On the Proxmox host, pass each /dev/nvidia* node into the CT with gid=993,mode=0660.'
            ensure_cuda_compiler
            driver_cuda=$(nvidia-smi 2>/dev/null | sed -n 's/.*CUDA Version: *\([0-9][0-9]*\)\..*/\1/p' | head -n1) || driver_cuda=''
            toolkit_cuda=$("$CUDA_COMPILER" --version | sed -n 's/.*release \([0-9][0-9]*\)\..*/\1/p' | head -n1) || toolkit_cuda=''
            if [[ -n $driver_cuda && -n $toolkit_cuda ]] && (( toolkit_cuda > driver_cuda )); then
                die "The CUDA ${toolkit_cuda} toolkit in this CT needs a host driver for CUDA ${toolkit_cuda}; driver ${host_driver} supports CUDA ${driver_cuda}. Update the host driver with tools/update-gpu-drivers.sh."
            fi
            CUDA_ARCH_BUILD=$(resolve_cuda_architectures "$CUDA_ARCHITECTURES") || die 'Cannot choose the CUDA architectures; see the message above.'
            ;;
        vulkan)
            vulkan_gpu_check llama-target
            ;;
    esac
    CPU_BUILD=$(cpu_build "$CPU_TARGET") || die 'Cannot choose the CPU build; see the message above.'

    installed_gpu='' needed_gpu=''
    if [[ $BACKEND == cuda ]]; then
        installed_gpu=", CUDA $(installed_cuda_architectures)"
        needed_gpu=", CUDA $CUDA_ARCH_BUILD"
    fi
    printf 'Installed build: llama.cpp %s (%s), CPU %s%s\n' "${installed_commit:-unknown}" "$BACKEND" "$(installed_cpu_build)" "$installed_gpu"
    printf 'This host needs: CPU %s%s\n' "$CPU_BUILD" "$needed_gpu"
    needed=false
    [[ $CPU_BUILD == "$(installed_cpu_build)" ]] || needed=true
    [[ $BACKEND != cuda || $CUDA_ARCH_BUILD == "$(installed_cuda_architectures)" ]] || needed=true
    [[ $FORCE_REBUILD != true ]] || needed=true
    state=$(systemctl show llama-server.service -p ActiveState --value)
    if ! $needed; then
        if [[ $state == inactive ]]; then
            printf 'The installed build already suits this host; nothing to do (the services stay stopped).\n'
            exit 0
        fi
        if [[ $state == active ]] && target_healthy 5; then
            printf 'The installed build already suits this host and the target is healthy; nothing to do.\n'
            exit 0
        fi
        printf 'The installed build already suits this host; restarting the services.\n'
        systemctl reset-failed llama-server.service llama-ollama-bridge.service 2>/dev/null || true
        systemctl restart llama-server.service llama-ollama-bridge.service
        target_healthy "${UPGRADE_HEALTH_TIMEOUT:-300}" ||
            die 'The target is still not healthy, and the build is not the cause; see journalctl -u llama-server. FORCE_REBUILD=true rebuilds anyway.'
        printf 'Target is healthy.\n'
        exit 0
    fi

    repo=$TARGET_ROOT/src/llama.cpp
    if [[ ! -f $repo/CMakeLists.txt ]]; then
        [[ $installed_commit =~ ^[0-9a-f]{40}$ ]] || die 'The llama.cpp source is missing and build-info.txt names no commit; use --upgrade.'
        printf 'The llama.cpp source is missing; fetching %s (needs network).\n' "$installed_commit"
        LLAMA_CPP_REF=$installed_commit fetch_llama_source "$repo" >/dev/null
    fi
    was_active=false
    [[ $state != inactive ]] && was_active=true
    aside=()
    stash() { set_aside "$1"; aside+=("$1"); }
    # A failed build changed nothing; after the swap, put the previous
    # llama-server and build-info.txt back and start them as they were.
    rollback() {
        local path
        rm -f -- "$TARGET_ROOT/bin/llama-server.new"
        if (( ${#aside[@]} == 0 )); then
            printf 'Rebuild failed; the installed llama-server was not changed.\n' >&2
            return
        fi
        printf 'Rebuild failed; restoring the previous llama-server...\n' >&2
        systemctl stop llama-ollama-bridge.service llama-server.service 2>/dev/null || true
        for path in "${aside[@]}"; do restore_aside "$path"; done
        if $was_active; then
            systemctl start llama-server.service llama-ollama-bridge.service 2>/dev/null || true
            printf 'The previous llama-server is back and started; it was not built for this host, so it may fail again.\n' >&2
        else
            printf 'The previous llama-server is back; the services stay stopped.\n' >&2
        fi
    }
    trap '[[ $BASHPID == "$$" ]] || exit 1; rollback; exit 1' ERR
    printf 'Rebuilding llama.cpp %s for this host; this can take a long time.\n' "${installed_commit:-$LLAMA_CPP_REF}"
    build_llama_server "$repo" "$TARGET_ROOT/bin/llama-server.new"
    if $was_active; then systemctl stop llama-ollama-bridge.service llama-server.service; fi
    stash "$TARGET_ROOT/bin/llama-server"
    mv -- "$TARGET_ROOT/bin/llama-server.new" "$TARGET_ROOT/bin/llama-server"
    stash "$TARGET_ROOT/build-info.txt"
    write_build_info "$installed_commit"
    if $was_active; then
        systemctl reset-failed llama-server.service llama-ollama-bridge.service 2>/dev/null || true
        systemctl start llama-server.service llama-ollama-bridge.service
        printf 'Waiting for the target to report ready...\n'
        target_healthy "${UPGRADE_HEALTH_TIMEOUT:-300}" || false
        printf 'Target is healthy on the rebuilt llama-server.\n'
    else
        printf 'Services were stopped before the rebuild and are left stopped.\n'
    fi
    trap - ERR
    printf 'Rebuild complete for this host. The previous llama-server is kept as llama-server.prev.\n'
    exit 0
fi

configure_model
BACKEND=${BACKEND:-cuda}
BUILD_JOBS=${BUILD_JOBS:-4}
CONTEXT_SIZE=${CONTEXT_SIZE:-65536}
PARALLEL_SLOTS=${PARALLEL_SLOTS:-1}
THREADS=${THREADS:-4}
if [[ $BACKEND != cpu ]]; then GPU_LAYERS=${GPU_LAYERS:-auto}; else GPU_LAYERS=${GPU_LAYERS:-0}; fi
MODEL_PARAMETER_SIZE=${MODEL_PARAMETER_SIZE:-unknown}
MODEL_FAMILY=${MODEL_FAMILY:-unknown}
MODEL_QUANTIZATION=${MODEL_QUANTIZATION:-unknown}
MODEL_CAPABILITIES=${MODEL_CAPABILITIES:-auto}
CUDA_ARCHITECTURES=${CUDA_ARCHITECTURES:-auto}
CUDA_COMPILER=${CUDA_COMPILER:-}
LLAMA_EXTRA_ARGS=${LLAMA_EXTRA_ARGS:-}
CPU_TARGET=${CPU_TARGET:-auto}
LLAMA_MTP=${LLAMA_MTP:-auto}
LLAMA_DRAFTER=${LLAMA_DRAFTER:-auto}
LLAMA_DRAFT_MODEL=${LLAMA_DRAFT_MODEL:-}
LLAMA_DRAFT_MODEL_URL=${LLAMA_DRAFT_MODEL_URL:-}

positive_int() { [[ $2 =~ ^[1-9][0-9]{0,8}$ ]] || die "$1 must be a positive integer."; }
for name in BUILD_JOBS CONTEXT_SIZE PARALLEL_SLOTS THREADS; do positive_int "$name" "${!name}"; done
[[ $GPU_LAYERS == auto || $GPU_LAYERS == all || $GPU_LAYERS =~ ^(0|[1-9][0-9]{0,5})$ ]] || die 'GPU_LAYERS must be auto, all, or a nonnegative integer.'
[[ $BACKEND == cpu || $BACKEND == cuda || $BACKEND == vulkan ]] || die 'BACKEND must be cpu, cuda or vulkan.'
require_backend_debian "$BACKEND"
[[ $BACKEND != cpu || $GPU_LAYERS == 0 ]] || die 'A CPU build requires GPU_LAYERS=0.'
[[ $LLAMA_CPP_REF =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die 'Use a release tag or full 40-character commit, without a refs/ prefix.'
[[ $LLAMA_CPP_REF != HEAD && $LLAMA_CPP_REF != master && $LLAMA_CPP_REF != main ]] || die 'Choose a pinned release tag or commit, not a branch.'
for name in MODEL_PARAMETER_SIZE MODEL_FAMILY MODEL_QUANTIZATION; do
    [[ ${!name} =~ ^[A-Za-z0-9._-]+$ ]] || die "$name contains unsupported characters."
done
[[ $MODEL_CAPABILITIES =~ ^(auto|(completion|tools|vision|embedding)(,(completion|tools|vision|embedding))*)$ ]] || die 'MODEL_CAPABILITIES must be auto, or a list of completion,tools,vision,embedding.'
valid_cuda_architectures "$CUDA_ARCHITECTURES" || die 'CUDA_ARCHITECTURES must be auto, native or a semicolon-separated CMake architecture list, e.g. 89 or 86;89;120.'
[[ -z $CUDA_COMPILER || $CUDA_COMPILER =~ ^/[A-Za-z0-9_./-]+$ ]] || die 'CUDA_COMPILER must be an absolute executable path without spaces.'
valid_extra_args "$LLAMA_EXTRA_ARGS" || die 'LLAMA_EXTRA_ARGS may contain only letters, digits, spaces and . _ , : = / + -'
valid_cpu_target "$CPU_TARGET" || die 'CPU_TARGET must be auto, native or portable.'
CPU_BUILD=$(cpu_build "$CPU_TARGET") || die 'Cannot choose the CPU build; see the message above.'
resolve_draft_settings

for path in /opt/llama-target /etc/llama-target /etc/systemd/system/llama-server.service /etc/systemd/system/llama-ollama-bridge.service /etc/systemd/system/llama-dashboard.service; do
    [[ ! -e $path && ! -L $path ]] || die "Refusing to overwrite $path. Inspect the existing installation before a manual update."
done
getent passwd llama-target >/dev/null && die 'The llama-target user already exists; inspect before installing.'
getent group llama-target >/dev/null && die 'The llama-target group already exists; inspect before installing.'
getent group 993 >/dev/null && die 'GID 993 is already in use. Resolve the dedicated target group and device mapping before installing.'
if command -v ss >/dev/null; then
    [[ -z $(ss -H -ltn '( sport = :8081 or sport = :8082 or sport = :11434 )') ]] || die 'Port 8081, 8082 or 11434 is already in use. Do not install over a live Ollama target.'
fi

trap '[[ $BASHPID == "$$" ]] || exit 1; printf "Installation stopped at line %s. Services were not started. Inspect partial files before retrying; no existing installation is overwritten.\n" "$LINENO" >&2' ERR
export DEBIAN_FRONTEND=noninteractive
if [[ $BACKEND == cuda ]]; then
    command -v nvidia-smi >/dev/null || die 'CUDA requested but nvidia-smi is missing; prepare matched userspace driver libraries first.'
    nvidia-smi -L || die 'GPU access is not working inside this CT.'
    ensure_cuda_compiler
    printf 'Using CUDA compiler: %s\n' "$CUDA_COMPILER"
    "$CUDA_COMPILER" --version || die "CUDA compiler could not run: $CUDA_COMPILER"
    CUDA_ARCH_BUILD=$(resolve_cuda_architectures "$CUDA_ARCHITECTURES") || die 'Cannot choose the CUDA architectures; see the message above.'
    printf 'CUDA architectures: %s\n' "$CUDA_ARCH_BUILD"
fi

apt-get -o Acquire::Retries=3 update
apt-get install --no-install-recommends -y ca-certificates curl git build-essential cmake ninja-build pkg-config python3 python3-venv libcurl4-openssl-dev libssl-dev
[[ $BACKEND != vulkan ]] || install_vulkan_packages
groupadd --system --gid 993 llama-target
useradd --system --gid llama-target --home-dir /var/lib/llama-target --no-create-home --shell /usr/sbin/nologin llama-target
if [[ $BACKEND == cuda ]]; then
    runuser -u llama-target -- nvidia-smi -L || die 'The llama-target account cannot access the GPU; check CT device gid=993 and mode=0660.'
elif [[ $BACKEND == vulkan ]]; then
    vulkan_gpu_check llama-target
fi
install -d -o root -g root -m 0755 /opt/llama-target /opt/llama-target/bin /opt/llama-target/src
install -d -o root -g llama-target -m 0750 /etc/llama-target
if [[ ! -d /var/lib/llama-target ]]; then
    install -d -o llama-target -g llama-target -m 0750 /var/lib/llama-target
fi
runuser -u llama-target -- test -w /var/lib/llama-target || die 'llama-target needs write access to its state directory /var/lib/llama-target.'
# Preserve existing shared/bind-mounted stores and their file ownership.
if [[ ! -d $MODEL_DIR ]]; then
    install -d -o llama-target -g llama-target -m 0750 "$MODEL_DIR"
fi
runuser -u llama-target -- test -x "$MODEL_DIR" || die "llama-target cannot traverse $MODEL_DIR; grant access to this model store."
if [[ -f $MODEL_PATH ]]; then
    runuser -u llama-target -- test -r "$MODEL_PATH" || die "llama-target cannot read $MODEL_PATH; grant read access to the GGUF."
fi
download_requested_gguf
prepare_draft_model
LLAMA_SPEC_ARGS=$(llama_spec_args) || die 'The speculative decoding settings cannot be applied; see above.'
printf 'Speculative decoding: %s\n' "${LLAMA_SPEC_ARGS:-none}"

printf 'Building llama.cpp from pinned ref: %s (CPU build: %s)\n' "$LLAMA_CPP_REF" "$CPU_BUILD"
resolved_commit=$(fetch_llama_source "$TARGET_ROOT/src/llama.cpp")
build_llama_server "$TARGET_ROOT/src/llama.cpp" "$TARGET_ROOT/bin/llama-server"
install_bridge "$source_dir"
install_dashboard "$source_dir"
write_build_info "$resolved_commit"
install -o root -g root -m 0644 "$source_dir/speculative.sh" "$TARGET_ROOT/bin/speculative.sh"
install -o root -g root -m 0755 "$source_dir/llama-server-launch.sh" "$TARGET_ROOT/bin/llama-server-launch.sh"

umask 027
cat > /etc/llama-target/llama-server.env <<SERVERENV
MODEL_PATH=$MODEL_PATH
MODEL_ALIAS=$MODEL_ALIAS
CONTEXT_SIZE=$CONTEXT_SIZE
PARALLEL_SLOTS=$PARALLEL_SLOTS
THREADS=$THREADS
GPU_LAYERS=$GPU_LAYERS
LLAMA_EXTRA_ARGS=$LLAMA_EXTRA_ARGS
LLAMA_MTP=$LLAMA_MTP
LLAMA_DRAFTER=$LLAMA_DRAFTER
LLAMA_DRAFT_MODEL=$LLAMA_DRAFT_MODEL
LLAMA_SPEC_ARGS=$LLAMA_SPEC_ARGS
SERVERENV
cat > /etc/llama-target/bridge.env <<BRIDGEENV
LLAMA_BASE_URL=http://127.0.0.1:8081
MODEL_ALIAS=$MODEL_ALIAS
MODEL_PATH=$MODEL_PATH
MODEL_PARAMETER_SIZE=$MODEL_PARAMETER_SIZE
MODEL_FAMILY=$MODEL_FAMILY
MODEL_QUANTIZATION=$MODEL_QUANTIZATION
MODEL_CAPABILITIES=$MODEL_CAPABILITIES
CONTEXT_SIZE=$CONTEXT_SIZE
PARALLEL_SLOTS=$PARALLEL_SLOTS
REQUEST_TIMEOUT_SECONDS=600
BRIDGEENV
chown root:llama-target /etc/llama-target/*.env
chmod 0640 /etc/llama-target/*.env
install -o root -g root -m 0644 "$source_dir/llama-server.service" "$source_dir/llama-ollama-bridge.service" \
    "$source_dir/llama-dashboard.service" /etc/systemd/system/
systemctl daemon-reload
systemctl enable llama-server.service llama-ollama-bridge.service llama-dashboard.service

printf '\nInstalled target build %s (%s). Services are enabled and currently stopped.\n' "$resolved_commit" "$BACKEND"
if [[ -n $MODEL_DOWNLOAD_URL ]]; then
    printf 'GGUF is available at %s, readable by llama-target.\n' "$MODEL_PATH"
else
    printf 'Stage the local GGUF at %s, readable by llama-target.\n' "$MODEL_PATH"
fi
printf 'Review /etc/llama-target/*.env and restrict TCP 11434 (API) and 8082 (dashboard) to trusted clients.\n'
printf 'Then run: systemctl start llama-server llama-ollama-bridge llama-dashboard\n'
printf 'Check readiness: curl --fail http://127.0.0.1:11434/healthz\n'
printf 'Monitor dashboard: http://<this CT>:8082/\n'
