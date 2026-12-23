#!/usr/bin/env bash
# Runs inside the dedicated Magnitude LXC (matching NVIDIA userspace first, when
# the CT has an NVIDIA card).
#
#   bash install-target.sh             install or update Magnitude and start it
#   bash install-target.sh --upgrade   move to the tested release (or
#                                      MAGNITUDE_VERSION); roll back on failure
#   bash install-target.sh --model     download and load MAGNITUDE_MODEL
#   bash install-target.sh --dry-run   print the plan; change nothing
#
# Magnitude (https://github.com/magnitudedev/magnitude) is published as signed,
# prebuilt releases. This script does not run its install.sh: it fetches the
# release's CLI-only payload and its inference engine from GitHub, checks both
# against the SHA-256 pinned in magnitude-release.txt, and unpacks them
# root-owned under /opt/magnitude, laid out as in upstream's Docker image.
# Magnitude's own updates are off, so a release changes only through here.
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

MAGNITUDE_RELEASES=https://github.com/magnitudedev/magnitude/releases/download
# Paths are overridable for tests only; the unit file uses the defaults.
MAGNITUDE_DIR=${MAGNITUDE_DIR:-/opt/magnitude}
MAGNITUDE_DATA_DIR=${MAGNITUDE_DATA_DIR:-/var/lib/magnitude}
MAGNITUDE_ETC_DIR=${MAGNITUDE_ETC_DIR:-/etc/magnitude-target}
# Root-only scratch for the pre-upgrade snapshot (removed after use).
MAGNITUDE_STATE_DIR=${MAGNITUDE_STATE_DIR:-/var/lib/magnitude-target}
UNIT_DIR=${UNIT_DIR:-/etc/systemd/system}
CLI_WRAPPER=${CLI_WRAPPER:-/usr/local/bin/magnitude}
VULKAN_ICD_DIR=${VULKAN_ICD_DIR:-/usr/share/vulkan/icd.d}
SERVICE_USER=${SERVICE_USER:-magnitude}
# GPU device nodes whose group the service user joins (glob-expanded).
GPU_NODES=${GPU_NODES:-'/dev/nvidia[0-9]* /dev/nvidiactl /dev/nvidia-uvm'}
DRI_NODES=${DRI_NODES:-'/dev/dri/renderD*'}

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
note() { printf '%s\n' "$*" >&2; }
run() {
    printf '+'; printf ' %q' "$@"; printf '\n'
    if (( ! dry_run )); then "$@"; fi
}
usage() {
    cat <<'USAGE'
Usage: bash install-target.sh [--dry-run] [--upgrade | --model]
Installs a pinned Magnitude release (https://github.com/magnitudedev/magnitude)
and runs `magnitude serve` as the hardened "magnitude" service: an
OpenAI-compatible API at http://<CT>:10100/inference/v1 with a key generated in
the CT. Re-running with the same release, settings and unit, while it is
healthy, does nothing; otherwise it upgrades, and returns to the previous
release, settings and unit if the new one does not come up.

--upgrade needs an existing installation; it is otherwise the same as a rerun.
--model downloads MAGNITUDE_MODEL into a running installation and loads it.
Models already there stay; Magnitude loads whichever a request names.

Reruns keep the settings of the existing installation (installed-env);
explicit, non-empty environment values override them.

Environment:
  MAGNITUDE_VERSION=0.3.49       (tested default. Another release is checked
                                 against the SHA-256 in that release's own
                                 magnitude-release.json)
  MAGNITUDE_PORT=10100
  MAGNITUDE_IDLE_MINUTES=never   (never, or 1-65535: unload a model after that
                                 many minutes without a request)
  MAGNITUDE_WEB_APP=false        (true: Magnitude's browser app at
                                 http://<CT>:10100, signed in to with the key)
  MAGNITUDE_ALLOWED_HOSTS=none   (comma-separated host names clients use for
                                 the CT besides its IP address, or none)
  MAGNITUDE_READY_TIMEOUT=900    (seconds to start, and without any progress
                                 while a model downloads or loads)
Not recorded; used once by an install or --model:
  MAGNITUDE_MODEL=none           (auto: Magnitude's first recommendation for
                                 this CT; an ID of model-select.sh; or a
                                 Hugging Face owner/repo[:QUANT])
  MAGNITUDE_CONTEXT=auto         (that model's context, such as 64k; auto is
                                 the largest that fits)
  MAGNITUDE_DRAFTER=auto         (its speculative-decoding drafter: auto, none,
                                 built-in, or a reference Magnitude takes)
USAGE
}

# Install helpers (sourced by test-install.sh) ---------------------------------

# release_value KEY: KEY of the pinned release (magnitude-release.txt).
release_value() { sed -n "s/^$1=//p" "$source_dir/magnitude-release.txt" | head -n1; }

valid_version() { [[ $1 =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z.-]+)?$ && ${#1} -le 64 ]]; }

# release_url VERSION FILE: releases are tagged @magnitudedev/cli@<version>.
release_url() { printf '%s/%%40magnitudedev%%2Fcli%%40%s/%s\n' "$MAGNITUDE_RELEASES" "$1" "$2"; }

# parse_release_manifest VERSION: the release.txt lines of VERSION from its
# magnitude-release.json on stdin. Fails unless every value has its form.
parse_release_manifest() {
    python3 -I -c '
import json, re, sys
version = sys.argv[1]
try:
    release = json.load(sys.stdin)
except ValueError:
    sys.exit("no manifest for Magnitude " + version + " (does that release exist?)")
if release.get("version") != version or release.get("tag") != "@magnitudedev/cli@" + version:
    sys.exit("the manifest is for another release")
if not re.fullmatch(r"[0-9a-f]{40}", release.get("sourceCommit", "")):
    sys.exit("the manifest names no source commit")
found = {item.get("id"): item for item in release["artifacts"]}
out = ["version=" + version, "source_commit=" + release["sourceCommit"]]
for name, key in (("cli", "cli-only-linux-x64-gnu"), ("engine", "icn-base-linux-x64-gnu")):
    item = found.get(key) or sys.exit("the release has no " + key)
    size = item.get("bytes")
    if (not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*\.tar\.gz", item.get("filename", ""))
            or not re.fullmatch(r"[0-9a-f]{64}", item.get("sha256", ""))
            or type(size) is not int or not 0 < size <= 2147483648):
        sys.exit("the manifest entry " + key + " is not usable")
    out += [name + "_file=" + item["filename"], name + "_bytes=" + str(size), name + "_sha256=" + item["sha256"]]
build = found["icn-base-linux-x64-gnu"].get("nativeBuild", "")
if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9.+-]{0,127}", build):
    sys.exit("the engine names no native build")
print("\n".join(out + ["native_build=" + build]))' "$1"
}

# validate_settings: die unless every setting has a value this script accepts.
validate_settings() {
    [[ $MAGNITUDE_PORT =~ ^[1-9][0-9]{0,4}$ ]] && (( MAGNITUDE_PORT >= 1024 && MAGNITUDE_PORT <= 65535 )) ||
        die 'MAGNITUDE_PORT must be 1024 to 65535 (the service has no privileges).'
    [[ $MAGNITUDE_IDLE_MINUTES == never ]] ||
        { [[ $MAGNITUDE_IDLE_MINUTES =~ ^[1-9][0-9]{0,4}$ ]] && (( MAGNITUDE_IDLE_MINUTES <= 65535 )); } ||
        die 'MAGNITUDE_IDLE_MINUTES must be never or 1 to 65535.'
    [[ $MAGNITUDE_WEB_APP =~ ^(true|false)$ ]] || die 'MAGNITUDE_WEB_APP must be true or false.'
    [[ $MAGNITUDE_ALLOWED_HOSTS == none ||
       ( ${#MAGNITUDE_ALLOWED_HOSTS} -le 500 && $MAGNITUDE_ALLOWED_HOSTS =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?(,[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?)*$ ) ]] ||
        die 'MAGNITUDE_ALLOWED_HOSTS must be none or host names separated by commas (no ports).'
}

SETTING_KEYS=(MAGNITUDE_PORT MAGNITUDE_IDLE_MINUTES MAGNITUDE_WEB_APP MAGNITUDE_ALLOWED_HOSTS)

# settings_env: the settings as KEY=value lines (no secrets).
settings_env() {
    local key
    for key in "${SETTING_KEYS[@]}"; do printf '%s=%s\n' "$key" "${!key}" || return 1; done
}

# settings_fingerprint: what the running service was set up with. A re-run that
# finds the same release, these settings and the same unit does nothing.
settings_fingerprint() {
    local key_hash
    key_hash=$(printf '%s' "${api_key:-}" | sha256sum | cut -d' ' -f1) || return 1
    settings_env || return 1
    printf 'key_sha256=%s\n' "$key_hash"
}

# load_settings FILE: set the recorded settings from FILE. The file is parsed,
# never sourced, and nothing changes unless every key is present and valid.
load_settings() {
    local file=$1 line key
    local -A found=()
    [[ -r $file ]] || return 1
    while IFS= read -r line; do
        [[ $line =~ ^(MAGNITUDE_[A-Z_]+)=(.*)$ ]] || continue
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

# saved_settings: an existing installation keeps its settings on every rerun
# (its last good install's record, or for an interrupted first install the
# settings it was started with). Explicit, non-empty environment values win.
saved_settings() {
    local key
    local -A overrides=()
    for key in "${SETTING_KEYS[@]}"; do
        if [[ -n ${!key-} ]]; then overrides[$key]=${!key}; fi
    done
    if [[ -e $MAGNITUDE_ETC_DIR/installed-env ]]; then
        load_settings "$MAGNITUDE_ETC_DIR/installed-env" ||
            die "Invalid or incomplete $MAGNITUDE_ETC_DIR/installed-env. Fix it, or remove it and set ${SETTING_KEYS[*]} explicitly."
    elif [[ -e $MAGNITUDE_ETC_DIR/pending-env ]] && load_settings "$MAGNITUDE_ETC_DIR/pending-env"; then
        note "Resuming an interrupted install with the settings it was started with ($MAGNITUDE_ETC_DIR/pending-env)."
    elif [[ -e $MAGNITUDE_ETC_DIR/pending-env || -e $MAGNITUDE_ETC_DIR/installed-settings ||
            -L $MAGNITUDE_DIR/cli/current || -e $UNIT_DIR/magnitude.service ]]; then
        # Never apply fresh defaults to an installation whose record is lost.
        for key in "${SETTING_KEYS[@]}"; do
            [[ -v overrides[$key] ]] ||
                die "Found an existing Magnitude installation but no readable settings record in $MAGNITUDE_ETC_DIR; set ${SETTING_KEYS[*]} explicitly, or restore installed-env."
        done
    fi
    for key in "${!overrides[@]}"; do printf -v "$key" '%s' "${overrides[$key]}"; done
}

# write_config FILE VERSION: set the keys this target owns in Magnitude's
# config.json and keep every other key (models, memory limits, devices, chat
# defaults). The key reaches python on stdin, never on its command line.
write_config() {
    printf '%s' "$api_key" | python3 -I -c '
import json, os, sys, tempfile
path, version, port, idle, web, hosts = sys.argv[1:7]
key = sys.stdin.read()
config = {}
if os.path.exists(path):
    with open(path, encoding="utf-8") as f:
        config = json.load(f)
    if not isinstance(config, dict):
        sys.exit(path + " is not a JSON object")
config["autoDownloadUpdates"] = False
config["pinnedVersion"] = version
config["modelIdleTimeoutMinutes"] = None if idle == "never" else int(idle)
config["network"] = {
    "enabled": True, "port": int(port), "apiKey": key, "requireApiKey": True,
    "remoteApp": web == "true",
    "allowedHosts": [] if hosts == "none" else hosts.lower().split(","),
}
config.setdefault("onboarding", "Completed")
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".config.")
with os.fdopen(fd, "w", encoding="utf-8") as f:
    json.dump(config, f, indent=2)
    f.write("\n")
    f.flush()
    os.fsync(f.fileno())
os.replace(tmp, path)' "$1" "$2" "$MAGNITUDE_PORT" "$MAGNITUDE_IDLE_MINUTES" "$MAGNITUDE_WEB_APP" "$MAGNITUDE_ALLOWED_HOSTS"
}

# json_get EXPRESSION: evaluate a python expression over the JSON document d on
# stdin and print it; fails when the document or a field is missing.
json_get() {
    python3 -I -c '
import json, sys
try:
    d = json.load(sys.stdin)
    value = eval(sys.argv[1], {"d": d, "len": len, "round": round})
except Exception:
    sys.exit(1)
if value is None:
    sys.exit(1)
print(value)' "$1" 2>/dev/null
}

# End install helpers. ----------------------------------------------------------

# as_service CMD...: run CMD as the service account from /, which it can read.
# The installer lock's descriptor is closed for it, so nothing it leaves
# running holds the lock after the installer has exited.
as_service() {
    if [[ -n ${install_lock_fd:-} ]]; then
        (cd / && runuser -u "$SERVICE_USER" -- env HOME="$MAGNITUDE_DATA_DIR" "$@") {install_lock_fd}>&-
    else
        (cd / && runuser -u "$SERVICE_USER" -- env HOME="$MAGNITUDE_DATA_DIR" "$@")
    fi
}
# The CLI talks to the running service over loopback.
magnitude_cli() { as_service "$MAGNITUDE_DIR/cli/current/magnitude" "$@"; }

# Serialize real runs before reading saved settings. Keep the descriptor open
# for the entire installer; never unlink the lock file while another run may
# be waiting on its inode. Dry runs do not write or take the lock.
acquire_install_lock() {
    (( dry_run )) && return 0
    [[ $EUID -eq 0 ]] || die 'Run as root inside the Magnitude LXC.'
    [[ $MAGNITUDE_ETC_DIR =~ ^/[A-Za-z0-9._/-]+$ && $MAGNITUDE_ETC_DIR != *..* ]] || die 'Invalid MAGNITUDE_ETC_DIR.'
    local previous_umask lock_directory
    lock_directory=$(realpath -m -- "$MAGNITUDE_ETC_DIR") || return 1
    previous_umask=$(umask)
    umask 077
    exec {install_lock_fd}>>"$lock_directory.lock"
    umask "$previous_umask"
    flock -n "$install_lock_fd" || die 'Another Magnitude installer is already running (or a process it started still holds the lock).'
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
    install -d -m 0700 "$MAGNITUDE_ETC_DIR"
    # Persist a newly created record directory before relying on its checkpoint.
    sync -- "$MAGNITUDE_ETC_DIR/.." || return 1
    local temporary
    temporary=$(stage_record "$MAGNITUDE_ETC_DIR/pending-env" settings_env) || return 1
    if ! publish_record "$temporary" "$MAGNITUDE_ETC_DIR/pending-env"; then
        rm -f -- "$temporary"
        return 1
    fi
}

save_settings() {
    local fingerprint_temporary env_temporary
    fingerprint_temporary=$(stage_record "$MAGNITUDE_ETC_DIR/installed-settings" settings_fingerprint) || return 1
    if ! env_temporary=$(stage_record "$MAGNITUDE_ETC_DIR/installed-env" settings_env); then
        rm -f -- "$fingerprint_temporary"
        return 1
    fi
    # installed-env (the settings every rerun starts from) goes first and the
    # fingerprint (the "nothing to do" marker) last: interrupted between the
    # two, the next run re-applies the new settings instead of reverting them.
    if ! publish_record "$env_temporary" "$MAGNITUDE_ETC_DIR/installed-env" ||
        ! publish_record "$fingerprint_temporary" "$MAGNITUDE_ETC_DIR/installed-settings"; then
        rm -f -- "$fingerprint_temporary" "$env_temporary"
        return 1
    fi
    rm -f -- "$MAGNITUDE_ETC_DIR/pending-env" || return 1
    sync -- "$MAGNITUDE_ETC_DIR"
}

ensure_api_key() {
    install -d -m 0700 "$MAGNITUDE_ETC_DIR"
    # A key write killed mid-way leaves its staging file (holding a key) even
    # when a key is in place by now; never keep such copies around.
    rm -f -- "$MAGNITUDE_ETC_DIR/api-key".?????? || return 1
    if [[ ! -s $MAGNITUDE_ETC_DIR/api-key ]]; then
        local temporary
        temporary=$(stage_record "$MAGNITUDE_ETC_DIR/api-key" openssl rand -hex 32) || return 1
        if ! publish_record "$temporary" "$MAGNITUDE_ETC_DIR/api-key"; then
            rm -f -- "$temporary"
            return 1
        fi
    fi
    chmod 0600 "$MAGNITUDE_ETC_DIR/api-key"
    sync -- "$MAGNITUDE_ETC_DIR/api-key" "$MAGNITUDE_ETC_DIR" || return 1
    api_key=$(< "$MAGNITUDE_ETC_DIR/api-key")
}

have_nodes() {
    local node
    # shellcheck disable=SC2048,SC2086  # the arguments are glob lists
    for node in $*; do [[ -e $node ]] && return 0; done
    return 1
}

# ensure_packages: what the payload needs beside glibc. Vulkan's loader is for
# any GPU (Magnitude uses CUDA on Ampere and newer, Vulkan on the rest), Mesa
# for AMD and Intel. A CPU-only CT gets neither.
ensure_packages() {
    local -a packages=(ca-certificates curl openssl python3 tar gzip)
    if have_nodes "$GPU_NODES" "$DRI_NODES"; then packages+=(libvulkan1); fi
    if have_nodes "$DRI_NODES"; then packages+=(mesa-vulkan-drivers); fi
    run apt-get update
    run env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${packages[@]}"
    # As upstream's image: NVIDIA's own Vulkan manifest names libGLX_nvidia,
    # which needs an X server; libEGL_nvidia works without one.
    if have_nodes "$GPU_NODES"; then
        if (( dry_run )); then printf '+ write %s/nvidia_egl_icd.json\n' "$VULKAN_ICD_DIR"; return 0; fi
        install -d -m 0755 "$VULKAN_ICD_DIR"
        printf '%s\n' '{"file_format_version":"1.0.1","ICD":{"library_path":"libEGL_nvidia.so.0","api_version":"1.3"}}' \
            > "$VULKAN_ICD_DIR/nvidia_egl_icd.json"
    fi
}

ensure_service_user() {
    local node group gid
    getent group "$SERVICE_USER" >/dev/null || groupadd --system "$SERVICE_USER"
    id -u "$SERVICE_USER" >/dev/null 2>&1 ||
        useradd --system --gid "$SERVICE_USER" --home-dir "$MAGNITUDE_DATA_DIR" \
            --no-create-home --shell /usr/sbin/nologin "$SERVICE_USER"
    # GPU access: join each passed-through node's non-root group. A root-group
    # node may still be usable when the service account itself has read/write
    # access (for example mode 0666); never add the account to group root.
    # shellcheck disable=SC2086  # GPU_NODES and DRI_NODES are glob lists by design
    for node in $GPU_NODES $DRI_NODES; do
        [[ -e $node ]] || continue
        gid=$(stat -c %g "$node")
        if [[ $gid == 0 ]]; then
            if as_service test -r "$node" && as_service test -w "$node"; then
                note "WARNING: $node is group root, but $SERVICE_USER can read and write it. Check its actual permissions against the PVE --devN setting; mode 0666 exposes the GPU to all CT users."
                if getent group video >/dev/null; then usermod -aG video "$SERVICE_USER"; fi
                continue
            fi
            die "$node is group root and $SERVICE_USER cannot read and write it. On the PVE host set its --devN mapping to path=$node,gid=44,mode=0660 (44 is video), reboot the CT, and retry."
        fi
        group=$(stat -c %G "$node")
        usermod -aG "$group" "$SERVICE_USER"
        as_service test -r "$node" && as_service test -w "$node" ||
            die "$SERVICE_USER cannot read and write $node after joining group $group (gid $gid); check its CT mode and Proxmox --devN mapping."
    done
    have_nodes "$GPU_NODES" || return 0
    as_service nvidia-smi -L >/dev/null ||
        die "$SERVICE_USER cannot use the NVIDIA GPU even though the device nodes are visible; inspect the CT's --devN mappings and permissions."
}

# resolve_release: the release to install in the rel_* variables. The tested one
# comes from magnitude-release.txt; any other from that release's manifest.
rel_cli_file='' rel_cli_bytes='' rel_cli_sha256=''
rel_engine_file='' rel_engine_bytes='' rel_engine_sha256='' rel_native_build=''
resolve_release() {
    local lines key
    if [[ $MAGNITUDE_VERSION == "$(release_value version)" ]]; then
        lines=$(< "$source_dir/magnitude-release.txt")
    else
        note "Magnitude $MAGNITUDE_VERSION is not the release tested here ($(release_value version)); its files are checked against its own manifest."
        lines=$(curl -fsSL --proto '=https' --retry 3 --connect-timeout 15 --max-time 60 --max-filesize 16777216 \
            "$(release_url "$MAGNITUDE_VERSION" magnitude-release.json)" | parse_release_manifest "$MAGNITUDE_VERSION") || return 1
    fi
    for key in cli_file cli_bytes cli_sha256 engine_file engine_bytes engine_sha256 native_build; do
        printf -v "rel_$key" '%s' "$(sed -n "s/^$key=//p" <<< "$lines" | head -n1)"
        [[ -n $(sed -n "s/^$key=//p" <<< "$lines") ]] || { note "The release record has no $key."; return 1; }
    done
}

# fetch_artifact FILE BYTES SHA256 DESTINATION: download and check one archive.
fetch_artifact() {
    local actual
    printf 'Downloading %s (%s MB)\n' "$1" "$(( $2 / 1000000 ))"
    curl -fsSL --proto '=https' --retry 3 --connect-timeout 15 --speed-limit 1 --speed-time 60 \
        --max-filesize "$2" -o "$4" "$(release_url "$MAGNITUDE_VERSION" "$1")" || return 1
    [[ $(stat -c %s "$4") == "$2" ]] || { note "$1 is not the $2 bytes the release names."; return 1; }
    actual=$(sha256sum "$4" | cut -d' ' -f1)
    [[ $actual == "$3" ]] || { note "$1 has SHA-256 $actual, not $3."; return 1; }
}

# release_unpacked VERSION: is VERSION completely in place? The stamp is
# written last and names both archives.
release_stamp() { printf 'cli=%s\nengine=%s\n' "$rel_cli_sha256" "$rel_engine_sha256"; }
release_unpacked() {
    [[ -x $MAGNITUDE_DIR/cli/$1/magnitude && -s $MAGNITUDE_DIR/inference/$1/installation.json &&
       -f $MAGNITUDE_DIR/inference/$1/.osr-release ]] &&
        [[ $(release_stamp) == "$(< "$MAGNITUDE_DIR/inference/$1/.osr-release")" ]]
}

# fetch_target: put the release beside the installed one without touching what
# runs. magnitude finds its files only in a directory named cli/<version>.
fetch_target() {
    local version=$MAGNITUDE_VERSION staging reported
    resolve_release || return 1
    release_unpacked "$version" && return 0
    install -d -m 0755 "$MAGNITUDE_DIR" "$MAGNITUDE_DIR/cli" "$MAGNITUDE_DIR/inference" || return 1
    rm -rf -- "$MAGNITUDE_DIR"/.staging-* || return 1
    staging=$(mktemp -d "$MAGNITUDE_DIR/.staging-XXXXXX") || return 1
    if ! { fetch_artifact "$rel_cli_file" "$rel_cli_bytes" "$rel_cli_sha256" "$staging/cli.tar.gz" &&
           fetch_artifact "$rel_engine_file" "$rel_engine_bytes" "$rel_engine_sha256" "$staging/engine.tar.gz" &&
           mkdir -p "$staging/cli/$version" "$staging/inference" &&
           tar -xzf "$staging/cli.tar.gz" -C "$staging/cli/$version" --no-same-owner --no-same-permissions &&
           tar -xzf "$staging/engine.tar.gz" -C "$staging/inference" --no-same-owner --no-same-permissions &&
           [[ -f $staging/cli/$version/magnitude-service && -f $staging/inference/bin/magnitude-inference ]] &&
           printf '{"schemaVersion":1,"nativeBuild":"%s"}\n' "$rel_native_build" > "$staging/inference/installation.json" &&
           release_stamp > "$staging/inference/.osr-release" &&
           chmod -R u=rwX,go=rX "$staging"; }; then
        rm -rf -- "$staging"
        return 1
    fi
    # Running it also proves that it runs on this CT's glibc.
    reported=$(cd / && HOME=$staging "$staging/cli/$version/magnitude" --version 2>&1) || reported="an error: $reported"
    if [[ $reported != "$version" ]]; then
        note "The downloaded magnitude reports $reported, not $version."
        rm -rf -- "$staging"
        return 1
    fi
    rm -rf -- "$MAGNITUDE_DIR/cli/$version" "$MAGNITUDE_DIR/inference/$version" || return 1
    mv -T -- "$staging/cli/$version" "$MAGNITUDE_DIR/cli/$version" || return 1
    mv -T -- "$staging/inference" "$MAGNITUDE_DIR/inference/$version" || return 1
    rm -rf -- "$staging"
}

current_version() { readlink "$MAGNITUDE_DIR/cli/current" 2>/dev/null || true; }

# select_release VERSION: point both current links at an unpacked release.
select_release() {
    local part
    [[ -d $MAGNITUDE_DIR/cli/$1 && -d $MAGNITUDE_DIR/inference/$1 ]] || return 1
    for part in cli inference; do
        ln -sfn -- "$1" "$MAGNITUDE_DIR/$part/.current.new" || return 1
        mv -fT -- "$MAGNITUDE_DIR/$part/.current.new" "$MAGNITUDE_DIR/$part/current" || return 1
    done
}

# prune_releases: keep only the release in use (about 900 MB each).
prune_releases() {
    local part entry keep
    keep=$(current_version)
    [[ -n $keep ]] || return 0
    for part in cli inference; do
        for entry in "$MAGNITUDE_DIR/$part"/*; do
            [[ ${entry##*/} == current || ${entry##*/} == "$keep" ]] || rm -rf -- "$entry"
        done
    done
}

# The command for administrators: Magnitude's CLI as the service account. Its
# updater and a second server have no place here.
write_wrapper() {
    local temporary
    temporary=$(mktemp "$CLI_WRAPPER.XXXXXX") || return 1
    cat > "$temporary" <<WRAPPER
#!/bin/sh
# Written by the OSR Magnitude target's install-target.sh.
case "\${1:-}" in
    update) echo 'This release is managed by the OSR target: run install-target.sh --upgrade (see targets/magnitude/README.md).' >&2; exit 1 ;;
    serve) echo 'Magnitude runs as a service here: systemctl restart magnitude' >&2; exit 1 ;;
esac
cd / || exit 1
if [ "\$(id -u)" -eq 0 ]; then
    exec runuser -u $SERVICE_USER -- env HOME=$MAGNITUDE_DATA_DIR $MAGNITUDE_DIR/cli/current/magnitude "\$@"
fi
echo 'Run magnitude as root in this CT.' >&2
exit 1
WRAPPER
    chmod 0755 "$temporary" && mv -fT -- "$temporary" "$CLI_WRAPPER"
}

config_file() { printf '%s/.magnitude/config.json\n' "$MAGNITUDE_DATA_DIR"; }

# Magnitude reads its settings at start, so the service is stopped (or was
# never started) when this runs.
apply_config() {
    local config
    config=$(config_file)
    install -d -o "$SERVICE_USER" -g "$SERVICE_USER" -m 0750 "$MAGNITUDE_DATA_DIR" "$MAGNITUDE_DATA_DIR/.magnitude" || return 1
    write_config "$config" "$MAGNITUDE_VERSION" || return 1
    chown "$SERVICE_USER:$SERVICE_USER" "$config" && chmod 0600 "$config"
}

write_unit() {
    install -m 0644 "$source_dir/magnitude.service" "$UNIT_DIR/magnitude.service" || return 1
    systemctl daemon-reload
}

# A service that kept failing hits systemd's start limit, which would refuse
# the restart that is meant to repair it.
restart_service() {
    systemctl reset-failed magnitude.service 2>/dev/null || true
    systemctl restart magnitude.service
}

# probe_health VERSION: /health is public and names the service, its version
# and its state.
probe_health() {
    local health
    health=$(curl -fsS --noproxy '*' --max-time 5 "http://127.0.0.1:${MAGNITUDE_PORT}/health" 2>/dev/null |
        json_get 'd["service"] + " " + d["version"] + " " + d["state"]["_tag"]') || return 1
    [[ $health == "magnitude-acn $1 Ready" ]]
}

# api_status ADDRESS [key]: the HTTP status of the model list there. The key
# goes through a file descriptor, so it never shows in the process list.
api_status() {
    if [[ ${2:-} == key ]]; then
        curl -sS --noproxy '*' -o /dev/null -w '%{http_code}' --max-time 10 -H @<(printf 'Authorization: Bearer %s\n' "$api_key") \
            "http://$1:${MAGNITUDE_PORT}/inference/v1/models" 2>/dev/null || true
    else
        curl -sS --noproxy '*' -o /dev/null -w '%{http_code}' --max-time 10 "http://$1:${MAGNITUDE_PORT}/inference/v1/models" 2>/dev/null || true
    fi
}

# check_network: a loopback caller needs no key, and Magnitude falls back to
# loopback only when it cannot use its network settings. So ask as the router
# does, by the CT's own address: the key must work and no key must not.
check_network() {
    local address with without
    address=$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+(\.[0-9]+){3}$' | head -n1) || address=''
    if [[ -z $address ]]; then
        note 'WARNING: this CT has no IPv4 address yet, so access from the network was not checked.'
        return 0
    fi
    with=$(api_status "$address" key)
    without=$(api_status "$address")
    [[ $with == 200 && $without == 401 ]] && return 0
    note "Magnitude answers http://$address:$MAGNITUDE_PORT/inference/v1/models with status ${with:-none} for its key (200 expected) and ${without:-none} without one (401 expected)."
    return 1
}

wait_ready() {
    local deadline=$(( SECONDS + MAGNITUDE_READY_TIMEOUT )) version
    version=$(current_version)
    while (( SECONDS < deadline )); do
        if probe_health "$version"; then
            check_network
            return
        fi
        if systemctl is-failed --quiet magnitude.service; then
            note 'magnitude.service failed; see journalctl -u magnitude.'
            return 1
        fi
        sleep 3
    done
    note "Magnitude $version is not ready on port $MAGNITUDE_PORT after ${MAGNITUDE_READY_TIMEOUT}s; see journalctl -u magnitude."
    return 1
}

# served_models: the model IDs the API offers now, one per line.
served_models() {
    curl -fsS --noproxy '*' --max-time 15 "http://127.0.0.1:${MAGNITUDE_PORT}/inference/v1/models" 2>/dev/null |
        json_get '"\n".join(m["id"] for m in d["data"])' || true
}

# wait_models LIST: after an upgrade every model offered before must be offered
# again. Magnitude assesses its models anew first, so allow time for that.
wait_models() {
    local wanted=$1 deadline=$(( SECONDS + MAGNITUDE_READY_TIMEOUT )) missing
    [[ -n $wanted ]] || return 0
    while true; do
        missing=$(comm -23 <(sort <<< "$wanted") <(served_models | sort))
        [[ -n $missing ]] || return 0
        (( SECONDS < deadline )) || break
        sleep 3
    done
    note "Magnitude $(current_version) no longer offers: $(tr '\n' ' ' <<< "$missing")"
    return 1
}

# Unchanged since the last successful install or upgrade, and serving?
nothing_to_do() {
    [[ -f $MAGNITUDE_ETC_DIR/installed-settings && -x $CLI_WRAPPER ]] &&
        [[ $(settings_fingerprint) == "$(< "$MAGNITUDE_ETC_DIR/installed-settings")" ]] &&
        cmp -s "$source_dir/magnitude.service" "$UNIT_DIR/magnitude.service" &&
        systemctl is-active --quiet magnitude.service &&
        probe_health "$MAGNITUDE_VERSION" && check_network
}

# report_gpu: which hardware Magnitude found. A CT given a GPU that Magnitude
# does not use still works, slowly, on the CPU: say so and why.
report_gpu() {
    local hardware count reason
    hardware=$(magnitude_cli hardware --json 2>/dev/null) || { note 'WARNING: magnitude hardware did not answer.'; return 0; }
    count=$(json_get 'len(d["hardware"]["accelerators"])' <<< "$hardware") || count=0
    if (( count > 0 )); then
        printf 'Magnitude found %s GPU(s); magnitude hardware shows them.\n' "$count"
    elif have_nodes "$GPU_NODES" "$DRI_NODES"; then
        reason=$(json_get 'd["hardware"]["gpuUnusedReason"]' <<< "$hardware") || reason='no reason given'
        note "WARNING: this CT has GPU device nodes, but Magnitude runs on the CPU: $reason"
    else
        printf 'Magnitude runs on the CPU (this CT has no GPU).\n'
    fi
}

# --- Models --------------------------------------------------------------------

# wait_assessed: until Magnitude has checked its catalog against this CT.
wait_assessed() {
    local deadline=$(( SECONDS + MAGNITUDE_READY_TIMEOUT ))
    printf 'Magnitude is checking which models fit this CT.\n'
    while (( SECONDS < deadline )); do
        [[ $(magnitude_cli models list --json 2>/dev/null | json_get 'd["preparation"]["assessment"]["complete"]') != True ]] || return 0
        sleep 3
    done
    note "Magnitude did not finish checking its models within ${MAGNITUDE_READY_TIMEOUT}s."
    return 1
}

# recommended_model [GROUP]: the ID Magnitude recommends first, or its choice
# of quant for GROUP. Prints nothing while it is still measuring speeds.
recommended_model() {
    magnitude_cli models recommend --limit 100 --json 2>/dev/null |
        json_get "next((m['model']['modelId'] for m in d['models'] if '${1:-}' in ('', m['base'])), None)" || true
}

# resolve_model REF: the reference to pull, on stdout. auto and a catalog ID
# are Magnitude's choice for this CT; when it has none in time, a catalog ID
# falls back to its largest quant that fits.
resolve_model() {
    local ref=$1 id='' quant deadline
    if [[ $ref != auto ]] && ! magnitude_model_row "$ref" >/dev/null; then printf '%s\n' "$ref"; return 0; fi
    wait_assessed >&2 || return 1
    deadline=$(( SECONDS + (MAGNITUDE_READY_TIMEOUT < 300 ? MAGNITUDE_READY_TIMEOUT : 300) ))
    while (( SECONDS < deadline )); do
        if [[ $ref == auto ]]; then id=$(recommended_model); else id=$(recommended_model "$ref"); fi
        [[ -z $id ]] || { printf '%s\n' "$id"; return 0; }
        sleep 5
    done
    if [[ $ref == auto ]]; then
        note 'Magnitude recommends no model for this CT yet (none fits, or its speed measurement has not finished). See: magnitude models recommend. Or name one with MAGNITUDE_MODEL.'
        return 1
    fi
    while IFS= read -r quant; do
        [[ $(magnitude_cli models show "$quant" --json 2>/dev/null |
            json_get 'd["model"]["servingState"]["assessment"]["_tag"]') == Fits ]] || continue
        note "Magnitude has not finished measuring speeds; taking the largest quant of $ref that fits: $quant."
        printf '%s\n' "$quant"
        return 0
    done < <(magnitude_model_quants "$ref"; echo)
    note "No quant of $ref fits this CT's memory. See: magnitude models show $ref"
    return 1
}

# model_state ID: "<acquisition> <residency> <done bytes> <total bytes> <failure>"
model_state() {
    magnitude_cli models show "$1" --json 2>/dev/null | json_get '(lambda a: " ".join([
        a["_tag"], a.get("residencyState", {}).get("_tag", "-"),
        str(a.get("progress", {}).get("completedBytes", 0)), str(a.get("progress", {}).get("totalBytes", 0)),
        str(a.get("failure") or a.get("residencyState", {}).get("failure") or "-")]))(d["model"]["acquisitionState"])'
}

# wait_model ID installed|loaded: follow a download or a load. It gives up
# after MAGNITUDE_READY_TIMEOUT seconds without any change.
wait_model() {
    local id=$1 goal=$2 state last='' changed=$SECONDS shown=0 have residency completed total failure
    while true; do
        state=$(model_state "$id") || state=''
        if [[ $state != "$last" ]]; then changed=$SECONDS; last=$state; fi
        read -r have residency completed total failure <<< "$state"
        case $goal:${have:-}:${residency:-} in
            installed:InstallFailed:*|installed:UpdateFailed:*) note "Magnitude could not download $id: $failure"; return 1 ;;
            installed:Installed:*|installed:Optimiz*|installed:UpdateAvailable:*|installed:External:*) return 0 ;;
            loaded:*:Ready) return 0 ;;
            loaded:*:Failed) note "Magnitude could not load $id: $failure"; return 1 ;;
        esac
        if [[ $goal == installed && ${total:-0} =~ ^[1-9][0-9]*$ ]] && (( SECONDS - shown >= 30 )); then
            shown=$SECONDS
            printf '  %s of %s MB\n' "$(( completed / 1000000 ))" "$(( total / 1000000 ))"
        fi
        if (( SECONDS - changed >= MAGNITUDE_READY_TIMEOUT )); then
            note "No progress for ${MAGNITUDE_READY_TIMEOUT}s ($id: ${last:-no answer}); see magnitude models show $id."
            return 1
        fi
        sleep 5
    done
}

