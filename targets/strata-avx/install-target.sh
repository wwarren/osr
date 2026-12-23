#!/usr/bin/env bash
# Runs inside the dedicated Strata AVX LXC after matching NVIDIA userspace is ready.
#
#   bash install-target.sh             build AVX Strata and start it
#   bash install-target.sh --upgrade   move to STRATA_COMMIT or an explicit STRATA_REF;
#                                      roll back to the previous commit on failure
#   bash install-target.sh --dry-run   print the plan; change nothing
#
# Strata's setup.sh options differ between releases (the docs list --host,
# --api-key and --data-dir; some checkouts do not accept them). This script
# reads the checked-out setup.sh --help and passes only options it supports,
# and refuses to continue when a required one is missing instead of guessing.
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

STRATA_URL=https://github.com/Niko1221/Strata.git
# Paths are overridable for tests only; the unit file uses the defaults.
STRATA_DIR=${STRATA_DIR:-/opt/strata}
STRATA_DATA_DIR=${STRATA_DATA_DIR:-/var/lib/strata}
STRATA_ETC_DIR=${STRATA_ETC_DIR:-/etc/strata-target}
# Root-only scratch for the pre-upgrade runtime snapshot (removed after use).
STRATA_STATE_DIR=${STRATA_STATE_DIR:-/var/lib/strata-target}
UNIT_DIR=${UNIT_DIR:-/etc/systemd/system}
# Strata's component folder with the Qwen4 engine compiled here (build_q4_engine).
STRATA_COMPONENTS_DIR=${STRATA_COMPONENTS_DIR:-$STRATA_DIR/.osr-components}
SERVICE_USER=${SERVICE_USER:-strata}
# GPU device nodes whose group the service user joins (glob-expanded).
GPU_NODES=${GPU_NODES:-'/dev/nvidia[0-9]* /dev/nvidiactl /dev/nvidia-uvm'}

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
note() { printf '%s\n' "$*" >&2; }
run() {
    printf '+'; printf ' %q' "$@"; printf '\n'
    if (( ! dry_run )); then "$@"; fi
}
usage() {
    cat <<'USAGE'
Usage: bash install-target.sh [--dry-run] [--upgrade]
Installs Strata from https://github.com/Niko1221/Strata.git as the "strata"
service account, compiles its engine for a CPU with AVX but no AVX2
(STRATA_ISA_FLOOR=avx), sets up the model, and starts the
hardened strata systemd service. Re-running fetches the tested default commit,
an explicit STRATA_COMMIT or the tip of an explicit STRATA_REF before stopping
anything. When the commit, settings and unit are unchanged and Strata is healthy
it does nothing;
otherwise it upgrades with rollback to the previous commit on failure.

--upgrade moves an existing install to STRATA_COMMIT (or the current tip of
STRATA_REF), re-runs setup for the configured model (nothing is downloaded
twice), restarts and health-checks the service, and returns to the previous
commit if any step fails.

Reruns, with or without --upgrade, keep the settings of the existing installation
(installed-env, or installed-settings for older installs); explicit, non-empty
environment values override them. A fresh install uses the defaults below.

Environment: STRATA_COMMIT=69332f62ec804194c8c32070e49c8bf4610a96a8 (tested default),
STRATA_REF=<branch or tag> (follow it when no commit is set); STRATA_COMMIT=
explicitly follows main,
STRATA_FAMILY=qwen4-35b-a3b (families.sh lists the tested commit's families: qwen,
swift, coder, unsloth, gyro, nvfp4, qwen36, ornith, hy4-flash, inkling-2-mini,
ling-3.2-air, qwen4-35b-a3b, nemochonk; another family the checkout's setup.sh
lists is also taken), STRATA_MODEL=UD-IQ4_XS for qwen4-35b-a3b (or the
selected family's default). Only qwen4-35b-a3b, the Qwen3.8-Flash-Next
families, qwen36 and ornith have an engine this target can compile for AVX,
STRATA_CONTEXT=131072,
STRATA_PARALLEL=1 (concurrent requests; requires checkout --parallel above 1),
STRATA_KV=<the family's default> (the KV cache. Qwen3.8-Flash-Next families:
int8 (default), k8v4 = 8-bit keys and 4-bit values, or q4_0, used above an
8192-token context. Other families: auto (default: pass no --kv, setup's own
choice) or the formats families.sh lists for them, e.g. fp8 for qwen36.
Installs from before this setting keep int8),
STRATA_MTP=auto (drafting, as PolyStrata's POLYSTRATA_MTP: auto passes nothing
and keeps setup's default, on wherever the model has a drafter; off starts
without one, frees about 1 GB of VRAM and skips the MTP download, at the price
of speed; on turns it back on, also after an earlier off),
STRATA_DRAFTER=auto (which drafter: auto is Strata's Auto rule; mtp the MTP
draft layer; dflash2 the DFlash2 drafter (qwen, gyro, unsloth, coder;
qwen4-35b-a3b; Inkling); dfly2 Hy4-Flash's drafter (its SQ sizes). families.sh lists each
family's; not with STRATA_MTP=off),
STRATA_MESSAGE_CACHE=false (true: also checkpoint a long conversation
before its last message, for agents that rewrite it; Strata's
STRATA_CACHE_MESSAGE_BOUNDARY=1 in the service environment),
STRATA_VISION=no, STRATA_PORT=8080, STRATA_READY_TIMEOUT=900 (seconds),
STRATA_ALLOW_NO_KEY=false (true: accept a checkout without --api-key support).
USAGE
}

# Install helpers (sourced by test-install.sh) ---------------------------------
# SETUP_HELP holds setup.sh --help output. It is parsed as text, never run.

# help_has FLAG: does this setup.sh accept the long option FLAG?
help_has() { grep -Eq -- "(^|[][[:space:],])$1([][[:space:]=,]|$)" <<< "$SETUP_HELP"; }

# help_choices FLAG: the {a,b,c} choices argparse lists for FLAG, space separated
# (empty when the option is free-form or absent).
help_choices() {
    sed -nE "s/.*(^|[][[:space:],])$1[[:space:]]+\{([^}]*)\}.*/\2/p" <<< "$SETUP_HELP" |
        head -n1 | tr ',' ' '
}

# check_choice FLAG VALUE: refuse VALUE when setup.sh lists choices that lack it.
check_choice() {
    local choices
    choices=$(help_choices "$1")
    [[ -z $choices || " $choices " == *" $2 "* ]] ||
        die "This Strata checkout does not accept $1 $2 (it offers: $choices). Choose one of those, or pin STRATA_REF/STRATA_COMMIT to a release that has it."
}

# validate_setup_options: every option this installer depends on must exist.
validate_setup_options() {
    local flag
    local -a missing=()
    for flag in --setup --no-start --yes --model --port --host; do
        help_has "$flag" || missing+=("$flag")
    done
    if ! help_has --api-key && [[ $STRATA_ALLOW_NO_KEY != true ]]; then
        missing+=(--api-key)
    fi
    (( ${#missing[@]} == 0 )) ||
        die "This Strata checkout's setup.sh does not accept: ${missing[*]}. The router reaches Strata over the network (--host) with a key (--api-key); without them the API listens on 127.0.0.1 only or unauthenticated. Pin STRATA_REF/STRATA_COMMIT to a release that supports them (set STRATA_ALLOW_NO_KEY=true to accept a keyless API)."
    help_has --family || [[ $STRATA_FAMILY == qwen ]] ||
        die "This Strata checkout has no --family option, so STRATA_FAMILY=$STRATA_FAMILY cannot be selected."
    check_choice --family "$STRATA_FAMILY"
    check_choice --model "$STRATA_MODEL"
    check_choice --vision "$STRATA_VISION"
    # A checkout without --kv keeps Strata's 8-bit cache, which is what int8 asks for.
    help_has --kv || [[ $STRATA_KV == int8 || $STRATA_KV == auto ]] ||
        die "This Strata checkout has no --kv option, so STRATA_KV=$STRATA_KV cannot be selected (it always uses the 8-bit cache). Set STRATA_KV=int8, or pin STRATA_REF/STRATA_COMMIT to a release that has --kv."
    if strata_kv_passed; then check_choice --kv "$STRATA_KV"; fi
    help_has --parallel || [[ $STRATA_PARALLEL == 1 ]] ||
        die 'This Strata checkout has no --parallel option; choose STRATA_PARALLEL=1 or a newer STRATA_COMMIT.'
    local -a drafter_args
    local i
    mapfile -t drafter_args < <(strata_drafter_args)
    for (( i = 0; i < ${#drafter_args[@]}; i += 2 )); do
        help_has "${drafter_args[i]}" ||
            die "This Strata checkout has no ${drafter_args[i]} option, so STRATA_MTP=$STRATA_MTP STRATA_DRAFTER=$STRATA_DRAFTER cannot be set. Use auto, or pin STRATA_REF/STRATA_COMMIT to a release that has it."
        check_choice "${drafter_args[i]}" "${drafter_args[i + 1]}"
    done
}

# strata_recorded KEY: KEY's value in the last good install's record
# (installed-env), or nothing. Parsed, never sourced.
strata_recorded() {
    [[ -n ${STRATA_ETC_DIR:-} && -r $STRATA_ETC_DIR/installed-env ]] || return 0
    sed -n "s/^$1=//p" "$STRATA_ETC_DIR/installed-env" | tail -n1
}

# strata_drafter_args: setup's flags for STRATA_MTP and STRATA_DRAFTER, flag
# and value on their own lines (nothing for auto). Each engine reads its own:
# Inkling turns drafting off with --drafter off, the others with --mtp off;
# --drafter names the drafter (for the flash families it only decides what
# setup downloads: the server reads the run config's "drafting",
# apply_drafting; Qwen4's setup does not read --drafter, so it is not passed
# there). The flash and q36 setups keep an earlier --mtp off in the
# run config ("mtp": false) until --mtp on, so auto after a recorded off passes
# on for that same family, upstream's "back to the default" (ling32's and
# qwen4's setups clear it themselves). A new family gets its own default.
strata_drafter_args() {
    local engine mtp=$STRATA_MTP
    engine=$(strata_family_engine "$STRATA_FAMILY" 2>/dev/null) || engine=''
    if [[ $mtp == auto && ( $engine == flash || $engine == q36 ) &&
          $(strata_recorded STRATA_FAMILY) == "$STRATA_FAMILY" && $(strata_recorded STRATA_MTP) == off ]]; then
        mtp=on
    fi
    case $mtp in
        off) if [[ $engine == inkling ]]; then printf '%s\n' --drafter off; else printf '%s\n' --mtp off; fi ;;
        on) if [[ $engine != inkling ]]; then printf '%s\n' --mtp on; fi ;;
    esac
    if [[ $STRATA_DRAFTER != auto && $engine != qwen4 ]]; then printf '%s\n' --drafter "$STRATA_DRAFTER"; fi
    return 0
}

# strata_drafting_value MTP DRAFTER: the run config's "drafting" for those
# settings on an engine whose server reads it there (flash, hy4): off when
# drafting is off, else the drafter; nothing for auto (Strata's own value).
# Qwen4's server reads a named drafter there too, but its setup writes the key
# itself and turns drafting off with --mtp off, so only the drafter is set.
strata_drafting_value() {
    case $(strata_family_engine "$STRATA_FAMILY" 2>/dev/null) in
        flash|hy4) ;;
        qwen4) if [[ $1 != off && $2 != auto ]]; then printf '%s\n' "$2"; fi; return 0 ;;
        *) return 0 ;;
    esac
    if [[ $1 == off ]]; then printf 'off\n'
    elif [[ $2 != auto ]]; then printf '%s\n' "$2"; fi
}

# launcher_parts SCRIPT: the Python, the Strata folder (the parent of
# serve/server.py) and the run config (--config) of setup's run-<model>.sh,
# one per line. The launcher is parsed as text, never run.
launcher_parts() {
    python3 -I - "$1" <<'PY'
import shlex, sys
from pathlib import Path
for line in Path(sys.argv[1]).read_text(encoding="utf-8").splitlines():
    words = shlex.split(line)
    if words[:1] == ["exec"] and "--config" in words and len(words) > 3:
        server = Path(words[2])
        print(words[1]); print(server.parent.parent); print(words[words.index("--config") + 1])
        sys.exit(0)
sys.exit(1)
PY
}

# strata_kv_passed: is --kv STRATA_KV given to setup? Not for auto (setup's
# own choice), and not for int8 on a family whose engine has no int8 format:
# int8 is what installs from before STRATA_KV, and before families.sh, saved,
# and setup would only warn and keep its default there.
strata_kv_passed() {
    [[ $STRATA_KV != auto ]] || return 1
    [[ " $(strata_kv_choices "$STRATA_FAMILY") " == *" $STRATA_KV "* ]]
}

# setup_args: setup.sh arguments, one per line, for installing or refreshing
# the model without starting it. The service uses upstream's run-<model>.sh.
# The API key is never included here: it would end up in the unit and in logs.
setup_args() {
    printf '%s\n' --setup --no-start
    printf '%s\n' --build
    printf '%s\n' --yes
    if help_has --no-browser; then printf '%s\n' --no-browser; fi
    if help_has --family; then printf '%s\n' --family "$STRATA_FAMILY"; fi
    printf '%s\n' --model "$STRATA_MODEL"
    if help_has --context; then printf '%s\n' --context "$STRATA_CONTEXT"; fi
    if help_has --kv && strata_kv_passed; then printf '%s\n' --kv "$STRATA_KV"; fi
    strata_drafter_args
    if help_has --parallel && (( STRATA_PARALLEL > 1 )); then printf '%s\n' --parallel "$STRATA_PARALLEL"; fi
    if help_has --vision; then printf '%s\n' --vision "$STRATA_VISION"; fi
    printf '%s\n' --host 0.0.0.0 --port "$STRATA_PORT"
    if help_has --data-dir; then
        printf '%s\n' --data-dir "$STRATA_DATA_DIR"
    elif help_has --models-dir; then
        printf '%s\n' --models-dir "$STRATA_DATA_DIR/models"
    fi
}

# setup_home: where setup.py writes its run scripts, configs and .venv. From
# Strata 0.2.16 that is terminal/ (its "0.2.16 layout": setup.sh runs
# terminal/setup.py, which moves an older checkout's run scripts there);
# earlier checkouts write in the checkout itself.
setup_home() {
    if [[ -f $STRATA_DIR/terminal/setup.py ]]; then printf '%s\n' "$STRATA_DIR/terminal"
    else printf '%s\n' "$STRATA_DIR"; fi
}

# select_run_script LOG MARKER: the launcher setup.py just generated. Setup
# prints "start script: run-<model>.sh" (the name only, in setup_home); when
# that line is missing (reworded in another release), fall back to the one
# run-*.sh written after MARKER was touched. Refuse an ambiguous or missing
# launcher rather than starting an older model's script.
select_run_script() {
    local log_file=$1 marker=${2:-} line name candidate found='' home
    local -a fresh=()
    home=$(setup_home)
    while IFS= read -r line; do
        [[ $line =~ start[[:space:]]script:[[:space:]]*(run-[a-z0-9._-]+\.sh) ]] || continue
        name=${BASH_REMATCH[1]}
        if [[ -n $found && $found != "$name" ]]; then
            printf 'Error: Strata setup reported more than one run script.\n' >&2
            return 1
        fi
        found=$name
    done < "$log_file"
    if [[ -z $found && -n $marker && -e $marker ]]; then
        mapfile -t fresh < <(find "$home" -maxdepth 1 -type f -name 'run-*.sh' -newer "$marker" -printf '%f\n')
        if (( ${#fresh[@]} == 1 )); then
            found=${fresh[0]}
            printf 'Note: setup did not name its start script; using %s, the launcher it just wrote.\n' "$found" >&2
        elif (( ${#fresh[@]} > 1 )); then
            printf 'Error: Strata setup wrote several run scripts (%s) and named none of them.\n' "${fresh[*]}" >&2
            return 1
        fi
    fi
    if [[ -z $found ]]; then
        printf 'Error: Strata setup did not report or write a run-<model>.sh script.\n' >&2
        return 1
    fi
    candidate=$home/$found
    if [[ ! -f $candidate || ! -x $candidate || -L $candidate ]]; then
        printf 'Error: Strata did not generate an executable %s.\n' "$candidate" >&2
        return 1
    fi
    run_script=$candidate
}

# settings_fingerprint: what the running service was set up with. A re-run that
# finds the same commit, these settings and the same unit does nothing.
settings_fingerprint() {
    local key_hash
    key_hash=$(printf '%s' "${api_key:-}" | sha256sum | cut -d' ' -f1) || return 1
    printf 'family=%s\nmodel=%s\ncontext=%s\nvision=%s\nport=%s\ndata_dir=%s\nallow_no_key=%s\nkey_sha256=%s\n' \
        "$STRATA_FAMILY" "$STRATA_MODEL" "$STRATA_CONTEXT" "$STRATA_VISION" "$STRATA_PORT" \
        "$STRATA_DATA_DIR" "$STRATA_ALLOW_NO_KEY" "$key_hash" || return 1
    # Only a non-default cache adds a line: an install from before STRATA_KV
    # ran int8 and keeps its fingerprint, so an unchanged rerun stays a no-op.
    if [[ $STRATA_KV != int8 ]]; then printf 'kv=%s\n' "$STRATA_KV"; fi
    if [[ $STRATA_PARALLEL != 1 ]]; then printf 'parallel=%s\n' "$STRATA_PARALLEL"; fi
    if [[ $STRATA_MESSAGE_CACHE == true ]]; then printf 'message_cache=true\n'; fi
    if [[ $STRATA_MTP != auto ]]; then printf 'mtp=%s\n' "$STRATA_MTP"; fi
    if [[ $STRATA_DRAFTER != auto ]]; then printf 'drafter=%s\n' "$STRATA_DRAFTER"; fi
}

# The settings that decide how setup runs. save_settings records them after
# every successful install or upgrade, so a failed upgrade can roll back to
# what last worked rather than re-running setup with the settings that failed.
SETTING_KEYS=(STRATA_FAMILY STRATA_MODEL STRATA_CONTEXT STRATA_PARALLEL STRATA_KV STRATA_MTP STRATA_DRAFTER
              STRATA_MESSAGE_CACHE STRATA_VISION STRATA_PORT STRATA_ALLOW_NO_KEY)
# Settings added after records existed, with the value those installs ran with.
# A record without one of them is still complete.
declare -gA SETTING_LEGACY_DEFAULTS=([STRATA_KV]=int8 [STRATA_PARALLEL]=1 [STRATA_MTP]=auto [STRATA_DRAFTER]=auto
                                  [STRATA_MESSAGE_CACHE]=false)

# required_setting_keys: the settings every record must hold.
required_setting_keys() {
    local key
    for key in "${SETTING_KEYS[@]}"; do
        [[ -v SETTING_LEGACY_DEFAULTS[$key] ]] || printf '%s\n' "$key"
    done
}

# validate_settings: die unless every setting has a value this script accepts.
# (Family, model and vision are also checked against setup.sh --help later.)
validate_settings() {
    [[ $STRATA_FAMILY =~ ^[a-z][a-z0-9._-]{0,31}$ ]] || die 'Invalid STRATA_FAMILY.'
    [[ $STRATA_MODEL =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die 'Invalid STRATA_MODEL.'
    [[ $STRATA_CONTEXT =~ ^[1-9][0-9]{0,8}$ ]] || die 'Invalid STRATA_CONTEXT.'
    [[ $STRATA_PARALLEL =~ ^[1-8]$ ]] || die 'STRATA_PARALLEL must be 1 to 8.'
    [[ " $(strata_all_kv) " == *" $STRATA_KV "* ]] ||
        die "STRATA_KV must be one of: $(strata_all_kv) (the family's formats in families.sh)."
    # int8 is always taken: older records hold it for every family (see
    # strata_kv_passed).
    [[ $STRATA_KV == int8 || " $(strata_kv_choices "$STRATA_FAMILY") " == *" $STRATA_KV "* ]] ||
        die "STRATA_KV=$STRATA_KV does not fit the $STRATA_FAMILY family; choose one of: $(strata_kv_choices "$STRATA_FAMILY")."
    [[ $STRATA_MTP =~ ^(auto|on|off)$ ]] || die 'STRATA_MTP must be auto, on or off.'
    [[ " $(strata_mtp_choices "$STRATA_FAMILY") " == *" $STRATA_MTP "* ]] ||
        die "STRATA_MTP=$STRATA_MTP does not fit the $STRATA_FAMILY family; choose one of: $(strata_mtp_choices "$STRATA_FAMILY")."
    [[ " $(strata_all_drafters) " == *" $STRATA_DRAFTER "* ]] ||
        die "STRATA_DRAFTER must be one of: $(strata_all_drafters) (the family's drafters in families.sh)."
    [[ " $(strata_drafter_choices "$STRATA_FAMILY" "$STRATA_MODEL") " == *" $STRATA_DRAFTER "* ]] ||
        die "STRATA_DRAFTER=$STRATA_DRAFTER does not fit $STRATA_FAMILY $STRATA_MODEL; choose one of: $(strata_drafter_choices "$STRATA_FAMILY" "$STRATA_MODEL")."
    [[ $STRATA_MTP != off || $STRATA_DRAFTER == auto ]] ||
        die "STRATA_DRAFTER=$STRATA_DRAFTER needs drafting on: STRATA_MTP=off starts without any drafter. Set one of them back to auto."
    [[ $STRATA_MESSAGE_CACHE =~ ^(true|false)$ ]] || die 'STRATA_MESSAGE_CACHE must be true or false.'
    [[ $STRATA_VISION =~ ^(yes|no|gpu|cpu)$ ]] || die 'Invalid STRATA_VISION.'
    [[ $STRATA_PORT =~ ^[1-9][0-9]{0,4}$ ]] && (( STRATA_PORT <= 65535 )) || die 'Invalid STRATA_PORT.'
    [[ $STRATA_ALLOW_NO_KEY =~ ^(true|false)$ ]] || die 'STRATA_ALLOW_NO_KEY must be true or false.'
}

# settings_env: the settings as KEY=value lines (no secrets).
settings_env() {
    local key
    for key in "${SETTING_KEYS[@]}"; do printf '%s=%s\n' "$key" "${!key}" || return 1; done
}

# load_settings FILE: set the recorded settings from FILE. The file is parsed,
# never sourced: only the known keys are read, and nothing is changed unless
# every key is present and valid (a key in SETTING_LEGACY_DEFAULTS may be
# missing: it takes that value). Returns 1 otherwise, for example for an
# install made by an earlier version of this script (fingerprint only).
load_settings() {
    local file=$1 line key
    local -A found=()
    [[ -r $file ]] || return 1
    while IFS= read -r line; do
        [[ $line =~ ^(STRATA_[A-Z_]+)=(.*)$ ]] || continue
        [[ " ${SETTING_KEYS[*]} " == *" ${BASH_REMATCH[1]} "* ]] || continue
        found[${BASH_REMATCH[1]}]=${BASH_REMATCH[2]}
    done < "$file"
    for key in "${!SETTING_LEGACY_DEFAULTS[@]}"; do
        [[ -v found[$key] ]] || found[$key]=${SETTING_LEGACY_DEFAULTS[$key]}
    done
    for key in "${SETTING_KEYS[@]}"; do [[ -v found[$key] ]] || return 1; done
    # Validate in a subshell first: validate_settings dies on a bad value.
    (
        for key in "${SETTING_KEYS[@]}"; do printf -v "$key" '%s' "${found[$key]}"; done
        validate_settings
    ) >/dev/null 2>&1 || return 1
    for key in "${SETTING_KEYS[@]}"; do printf -v "$key" '%s' "${found[$key]}"; done
}

# start_env: the unit's EnvironmentFile: the launcher path ExecStart expands,
# and engine settings (the server passes its environment to the engine).
start_env() {
    printf '# Written by install-target.sh for this Strata checkout; do not edit.\n'
    # Opt-in upstream: one more checkpoint at the previous turn boundary of a
    # prompt of 8192+ tokens, so a rewritten last message reuses the history.
    if [[ ${STRATA_MESSAGE_CACHE:-false} == true ]]; then printf 'STRATA_CACHE_MESSAGE_BOUNDARY=1\n'; fi
    # The server finds the engine compiled here in this component folder.
    engine_env
    printf 'STRATA_RUN_SCRIPT=%s\n' "$run_script"
}

# fingerprint_env FILE: an installed-settings fingerprint (written by every
# version of this script) as the KEY=value lines load_settings reads.
fingerprint_env() {
    sed -n -e 's/^family=/STRATA_FAMILY=/p' \
        -e 's/^model=/STRATA_MODEL=/p' \
        -e 's/^context=/STRATA_CONTEXT=/p' \
        -e 's/^parallel=/STRATA_PARALLEL=/p' \
        -e 's/^kv=/STRATA_KV=/p' \
        -e 's/^mtp=/STRATA_MTP=/p' \
        -e 's/^drafter=/STRATA_DRAFTER=/p' \
        -e 's/^message_cache=/STRATA_MESSAGE_CACHE=/p' \
        -e 's/^vision=/STRATA_VISION=/p' \
        -e 's/^port=/STRATA_PORT=/p' \
        -e 's/^allow_no_key=/STRATA_ALLOW_NO_KEY=/p' "$1"
}

# saved_settings: an existing installation keeps its settings on every rerun,
# with or without --upgrade: the record of its last good install, or for an
# install made before that record existed, its installed-settings fingerprint.
# Explicit, non-empty environment values win. Only a fresh install with no
# checkout, unit or settings record uses the defaults below.
saved_settings() {
    local key
    local -A overrides=()
    for key in "${SETTING_KEYS[@]}"; do
        if [[ -n ${!key-} ]]; then overrides[$key]=${!key}; fi
    done
    if [[ -e $STRATA_ETC_DIR/installed-env ]]; then
        load_settings "$STRATA_ETC_DIR/installed-env" ||
            die "Invalid or incomplete $STRATA_ETC_DIR/installed-env. Fix it, or remove it to fall back to installed-settings; explicit settings in the environment still win."
    elif [[ -e $STRATA_ETC_DIR/installed-settings || -L $STRATA_ETC_DIR/installed-settings ||
            -e $STRATA_ETC_DIR/pending-env || -L $STRATA_ETC_DIR/pending-env ||
            -e $STRATA_DIR/.git || -L $STRATA_DIR/.git ||
            -e $UNIT_DIR/strata.service || -L $UNIT_DIR/strata.service ]]; then
        # A checkout or unit still identifies an existing installation when
        # its records have been lost. Never apply fresh defaults to it.
        if [[ -f $STRATA_ETC_DIR/installed-settings && -r $STRATA_ETC_DIR/installed-settings ]] &&
                load_settings <(fingerprint_env "$STRATA_ETC_DIR/installed-settings"); then
            note "Using the settings recorded in $STRATA_ETC_DIR/installed-settings (an install from before installed-env)."
        elif [[ ! -e $STRATA_ETC_DIR/installed-settings && ! -L $STRATA_ETC_DIR/installed-settings &&
                -f $STRATA_ETC_DIR/pending-env && -r $STRATA_ETC_DIR/pending-env ]] &&
                load_settings "$STRATA_ETC_DIR/pending-env"; then
            # A first install that stopped part-way resumes with the settings it
            # was started with, never with the defaults.
            note "Resuming an interrupted install with the settings it was started with ($STRATA_ETC_DIR/pending-env)."
        else
            local missing
            if [[ -e $STRATA_ETC_DIR/installed-settings || -L $STRATA_ETC_DIR/installed-settings ]]; then
                missing="Cannot read this installation's settings from $STRATA_ETC_DIR/installed-settings"
            else
                missing="Found an existing Strata installation (checkout, unit or pending-env) but no readable settings record (installed-env, installed-settings or pending-env in $STRATA_ETC_DIR)"
            fi
            local -a required
            mapfile -t required < <(required_setting_keys)
            for key in "${required[@]}"; do
                [[ -v overrides[$key] ]] ||
                    die "$missing; set ${required[*]} explicitly, or restore a record."
            done
        fi
    fi
    # A different family needs its own default model and KV cache unless they
    # are given (the saved ones may not exist for it, and setup would fail
    # after the stop).
    if [[ -v overrides[STRATA_FAMILY] && ${overrides[STRATA_FAMILY]} != "${STRATA_FAMILY:-}" ]]; then
        [[ -v overrides[STRATA_MODEL] ]] || unset STRATA_MODEL
        [[ -v overrides[STRATA_KV] ]] || unset STRATA_KV
        [[ -v overrides[STRATA_MTP] ]] || unset STRATA_MTP
        [[ -v overrides[STRATA_DRAFTER] ]] || unset STRATA_DRAFTER
    fi
    for key in "${!overrides[@]}"; do printf -v "$key" '%s' "${overrides[$key]}"; done
}

# End install helpers. ----------------------------------------------------------

# as_service CMD...: run CMD as the service account. The installer lock's
# descriptor is closed for it, so nothing it leaves running in the background
# (git's detached housekeeping, an upstream script's helper) holds the lock
# after the installer has exited.
as_service() {
    if [[ -n ${install_lock_fd:-} ]]; then
        runuser -u "$SERVICE_USER" -- env HOME="$STRATA_DATA_DIR" "$@" {install_lock_fd}>&-
    else
        runuser -u "$SERVICE_USER" -- env HOME="$STRATA_DATA_DIR" "$@"
    fi
}
git_root() { git -c safe.directory="$STRATA_DIR" -C "$STRATA_DIR" "$@"; }
verify_source_origin() {
    local origin
    origin=$(git_root remote get-url origin)
    [[ $origin == "$STRATA_URL" ]] || die "Existing $STRATA_DIR origin is not official: $origin"
}

# Fetch STRATA_COMMIT (or the tip of STRATA_REF) into FETCH_HEAD without
# touching the checkout, and print the fetched commit. A fetch by commit works
# for any commit, not only a branch tip.
fetch_target() {
    local fetched
    if [[ ! -d $STRATA_DIR/.git ]]; then
        as_service git init -q "$STRATA_DIR"
        as_service git -C "$STRATA_DIR" remote add origin "$STRATA_URL"
    fi
    as_service git -c gc.autoDetach=false -c maintenance.autoDetach=false -C "$STRATA_DIR" fetch -q --depth 1 origin "${STRATA_COMMIT:-$STRATA_REF}" >&2 || return 1
    fetched=$(git_root rev-parse FETCH_HEAD) || return 1
    if [[ -n $STRATA_COMMIT && ${fetched,,} != "${STRATA_COMMIT,,}" ]]; then
        note "Fetched $fetched; expected $STRATA_COMMIT."
        return 1
    fi
    printf '%s\n' "$fetched"
}

# drop_venv_before_layout_move: Strata 0.2.16's setup.sh moves an older
# checkout's .venv into terminal/ (mv .venv terminal/.venv) before it runs
# setup.py. A virtualenv cannot be moved: the launchers pip wrote in it, such
# as cmake, still start with #!<checkout>/.venv/bin/python and no longer run,
# while its record of installed packages says they are there, so setup stops
# with "cmake / ninja not found after installing them". A checkout that brings
# that layout therefore lets setup.sh make a new .venv in terminal/ (it
# reinstalls the Python packages). An upgrade's rollback snapshot, taken
# before the checkout, still holds the old .venv.
drop_venv_before_layout_move() {
    [[ -f $STRATA_DIR/terminal/setup.py && ! -e $STRATA_DIR/terminal/.venv && -e $STRATA_DIR/.venv ]] || return 0
    note "This Strata keeps its Python environment in terminal/; a virtualenv cannot be moved there, so setup makes a new one (the Python packages are installed again)."
    rm -rf -- "$STRATA_DIR/.venv"
}

# Check out a commit that is already in the local repository (no network).
checkout_local() {
    as_service git -C "$STRATA_DIR" checkout -q --detach "$1"
    printf 'Strata source commit: %s\n' "$(git_root rev-parse HEAD)"
    drop_venv_before_layout_move
}

probe_setup_help() {
    # setup.sh creates its .venv on first use, then prints argparse help.
    SETUP_HELP=$(cd "$STRATA_DIR" && as_service bash ./setup.sh --help 2>&1) ||
        die "bash setup.sh --help failed in $STRATA_DIR:"$'\n'"$SETUP_HELP"
    validate_setup_options
    help_has --build || die 'This Strata checkout has no --build option; an AVX target must build its engine from source.'
}

# Upstream setup runs as the unprivileged service account, so its sudo package
# commands cannot succeed. Choose a toolkit NVIDIA publishes for this CT;
# cuda-toolkit-X-Y does not install a kernel driver.
cuda_toolkit_target() {
    local ID VERSION_ID
    # shellcheck disable=SC1090,SC1091
    . "${STRATA_OS_RELEASE:-/etc/os-release}"
    case $ID:$VERSION_ID in
        ubuntu:22.04) printf 'ubuntu2204 13.0\n' ;;
        ubuntu:24.04) printf 'ubuntu2404 13.0\n' ;;
        debian:12) printf 'debian12 13.0\n' ;;
        debian:13) printf 'debian13 13.1\n' ;;
        *) return 1 ;;
    esac
}

install_cuda_toolkit() {
    local version distro package keyring keyring_url temporary nvcc
    read -r distro version < <(cuda_toolkit_target) || return 1
    [[ -n $distro && -n $version ]] || return 1
    package=cuda-toolkit-${version/./-}
    nvcc=${STRATA_NVCC:-/usr/local/cuda-$version/bin/nvcc}
    keyring=cuda-keyring_1.1-1_all.deb
    keyring_url="https://developer.download.nvidia.com/compute/cuda/repos/$distro/x86_64/$keyring"
    note "Strata needs build tools for a local engine build; installing $package from NVIDIA's $distro repository as root."
    apt-get update
    apt-get install -y ca-certificates curl build-essential
    temporary=$(mktemp "${TMPDIR:-/tmp}/strata-cuda-keyring.XXXXXX.deb")
    if ! curl -fsSL --retry 3 -o "$temporary" "$keyring_url"; then
        rm -f -- "$temporary"
        die "Could not download NVIDIA's CUDA keyring from $keyring_url."
    fi
    if ! dpkg -i "$temporary"; then
        rm -f -- "$temporary"
        die "Could not install NVIDIA's CUDA keyring for $distro."
    fi
    rm -f -- "$temporary"
    apt-get update
    apt-cache show "$package" >/dev/null 2>&1 ||
        die "NVIDIA's $distro repository does not offer $package."
    apt-get install -y "$package"
    [[ -x $nvcc ]] || die "$package installed but $nvcc is missing."
    "$nvcc" --version | grep -Fq "release $version" ||
        die "$nvcc does not report CUDA $version after installing $package."
    as_service nvidia-smi -L >/dev/null || die 'NVIDIA GPU access failed after the CUDA toolkit install.'
    note "CUDA $version toolkit is ready; retrying Strata setup as $SERVICE_USER."
}

# --- The engine, compiled for a CPU without AVX2 -------------------------------
# Strata's setup.sh --build compiles the engine of the Qwen3.8-Flash-Next and
# Qwen3.6 families, and honours STRATA_ISA_FLOOR there. The Qwen4 family runs on
# an engine of its own (model shape q4_lite, component strata-q4-lite) that
# setup never compiles: it downloads the ready-made one, which needs AVX2. So
# this script compiles that engine with Strata's own release script, puts the
# package where Strata looks for engines, and keeps setup from replacing it.

# avx_engine_route FAMILY: how FAMILY's engine is compiled for this CPU: here
# (q4_lite) or by setup.sh --build (setup). Fails for the families whose engine
# this target cannot compile for a CPU without AVX2.
avx_engine_route() {
    case $(strata_family_engine "$1" 2>/dev/null) in
        qwen4) echo q4_lite ;;
        flash|q36) echo setup ;;
        *) return 1 ;;
    esac
}
builds_q4_engine() { [[ $(avx_engine_route "$STRATA_FAMILY") == q4_lite ]]; }

# avx_cuda_archs: the compute capabilities (75, 86, ...) of this CT's GPUs the
# engine is compiled for, joined by ";". Fails without one of 7.5 or newer.
avx_cuda_archs() {
    local cap archs
    archs=$(nvidia-smi --query-gpu=compute_cap --format=csv,noheader 2>/dev/null |
        while IFS= read -r cap; do
            cap=${cap//[[:space:]]/}
            [[ $cap =~ ^([0-9]+)\.([0-9])$ ]] || continue
            cap=${BASH_REMATCH[1]}${BASH_REMATCH[2]}
            (( cap < 75 )) || printf '%s\n' "$cap"
        done | sort -un | paste -sd';')
    [[ -n $archs ]] && printf '%s\n' "$archs"
}

# q4_engine_key: what the installed engine must have been compiled from and for.
# Raise recipe when the build below changes, so existing CTs compile again.
q4_engine_key() {
    printf 'recipe=1\ncommit=%s\narchs=%s\ncuda=%s\nvision=%s\n' "$(git_root rev-parse HEAD)" "$(avx_cuda_archs)" \
        "$(cuda_toolkit_target | cut -d' ' -f2)" "$( [[ $STRATA_VISION == no ]] && echo no || echo yes )"
}
# q4_engine_current: is the engine for this commit, GPU and toolkit installed?
q4_engine_current() {
    local -a manifests=("$STRATA_COMPONENTS_DIR"/shapes/q4_lite/engine/*/engine-component.json)
    [[ ${#manifests[@]} == 1 && -f ${manifests[0]} && -f $STRATA_COMPONENTS_DIR/osr-build ]] &&
        [[ $(q4_engine_key) == "$(< "$STRATA_COMPONENTS_DIR/osr-build")" ]]
}

# build_q4_engine: compile strata-q4-lite with STRATA_ISA_FLOOR=avx for this
# CT's GPUs and install it as the only q4_lite engine in STRATA_COMPONENTS_DIR.
# That folder is inside the checkout, so an upgrade's snapshot and rollback
# cover the engine too. Runs after probe_setup_help, which makes setup's venv.
build_q4_engine() {
    local archs version nvcc toolkit python script work place last real arch package
    local -a packages=()
    if q4_engine_current; then
        note 'The AVX build of the Qwen4 engine is already installed for this commit and GPU.'
        return 0
    fi
    script=$STRATA_DIR/tools/packaging/build_cuda_linux.sh
    [[ -f $script && -f $STRATA_DIR/engine/include/strata/core/geometries/q4_lite.hpp ]] ||
        die "This Strata checkout cannot compile the Qwen4 engine (no ${script#"$STRATA_DIR"/} or q4_lite geometry). Pin STRATA_COMMIT to a release that has them."
    archs=$(avx_cuda_archs) || die 'The Qwen4 engine needs an NVIDIA GPU with compute capability 7.5 or newer (RTX 20 or later).'
    version=$(cuda_toolkit_target | cut -d' ' -f2)
    [[ -n $version ]] || die 'No CUDA toolkit is known for this distribution; use Debian 12/13 or Ubuntu 22.04/24.04.'
    nvcc=${STRATA_NVCC:-/usr/local/cuda-$version/bin/nvcc}
    if [[ ! -x $nvcc ]] || ! command -v g++ >/dev/null; then install_cuda_toolkit; fi
    toolkit=${nvcc%/bin/nvcc}
    python=$(setup_home)/.venv/bin/python
    [[ -x $python ]] || die "Strata's Python environment is missing: $python"
    # From the checkout: the service account cannot read the directory root is in.
    (cd "$STRATA_DIR" && as_service "$python" -m pip install -q -r "$(setup_home)/requirements-build.txt") ||
        die 'Could not install CMake and Ninja (requirements-build.txt) in the Strata Python environment.'
    work=$STRATA_DATA_DIR/avx-build
    # Compiled afresh: CMake caches the toolkit, the CPU floor and ggml's options.
    rm -rf -- "$work"
    as_service mkdir -p "$work"
    note "Compiling Strata's Qwen4 engine for an AVX CPU and compute capability $archs with CUDA $version. Allow 10 to 40 minutes, once per Strata version."
    if [[ $STRATA_VISION != no ]]; then
        # The release script compiles the picture reader for AVX2 only, so it is
        # compiled here first; the script then packs the one it finds.
        last=${archs##*;} real=''
        for arch in ${archs//;/ }; do real+="${real:+;}$arch-real"; done
        (cd "$STRATA_DIR" && as_service env PATH="${python%/*}:${nvcc%/*}:$PATH" cmake -G Ninja -S "$(setup_home)/tools/vision" -B "$work/vision" \
            -DCMAKE_BUILD_TYPE=Release -DSTRATA_VISION_CUDA=ON -DSTRATA_PORTABLE=OFF -DSTRATA_ISA_FLOOR=avx \
            "-DCMAKE_CUDA_ARCHITECTURES=$real;$last-virtual" "-DCMAKE_CUDA_COMPILER=$nvcc" \
            -DCMAKE_BUILD_WITH_INSTALL_RPATH=ON "-DCMAKE_INSTALL_RPATH=\$ORIGIN") ||
            die 'Could not configure the picture reader (strata-vision).'
        (cd "$STRATA_DIR" && as_service env PATH="${python%/*}:${nvcc%/*}:$PATH" cmake --build "$work/vision" --target strata-vision -j "$(nproc)") ||
            die 'Could not compile the picture reader (strata-vision).'
    fi
    # STRATA_CMAKE_EXTRA follows the script's own options, so these win: no
    # AVX2 release baseline (STRATA_PORTABLE), and no Hy4-Flash engine beside it.
    (cd "$STRATA_DIR" && as_service env PATH="${python%/*}:${nvcc%/*}:$PATH" CUDA_HOME="$toolkit" PYTHON="$python" \
        SHAPE=q4_lite VARIANT=cuda13 ARCHS="$archs" BUILD="$work/engine" OUT="$work/out" \
        BUILD_VISION=0 BUILD_VISION_DIR="$work/vision" STRATA_KEEP_SYMBOLS=0 TMPDIR="$work" \
        STRATA_CMAKE_EXTRA='-DSTRATA_PORTABLE=OFF -DSTRATA_ISA_FLOOR=avx -DSTRATA_BUILD_HY4_FLASH=OFF -DGGML_CCACHE=OFF' \
        sh "$script") || die "Could not compile Strata's Qwen4 engine for AVX."
    # The script would build an AVX2 engine if a later version stopped honouring
    # the floor; what CMake recorded says which one this is.
    grep -Eq '^STRATA_ISA_FLOOR:[A-Z]+=avx$' "$work/engine/CMakeCache.txt" &&
        grep -Eq '^STRATA_PORTABLE:[A-Z]+=OFF$' "$work/engine/CMakeCache.txt" ||
        die 'The Qwen4 engine was not configured for an AVX CPU (STRATA_ISA_FLOOR=avx); it is not installed.'
    for package in "$work"/out/*/engine-component.json; do
        [[ ! -f $package ]] || packages+=("${package%/*}")
    done
    (( ${#packages[@]} == 1 )) || die "Expected one engine package in $work/out, found ${#packages[@]}."
    place=$STRATA_COMPONENTS_DIR/shapes/q4_lite/engine
    rm -rf -- "$STRATA_COMPONENTS_DIR/osr-build" "$STRATA_COMPONENTS_DIR/shapes/q4_lite"
    as_service mkdir -p "$place"
    as_service mv -- "${packages[0]}" "$place/"
    q4_engine_key > "$STRATA_COMPONENTS_DIR/osr-build"
    rm -rf -- "$work"
    note "The AVX build of the Qwen4 engine is installed: $place/${packages[0]##*/}"
}

# engine_env: for the Qwen4 family, the variables that make setup and the
# server use the engine compiled above. Setup asks Strata's update feed for a
# newer engine on every run; a feed it cannot read makes it keep the installed
# one (and stop, rather than download, when there is none).
engine_env() {
    if ! builds_q4_engine; then return 0; fi
    printf 'STRATA_COMPONENTS_DIR=%s\n' "$STRATA_COMPONENTS_DIR"
    printf 'STRATA_UPDATE_FEED=%s\n' "$STRATA_COMPONENTS_DIR/no-feed"
}

run_setup() {
    local -a args setup_env
    local setup_log marker attempt sudo_guard
    if builds_q4_engine; then build_q4_engine; fi
    mapfile -t setup_env < <(engine_env)
    mapfile -t args < <(setup_args)
    setup_log=$(mktemp "$STRATA_ETC_DIR/setup-output.XXXXXX")
    # A second in the past, so a launcher written in the same second still
    # counts as newer on filesystems with coarse timestamps.
    marker=$(mktemp "$STRATA_ETC_DIR/setup-start.XXXXXX")
    touch -d "@$(( $(date +%s) - 1 ))" "$marker"
    # Upstream calls sudo when a build needs system packages. The service user
    # has no sudo password. Shadow sudo for this setup invocation so it fails
    # promptly without detaching the build from the caller's terminal.
    sudo_guard=$(mktemp -d /tmp/strata-sudo-guard.XXXXXX)
    cat > "$sudo_guard/sudo" <<'NO_SUDO'
#!/bin/sh
printf 'strata-target: upstream setup requested sudo; the target installer will provision build tools as root.\n' >&2
exit 1
NO_SUDO
    chmod 0755 "$sudo_guard" "$sudo_guard/sudo"
    for attempt in 1 2; do
        if help_has --api-key; then
            printf '+ bash setup.sh %s --api-key [redacted]\n' "${args[*]}"
            if (cd "$STRATA_DIR" && umask 027 && as_service env STRATA_ISA_FLOOR=avx "${setup_env[@]}" PATH="$sudo_guard:$PATH" bash ./setup.sh "${args[@]}" --api-key "$api_key") 2>&1 | tee "$setup_log"; then
                break
            fi
        else
            note "WARNING: this Strata checkout has no --api-key option; its API is unauthenticated."
            printf '+ bash setup.sh %s\n' "${args[*]}"
            if (cd "$STRATA_DIR" && umask 027 && as_service env STRATA_ISA_FLOOR=avx "${setup_env[@]}" PATH="$sudo_guard:$PATH" bash ./setup.sh "${args[@]}") 2>&1 | tee "$setup_log"; then
                break
            fi
        fi
        # The message's list of systems grows between releases ("... on Ubuntu
        # 22.04 / 24.04 only", later "... and Debian 12 / 13 only"): match its start.
        if (( attempt == 1 )) &&
            { grep -Fq 'the CUDA Toolkit can be installed automatically on Ubuntu' "$setup_log" ||
              grep -Fq 'strata-target: upstream setup requested sudo' "$setup_log"; } &&
            cuda_toolkit_target >/dev/null; then
            install_cuda_toolkit
            continue
        fi
        rm -f "$setup_log" "$marker" "$sudo_guard/sudo"
        rmdir "$sudo_guard"
        return 1
    done
    if ! select_run_script "$setup_log" "$marker"; then
        rm -f "$setup_log" "$marker" "$sudo_guard/sudo"
        rmdir "$sudo_guard"
        return 1
    fi
    rm -f "$setup_log" "$marker" "$sudo_guard/sudo"
    rmdir "$sudo_guard"
}

# Serialize real runs before reading saved settings. Keep the descriptor open
# for the entire installer; never unlink the lock file while another run may
# be waiting on its inode. Dry runs do not write or take the lock.
acquire_install_lock() {
    (( dry_run )) && return 0
    [[ $EUID -eq 0 ]] || die 'Run as root inside the Strata LXC.'
    [[ $STRATA_ETC_DIR =~ ^/[A-Za-z0-9._/-]+$ && $STRATA_ETC_DIR != *..* ]] || die 'Invalid STRATA_ETC_DIR.'
    local previous_umask lock_directory
    lock_directory=$(realpath -m -- "$STRATA_ETC_DIR") || return 1
    previous_umask=$(umask)
    umask 077
    exec {install_lock_fd}>>"$lock_directory.lock"
    umask "$previous_umask"
    flock -n "$install_lock_fd" || die 'Another Strata installer is already running (or a process it started still holds the lock).'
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
    install -d -m 0700 "$STRATA_ETC_DIR"
    # Persist a newly created record directory before relying on its checkpoint.
    sync -- "$STRATA_ETC_DIR/.." || return 1
    local temporary
    temporary=$(stage_record "$STRATA_ETC_DIR/pending-env" settings_env) || return 1
    if ! publish_record "$temporary" "$STRATA_ETC_DIR/pending-env"; then
        rm -f -- "$temporary"
        return 1
    fi
}

save_settings() {
    local fingerprint_temporary env_temporary
    fingerprint_temporary=$(stage_record "$STRATA_ETC_DIR/installed-settings" settings_fingerprint) || return 1
    if ! env_temporary=$(stage_record "$STRATA_ETC_DIR/installed-env" settings_env); then
        rm -f -- "$fingerprint_temporary"
        return 1
    fi
    # Prepare both records before publishing either. Each rename publishes a
    # complete record. installed-env (the settings every rerun starts from) goes
    # first and the fingerprint (the "nothing to do" marker) last: interrupted
    # between the two, the next run has the new settings and an old marker, so
    # it re-applies them once instead of reverting to the previous settings.
    if ! publish_record "$env_temporary" "$STRATA_ETC_DIR/installed-env" ||
        ! publish_record "$fingerprint_temporary" "$STRATA_ETC_DIR/installed-settings"; then
        rm -f -- "$fingerprint_temporary" "$env_temporary"
        return 1
    fi
    # installed.service was written by an earlier revision and is not used.
    rm -f -- "$STRATA_ETC_DIR/installed.service" "$STRATA_ETC_DIR/pending-env" || return 1
    sync -- "$STRATA_ETC_DIR"
}

ensure_api_key() {
    install -d -m 0700 "$STRATA_ETC_DIR"
    # A key write killed mid-way leaves its staging file (holding a key) even
    # when a key is in place by now; never keep such copies around.
    rm -f -- "$STRATA_ETC_DIR/api-key".?????? || return 1
    if [[ ! -s $STRATA_ETC_DIR/api-key ]]; then
        local temporary
        temporary=$(stage_record "$STRATA_ETC_DIR/api-key" openssl rand -hex 32) || return 1
        if ! publish_record "$temporary" "$STRATA_ETC_DIR/api-key"; then
            rm -f -- "$temporary"
            return 1
        fi
    fi
    chmod 0600 "$STRATA_ETC_DIR/api-key"
    sync -- "$STRATA_ETC_DIR/api-key" "$STRATA_ETC_DIR" || return 1
    api_key=$(< "$STRATA_ETC_DIR/api-key")
}

# Unchanged since the last successful install or upgrade, and serving?
nothing_to_do() {
    [[ -f $STRATA_ETC_DIR/installed-settings ]] &&
        [[ $(settings_fingerprint) == "$(< "$STRATA_ETC_DIR/installed-settings")" ]] &&
        cmp -s "$source_dir/strata.service" "$UNIT_DIR/strata.service" &&
        { ! builds_q4_engine || q4_engine_current; } &&
        systemctl is-active --quiet strata.service &&
        probe_health
}

# apply_drafting: after setup, the run config's "drafting" for STRATA_MTP and
# STRATA_DRAFTER where the server reads the drafter there (the flash, hy4 and
# qwen4 engines; strata_drafting_value), and for DFlash2 on a flash family or
# Qwen4 its drafter (`strata drafting fetch`: setup's --drafter dflash2 skips the MTP
# layer's download but leaves this fetch to the app). Setup keeps a key it
# does not write itself, so auto after a value this target wrote (the last
# good install's record) removes that value; a value Strata's own app wrote
# stays. Runs as the service account, inside the rollback-protected path.
apply_drafting() {
    local want previous engine
    local -a parts
    want=$(strata_drafting_value "$STRATA_MTP" "$STRATA_DRAFTER")
    previous=$(strata_drafting_value "$(strata_recorded STRATA_MTP)" "$(strata_recorded STRATA_DRAFTER)")
    [[ $(strata_recorded STRATA_FAMILY) == "$STRATA_FAMILY" ]] || previous=''
    engine=$(strata_family_engine "$STRATA_FAMILY" 2>/dev/null) || engine=''
    [[ -n $want || -n $previous || ( $STRATA_DRAFTER == dflash2 && $engine =~ ^(flash|qwen4)$ ) ]] || return 0
    mapfile -t parts < <(launcher_parts "$run_script")
    if (( ${#parts[@]} != 3 )) || [[ ! -f ${parts[2]} ]]; then
        printf 'Error: cannot find the run config in %s to set its drafter.\n' "$run_script" >&2
        return 1
    fi
    as_service "${parts[0]}" -I - "${parts[2]}" "${want:-auto}" "${previous:-auto}" <<'PY' || return 1
import json, os, sys, tempfile
path, want, previous = sys.argv[1:4]
with open(path, encoding="utf-8-sig") as f:
    cfg = json.load(f)
if want != "auto":
    if cfg.get("drafting") == want:
        sys.exit(0)
    cfg["drafting"] = want
elif previous != "auto" and cfg.get("drafting") == previous:
    del cfg["drafting"]
else:
    sys.exit(0)
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".drafting.")
with os.fdopen(fd, "w", encoding="utf-8") as f:
    json.dump(cfg, f, indent=2)
    f.write("\n")
os.chmod(tmp, os.stat(path).st_mode & 0o7777)
os.replace(tmp, path)
print(f"Run config {path}: drafting {want if want != 'auto' else 'back to Auto'}.")
PY
    if [[ $STRATA_DRAFTER == dflash2 && $engine =~ ^(flash|qwen4)$ ]]; then
        printf '+ strata drafting fetch --config %s --mode dflash2 --if-needed\n' "${parts[2]}"
        (cd "${parts[1]}" && as_service "${parts[0]}" strata.py drafting fetch --config "${parts[2]}" \
            --mode dflash2 --if-needed) || { printf 'Error: the DFlash2 drafter could not be fetched.\n' >&2; return 1; }
    fi
}

write_unit() {
    start_env > "$STRATA_ETC_DIR/strata.env"
    chmod 0644 "$STRATA_ETC_DIR/strata.env"
    install -m 0644 "$source_dir/strata.service" "$UNIT_DIR/strata.service"
    systemctl daemon-reload
}

# Upstream answers /health without a key. A 200 alone is insufficient: the
# response can report loaded=false while the engine is still coming up.
probe_health() {
    curl -fsS --max-time 5 "http://127.0.0.1:${STRATA_PORT}/health" 2>/dev/null |
        python3 -c 'import json,sys; h=json.load(sys.stdin); sys.exit(0 if h.get("status") == "ok" and h.get("loaded") is True else 1)' \
            >/dev/null 2>&1
}

wait_ready() {
    local deadline=$(( SECONDS + STRATA_READY_TIMEOUT ))
    while (( SECONDS < deadline )); do
        probe_health && return 0
        if systemctl is-failed --quiet strata.service; then
            note "strata.service failed; see journalctl -u strata."
            return 1
        fi
        sleep 5
    done
    note "Strata has not answered on port $STRATA_PORT within ${STRATA_READY_TIMEOUT}s; see journalctl -u strata."
    return 1
}

ensure_service_user() {
    local node group gid
    getent group "$SERVICE_USER" >/dev/null || groupadd --system "$SERVICE_USER"
    id -u "$SERVICE_USER" >/dev/null 2>&1 ||
        useradd --system --gid "$SERVICE_USER" --home-dir "$STRATA_DATA_DIR" \
            --no-create-home --shell /usr/sbin/nologin "$SERVICE_USER"
    # GPU access: join each passed-through node's non-root group. A root-group
    # node may still be usable when the service account itself has read/write
    # access (for example mode 0666); never add the account to group root.
    # The account joins video (gid 44, provision-lxc.sh's GPU_GID default)
    # anyway, so the service keeps its GPU when the mapping is later tightened
    # to gid=44,mode=0660 and the CT restarts.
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
    # A complete installation uses the upgrade path on a normal rerun too, so
    # the service is stopped and the previous commit can be restored on failure.
    if [[ -d $STRATA_DIR/.git && -f $UNIT_DIR/strata.service ]]; then
        do_upgrade
        return
    fi
    write_pending
    run apt-get update
    run env DEBIAN_FRONTEND=noninteractive apt-get install -y ca-certificates curl git openssl python3 python3-venv python3-pip
    if (( dry_run )); then
        printf '+ create the %s service account; add it to the groups of %s\n' "$SERVICE_USER" "$GPU_NODES"
        printf '+ git fetch --depth 1 %s %s into %s (as %s)\n' "$STRATA_URL" "${STRATA_COMMIT:-$STRATA_REF}" "$STRATA_DIR" "$SERVICE_USER"
        printf '+ bash setup.sh --help: keep only the options this checkout supports\n'
        if builds_q4_engine; then
            printf '+ install NVIDIA CUDA toolkit as root (13.0 on Ubuntu/Debian 12, 13.1 on Debian 13) and CMake/Ninja in the Strata venv\n'
            printf '+ SHAPE=q4_lite STRATA_CMAKE_EXTRA="-DSTRATA_PORTABLE=OFF -DSTRATA_ISA_FLOOR=avx ..." sh tools/packaging/build_cuda_linux.sh: compile the Qwen4 engine for this GPU into %s\n' "$STRATA_COMPONENTS_DIR"
        fi
        printf '+ STRATA_ISA_FLOOR=avx bash setup.sh --setup --no-start --build --yes [--no-browser] [--family %s] --model %s [--context %s] %s[--vision %s] --host 0.0.0.0 --port %s [--data-dir %s] --api-key [redacted]\n' \
            "$STRATA_FAMILY" "$STRATA_MODEL" "$STRATA_CONTEXT" "$(strata_kv_passed && printf '[--kv %s] ' "$STRATA_KV")" \
            "$STRATA_VISION" "$STRATA_PORT" "$STRATA_DATA_DIR"
        printf '+ if setup needs a local engine build: install NVIDIA CUDA toolkit as root (13.0 on Ubuntu/Debian 12, 13.1 on Debian 13), then retry setup once\n'
        if [[ $STRATA_MTP != auto || $STRATA_DRAFTER != auto ]]; then
            printf '+ drafting %s, drafter %s: setup gets [%s]%s\n' "$STRATA_MTP" "$STRATA_DRAFTER" \
                "$(strata_drafter_args | paste -sd' ')" \
                "$(value=$(strata_drafting_value "$STRATA_MTP" "$STRATA_DRAFTER") && [[ -n $value ]] &&
                    printf '; the run config gets "drafting": "%s"' "$value")"
        fi
        printf '+ verify setup generated run-<model>.sh; write %s/strata.env (%sSTRATA_RUN_SCRIPT) and %s/strata.service\n' \
            "$STRATA_ETC_DIR" "$( [[ $STRATA_MESSAGE_CACHE == true ]] && printf 'STRATA_CACHE_MESSAGE_BOUNDARY=1, ' )" "$UNIT_DIR"
        run systemctl enable strata.service
        run systemctl restart strata.service
        printf '+ wait for http://127.0.0.1:%s/health to report loaded=true (up to %ss)\n' "$STRATA_PORT" "$STRATA_READY_TIMEOUT"
        return 0
    fi
    ensure_api_key
    ensure_service_user
    install -d -m 0700 "$STRATA_ETC_DIR"
    install -d -o "$SERVICE_USER" -g "$SERVICE_USER" -m 0750 "$STRATA_DATA_DIR"
    if [[ -d $STRATA_DIR/.git ]]; then
        verify_source_origin
        # Earlier versions of this script installed as root: hand the tree over.
        chown -R "$SERVICE_USER:$SERVICE_USER" "$STRATA_DIR" "$STRATA_DATA_DIR"
        printf 'Resuming the incomplete Strata checkout at %s.\n' "$STRATA_DIR"
    else
        install -d -o "$SERVICE_USER" -g "$SERVICE_USER" -m 0755 "$STRATA_DIR"
    fi
    local target
    target=$(fetch_target) || die "Could not fetch $STRATA_URL ${STRATA_COMMIT:-$STRATA_REF}."
    checkout_local "$target"
    probe_setup_help
    run_setup
    apply_drafting
    write_unit
    systemctl enable strata.service
    systemctl restart strata.service
    wait_ready || die 'Strata did not become ready.'
    save_settings
}

# Check out COMMIT (already local) and bring the service up on it. Runs in a
# subshell with errexit, so any failure returns non-zero to the caller.
apply_checkout() {
    set -e
    checkout_local "$1"
    probe_setup_help
    run_setup
    apply_drafting
    write_unit
    systemctl restart strata.service
    wait_ready
}

# Keep a complete runnable checkout at its original absolute path on rollback.
# Models in the separate data directory are not copied. Stop the service before
# taking this snapshot so configs, venv and binaries form one consistent state.
snapshot_runtime() {
    # Snapshots of an earlier revision lived in $STRATA_ETC_DIR.
    rm -f -- "$STRATA_ETC_DIR/rollback-runtime.tar" "$STRATA_ETC_DIR/rollback-runtime.tar.new" "$STRATA_ETC_DIR/rollback.service" "$STRATA_ETC_DIR/rollback.env"
    install -d -m 0700 "$STRATA_STATE_DIR"
    (umask 077
     tar -C "$STRATA_DIR" --exclude='./.git' -cpf "$STRATA_STATE_DIR/rollback-runtime.tar.new" . &&
     mv -f -- "$STRATA_STATE_DIR/rollback-runtime.tar.new" "$STRATA_STATE_DIR/rollback-runtime.tar") || {
        rm -f -- "$STRATA_STATE_DIR/rollback-runtime.tar.new"
        return 1
    }
    cp -p -- "$UNIT_DIR/strata.service" "$STRATA_STATE_DIR/rollback.service" || return 1
    cp -p -- "$STRATA_ETC_DIR/strata.env" "$STRATA_STATE_DIR/rollback.env"
}

# clear_snapshot: drop the snapshot once it is no longer needed (after a
# successful upgrade or rollback). A failed rollback keeps it for inspection.
clear_snapshot() {
    rm -f -- "$STRATA_STATE_DIR/rollback-runtime.tar" "$STRATA_STATE_DIR/rollback-runtime.tar.new" "$STRATA_STATE_DIR/rollback.service" "$STRATA_STATE_DIR/rollback.env"
}

# restore_probe_settings: the port from the fingerprint, for installs made
# before installed-env existed.
restore_probe_settings() {
    local port
    port=$(sed -n 's/^port=//p' "$STRATA_ETC_DIR/installed-settings" 2>/dev/null | tail -n1) || true
    if [[ $port =~ ^[1-9][0-9]{0,4}$ ]] && (( port <= 65535 )); then STRATA_PORT=$port; fi
}

# No setup, pip, compiler or model download is invoked on this path. The
# caller has set the settings the previous runtime ran with (wait_ready uses
# its port).
restore_runtime() {
    set -e
    [[ $STRATA_DIR != / && -d $STRATA_DIR/.git && -s $STRATA_STATE_DIR/rollback-runtime.tar ]]
    as_service git -C "$STRATA_DIR" reset -q --hard "$1"
    find "$STRATA_DIR" -mindepth 1 -maxdepth 1 ! -name .git -exec rm -rf -- {} +
    tar -C "$STRATA_DIR" -xpf "$STRATA_STATE_DIR/rollback-runtime.tar"
    install -m 0644 "$STRATA_STATE_DIR/rollback.service" "$UNIT_DIR/strata.service"
    cp -p -- "$STRATA_STATE_DIR/rollback.env" "$STRATA_ETC_DIR/strata.env"
    systemctl daemon-reload
    systemctl restart strata.service
    wait_ready
}

do_upgrade() {
    if (( dry_run )); then
        printf '+ git fetch --depth 1 %s %s (before anything is stopped; a failed fetch changes nothing)\n' \
            "$STRATA_URL" "${STRATA_COMMIT:-$STRATA_REF}"
        printf '+ same commit, settings and unit, and /health healthy: nothing to do\n'
        printf '+ otherwise: record the current commit; systemctl stop strata.service; checkout; setup.sh --setup --no-start ...; restart; wait for /health loaded=true\n'
        printf '+ on failure: check out the previous commit locally (no network) and restore its runnable checkout, launcher and unit without setup or downloads (%s/rollback-runtime.tar, removed afterwards)\n' "$STRATA_STATE_DIR"
        return 0
    fi
    [[ -d $STRATA_DIR/.git && -f $UNIT_DIR/strata.service ]] ||
        die "No Strata installation at $STRATA_DIR; run without --upgrade first."
    verify_source_origin
    ensure_api_key
    ensure_service_user
    chown -R "$SERVICE_USER:$SERVICE_USER" "$STRATA_DIR" "$STRATA_DATA_DIR"
    local previous target rc
    previous=$(git_root rev-parse HEAD)
    # Keep the running commit reachable so rollback never needs the network.
    as_service git -C "$STRATA_DIR" update-ref refs/strata/previous "$previous"
    target=$(fetch_target) ||
        die "Could not fetch $STRATA_URL ${STRATA_COMMIT:-$STRATA_REF}; Strata was not stopped or changed."
    if [[ $target == "$previous" ]] && nothing_to_do; then
        # A matching legacy fingerprint is sufficient to migrate its records.
        if [[ ! -f $STRATA_ETC_DIR/installed-env ]]; then
            save_settings
        fi
        printf 'Strata is already at %s with these settings and is healthy; nothing to do.\n' "$previous"
        return 0
    fi
    if [[ $target == "$previous" ]]; then
        printf 'Re-applying Strata %s (settings, unit or health changed).\n' "$previous"
    else
        printf 'Upgrading Strata from %s to %s.\n' "$previous" "$target"
    fi
    upgrade_guard on
    systemctl stop strata.service
    if ! snapshot_runtime; then
        note 'Could not snapshot the previous runtime; no upgrade was applied.'
        (load_settings "$STRATA_ETC_DIR/installed-env" || restore_probe_settings
         systemctl restart strata.service; wait_ready) ||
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
        printf 'Strata is running %s.\n' "$(git_root rev-parse HEAD)"
        upgrade_guard off
        return 0
    fi
    note "Upgrade failed; returning to $previous."
    upgrade_guard rollback
    systemctl stop strata.service || true
    # The settings the previous runtime ran with: the record of the last good
    # install (the fingerprint's port for older installs). wait_ready checks
    # the restored service on that port.
    if load_settings "$STRATA_ETC_DIR/installed-env"; then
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
        : > "$STRATA_STATE_DIR/rollback-failed" || true
        die "Rollback to $previous failed too; inspect journalctl -u strata and $STRATA_DIR; the snapshot is kept in $STRATA_STATE_DIR."
    fi
    clear_snapshot
    die "Upgrade failed; Strata is running $previous again."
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
# The family catalog: default sizes and KV cache formats, which the saved
# settings are checked against (pushed beside this script by provision-lxc.sh
# and upgrade-all.sh).
families_file=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/families.sh
[[ -r $families_file ]] || die "Missing $families_file (push it beside install-target.sh)."
# shellcheck source=families.sh
source "$families_file"
acquire_install_lock
saved_settings
# A failed rollback keeps the last good runtime in $STRATA_STATE_DIR; an upgrade
# would snapshot over it and an unchanged run would hide it, so stop until
# someone has looked (see the README).
if (( ! dry_run )) && [[ -e $STRATA_STATE_DIR/rollback-failed ]]; then
    die "A rollback failed earlier; the previous runtime is kept in $STRATA_STATE_DIR. Inspect or restore it, then delete $STRATA_STATE_DIR/rollback-failed and rerun."
fi
# A fresh invocation without a commit or ref uses the tested source. An
# explicit ref, or an explicitly empty commit, keeps branch-based upgrades
# available without silently following an upstream change by default.
STRATA_DEFAULT_COMMIT=69332f62ec804194c8c32070e49c8bf4610a96a8
if [[ ! ${STRATA_COMMIT+x} && ! ${STRATA_REF+x} ]]; then
    STRATA_COMMIT=$STRATA_DEFAULT_COMMIT
else
    STRATA_COMMIT=${STRATA_COMMIT:-}
fi
STRATA_REF=${STRATA_REF:-main}
STRATA_FAMILY=${STRATA_FAMILY:-qwen4-35b-a3b}
# Default model and KV cache per family (families.sh). A family the catalog
# does not list (one a newer pin adds) needs STRATA_MODEL; its cache defaults
# to int8, as before families.sh.
[[ $STRATA_FAMILY =~ ^[a-z][a-z0-9._-]{0,31}$ ]] || die 'Invalid STRATA_FAMILY.'
if [[ -z ${STRATA_MODEL:-} ]]; then
    if [[ $STRATA_FAMILY == qwen4-35b-a3b ]]; then STRATA_MODEL=UD-IQ4_XS
    else
        STRATA_MODEL=$(strata_family_default "$STRATA_FAMILY") ||
            die "families.sh has no default size for STRATA_FAMILY=$STRATA_FAMILY; set STRATA_MODEL too."
    fi
fi
STRATA_CONTEXT=${STRATA_CONTEXT:-131072}
STRATA_PARALLEL=${STRATA_PARALLEL:-1}
STRATA_KV=${STRATA_KV:-$(strata_kv_default "$STRATA_FAMILY")}
STRATA_MTP=${STRATA_MTP:-auto}
STRATA_DRAFTER=${STRATA_DRAFTER:-auto}
STRATA_MESSAGE_CACHE=${STRATA_MESSAGE_CACHE:-false}
STRATA_VISION=${STRATA_VISION:-no}
STRATA_PORT=${STRATA_PORT:-8080}
STRATA_READY_TIMEOUT=${STRATA_READY_TIMEOUT:-900}
STRATA_ALLOW_NO_KEY=${STRATA_ALLOW_NO_KEY:-false}
[[ $STRATA_REF =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ && $STRATA_REF != HEAD && $STRATA_REF != *..* ]] || die 'Invalid STRATA_REF.'
[[ -z $STRATA_COMMIT || $STRATA_COMMIT =~ ^[0-9a-fA-F]{40}$ ]] || die 'Invalid STRATA_COMMIT.'
# The families are checked against setup.sh --help choices once it is fetched.
validate_settings
[[ $STRATA_READY_TIMEOUT =~ ^[1-9][0-9]{0,5}$ ]] || die 'Invalid STRATA_READY_TIMEOUT.'
avx_engine_route "$STRATA_FAMILY" >/dev/null ||
    die "strata-avx cannot compile the $STRATA_FAMILY family's engine for a CPU without AVX2 (Strata only offers it ready-made or for AVX2). Choose qwen4-35b-a3b, qwen, swift, coder, unsloth, gyro, nvfp4, qwen36 or ornith."
for path_var in STRATA_COMPONENTS_DIR STRATA_DIR STRATA_DATA_DIR STRATA_ETC_DIR STRATA_STATE_DIR UNIT_DIR; do
    [[ ${!path_var} =~ ^/[A-Za-z0-9._/-]+$ && ${!path_var} != *..* ]] || die "Invalid $path_var."
done
[[ $SERVICE_USER =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die 'Invalid SERVICE_USER.'

source_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
[[ -r $source_dir/strata.service ]] || die "Missing $source_dir/strata.service"
SETUP_HELP=''
api_key='[generated inside CT]'
if (( ! dry_run )); then
    [[ $EUID -eq 0 ]] || die 'Run as root inside the Strata LXC.'
    grep -qm1 -w avx /proc/cpuinfo || die 'strata-avx needs a host CPU with AVX exposed to the CT.'
    if [[ -e $STRATA_DIR && ! -d $STRATA_DIR/.git ]] && [[ -n $(ls -A "$STRATA_DIR" 2>/dev/null) ]]; then
        die "$STRATA_DIR exists but is not a Git checkout; inspect it before continuing."
    fi
    command -v nvidia-smi >/dev/null || die 'nvidia-smi is missing; install host-matched guest NVIDIA userspace first.'
    nvidia-smi -L || die 'NVIDIA GPU is not accessible inside the CT.'
fi

if [[ $mode == upgrade ]]; then
    do_upgrade
else
    do_install
fi
printf 'Strata is configured on TCP %s; API key: %s/api-key\n' "$STRATA_PORT" "$STRATA_ETC_DIR"
