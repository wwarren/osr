#!/usr/bin/env bash
# Runs inside the dedicated TrashCanAI LXC once its GPUs are passed through, or
# in a CPU-only CT.
#
#   bash install-target.sh             install or update TrashCanAI and start it
#   bash install-target.sh --upgrade   move to TRASHCANAI_COMMIT or TRASHCANAI_REF
#                                      (default tested commit in
#                                      upstream-commit.txt) and to the llama.cpp
#                                      of llama-commit.txt; roll back to the
#                                      previous commit and engine on failure
#   bash install-target.sh --dry-run   print the plan; change nothing
#
# TrashCanAI (https://github.com/devwithzachary/TrashCanAI, GPL-3.0) turns a
# 2013 Mac Pro (MacPro6,1: Ivy Bridge Xeon, two FirePro D300/D500/D700) into a
# llama.cpp server with presets tuned for it. This target takes the presets
# (scripts/trashcan-models.ini) from the pinned checkout, builds a pinned
# llama.cpp (Vulkan, for this CPU's instruction set) and serves them through
# llama-server's model router. None of upstream's scripts is run: they set up a
# whole Ubuntu host, and the host's part (kernel driver, fans, governor) stays
# with the Proxmox host (see README.md).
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

TRASHCANAI_URL=https://github.com/devwithzachary/TrashCanAI.git
LLAMA_URL=https://github.com/ggml-org/llama.cpp.git
# Paths are overridable for tests only; the unit file uses the defaults.
TRASHCANAI_DIR=${TRASHCANAI_DIR:-/opt/trashcanai}
TRASHCANAI_DATA_DIR=${TRASHCANAI_DATA_DIR:-/var/lib/trashcanai}
TRASHCANAI_ETC_DIR=${TRASHCANAI_ETC_DIR:-/etc/trashcanai-target}
# The served presets and the server's copy of the API key: root may change
# them, the trashcanai group may only read them. Kept apart from the root-only
# records above.
TRASHCANAI_CONFIG_DIR=${TRASHCANAI_CONFIG_DIR:-/etc/trashcanai}
# Root-only scratch for the pre-upgrade runtime snapshot (removed after use).
TRASHCANAI_STATE_DIR=${TRASHCANAI_STATE_DIR:-/var/lib/trashcanai-target}
UNIT_DIR=${UNIT_DIR:-/etc/systemd/system}
SERVICE_USER=${SERVICE_USER:-trashcanai}
# GPU device nodes whose group the service user joins (glob-expanded).
GPU_NODES=${GPU_NODES:-}
MEMINFO=${MEMINFO:-/proc/meminfo}
CPUINFO=${CPUINFO:-/proc/cpuinfo}
OS_RELEASE=${OS_RELEASE:-/etc/os-release}
DRM_SYSFS=${DRM_SYSFS:-/sys/class/drm}

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
note() { printf '%s\n' "$*" >&2; }
run() {
    printf '+'; printf ' %q' "$@"; printf '\n'
    if (( ! dry_run )); then "$@"; fi
}
usage() {
    cat <<'USAGE'
Usage: bash install-target.sh [--dry-run] [--upgrade]
Installs https://github.com/devwithzachary/TrashCanAI.git as the "trashcanai"
service account: builds the pinned llama.cpp (llama-commit.txt) with the Vulkan
backend (or CPU only) for the instruction set of this CPU, downloads the pinned
GGUF files of TRASHCANAI_MODELS (see trashcanai-weights.txt), writes the selected
presets of upstream's scripts/trashcan-models.ini with this CT's paths, threads
and GPUs, starts the hardened trashcanai systemd service and has every selected
preset answer once. Re-running fetches TRASHCANAI_COMMIT or TRASHCANAI_REF and
builds a changed engine before stopping anything: when the commit, engine,
settings, weights and unit are unchanged and the server is healthy it does
nothing; otherwise it restarts with the new ones, rolling back to the previous
commit and engine on failure.

Reruns, with or without --upgrade, keep the settings of the existing installation
(installed-env, or installed-settings if that is missing); explicit, non-empty
environment values override them. A fresh install uses the defaults below.

Environment: by default, use the tested commit in upstream-commit.txt.
TRASHCANAI_REF=<branch or tag, e.g. main> or TRASHCANAI_COMMIT=<full SHA-1 pin>
overrides that default (TRASHCANAI_COMMIT wins if both are set).
TRASHCANAI_LLAMA_COMMIT=<full SHA-1 of llama.cpp> (default llama-commit.txt),
TRASHCANAI_BACKEND=auto (vulkan when a GPU render node is passed in, else cpu),
TRASHCANAI_MODELS=auto (one preset that fits the cards or the RAM) or a
comma-separated list of presets, the first loaded at start:
  trash-qwen35-9b, trash-qwen35-code, trash-qwen35-fast, trash-maple,
  trash-gemma4-e2b, trash-gemma4-e4b, trash-moe-qwen, trash-moe-gemma,
  trash-fast, trash-social, trash-code, trash-deep, trash-heavy, trash-vision.
One model is in memory at a time: a request for another preset waits until the
running ones finish and the other model is loaded.
TRASHCANAI_PORT=8080, TRASHCANAI_CONTEXT=auto (each preset's own, 2048 to 8192
tokens; a number applies to every preset but trash-vision),
TRASHCANAI_THREADS=auto (the CT's cores, at most the CPU's physical ones),
TRASHCANAI_VERIFY=true (one short answer from every selected preset),
TRASHCANAI_BUILD_JOBS=auto, TRASHCANAI_READY_TIMEOUT=1800 (seconds).
USAGE
}

# Install helpers (sourced by test-install.sh) ---------------------------------

PRESET_FILE=scripts/trashcan-models.ini
PRESET_IDS=(trash-qwen35-9b trash-qwen35-code trash-qwen35-fast trash-maple trash-gemma4-e2b trash-gemma4-e4b
    trash-moe-qwen trash-moe-gemma trash-fast trash-social trash-code trash-deep trash-heavy trash-vision)
# The preset options served_presets passes on. Anything else in a newer
# upstream file (an address, a key, a path) is refused, not served unseen.
PRESET_KEYS=(model mmproj threads ctx-size parallel jinja no-jinja chat-template n-gpu-layers split-mode
    tensor-split flash-attn reasoning-budget n-cpu-moe batch-size ubatch-size cache-type-k cache-type-v)