# install_model: download MAGNITUDE_MODEL, load it, and see it offered.
install_model() {
    local ref answer id errors
    local -a pull=()
    ref=$(resolve_model "$MAGNITUDE_MODEL") || return 1
    printf 'Downloading model %s\n' "$ref"
    [[ $MAGNITUDE_CONTEXT == auto ]] || pull+=(--context "$MAGNITUDE_CONTEXT")
    # Only a repository reference takes its drafter with the download; other
    # models are given it afterwards.
    [[ $MAGNITUDE_DRAFTER == auto || $ref == *:gguf:* || $ref == hf:* ]] || pull+=(--drafter "$MAGNITUDE_DRAFTER")
    errors=$(mktemp) || return 1
    if ! answer=$(magnitude_cli models pull "$ref" --json "${pull[@]}" 2> "$errors"); then
        note "Magnitude refused $ref: $(json_get 'd["error"]["message"]' < "$errors" || cat "$errors")"
        rm -f -- "$errors"
        return 1
    fi
    rm -f -- "$errors"
    id=$(json_get 'd.get("modelId") or d["added"]["modelId"]' <<< "$answer") || { note "Unexpected answer from magnitude models pull: $answer"; return 1; }
    wait_model "$id" installed || return 1
    if [[ $MAGNITUDE_DRAFTER != auto && ( $ref == *:gguf:* || $ref == hf:* ) ]]; then
        magnitude_cli models drafter "$id" "$MAGNITUDE_DRAFTER" || return 1
        wait_model "$id" installed || return 1
    fi
    printf 'Loading %s\n' "$id"
    magnitude_cli models load "$id" >/dev/null || return 1
    wait_model "$id" loaded || return 1
    wait_models "$id" || return 1
    printf 'Magnitude serves %s\n' "$id"
}

# A model is not part of the rollback: Magnitude itself is up and its record is
# saved, so a failed download is only reported, and the same command retries it.
maybe_install_model() {
    [[ $MAGNITUDE_MODEL != none ]] || return 0
    install_model ||
        die "Magnitude is running, but the model was not installed. Retry with: MAGNITUDE_MODEL=$MAGNITUDE_MODEL bash $source_dir/install-target.sh --model"
}

# --- Install, upgrade, rollback --------------------------------------------------

do_install() {
    # A complete installation uses the upgrade path on a normal rerun too, so
    # the previous release and settings can be restored on failure.
    if [[ -L $MAGNITUDE_DIR/cli/current && -f $UNIT_DIR/magnitude.service && -e $MAGNITUDE_ETC_DIR/installed-env ]]; then
        do_upgrade
        return
    fi
    write_pending
    ensure_packages
    if (( dry_run )); then
        printf '+ create the %s service account; add it to the groups of %s %s\n' "$SERVICE_USER" "$GPU_NODES" "$DRI_NODES"
        printf '+ download Magnitude %s (CLI-only payload and inference engine) from GitHub; check size and SHA-256\n' "$MAGNITUDE_VERSION"
        printf '+ unpack to %s/cli/%s and %s/inference/%s (root-owned) and point current at them\n' "$MAGNITUDE_DIR" "$MAGNITUDE_VERSION" "$MAGNITUDE_DIR" "$MAGNITUDE_VERSION"
        printf '+ write %s (0600): port %s, key [redacted], web app %s, idle unload %s, no self-update\n' "$(config_file)" "$MAGNITUDE_PORT" "$MAGNITUDE_WEB_APP" "$MAGNITUDE_IDLE_MINUTES"
        printf '+ write %s and %s/magnitude.service\n' "$CLI_WRAPPER" "$UNIT_DIR"
        run systemctl enable magnitude.service
        run systemctl restart magnitude.service
        printf '+ wait for /health to report Ready; check that the API wants its key (up to %ss)\n' "$MAGNITUDE_READY_TIMEOUT"
        [[ $MAGNITUDE_MODEL == none ]] ||
            printf '+ magnitude models pull and load: %s (context %s, drafter %s)\n' "$(magnitude_model_label "$MAGNITUDE_MODEL")" "$MAGNITUDE_CONTEXT" "$MAGNITUDE_DRAFTER"
        return 0
    fi
    ensure_api_key
    ensure_service_user
    fetch_target || die "Could not fetch Magnitude $MAGNITUDE_VERSION."
    systemctl stop magnitude.service 2>/dev/null || true
    select_release "$MAGNITUDE_VERSION"
    apply_config
    write_wrapper
    write_unit
    systemctl enable magnitude.service
    restart_service
    wait_ready || die 'Magnitude did not become ready.'
    save_settings
    prune_releases
    report_gpu
}