# preset_values FILE PRESET KEY: the value of KEY in that section.
preset_values() {
    awk -v preset="$2" -v key="$3" '
        { sub(/\r$/, ""); gsub(/^[ \t]+|[ \t]+$/, "") }
        /^\[.*\]$/ { name = substr($0, 2, length($0) - 2); next }
        /^[;#]/ || name != preset { next }
        { k = $0; sub(/[ \t]*=.*/, "", k); v = $0; sub(/^[^=]*=[ \t]*/, "", v); if (k == key) print v }' "$1"
}

# validate_checkout DIR: refuse a checkout this installer does not know how to
# serve, before anything is stopped: the preset file, its version, only known
# options with plain values, and every selected preset with the model files
# trashcanai-weights.txt pins.
validate_checkout() {
    local file=$1/$PRESET_FILE bad preset wanted have
    [[ -f $file ]] || { note "This TrashCanAI checkout lacks $PRESET_FILE. Pin a compatible TRASHCANAI_COMMIT."; return 1; }
    bad=$(awk -v keys=" ${PRESET_KEYS[*]} " '
        { sub(/\r$/, ""); gsub(/^[ \t]+|[ \t]+$/, "") }
        /^[;#]/ || $0 == "" { next }
        /^\[.*\]$/ { sections = 1; if ($0 !~ /^\[(\*|[a-z0-9][a-z0-9._-]*)\]$/) print "section " $0; next }
        { k = $0; sub(/[ \t]*=.*/, "", k); v = $0; sub(/^[^=]*=[ \t]*/, "", v) }
        !sections { if (k != "version" || v != "1") print "header " $0; else version = 1; next }
        index($0, "=") == 0 || index(keys, " " k " ") == 0 || v !~ /^[A-Za-z0-9._,\/-]+$/ { print "option " k }
        END { if (!version) print "version = 1 missing" }' "$file" | paste -sd';' -) || return 1
    [[ -z $bad ]] || { note "This TrashCanAI checkout's $PRESET_FILE has what this target does not handle: $bad. Pin a compatible TRASHCANAI_COMMIT."; return 1; }
    for preset in ${TRASHCANAI_MODELS//,/ }; do
        have=$( { preset_values "$file" "$preset" model; preset_values "$file" "$preset" mmproj; } | sed 's|.*/||' | sort)
        wanted=$(awk -v p="$preset" '$1 == p { print $2 }' "$source_dir/trashcanai-weights.txt" | sort)
        [[ -n $have && $have == "$wanted" ]] || {
            note "Preset $preset of this TrashCanAI checkout uses ${have:-no model file}, not the reviewed ${wanted:-(none)}. Pin a compatible TRASHCANAI_COMMIT or update trashcanai-weights.txt."
            return 1
        }
    done
}

# weight_rows FILE PRESET...: the rows of those presets, checked, as
# "preset file size hash url" lines.
weight_rows() {
    local file=$1 preset name size hash url extra
    local -A found=()
    shift
    while read -r preset name size hash url extra; do
        [[ -n $preset && $preset != \#* ]] || continue
        if [[ ! $preset =~ ^[a-z0-9][a-z0-9-]*$ || ! $name =~ ^[A-Za-z0-9][A-Za-z0-9._-]*\.gguf$ ||
              ! $size =~ ^[1-9][0-9]{0,14}$ || ! $hash =~ ^sha256:[0-9a-f]{64}$ || -n $extra ||
              ! $url =~ ^https://huggingface\.co/[^[:space:]\'\"\`\$\\]+/resolve/[0-9a-f]{40}/[^[:space:]\'\"\`\$\\]+$ ||
              ${url##*/} != "$name" ]]; then
            printf 'Error: malformed row in %s: %s %s\n' "$file" "$preset" "$name" >&2
            return 1
        fi
        [[ " $* " == *" $preset "* ]] || continue
        printf '%s %s %s %s %s\n' "$preset" "$name" "$size" "$hash" "$url"
        found[$preset]=1
    done < "$file"
    (( ${#found[@]} == $# )) || { printf 'Error: %s does not list every preset of: %s\n' "$file" "$*" >&2; return 1; }
}

# auto_models BACKEND MIB GPUS: the preset for the cards' memory together
# (vulkan) or the CT's RAM (cpu). One preset, so no request waits for a swap.
# Two D500 (2 x 3 GB) hold the 9B with upstream's 4096-token context; one
# 6 GB card has less room to spare, so it gets the 4B, as two D300 (2 x 2 GB) do.
auto_models() {
    local backend=$1 mib=$2 gpus=${3:-0}
    if [[ $backend == vulkan ]]; then
        if (( mib >= 8000 || ( gpus >= 2 && mib >= 6000 ) )); then echo trash-qwen35-9b
        elif (( mib >= 3900 )); then echo trash-qwen35-code
        else echo trash-qwen35-fast; fi
    elif (( mib >= 30000 )); then echo trash-moe-qwen
    elif (( mib >= 9000 )); then echo trash-qwen35-code
    else echo trash-qwen35-fast; fi
}

# auto_threads: the CT's cores, at most the physical cores /proc/cpuinfo names
# (two threads of one core slow llama.cpp down; upstream runs 12 on 12 cores).
auto_threads() {
    local cores physical
    cores=$(nproc)
    physical=$(awk -F: '/^physical id/ { s[$2] = 1 } /^cpu cores/ { c = $2 + 0 }
        END { n = 0; for (i in s) n++; print (n ? n : 1) * c }' "$CPUINFO" 2>/dev/null || echo 0)
    if (( physical > 0 && physical < cores )); then cores=$physical; fi
    printf '%s\n' "$cores"
}

# cpu_cmake_args: the CMake options for exactly the instruction sets this CPU
# lists, one per line. llama.cpp's own detection (GGML_NATIVE) is off: it has
# built code that an AVX-only Ivy Bridge Xeon cannot run, and the flags are
# part of the engine's identity (a CT moved to another host is rebuilt).
cpu_cmake_args() {
    local line pair
    # The first core's line. sed stops there itself: piped into head, it would
    # report a broken pipe on a CPU with many cores.
    line=$(sed -n '/^flags[[:space:]]*:/{s/^flags[[:space:]]*:[[:space:]]*//p;q;}' "$CPUINFO")
    [[ -n $line ]] || { note "Cannot read the CPU's instruction sets from $CPUINFO."; return 1; }
    printf '%s\n' -DGGML_NATIVE=OFF
    for pair in sse4_2:SSE42 avx:AVX f16c:F16C avx2:AVX2 bmi2:BMI2 fma:FMA; do
        if [[ " $line " == *" ${pair%:*} "* ]]; then printf -- '-DGGML_%s=ON\n' "${pair#*:}"
        else printf -- '-DGGML_%s=OFF\n' "${pair#*:}"; fi
    done
    printf '%s\n' -DGGML_AVX_VNNI=OFF -DGGML_AVX512=OFF
}
# engine_id: the llama.cpp commit, backend and CPU options of the engine this
# install needs; the built one records it in .osr/engine.
engine_id() {
    local args
    args=$(cpu_cmake_args) || return 1
    printf '%s %s %s\n' "$TRASHCANAI_LLAMA_COMMIT" "$TRASHCANAI_BACKEND" "$(tr '\n' ' ' <<< "$args" | sed 's/ $//')"
}

# The settings that decide how TrashCanAI is installed and served.
# save_settings records them after every successful install or upgrade, so a
# failed upgrade can roll back to what last worked.
SETTING_KEYS=(TRASHCANAI_BACKEND TRASHCANAI_MODELS TRASHCANAI_PORT TRASHCANAI_CONTEXT TRASHCANAI_THREADS)

# valid_models LIST: auto, or known presets separated by commas, none twice.
valid_models() {
    local preset seen=' '
    [[ $1 == auto ]] && return 0
    [[ $1 =~ ^[a-z0-9-]+(,[a-z0-9-]+)*$ ]] || return 1
    for preset in ${1//,/ }; do
        [[ " ${PRESET_IDS[*]} " == *" $preset "* && $seen != *" $preset "* ]] || return 1
        seen+="$preset "
    done
}
# validate_settings: die unless every setting has a value this script accepts.
validate_settings() {
    [[ $TRASHCANAI_BACKEND =~ ^(vulkan|cpu)$ ]] || die 'TRASHCANAI_BACKEND must be vulkan or cpu.'
    valid_models "$TRASHCANAI_MODELS" ||
        die "TRASHCANAI_MODELS must be auto or a comma-separated list, without repeats, of: ${PRESET_IDS[*]}."
    [[ $TRASHCANAI_PORT =~ ^[1-9][0-9]{0,4}$ ]] && (( TRASHCANAI_PORT <= 65535 )) || die 'Invalid TRASHCANAI_PORT.'
    [[ $TRASHCANAI_CONTEXT == auto || ( $TRASHCANAI_CONTEXT =~ ^[1-9][0-9]{3,5}$ && $TRASHCANAI_CONTEXT -ge 1024 &&
       $TRASHCANAI_CONTEXT -le 262144 ) ]] || die 'TRASHCANAI_CONTEXT must be auto or 1024..262144 tokens.'
    [[ $TRASHCANAI_THREADS == auto || ( $TRASHCANAI_THREADS =~ ^[1-9][0-9]{0,2}$ && $TRASHCANAI_THREADS -le 512 ) ]] ||
        die 'TRASHCANAI_THREADS must be auto or 1..512.'
}

# settings_env: the settings as KEY=value lines (no secrets).
settings_env() {
    local key
    for key in "${SETTING_KEYS[@]}"; do printf '%s=%s\n' "$key" "${!key}" || return 1; done
}

# load_settings FILE: set the recorded settings from FILE. The file is parsed,
# never sourced: only the known keys are read, and nothing is changed unless
# every key is present and valid.
load_settings() {
    local file=$1 line key
    local -A found=()
    [[ -r $file ]] || return 1
    while IFS= read -r line; do
        [[ $line =~ ^(TRASHCANAI_[A-Z_]+)=(.*)$ ]] || continue
        [[ " ${SETTING_KEYS[*]} " == *" ${BASH_REMATCH[1]} "* ]] || continue
        found[${BASH_REMATCH[1]}]=${BASH_REMATCH[2]}
    done < "$file"
    for key in "${SETTING_KEYS[@]}"; do [[ -v found[$key] ]] || return 1; done
    # Validate in a subshell first: validate_settings dies on a bad value.
    (
        for key in "${SETTING_KEYS[@]}"; do printf -v "$key" '%s' "${found[$key]}"; done
        validate_settings
    ) >/dev/null 2>&1 || return 1
    for key in "${SETTING_KEYS[@]}"; do printf -v "$key" '%s' "${found[$key]}"; done
}

# fingerprint_env FILE: an installed-settings fingerprint as the KEY=value
# lines load_settings reads.
fingerprint_env() {
    sed -n -e 's/^backend=/TRASHCANAI_BACKEND=/p' \
        -e 's/^models=/TRASHCANAI_MODELS=/p' \
        -e 's/^port=/TRASHCANAI_PORT=/p' \
        -e 's/^context=/TRASHCANAI_CONTEXT=/p' \
        -e 's/^threads=/TRASHCANAI_THREADS=/p' "$1"
}

# saved_settings: an existing installation keeps its settings on every rerun,
# with or without --upgrade. Explicit, non-empty environment values win. Only
# a fresh install with no checkout, unit or settings record uses the defaults.
saved_settings() {
    local key
    local -A overrides=()
    for key in "${SETTING_KEYS[@]}"; do
        if [[ -n ${!key-} ]]; then overrides[$key]=${!key}; fi
    done
    if [[ -e $TRASHCANAI_ETC_DIR/installed-env ]]; then
        load_settings "$TRASHCANAI_ETC_DIR/installed-env" ||
            die "Invalid or incomplete $TRASHCANAI_ETC_DIR/installed-env. Fix it, or remove it to fall back to installed-settings; explicit settings in the environment still win."
    elif [[ -e $TRASHCANAI_ETC_DIR/installed-settings || -L $TRASHCANAI_ETC_DIR/installed-settings ||
            -e $TRASHCANAI_ETC_DIR/pending-env || -L $TRASHCANAI_ETC_DIR/pending-env ||
            -e $TRASHCANAI_DIR/.git || -L $TRASHCANAI_DIR/.git ||
            -e $UNIT_DIR/trashcanai.service || -L $UNIT_DIR/trashcanai.service ]]; then
        # A checkout or unit still identifies an existing installation when
        # its records have been lost. Never apply fresh defaults to it.
        if [[ -f $TRASHCANAI_ETC_DIR/installed-settings && -r $TRASHCANAI_ETC_DIR/installed-settings ]] &&
                load_settings <(fingerprint_env "$TRASHCANAI_ETC_DIR/installed-settings"); then
            note "Using the settings recorded in $TRASHCANAI_ETC_DIR/installed-settings (installed-env is missing)."
        elif [[ ! -e $TRASHCANAI_ETC_DIR/installed-settings && ! -L $TRASHCANAI_ETC_DIR/installed-settings &&
                -f $TRASHCANAI_ETC_DIR/pending-env && -r $TRASHCANAI_ETC_DIR/pending-env ]] &&
                load_settings "$TRASHCANAI_ETC_DIR/pending-env"; then
            # A first install that stopped part-way resumes with the settings it
            # was started with, never with the defaults.
            note "Resuming an interrupted install with the settings it was started with ($TRASHCANAI_ETC_DIR/pending-env)."
        else
            local missing
            if [[ -e $TRASHCANAI_ETC_DIR/installed-settings || -L $TRASHCANAI_ETC_DIR/installed-settings ]]; then
                missing="Cannot read this installation's settings from $TRASHCANAI_ETC_DIR/installed-settings"
            else
                missing="Found an existing TrashCanAI installation (checkout, unit or pending-env) but no readable settings record (installed-env, installed-settings or pending-env in $TRASHCANAI_ETC_DIR)"
            fi
            for key in "${SETTING_KEYS[@]}"; do
                [[ -v overrides[$key] ]] ||
                    die "$missing; set ${SETTING_KEYS[*]} explicitly, or restore a record."
            done
        fi
    fi
    # A changed backend is sized for the machine again unless supplied.
    if [[ -v overrides[TRASHCANAI_BACKEND] && ${overrides[TRASHCANAI_BACKEND]} != "${TRASHCANAI_BACKEND:-}" ]]; then
        [[ -v overrides[TRASHCANAI_MODELS] ]] || TRASHCANAI_MODELS=auto
        [[ -v overrides[TRASHCANAI_THREADS] ]] || TRASHCANAI_THREADS=auto
    fi
    for key in "${!overrides[@]}"; do printf -v "$key" '%s' "${overrides[$key]}"; done
}

# server_env: the unit's EnvironmentFile. No secrets.
server_env() {
    printf '# Written by install-target.sh; do not edit.\n'
    printf 'TRASHCANAI_PORT=%s\nLLAMA_CACHE=%s/cache\nMESA_SHADER_CACHE_DIR=%s/cache/mesa\n' \
        "$TRASHCANAI_PORT" "$TRASHCANAI_DATA_DIR" "$TRASHCANAI_DATA_DIR"
}

# served_presets: upstream's preset file cut down to TRASHCANAI_MODELS, with this
# CT's model paths and threads, the context asked for, and only as much
# multi-GPU split as there are cards. The first preset is loaded at start.
served_presets() {
    printf '; Written by install-target.sh from %s; do not edit.\n' "$PRESET_FILE"
    awk -v want=" ${TRASHCANAI_MODELS//,/ } " -v first="${TRASHCANAI_MODELS%%,*}" -v models="$TRASHCANAI_DATA_DIR/models" \
        -v threads="$TRASHCANAI_THREADS" -v ctx="$TRASHCANAI_CONTEXT" -v backend="$TRASHCANAI_BACKEND" -v gpus="$gpu_count" '
        { sub(/\r$/, ""); gsub(/^[ \t]+|[ \t]+$/, "") }
        /^[;#]/ || $0 == "" { next }
        /^\[.*\]$/ {
            sections = 1
            name = substr($0, 2, length($0) - 2)
            keep = name == "*" || index(want, " " name " ")
            if (keep) printf "\n[%s]\n", name
            if (name == first) print "load-on-startup = true"
            next
        }
        !sections { print; next }
        !keep { next }
        { key = $0; sub(/[ \t]*=.*/, "", key); value = $0; sub(/^[^=]*=[ \t]*/, "", value) }
        key == "model" || key == "mmproj" { sub(/^.*\//, "", value); value = models "/" value }
        key == "threads" { value = threads }
        # moondream2 was trained on 2048 tokens: its own context stays.
        key == "ctx-size" && ctx != "auto" && name != "trash-vision" { value = ctx }
        backend == "cpu" && (key == "split-mode" || key == "tensor-split") { next }
        backend == "cpu" && key == "n-gpu-layers" { value = 0 }
        gpus < 2 && key == "tensor-split" { next }
        gpus < 2 && key == "split-mode" { value = "none" }
        { print key " = " value }' "$TRASHCANAI_DIR/$PRESET_FILE"
}
presets_file() { printf '%s/models.ini\n' "$TRASHCANAI_CONFIG_DIR"; }
key_file() { printf '%s/api-key\n' "$TRASHCANAI_CONFIG_DIR"; }

# settings_fingerprint: what the running service was set up with. A rerun that
# finds the same commit, this fingerprint and the same unit does nothing.
settings_fingerprint() {
    local env_hash presets_hash weights_hash engine
    env_hash=$(server_env | sha256sum | cut -d' ' -f1) || return 1
    presets_hash=$(served_presets | sha256sum | cut -d' ' -f1) || return 1
    weights_hash=$(sha256sum "$source_dir/trashcanai-weights.txt" | cut -d' ' -f1) || return 1
    engine=$(engine_id) || return 1
    printf 'backend=%s\nmodels=%s\nport=%s\ncontext=%s\nthreads=%s\nverify=%s\nengine=%s\nweights_sha256=%s\nenv_sha256=%s\npresets_sha256=%s\n' \
        "$TRASHCANAI_BACKEND" "$TRASHCANAI_MODELS" "$TRASHCANAI_PORT" "$TRASHCANAI_CONTEXT" "$TRASHCANAI_THREADS" \
        "$TRASHCANAI_VERIFY" "$engine" "$weights_hash" "$env_hash" "$presets_hash"
}

# End install helpers. ----------------------------------------------------------

# as_service CMD...: run CMD as the service account. The installer lock's
# descriptor is closed for it, so nothing it leaves running in the background
# (git's detached housekeeping) holds the lock after the installer has exited.
as_service() {
    if [[ -n ${install_lock_fd:-} ]]; then
        runuser -u "$SERVICE_USER" -- env HOME="$TRASHCANAI_DATA_DIR" "$@" {install_lock_fd}>&-
    else
        runuser -u "$SERVICE_USER" -- env HOME="$TRASHCANAI_DATA_DIR" "$@"
    fi
}
git_root() { git -c safe.directory="$TRASHCANAI_DIR" -C "$TRASHCANAI_DIR" "$@"; }
verify_source_origin() {
    local origin
    origin=$(git_root remote get-url origin)
    [[ $origin == "$TRASHCANAI_URL" ]] || die "Existing $TRASHCANAI_DIR origin is not official: $origin"
}

fetch_spec() {
    if [[ -n $TRASHCANAI_COMMIT ]]; then printf '%s\n' "$TRASHCANAI_COMMIT"; else printf '%s\n' "$TRASHCANAI_REF"; fi
}

# Fetch the target into FETCH_HEAD without touching the checkout, and print
# the fetched commit. A fetch by commit works for any commit, not only a
# branch tip.
fetch_target() {
    local fetched
    if [[ ! -d $TRASHCANAI_DIR/.git ]]; then
        as_service git init -q "$TRASHCANAI_DIR"
        as_service git -C "$TRASHCANAI_DIR" remote add origin "$TRASHCANAI_URL"
    fi
    as_service git -c gc.autoDetach=false -c maintenance.autoDetach=false -C "$TRASHCANAI_DIR" fetch -q --depth 1 origin "$(fetch_spec)" >&2 || return 1
    fetched=$(git_root rev-parse 'FETCH_HEAD^{commit}') || return 1
    if [[ -n $TRASHCANAI_COMMIT && ${fetched,,} != "${TRASHCANAI_COMMIT,,}" ]]; then
        note "Fetched $fetched; expected $TRASHCANAI_COMMIT."
        return 1
    fi
    printf '%s\n' "$fetched"
}

# Check out a commit that is already in the local repository (no network). The
# engine in .osr is not part of the repository and stays.
checkout_local() {
    as_service git -C "$TRASHCANAI_DIR" checkout -q --detach "$1"
    printf 'TrashCanAI source commit: %s\n' "$(git_root rev-parse HEAD)"
}

# --- engine -------------------------------------------------------------------
staged_engine() { printf '%s/engine/llama-server\n' "$TRASHCANAI_DATA_DIR"; }
installed_engine_id() { cat -- "$TRASHCANAI_DIR/.osr/engine" 2>/dev/null || true; }

# build_engine: llama-server of TRASHCANAI_LLAMA_COMMIT for this backend and CPU,
# built as the service account into the data directory while a running service
# keeps serving. install_engine puts it in place. An engine that is installed
# or already staged is not built again.
build_engine() {
    local id src=$TRASHCANAI_DATA_DIR/build/llama.cpp stage jobs mem commit dependencies
    local -a args=() cpu_args=()
    id=$(engine_id) || return 1
    if [[ $(installed_engine_id) == "$id" && -x $TRASHCANAI_DIR/.osr/llama-server ]]; then
        printf 'Have the llama.cpp engine (%s).\n' "$id"
        return 0
    fi
    stage=$(staged_engine)
    if [[ $(cat -- "${stage%/*}/id" 2>/dev/null || true) == "$id" && -x $stage ]]; then
        printf 'Have the llama.cpp engine, built earlier (%s).\n' "$id"
        return 0
    fi
    printf 'Building llama.cpp %s (%s); this takes 10 to 40 minutes on a 2013 Mac Pro.\n' "$TRASHCANAI_LLAMA_COMMIT" "$TRASHCANAI_BACKEND"
    as_service rm -rf -- "$TRASHCANAI_DATA_DIR/build" "${stage%/*}" || return 1
    as_service mkdir -p -- "$src" "${stage%/*}" || return 1
    as_service git init -q "$src" || return 1
    as_service git -C "$src" remote add origin "$LLAMA_URL" || return 1
    as_service git -c gc.autoDetach=false -c maintenance.autoDetach=false -C "$src" fetch -q --depth 1 origin "$TRASHCANAI_LLAMA_COMMIT" >&2 || return 1
    commit=$(as_service git -C "$src" rev-parse 'FETCH_HEAD^{commit}') || return 1
    [[ ${commit,,} == "${TRASHCANAI_LLAMA_COMMIT,,}" ]] ||
        { note "Fetched llama.cpp $commit; expected $TRASHCANAI_LLAMA_COMMIT."; return 1; }
    as_service git -C "$src" checkout -q --detach "$commit" || return 1
    mapfile -t cpu_args < <(cpu_cmake_args)
    args=(-S "$src" -B "$src/build" -G Ninja -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF
        -DLLAMA_BUILD_SERVER=ON -DLLAMA_BUILD_TESTS=OFF -DLLAMA_BUILD_EXAMPLES=OFF -DLLAMA_BUILD_APP=OFF
        -DLLAMA_OPENSSL=ON -DLLAMA_BUILD_UI=OFF -DLLAMA_USE_PREBUILT_UI=OFF -DLLAMA_BUILD_IS_DEV=OFF
        "${cpu_args[@]}")
    if [[ $TRASHCANAI_BACKEND == vulkan ]]; then args+=(-DGGML_VULKAN=ON); fi
    # About 1.5 GiB of RAM for each compiler that runs at once.
    jobs=$TRASHCANAI_BUILD_JOBS
    if [[ $jobs == auto ]]; then
        jobs=$(nproc)
        mem=$(awk '$1 == "MemTotal:" { print int($2 / 1572864) }' "$MEMINFO")
        if (( mem < jobs )); then jobs=$(( mem > 0 ? mem : 1 )); fi
    fi
    as_service cmake "${args[@]}" || return 1
    as_service cmake --build "$src/build" --target llama-server --parallel "$jobs" || return 1
    as_service install -m 0755 "$src/build/bin/llama-server" "$stage" || return 1
    dependencies=$(as_service ldd "$stage") || return 1
    [[ $dependencies != *'not found'* ]] || { note "The built llama-server lacks a shared library: $dependencies"; return 1; }
    as_service "$stage" --version || { note 'The built llama-server does not run on this CPU.'; return 1; }
    printf '%s\n' "$id" | as_service tee "${stage%/*}/id" >/dev/null || return 1
    as_service rm -rf -- "$TRASHCANAI_DATA_DIR/build"
}
# install_engine: the staged engine into the checkout's .osr, beside its id.
# The service must be stopped.
install_engine() {
    local id stage
    id=$(engine_id) || return 1
    [[ $(installed_engine_id) != "$id" || ! -x $TRASHCANAI_DIR/.osr/llama-server ]] || return 0
    stage=$(staged_engine)
    [[ $(cat -- "${stage%/*}/id" 2>/dev/null || true) == "$id" ]] || { note 'The llama.cpp engine was not built.'; return 1; }
    install -d -o "$SERVICE_USER" -g "$SERVICE_USER" -m 0755 "$TRASHCANAI_DIR/.osr" || return 1
    rm -f -- "$TRASHCANAI_DIR/.osr/engine" || return 1
    install -o "$SERVICE_USER" -g "$SERVICE_USER" -m 0755 "$stage" "$TRASHCANAI_DIR/.osr/llama-server" || return 1
    printf '%s\n' "$id" > "$TRASHCANAI_DIR/.osr/engine"
}
# drop_staged_engine: the staged copy, once the installed one has proved itself.
drop_staged_engine() { as_service rm -rf -- "$TRASHCANAI_DATA_DIR/engine"; }

# --- weights ------------------------------------------------------------------
# hf_head URL: "<status> <X-Linked-Size> <X-Linked-Etag>" of a Hugging Face
# resolve URL, without following its redirect ("-" when absent).
hf_head() {
    curl -sS --max-time 30 --proto '=https' -I -- "$1" 2>/dev/null | tr -d '\r' | awk '
        tolower($1) ~ /^http\// { status = $2 }
        tolower($1) == "x-linked-size:" { size = $2 }
        tolower($1) == "x-linked-etag:" { etag = $2; gsub(/"/, "", etag) }
        END { printf "%s %s %s\n", status ? status : "000", size ? size : "-", etag ? tolower(etag) : "-" }'
}
# The record of weights already verified: "file hash size mtime" lines,
# root-owned, so a rerun need not hash them again.
verified_record() { printf '%s/verified-weights\n' "$TRASHCANAI_ETC_DIR"; }
is_verified() {
    local name=$1 hash=$2 file stat
    file=$TRASHCANAI_DATA_DIR/models/$name
    as_service test -f "$file" || return 1
    stat=$(as_service stat -c '%s %Y' -- "$file") || return 1
    grep -qxF -- "$name $hash $stat" "$(verified_record)" 2>/dev/null
}
record_weight() {
    local record temporary
    record=$(verified_record)
    temporary=$(mktemp "$record.XXXXXX")
    { grep -v -- "^$1 " "$record" 2>/dev/null || true; printf '%s\n' "$*"; } > "$temporary"
    chmod 0644 "$temporary"
    mv -f -- "$temporary" "$record"
}
# hash_matches FILE HASH: sha256:<hex>, hashed as the service account, which
# owns the data directory.
hash_matches() {
    local file=$1 hash=$2 actual
    actual=sha256:$(as_service sha256sum -- "$file" | awk '{ print $1 }')
    [[ $actual == "$hash" ]] || { note "$file has SHA-256 ${actual#*:}, not ${hash#*:}."; return 1; }
}
# download URL FILE SIZE: FILE (as the service account), resuming FILE if it
# is a shorter partial download; FILE ends up exactly SIZE bytes or this fails.
download() {
    local url=$1 file=$2 size=$3 have attempt
    for attempt in 1 2 3 4 5; do
        have=$(as_service stat -c %s -- "$file" 2>/dev/null || echo 0)
        if (( have > size )); then as_service rm -f -- "$file"; have=0; fi
        (( have == size )) && return 0
        printf 'Downloading %s (%s of %s MB)...\n' "${file##*/}" "$(( have / 1048576 ))" "$(( size / 1048576 ))"
        if as_service curl -fSL --progress-bar --proto '=https' --speed-limit 65536 --speed-time 120 \
                -C "$have" -o "$file" -- "$url"; then
            continue
        fi
        if (( attempt < 5 )); then note 'The download was interrupted; resuming.'; sleep 5; fi
    done
    have=$(as_service stat -c %s -- "$file" 2>/dev/null || echo 0)
    (( have == size )) || { note "Downloading ${file##*/} failed ($have of $size bytes). Rerun install-target.sh to resume it."; return 1; }
}
# fetch_file NAME SIZE HASH URL: models/NAME, downloaded unless verified.
fetch_file() {
    local name=$1 size=$2 hash=$3 url=$4 file partial stat
    file=$TRASHCANAI_DATA_DIR/models/$name
    partial=$TRASHCANAI_DATA_DIR/models/.$name.part
    is_verified "$name" "$hash" && { printf 'Have %s (verified).\n' "$name"; return 0; }
    if as_service test -e "$file"; then
        stat=$(as_service stat -c '%s %Y' -- "$file")
        [[ ${stat%% *} == "$size" ]] || die "$file is ${stat%% *} bytes, not $size. Move it aside to download it again."
        printf 'Checking %s...\n' "$name"
        hash_matches "$file" "$hash" || die "$file does not match trashcanai-weights.txt. Move it aside to download it again."
        record_weight "$name" "$hash" "$stat"
        return 0
    fi
    download "$url" "$partial" "$size" || exit 1
    printf 'Checking %s...\n' "$name"
    if ! hash_matches "$partial" "$hash"; then
        as_service rm -f -- "$partial"
        die "Checksum mismatch for $name. The download was removed."
    fi
    as_service mv -f -- "$partial" "$file"
    record_weight "$name" "$hash" "$(as_service stat -c '%s %Y' -- "$file")"
    printf 'Installed %s.\n' "$name"
}

# install_weights: the GGUF files of every selected preset. Files not yet verified are
# checked against Hugging Face (status, size and SHA-256) and the free space
# is compared with what is missing before anything is downloaded; a fully
# verified set needs no network.
install_weights() {
    local rows name size hash url status linked_size etag need=0 have avail
    local -a plan=() models=()
    read -r -a models <<< "${TRASHCANAI_MODELS//,/ }"
    rows=$(weight_rows "$source_dir/trashcanai-weights.txt" "${models[@]}") || return 1
    as_service mkdir -p -- "$TRASHCANAI_DATA_DIR/models"
    while read -r _ name size hash url <&3; do
        plan+=("$name $size $hash $url")
        if is_verified "$name" "$hash" || as_service test -e "$TRASHCANAI_DATA_DIR/models/$name"; then continue; fi
        read -r status linked_size etag < <(hf_head "$url")
        case $status in
            2??|3??) ;;
            *) note "$url did not answer (HTTP $status); check the CT's internet access."; return 1 ;;
        esac
        [[ $linked_size == - || $linked_size == "$size" ]] ||
            { note "$name is now $linked_size bytes upstream, not the reviewed $size. Review it and update trashcanai-weights.txt."; return 1; }
        if [[ $etag != - && $etag != "${hash#sha256:}" ]]; then
            note "Hugging Face reports SHA-256 $etag for $name, not the reviewed ${hash#sha256:}. Review it and update trashcanai-weights.txt."
            return 1
        fi
        have=$(as_service stat -c %s -- "$TRASHCANAI_DATA_DIR/models/.$name.part" 2>/dev/null || echo 0)
        (( have <= size )) || have=0
        need=$(( need + size - have ))
    done 3<<< "$rows"
    if (( need > 0 )); then
        avail=$(df -PB1 -- "$TRASHCANAI_DATA_DIR/models" | awk 'NR == 2 { print $4 }')
        [[ $avail =~ ^[0-9]+$ ]] || { note "Cannot read the free space of $TRASHCANAI_DATA_DIR/models."; return 1; }
        if (( avail < need + 1073741824 )); then
            note "The model files need $(( (need + 1073741823) / 1073741824 )) GiB more, plus 1 GiB of room, but $TRASHCANAI_DATA_DIR has $(( avail / 1073741824 )) GiB free."
            note "Grow the CT's disk (pct resize <CT_ID> rootfs +<N>G on the PVE host) and rerun."
            return 1
        fi
    fi
    local entry ename esize ehash eurl
    for entry in "${plan[@]}"; do
        read -r ename esize ehash eurl <<< "$entry"
        fetch_file "$ename" "$esize" "$ehash" "$eurl"
    done
    printf 'The model files are installed: %s.\n' "${models[*]}"
}

# Serialize real runs before reading saved settings. Keep the descriptor open
# for the entire installer; never unlink the lock file while another run may
# be waiting on its inode. Dry runs do not write or take the lock.
acquire_install_lock() {
    (( dry_run )) && return 0
    [[ $EUID -eq 0 ]] || die 'Run as root inside the TrashCanAI LXC.'
    [[ $TRASHCANAI_ETC_DIR =~ ^/[A-Za-z0-9._/-]+$ && $TRASHCANAI_ETC_DIR != *..* ]] || die 'Invalid TRASHCANAI_ETC_DIR.'
    local previous_umask lock_directory
    lock_directory=$(realpath -m -- "$TRASHCANAI_ETC_DIR") || return 1
    previous_umask=$(umask)
    umask 077
    exec {install_lock_fd}>>"$lock_directory.lock"
    umask "$previous_umask"
    flock -n "$install_lock_fd" || die 'Another TrashCanAI installer is already running (or a process it started still holds the lock).'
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
    install -d -m 0700 "$TRASHCANAI_ETC_DIR"
    # Persist a newly created record directory before relying on its checkpoint.
    sync -- "$TRASHCANAI_ETC_DIR/.." || return 1
    local temporary
    temporary=$(stage_record "$TRASHCANAI_ETC_DIR/pending-env" settings_env) || return 1
    if ! publish_record "$temporary" "$TRASHCANAI_ETC_DIR/pending-env"; then
        rm -f -- "$temporary"
        return 1
    fi
}

save_settings() {
    local fingerprint_temporary env_temporary
    fingerprint_temporary=$(stage_record "$TRASHCANAI_ETC_DIR/installed-settings" settings_fingerprint) || return 1
    if ! env_temporary=$(stage_record "$TRASHCANAI_ETC_DIR/installed-env" settings_env); then
        rm -f -- "$fingerprint_temporary"
        return 1
    fi
    # Prepare both records before publishing either. Each rename publishes a
    # complete record. installed-env (the settings every rerun starts from) goes
    # first and the fingerprint (the "nothing to do" marker) last: interrupted
    # between the two, the next run has the new settings and an old marker, so
    # it re-applies them once instead of reverting to the previous settings.
    if ! publish_record "$env_temporary" "$TRASHCANAI_ETC_DIR/installed-env" ||
        ! publish_record "$fingerprint_temporary" "$TRASHCANAI_ETC_DIR/installed-settings"; then
        rm -f -- "$fingerprint_temporary" "$env_temporary"
        return 1
    fi
    rm -f -- "$TRASHCANAI_ETC_DIR/pending-env" || return 1
    sync -- "$TRASHCANAI_ETC_DIR"
}

ensure_api_key() {
    install -d -m 0700 "$TRASHCANAI_ETC_DIR"
    # A key write killed mid-way leaves its staging file (holding a key) even
    # when a key is in place by now; never keep such copies around.
    rm -f -- "$TRASHCANAI_ETC_DIR/api-key".?????? || return 1
    if [[ ! -s $TRASHCANAI_ETC_DIR/api-key ]]; then
        local temporary
        temporary=$(stage_record "$TRASHCANAI_ETC_DIR/api-key" openssl rand -hex 32) || return 1
        if ! publish_record "$temporary" "$TRASHCANAI_ETC_DIR/api-key"; then
            rm -f -- "$temporary"
            return 1
        fi
    fi
    chmod 0600 "$TRASHCANAI_ETC_DIR/api-key"
    sync -- "$TRASHCANAI_ETC_DIR/api-key" "$TRASHCANAI_ETC_DIR" || return 1
    api_key=$(< "$TRASHCANAI_ETC_DIR/api-key")
}

# The installed presets, key copy, environment and unit are what this run would write?
config_current() {
    [[ -f $(presets_file) && $(served_presets) == "$(< "$(presets_file)")" ]] &&
        [[ -f $(key_file) && $api_key == "$(< "$(key_file)")" ]] &&
        [[ -f $TRASHCANAI_ETC_DIR/trashcanai.env && $(server_env) == "$(< "$TRASHCANAI_ETC_DIR/trashcanai.env")" ]] &&
        [[ $(installed_engine_id) == "$(engine_id)" && -x $TRASHCANAI_DIR/.osr/llama-server ]]
}

# Unchanged since the last successful install or upgrade, and serving?
nothing_to_do() {
    [[ -f $TRASHCANAI_ETC_DIR/installed-settings ]] &&
        [[ $(settings_fingerprint) == "$(< "$TRASHCANAI_ETC_DIR/installed-settings")" ]] &&
        config_current &&
        cmp -s "$source_dir/trashcanai.service" "$UNIT_DIR/trashcanai.service" &&
        systemctl is-active --quiet trashcanai.service &&
        probe_health
}

# write_shared FILE CMD...: CMD's output as FILE, which root may change and the
# trashcanai group may read.
write_shared() {
    local file=$1 temporary
    shift
    temporary=$(stage_record "$file" "$@") || return 1
    chgrp "$SERVICE_USER" "$temporary" && chmod 0640 "$temporary" || { rm -f -- "$temporary"; return 1; }
    publish_record "$temporary" "$file" || { rm -f -- "$temporary"; return 1; }
}
# write_unit: the served presets, the server's copy of the key, the unit's
# environment and the unit.
write_unit() {
    install -d -o root -g "$SERVICE_USER" -m 0750 "$TRASHCANAI_CONFIG_DIR" || return 1
    write_shared "$(presets_file)" served_presets || return 1
    write_shared "$(key_file)" printf '%s\n' "$api_key" || return 1
    server_env > "$TRASHCANAI_ETC_DIR/trashcanai.env" || return 1
    chmod 0644 "$TRASHCANAI_ETC_DIR/trashcanai.env"
    install -m 0644 "$source_dir/trashcanai.service" "$UNIT_DIR/trashcanai.service" || return 1
    systemctl daemon-reload
}

# server_models: /v1/models (with the key) as "id status" lines; "failed"
# for a model whose last load ended in an error.
server_models() {
    curl -fsS --max-time 5 -H @<(printf 'Authorization: Bearer %s\n' "$api_key") \
        "http://127.0.0.1:${TRASHCANAI_PORT}/v1/models" 2>/dev/null |
        python3 -c 'import json,sys
for m in json.load(sys.stdin).get("data") or []:
    s = m.get("status") or {}
    print(m.get("id"), "failed" if s.get("failed") else s.get("value"))' 2>/dev/null
}
# /health answers once the router listens; /v1/models (with the key) must list
# every selected preset.
probe_health() {
    local listed preset
    curl -fsS --max-time 5 "http://127.0.0.1:${TRASHCANAI_PORT}/health" >/dev/null 2>&1 || return 1
    listed=$(server_models) || return 1
    for preset in ${TRASHCANAI_MODELS//,/ }; do
        grep -q "^$preset " <<< "$listed" || return 1
    done
}

# wait_ready: healthy, and the first preset (loaded at start) is in memory.
wait_ready() {
    local deadline=$(( SECONDS + TRASHCANAI_READY_TIMEOUT )) first=${TRASHCANAI_MODELS%%,*} state
    while (( SECONDS < deadline )); do
        if probe_health; then
            state=$(server_models | awk -v p="$first" '$1 == p { print $2 }')
            case $state in
                loaded|sleeping) return 0 ;;
                failed)
                    note "$first could not be loaded (not enough GPU memory or RAM, most often); see journalctl -u trashcanai. Choose a smaller preset in TRASHCANAI_MODELS."
                    return 1 ;;
            esac
        fi
        if systemctl is-failed --quiet trashcanai.service; then
            note "trashcanai.service failed; see journalctl -u trashcanai."
            return 1
        fi
        sleep 5
    done
    note "TrashCanAI has not served $first on port $TRASHCANAI_PORT within ${TRASHCANAI_READY_TIMEOUT}s; see journalctl -u trashcanai."
    return 1
}

# verify_models: a short answer from every selected preset, the first one last
# so that it is the one left in memory.
verify_models() {
    local preset answer
    local -a order=()
    [[ $TRASHCANAI_VERIFY == true ]] || return 0
    [[ $TRASHCANAI_MODELS != *,* ]] || IFS=, read -r -a order <<< "${TRASHCANAI_MODELS#*,}"
    for preset in "${order[@]}" "${TRASHCANAI_MODELS%%,*}"; do
        printf 'Checking %s...\n' "$preset"
        answer=$(curl -fsS --max-time "$TRASHCANAI_READY_TIMEOUT" -H @<(printf 'Authorization: Bearer %s\n' "$api_key") \
            -H 'Content-Type: application/json' \
            -d "{\"model\":\"$preset\",\"max_tokens\":16,\"temperature\":0,\"messages\":[{\"role\":\"user\",\"content\":\"Say hello.\"}]}" \
            "http://127.0.0.1:${TRASHCANAI_PORT}/v1/chat/completions" 2>/dev/null |
            python3 -c 'import json,sys
r = json.load(sys.stdin)
n = int(r["usage"]["completion_tokens"])
assert r["choices"] and n > 0
rate = (r.get("timings") or {}).get("predicted_per_second")
print(f"{n} tokens" + (f", {rate:.1f} tokens/s" if rate else ""))' 2>/dev/null) || {
            note "$preset did not answer (not enough GPU memory or RAM, most often); see journalctl -u trashcanai. Leave it out of TRASHCANAI_MODELS or choose a smaller preset."
            return 1
        }
        printf '%s answers (%s).\n' "$preset" "$answer"
    done
}

ensure_service_user() {
    local node group gid
    getent group "$SERVICE_USER" >/dev/null || groupadd --system "$SERVICE_USER"
    id -u "$SERVICE_USER" >/dev/null 2>&1 ||
        useradd --system --gid "$SERVICE_USER" --home-dir "$TRASHCANAI_DATA_DIR" \
            --no-create-home --shell /usr/sbin/nologin "$SERVICE_USER"
    # GPU access: join the group that owns each passed-through node. A node may
    # appear as root:root inside the CT despite a gid=44 --devN mapping; accept
    # it only if the service account can already read and write it. Never add
    # the account to group root: that would grant far more than the GPU. Join
    # video when it exists so a later corrected gid=44 mapping still works.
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
            die "$node is group root and $SERVICE_USER cannot read and write it. On the PVE host compare 'pct config <CT_ID>' with the node's actual CT permissions. If its --devN mapping is missing or wrong, set path=$node,gid=44,mode=0660 (44 is \"video\"), reboot the CT and run this again; otherwise investigate the device mount."
        fi
        group=$(stat -c %G "$node")
        usermod -aG "$group" "$SERVICE_USER"
        as_service test -r "$node" && as_service test -w "$node" ||
            die "$SERVICE_USER cannot read and write $node after joining group $group (gid $gid); check its CT mode and the Proxmox --devN mapping."
    done
}

# render_nodes: the passed-through DRM render nodes, one per line.
render_nodes() { compgen -G "${TRASHCANAI_RENDER_GLOB:-/dev/dri/renderD*}" || true; }

# check_vulkan: the service account must see every passed-through card as a
# discrete Vulkan GPU (llvmpipe, Mesa's CPU renderer, is not one).
check_vulkan() {
    [[ $TRASHCANAI_BACKEND == vulkan ]] || return 0
    local summary seen
    summary=$(as_service vulkaninfo --summary 2>&1) || { note "vulkaninfo failed as $SERVICE_USER: $summary"; return 1; }
    seen=$(grep -c 'PHYSICAL_DEVICE_TYPE_DISCRETE_GPU' <<< "$summary" || true)
    (( seen >= gpu_count )) || {
        note "Vulkan sees $seen of the $gpu_count passed-through GPUs. The host must drive FirePro D300/D500/D700 cards with amdgpu (amdgpu.si_support=1 radeon.si_support=0 on the Proxmox host's kernel command line, then a reboot); see README.md."
        return 1
    }
    grep 'deviceName' <<< "$summary" | sed 's/^[[:space:]]*deviceName[[:space:]]*=/Vulkan GPU:/'
}

install_packages() {
    local -a packages=(ca-certificates curl git openssl python3 build-essential cmake ninja-build pkg-config libssl-dev)
    [[ $TRASHCANAI_BACKEND != vulkan ]] ||
        packages+=(mesa-vulkan-drivers libvulkan1 libvulkan-dev glslc spirv-headers vulkan-tools)
    run apt-get update
    run env DEBIAN_FRONTEND=noninteractive apt-get install -y "${packages[@]}"
}

do_install() {
    # A complete installation uses the upgrade path on a normal rerun too, so
    # the service is stopped and the previous commit can be restored on failure.
    if [[ -d $TRASHCANAI_DIR/.git && -f $UNIT_DIR/trashcanai.service ]]; then
        do_upgrade
        return
    fi
    write_pending
    install_packages
    if (( dry_run )); then
        printf '+ create the %s service account; add it to the groups of %s\n' "$SERVICE_USER" "${GPU_NODES:-(no GPU)}"
        printf '+ git fetch --depth 1 %s %s into %s (as %s)\n' "$TRASHCANAI_URL" "$(fetch_spec)" "$TRASHCANAI_DIR" "$SERVICE_USER"
        printf '+ check the checkout: %s with known options and the reviewed model files\n' "$PRESET_FILE"
        printf '+ build llama-server of llama.cpp %s (%s, for this CPU'\''s instruction sets) as %s\n' \
            "$TRASHCANAI_LLAMA_COMMIT" "$TRASHCANAI_BACKEND" "$SERVICE_USER"
        printf '+ download and verify the GGUF files of %s (trashcanai-weights.txt) into %s/models\n' "$TRASHCANAI_MODELS" "$TRASHCANAI_DATA_DIR"
        printf '+ write %s, %s (the key [redacted]; both root:%s 0640), %s/trashcanai.env and %s/trashcanai.service\n' \
            "$(presets_file)" "$(key_file)" "$SERVICE_USER" "$TRASHCANAI_ETC_DIR" "$UNIT_DIR"
        run systemctl enable trashcanai.service
        run systemctl restart trashcanai.service
        printf '+ wait for /health, /v1/models and the first preset (up to %ss)%s\n' "$TRASHCANAI_READY_TIMEOUT" \
            "$([[ $TRASHCANAI_VERIFY != true ]] || printf '; one short answer from every preset')"
        return 0
    fi
    ensure_api_key
    ensure_service_user
    install -d -o "$SERVICE_USER" -g "$SERVICE_USER" -m 0750 "$TRASHCANAI_DATA_DIR"
    install -d -m 0700 "$TRASHCANAI_STATE_DIR"
    check_vulkan || die 'The GPUs are not usable (see above).'
    if [[ -d $TRASHCANAI_DIR/.git ]]; then
        verify_source_origin
        chown -R "$SERVICE_USER:$SERVICE_USER" "$TRASHCANAI_DIR"
        printf 'Resuming the incomplete TrashCanAI checkout at %s.\n' "$TRASHCANAI_DIR"
    else
        install -d -o "$SERVICE_USER" -g "$SERVICE_USER" -m 0755 "$TRASHCANAI_DIR"
    fi
    local target
    target=$(fetch_target) || die "Could not fetch $TRASHCANAI_URL $(fetch_spec)."
    checkout_local "$target"
    validate_checkout "$TRASHCANAI_DIR" || die 'This TrashCanAI commit is not one this installer can serve (see above).'
    build_engine || die 'Building llama.cpp failed (see above).'
    install_weights || die 'Installing the model files failed (see above); rerun to resume.'
    install_engine || die 'Installing the engine failed (see above).'
    write_unit
    systemctl enable trashcanai.service
    systemctl restart trashcanai.service
    wait_ready || die 'TrashCanAI did not become ready.'
    verify_models || die 'A preset did not pass its check on this machine (see above).'
    save_settings
    drop_staged_engine
}

# Check out COMMIT (already local) and bring the service up on it. Runs in a
# subshell with errexit, so any failure returns non-zero to the caller.
apply_checkout() {
    set -e
    checkout_local "$1"
    validate_checkout "$TRASHCANAI_DIR"
    install_engine
    write_unit
    systemctl restart trashcanai.service
    wait_ready
    verify_models
}

# Keep a complete runnable checkout (presets and engine) at its original path
# on rollback, with the unit, its environment, the served presets and the
# server's key. Models in the data directory are not copied: an upgrade only
# adds files there. Stop the service before taking this snapshot so it forms
# one consistent state.
snapshot_runtime() {
    install -d -m 0700 "$TRASHCANAI_STATE_DIR"
    (umask 077
     tar -C "$TRASHCANAI_DIR" --exclude='./.git' -cpf "$TRASHCANAI_STATE_DIR/rollback-runtime.tar.new" . &&
     mv -f -- "$TRASHCANAI_STATE_DIR/rollback-runtime.tar.new" "$TRASHCANAI_STATE_DIR/rollback-runtime.tar") || {
        rm -f -- "$TRASHCANAI_STATE_DIR/rollback-runtime.tar.new"
        return 1
    }
    cp -p -- "$UNIT_DIR/trashcanai.service" "$TRASHCANAI_STATE_DIR/rollback.service" || return 1
    cp -p -- "$TRASHCANAI_ETC_DIR/trashcanai.env" "$TRASHCANAI_STATE_DIR/rollback.env" || return 1
    cp -p -- "$(presets_file)" "$TRASHCANAI_STATE_DIR/rollback.ini" || return 1
    cp -p -- "$(key_file)" "$TRASHCANAI_STATE_DIR/rollback.key" || return 1
}

# clear_snapshot: drop the snapshot once it is no longer needed (after a
# successful upgrade or rollback). A failed rollback keeps it for inspection.
clear_snapshot() {
    [[ $TRASHCANAI_STATE_DIR != / ]] || return 1
    rm -f -- "$TRASHCANAI_STATE_DIR/rollback-runtime.tar" "$TRASHCANAI_STATE_DIR/rollback-runtime.tar.new" \
        "$TRASHCANAI_STATE_DIR/rollback.service" "$TRASHCANAI_STATE_DIR/rollback.env" \
        "$TRASHCANAI_STATE_DIR/rollback.ini" "$TRASHCANAI_STATE_DIR/rollback.key"
}

# restore_probe_settings: the port and presets from the fingerprint, for
# installs whose installed-env is missing.
restore_probe_settings() {
    local port models
    port=$(sed -n 's/^port=//p' "$TRASHCANAI_ETC_DIR/installed-settings" 2>/dev/null | tail -n1) || true
    if [[ $port =~ ^[1-9][0-9]{0,4}$ ]] && (( port <= 65535 )); then TRASHCANAI_PORT=$port; fi
    models=$(sed -n 's/^models=//p' "$TRASHCANAI_ETC_DIR/installed-settings" 2>/dev/null | tail -n1) || true
    if [[ -n $models && $models != auto ]] && valid_models "$models"; then TRASHCANAI_MODELS=$models; fi
}

# No build or download is invoked on this path. The caller has set the
# settings the previous runtime ran with (wait_ready uses its port and presets).
restore_runtime() {
    set -e
    [[ $TRASHCANAI_DIR != / && -d $TRASHCANAI_DIR/.git && -s $TRASHCANAI_STATE_DIR/rollback-runtime.tar ]]
    as_service git -C "$TRASHCANAI_DIR" reset -q --hard "$1"
    find "$TRASHCANAI_DIR" -mindepth 1 -maxdepth 1 ! -name .git -exec rm -rf -- {} +
    tar -C "$TRASHCANAI_DIR" -xpf "$TRASHCANAI_STATE_DIR/rollback-runtime.tar"
    install -m 0644 "$TRASHCANAI_STATE_DIR/rollback.service" "$UNIT_DIR/trashcanai.service"
    cp -p -- "$TRASHCANAI_STATE_DIR/rollback.env" "$TRASHCANAI_ETC_DIR/trashcanai.env"
    cp -p -- "$TRASHCANAI_STATE_DIR/rollback.ini" "$(presets_file)"
    cp -p -- "$TRASHCANAI_STATE_DIR/rollback.key" "$(key_file)"
    systemctl daemon-reload
    systemctl restart trashcanai.service
    wait_ready
}

do_upgrade() {
    if (( dry_run )); then
        printf '+ git fetch --depth 1 %s %s (before anything is stopped; a failed fetch changes nothing)\n' \
            "$TRASHCANAI_URL" "$(fetch_spec)"
        printf '+ verify (or resume downloading) the model files, and build llama.cpp %s if the engine changed, while the service keeps running\n' "$TRASHCANAI_LLAMA_COMMIT"
        printf '+ same commit, engine, settings, presets and unit, and serving: nothing to do\n'
        printf '+ otherwise: record the current commit; systemctl stop trashcanai.service; snapshot; checkout; install the engine; restart; wait for the first preset; one short answer from every preset\n'
        printf '+ on failure: check out the previous commit locally (no network) and restore its checkout with the engine, unit, environment, presets and key without building or downloading (%s/rollback-runtime.tar, removed afterwards)\n' "$TRASHCANAI_STATE_DIR"
        return 0
    fi
    [[ -d $TRASHCANAI_DIR/.git && -f $UNIT_DIR/trashcanai.service ]] ||
        die "No TrashCanAI installation at $TRASHCANAI_DIR; run without --upgrade first."
    verify_source_origin
    ensure_api_key
    ensure_service_user
    install -d -m 0700 "$TRASHCANAI_STATE_DIR"
    chown -R "$SERVICE_USER:$SERVICE_USER" "$TRASHCANAI_DIR"
    local previous target rc
    previous=$(git_root rev-parse HEAD)
    # Keep the running commit reachable so rollback never needs the network.
    as_service git -C "$TRASHCANAI_DIR" update-ref refs/trashcanai/previous "$previous"
    target=$(fetch_target) ||
        die "Could not fetch $TRASHCANAI_URL $(fetch_spec); TrashCanAI was not stopped or changed."
    install_weights ||
        die "The model files could not be verified or completed; TrashCanAI was not stopped or changed."
    if [[ $target == "$previous" ]] && nothing_to_do; then
        # A matching fingerprint without installed-env migrates its records.
        if [[ ! -f $TRASHCANAI_ETC_DIR/installed-env ]]; then
            save_settings
        fi
        printf 'TrashCanAI is already at %s with these settings and is healthy; nothing to do.\n' "$previous"
        return 0
    fi
    if [[ $(installed_engine_id) != "$(engine_id)" ]]; then
        # A changed engine may need packages of the other backend.
        install_packages
        check_vulkan || die 'The GPUs are not usable (see above); TrashCanAI was not stopped or changed.'
        build_engine || die 'Building llama.cpp failed (see above); TrashCanAI was not stopped or changed.'
    fi
    if [[ $target == "$previous" ]]; then
        printf 'Re-applying TrashCanAI %s (engine, settings, presets, unit or health changed).\n' "$previous"
    else
        printf 'Upgrading TrashCanAI from %s to %s.\n' "$previous" "$target"
    fi
    upgrade_guard on
    systemctl stop trashcanai.service
    if ! snapshot_runtime; then
        note 'Could not snapshot the previous runtime; no upgrade was applied.'
        (load_settings "$TRASHCANAI_ETC_DIR/installed-env" || restore_probe_settings
         systemctl restart trashcanai.service; wait_ready) ||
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
        drop_staged_engine
        printf 'TrashCanAI is running %s.\n' "$(git_root rev-parse HEAD)"
        upgrade_guard off
        return 0
    fi
    note "Upgrade failed; returning to $previous."
    upgrade_guard rollback
    systemctl stop trashcanai.service || true
    # The settings the previous runtime ran with: the record of the last good
    # install (the fingerprint's port and presets otherwise). wait_ready checks
    # the restored service with them.
    if load_settings "$TRASHCANAI_ETC_DIR/installed-env"; then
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
        : > "$TRASHCANAI_STATE_DIR/rollback-failed" || true
        die "Rollback to $previous failed too; inspect journalctl -u trashcanai and $TRASHCANAI_DIR; the snapshot is kept in $TRASHCANAI_STATE_DIR."
    fi
    clear_snapshot
    die "Upgrade failed; TrashCanAI is running $previous again."
}

# resolve_auto: the cards, presets and threads for settings left at auto, and
# whether the CT can hold them, before anything is installed.
resolve_auto() {
    local node vram total=0 known=1 ram_kib preset size rows need=0 want ngl
    ram_kib=$(awk '$1 == "MemTotal:" { print $2 }' "$MEMINFO" 2>/dev/null || true)
    [[ $ram_kib =~ ^[0-9]+$ ]] || die "Cannot read the CT's RAM from $MEMINFO."
    if [[ $TRASHCANAI_BACKEND == vulkan ]]; then
        # Mesa's RADV and the shader compiler llama.cpp needs are recent enough
        # in Debian 13, not in Debian 12 or Ubuntu 24.04.
        grep -qE '^ID="?debian"?$' "$OS_RELEASE" && grep -qE '^VERSION_ID="?13"?$' "$OS_RELEASE" ||
            die 'TRASHCANAI_BACKEND=vulkan needs a Debian 13 CT.'
        gpu_count=0
        for node in $(render_nodes); do
            gpu_count=$(( gpu_count + 1 ))
            vram=$(cat -- "$DRM_SYSFS/${node##*/}/device/mem_info_vram_total" 2>/dev/null || true)
            if [[ $vram =~ ^[0-9]+$ ]]; then total=$(( total + vram / 1048576 )); else known=0; fi
        done
        (( gpu_count > 0 )) || die 'No GPU render node (/dev/dri/renderD*) is passed into this CT; use TRASHCANAI_BACKEND=cpu or pass the cards through.'
        (( gpu_count <= 2 )) || die "The presets split a model over at most two cards; $gpu_count render nodes are passed in."
        if (( known )); then note "GPUs: $gpu_count, $total MiB together."
        elif [[ $TRASHCANAI_MODELS == auto ]]; then
            die "Cannot read the cards' memory in $DRM_SYSFS; choose the presets with TRASHCANAI_MODELS."
        fi
        [[ $TRASHCANAI_MODELS != auto ]] || { TRASHCANAI_MODELS=$(auto_models vulkan "$total" "$gpu_count"); note "Preset for these cards: $TRASHCANAI_MODELS."; }
    else
        gpu_count=0
        [[ $TRASHCANAI_MODELS != auto ]] || { TRASHCANAI_MODELS=$(auto_models cpu "$(( ram_kib / 1024 ))"); note "Preset for the CPU with this RAM: $TRASHCANAI_MODELS."; }
    fi
    [[ $TRASHCANAI_THREADS != auto ]] || TRASHCANAI_THREADS=$(auto_threads)
    validate_settings
    # A preset that runs (partly) on the CPU keeps its whole model in RAM.
    rows=$(weight_rows "$source_dir/trashcanai-weights.txt" ${TRASHCANAI_MODELS//,/ }) || exit 1
    while read -r preset _ size _; do
        want=3072
        if [[ $TRASHCANAI_BACKEND == cpu || " trash-deep trash-heavy trash-moe-qwen trash-moe-gemma " == *" $preset "* ]]; then
            want=$(( size / 1048576 + 2048 ))
        fi
        if (( want > need )); then need=$want; ngl=$preset; fi
    done <<< "$rows"
    (( ram_kib / 1024 >= need )) ||
        die "The CT has $(( ram_kib / 1024 )) MiB of RAM; $ngl needs about $need MiB. Raise the CT's memory or choose a smaller preset. Nothing was downloaded."
}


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
# A failed rollback keeps the last good runtime in $TRASHCANAI_STATE_DIR; an upgrade
# would snapshot over it and an unchanged run would hide it, so stop until
# someone has looked (see the README).
if (( ! dry_run )) && [[ -e $TRASHCANAI_STATE_DIR/rollback-failed ]]; then
    die "A rollback failed earlier; the previous runtime is kept in $TRASHCANAI_STATE_DIR. Inspect or restore it, then delete $TRASHCANAI_STATE_DIR/rollback-failed and rerun."
fi
source_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
for file in trashcanai.service trashcanai-weights.txt upstream-commit.txt llama-commit.txt; do
    [[ -r $source_dir/$file ]] || die "Missing $source_dir/$file"
done
default_commit=$(< "$source_dir/upstream-commit.txt")
[[ $default_commit =~ ^[0-9a-f]{40}$ ]] || die 'Invalid upstream-commit.txt.'
if [[ -z ${TRASHCANAI_REF:-} && -z ${TRASHCANAI_COMMIT:-} ]]; then TRASHCANAI_COMMIT=$default_commit; fi
TRASHCANAI_REF=${TRASHCANAI_REF:-main}
TRASHCANAI_COMMIT=${TRASHCANAI_COMMIT:-}
TRASHCANAI_LLAMA_COMMIT=${TRASHCANAI_LLAMA_COMMIT:-$(< "$source_dir/llama-commit.txt")}
# auto: Vulkan when a GPU render node is passed into the CT, else the CPU.
TRASHCANAI_BACKEND=${TRASHCANAI_BACKEND:-auto}
if [[ $TRASHCANAI_BACKEND == auto ]]; then
    if [[ -n $(render_nodes) ]] || (( dry_run )); then TRASHCANAI_BACKEND=vulkan; else TRASHCANAI_BACKEND=cpu; fi
fi
TRASHCANAI_MODELS=${TRASHCANAI_MODELS:-auto}
TRASHCANAI_PORT=${TRASHCANAI_PORT:-8080}
TRASHCANAI_CONTEXT=${TRASHCANAI_CONTEXT:-auto}
TRASHCANAI_THREADS=${TRASHCANAI_THREADS:-auto}
TRASHCANAI_VERIFY=${TRASHCANAI_VERIFY:-true}
TRASHCANAI_BUILD_JOBS=${TRASHCANAI_BUILD_JOBS:-auto}
TRASHCANAI_READY_TIMEOUT=${TRASHCANAI_READY_TIMEOUT:-1800}
[[ $TRASHCANAI_REF =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ && $TRASHCANAI_REF != HEAD && $TRASHCANAI_REF != *..* ]] || die 'Invalid TRASHCANAI_REF.'
[[ -z $TRASHCANAI_COMMIT || $TRASHCANAI_COMMIT =~ ^[0-9a-fA-F]{40}$ ]] || die 'Invalid TRASHCANAI_COMMIT.'
[[ $TRASHCANAI_LLAMA_COMMIT =~ ^[0-9a-fA-F]{40}$ ]] || die 'Invalid TRASHCANAI_LLAMA_COMMIT (a full SHA-1).'
validate_settings
[[ $TRASHCANAI_VERIFY =~ ^(true|false)$ ]] || die 'TRASHCANAI_VERIFY must be true or false.'
[[ $TRASHCANAI_BUILD_JOBS == auto || $TRASHCANAI_BUILD_JOBS =~ ^[1-9][0-9]{0,2}$ ]] || die 'TRASHCANAI_BUILD_JOBS must be auto or 1..999.'
[[ $TRASHCANAI_READY_TIMEOUT =~ ^[1-9][0-9]{0,5}$ ]] || die 'Invalid TRASHCANAI_READY_TIMEOUT.'
for path_var in TRASHCANAI_DIR TRASHCANAI_DATA_DIR TRASHCANAI_ETC_DIR TRASHCANAI_CONFIG_DIR TRASHCANAI_STATE_DIR UNIT_DIR; do
    [[ ${!path_var} =~ ^/[A-Za-z0-9._/-]+$ && ${!path_var} != *..* ]] || die "Invalid $path_var."
done
[[ $SERVICE_USER =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die 'Invalid SERVICE_USER.'
if [[ -z $GPU_NODES && $TRASHCANAI_BACKEND == vulkan ]]; then GPU_NODES='/dev/dri/renderD*'; fi
weight_rows "$source_dir/trashcanai-weights.txt" "${PRESET_IDS[@]}" >/dev/null || exit 1
# Every path below is absolute. The service account runs commands from here,
# not from the root-only deploy directory the installer was started in.
cd /
api_key='[generated inside CT]'
gpu_count=0
if (( dry_run )); then
    # The plan shows what auto stands for without a GPU to read.
    [[ $TRASHCANAI_MODELS != auto ]] || TRASHCANAI_MODELS='<the preset that fits>'
else
    [[ $EUID -eq 0 ]] || die 'Run as root inside the TrashCanAI LXC.'
    if [[ -e $TRASHCANAI_DIR && ! -d $TRASHCANAI_DIR/.git ]] && [[ -n $(ls -A "$TRASHCANAI_DIR" 2>/dev/null) ]]; then
        die "$TRASHCANAI_DIR exists but is not a Git checkout; inspect it before continuing."
    fi
    resolve_auto
fi

if [[ $mode == upgrade ]]; then
    do_upgrade
else
    do_install
fi
printf 'TrashCanAI is configured on TCP %s (%s, %s); API key: %s/api-key\n' "$TRASHCANAI_PORT" "$TRASHCANAI_MODELS" "$TRASHCANAI_BACKEND" "$TRASHCANAI_ETC_DIR"