# apply_checkout VERSION MODELS: bring the service up on VERSION, already
# unpacked, still offering MODELS. Runs in a subshell with
# errexit, so any failure returns non-zero to the caller.
apply_checkout() {
    set -e
    select_release "$1"
    apply_config
    write_wrapper
    write_unit
    restart_service
    wait_ready
    wait_models "$2"
}

# The previous release stays unpacked beside the new one, so the snapshot is
# only what changes in place: the unit and Magnitude's settings.
snapshot_runtime() {
    install -d -m 0700 "$MAGNITUDE_STATE_DIR" || return 1
    cp -p -- "$UNIT_DIR/magnitude.service" "$MAGNITUDE_STATE_DIR/rollback.service" || return 1
    cp -p -- "$(config_file)" "$MAGNITUDE_STATE_DIR/rollback-config.json" || return 1
}

# clear_snapshot: drop the snapshot once it is no longer needed (after a
# successful upgrade or rollback). A failed rollback keeps it for inspection.
clear_snapshot() {
    rm -f -- "$MAGNITUDE_STATE_DIR/rollback.service" "$MAGNITUDE_STATE_DIR/rollback-config.json"
}

# Nothing is downloaded on this path. The caller has set the settings the
# previous runtime ran with (wait_ready uses its port).
restore_runtime() {
    set -e
    [[ -s $MAGNITUDE_STATE_DIR/rollback-config.json && -s $MAGNITUDE_STATE_DIR/rollback.service ]]
    select_release "$1"
    cp -p -- "$MAGNITUDE_STATE_DIR/rollback-config.json" "$(config_file)"
    install -m 0644 "$MAGNITUDE_STATE_DIR/rollback.service" "$UNIT_DIR/magnitude.service"
    systemctl daemon-reload
    restart_service
    wait_ready
}

do_upgrade() {
    if (( dry_run )); then
        printf '+ download and check Magnitude %s beside the installed one (before anything is stopped; a failure changes nothing)\n' "$MAGNITUDE_VERSION"
        printf '+ same release, settings and unit, and healthy: nothing to do\n'
        printf '+ otherwise: systemctl stop magnitude.service; switch the release links, settings and unit; restart; wait for /health and for every model offered before\n'
        printf '+ on failure: switch back to the previous release, settings and unit (no download)\n'
        [[ $MAGNITUDE_MODEL == none ]] || printf '+ then magnitude models pull and load: %s\n' "$(magnitude_model_label "$MAGNITUDE_MODEL")"
        return 0
    fi
    [[ -L $MAGNITUDE_DIR/cli/current && -f $UNIT_DIR/magnitude.service ]] ||
        die "No Magnitude installation at $MAGNITUDE_DIR; run without --upgrade first."
    ensure_api_key
    ensure_service_user
    local previous rc models=''
    previous=$(current_version)
    fetch_target || die "Could not fetch Magnitude $MAGNITUDE_VERSION; Magnitude was not stopped or changed."
    if [[ $MAGNITUDE_VERSION == "$previous" ]] && nothing_to_do; then
        prune_releases
        printf 'Magnitude is already at %s with these settings and is healthy; nothing to do.\n' "$previous"
        return 0
    fi
    if [[ $MAGNITUDE_VERSION == "$previous" ]]; then
        printf 'Re-applying Magnitude %s (settings, unit or health changed).\n' "$previous"
    else
        printf 'Upgrading Magnitude from %s to %s.\n' "$previous" "$MAGNITUDE_VERSION"
    fi
    # Ask on the port it runs on now, not on the one it is about to get.
    models=$(load_settings "$MAGNITUDE_ETC_DIR/installed-env" >/dev/null 2>&1; served_models)
    [[ -n $models ]] || note 'Note: Magnitude offers no model now, so the upgrade cannot check that its models still run.'
    upgrade_guard on
    systemctl stop magnitude.service
    if ! snapshot_runtime; then
        note 'Could not snapshot the previous settings; no upgrade was applied.'
        (load_settings "$MAGNITUDE_ETC_DIR/installed-env" || true
         restart_service; wait_ready) ||
            die 'Snapshot failed and the previous service did not become ready.'
        die 'Snapshot failed; the previous service is running again.'
    fi
    set +e
    ( apply_checkout "$MAGNITUDE_VERSION" "$models" )
    rc=$?
    set -e
    if (( rc == 0 )); then
        save_settings
        clear_snapshot
        prune_releases
        upgrade_guard off
        printf 'Magnitude is running %s.\n' "$(current_version)"
        report_gpu
        return 0
    fi
    note "Upgrade failed; returning to $previous."
    upgrade_guard rollback
    systemctl stop magnitude.service || true
    if load_settings "$MAGNITUDE_ETC_DIR/installed-env"; then
        note "Restoring the settings it last ran with: $(settings_env | tr '\n' ' ')"
    fi
    set +e
    ( restore_runtime "$previous" )
    rc=$?
    set -e
    if (( rc != 0 )); then
        : > "$MAGNITUDE_STATE_DIR/rollback-failed" || true
        die "Rollback to $previous failed too; inspect journalctl -u magnitude and $MAGNITUDE_DIR; the snapshot is kept in $MAGNITUDE_STATE_DIR."
    fi
    clear_snapshot
    die "Upgrade failed; Magnitude is running $previous again."
}

dry_run=0
mode=install
while (( $# )); do
    case $1 in
        --dry-run) dry_run=1 ;;
        --upgrade) mode=upgrade ;;
        --model) mode=model ;;
        --help|-h) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
    shift
done
source_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
for file in magnitude.service magnitude-release.txt model-select.sh; do
    [[ -r $source_dir/$file ]] || die "Missing $source_dir/$file"
done
# shellcheck source=model-select.sh
source "$source_dir/model-select.sh"
acquire_install_lock
saved_settings
# A failed rollback keeps its snapshot; an upgrade would write over it and an
# unchanged run would hide it, so stop until someone has looked (README.md).
if (( ! dry_run )) && [[ -e $MAGNITUDE_STATE_DIR/rollback-failed ]]; then
    die "A rollback failed earlier; the previous settings are kept in $MAGNITUDE_STATE_DIR. Inspect or restore them, then delete $MAGNITUDE_STATE_DIR/rollback-failed and rerun."
fi
MAGNITUDE_VERSION=${MAGNITUDE_VERSION:-$(release_value version)}
MAGNITUDE_VERSION=${MAGNITUDE_VERSION#v}
MAGNITUDE_PORT=${MAGNITUDE_PORT:-10100}
MAGNITUDE_IDLE_MINUTES=${MAGNITUDE_IDLE_MINUTES:-never}
MAGNITUDE_WEB_APP=${MAGNITUDE_WEB_APP:-false}
MAGNITUDE_ALLOWED_HOSTS=${MAGNITUDE_ALLOWED_HOSTS:-none}
MAGNITUDE_READY_TIMEOUT=${MAGNITUDE_READY_TIMEOUT:-900}
MAGNITUDE_MODEL=${MAGNITUDE_MODEL:-none}
MAGNITUDE_CONTEXT=${MAGNITUDE_CONTEXT:-auto}
MAGNITUDE_DRAFTER=${MAGNITUDE_DRAFTER:-auto}
valid_version "$MAGNITUDE_VERSION" || die 'MAGNITUDE_VERSION must be a release such as 0.3.49.'
[[ $MAGNITUDE_READY_TIMEOUT =~ ^[1-9][0-9]{0,5}$ ]] || die 'MAGNITUDE_READY_TIMEOUT must be a positive number of seconds.'
magnitude_valid_model "$MAGNITUDE_MODEL" || die 'MAGNITUDE_MODEL must be none, auto, an ID of model-select.sh, or a Hugging Face owner/repo[:QUANT].'
[[ $MAGNITUDE_CONTEXT =~ ^(auto|[1-9][0-9]{0,8}[kKmM]?)$ ]] || die 'MAGNITUDE_CONTEXT must be auto or a size such as 64k.'
[[ ${#MAGNITUDE_DRAFTER} -le 400 && $MAGNITUDE_DRAFTER =~ ^[A-Za-z0-9][A-Za-z0-9._:/+@-]*$ ]] || die 'Invalid MAGNITUDE_DRAFTER.'
validate_settings
[[ $(uname -m) == x86_64 ]] || (( dry_run )) || die 'This target installs the x86-64 release.'

case $mode in
    install) do_install; (( dry_run )) || maybe_install_model ;;
    upgrade) do_upgrade; (( dry_run )) || maybe_install_model ;;
    model)
        [[ $MAGNITUDE_MODEL != none ]] || die 'Set MAGNITUDE_MODEL to the model to download.'
        if (( dry_run )); then
            printf '+ magnitude models pull and load: %s (context %s, drafter %s)\n' "$(magnitude_model_label "$MAGNITUDE_MODEL")" "$MAGNITUDE_CONTEXT" "$MAGNITUDE_DRAFTER"
        else
            [[ -L $MAGNITUDE_DIR/cli/current ]] && probe_health "$(current_version)" ||
                die 'Magnitude is not installed and running here; run install-target.sh first.'
            maybe_install_model
        fi ;;
esac
