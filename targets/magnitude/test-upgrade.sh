#!/usr/bin/env bash
# Whole-script runs of install-target.sh against a temporary tree: install,
# unchanged rerun, settings changes, upgrade, every rollback path and the model
# step. The release is two small archives with a fake magnitude CLI; systemctl,
# curl and the account tools are stubs. Nothing is downloaded or started.
#
# install-target.sh needs root, so without it the script re-execs in a user
# namespace where it is root.
set -Eeuo pipefail
exec </dev/null
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
fail() { printf 'FAIL %s\n%s\n' "$*" "${output:-}" >&2; exit 1; }
passed=0
pass() { passed=$((passed + 1)); printf 'PASS %s\n' "$1"; }

if (( EUID != 0 )); then
    if command -v unshare >/dev/null 2>&1 && unshare -Ur true >/dev/null 2>&1; then
        exec unshare -Ur bash "${BASH_SOURCE[0]}" "$@"
    fi
    printf 'SKIP Magnitude upgrade cases (install-target.sh needs root, no user namespace available)\n'
    exit 0
fi

tmp_root=$(mktemp -d "${TMPDIR:-/tmp}/magnitude-upgrade-test.XXXXXX")
trap 'rm -rf -- "$tmp_root"' EXIT
chmod 0755 "$tmp_root"
deploy=$tmp_root/deploy; bin=$tmp_root/bin; web=$tmp_root/web; world=$tmp_root/world
mkdir -p "$deploy" "$bin" "$web" "$world"
cp "$script_dir/install-target.sh" "$script_dir/magnitude.service" "$script_dir/model-select.sh" "$deploy/"
log=$tmp_root/calls.log; : > "$log"

# --- a fake release: make_release VERSION ----------------------------------------
# Its CLI answers from files in $world: installed (IDs), loaded, recommend.
make_release() {
    local v=$1 d=$tmp_root/build
    rm -rf "$d"; mkdir -p "$d/cli" "$d/engine/bin" "$web/$v"
    cat > "$d/cli/magnitude" <<CLI
#!/usr/bin/env bash
w=$world
[[ \$1 == --version ]] && { echo $v; exit 0; }
echo "magnitude \$*" >> "$log"
model=hf:unsloth/Qwen3.5-4B-MTP-GGUF/Qwen3.5-4B-UD-Q5_K_XL.gguf
case "\$1 \$2" in
    'hardware --json') echo '{"hardware":{"accelerators":[],"gpuUnusedReason":"no driver"}}' ;;
    'models list') echo '{"preparation":{"assessment":{"complete":true}}}' ;;
    'models recommend') cat "\$w/recommend" ;;
    'models show')
        if [[ \$3 == *:gguf:* ]]; then
            fits=DoesNotFit; [[ \$3 != *:q5 ]] || fits=Fits
            echo '{"model":{"servingState":{"assessment":{"_tag":"'\$fits'"}}}}'
        elif [[ -e \$w/download-fails ]]; then
            echo '{"model":{"acquisitionState":{"_tag":"InstallFailed","failure":{"_tag":"NetworkUnavailable"}}}}'
        else
            residency=Unloaded; [[ ! -e \$w/loaded ]] || residency=Ready
            echo '{"model":{"acquisitionState":{"_tag":"Installed","residencyState":{"_tag":"'\$residency'"}}}}'
        fi ;;
    'models pull')
        [[ \$3 != bad/* ]] || { echo '{"error":{"message":"No kernels for it.","code":"x"}}' >&2; exit 1; }
        echo '{"_tag":"Model","modelId":"'\$model'","outcome":"Installing"}'; echo "\$model" >> "\$w/installed" ;;
    'models load') : > "\$w/loaded" ;;
esac
CLI
    printf 'service %s\n' "$v" > "$d/cli/magnitude-service"
    printf 'engine %s\n' "$v" > "$d/engine/bin/magnitude-inference"
    chmod 0755 "$d/cli/magnitude"
    tar -C "$d/cli" -czf "$web/$v/cli.tar.gz" .
    tar -C "$d/engine" -czf "$web/$v/engine.tar.gz" .
    python3 -I - "$web/$v" "$v" <<'PY'
import hashlib, json, os, sys
d, v = sys.argv[1:]
def item(i, f):
    data = open(os.path.join(d, f), "rb").read()
    return {"id": i, "filename": f, "bytes": len(data), "sha256": hashlib.sha256(data).hexdigest()}
engine = item("icn-base-linux-x64-gnu", "engine.tar.gz")
engine["nativeBuild"] = "0.1.0+src." + v
json.dump({"version": v, "tag": "@magnitudedev/cli@" + v, "sourceCommit": "a" * 40,
           "artifacts": [item("cli-only-linux-x64-gnu", "cli.tar.gz"), engine]},
          open(os.path.join(d, "magnitude-release.json"), "w"))
PY
}
# pin_release VERSION: the deploy directory's tested release.
pin_release() {
    local f=$web/$1
    printf 'version=%s\nsource_commit=%s\ncli_file=cli.tar.gz\ncli_bytes=%s\ncli_sha256=%s\nengine_file=engine.tar.gz\nengine_bytes=%s\nengine_sha256=%s\nnative_build=0.1.0+src.%s\n' \
        "$1" "$(printf 'a%.0s' {1..40})" "$(stat -c %s "$f/cli.tar.gz")" "$(sha256sum "$f/cli.tar.gz" | cut -d' ' -f1)" \
        "$(stat -c %s "$f/engine.tar.gz")" "$(sha256sum "$f/engine.tar.gz" | cut -d' ' -f1)" "$1" > "$deploy/magnitude-release.txt"
}
for v in 1.0.0 1.1.0 1.2.0; do make_release "$v"; done
pin_release 1.0.0

# --- stubs ------------------------------------------------------------------------
stub() { printf '#!/usr/bin/env bash\necho "%s $*" >> "%s"\n%s\n' "$1" "$log" "$2" > "$bin/$1"; chmod +x "$bin/$1"; }
for name in apt-get groupadd useradd usermod chown sync; do stub "$name" 'exit 0'; done
stub sleep 'exec /usr/bin/sleep 0.05'
stub getent 'exit 2'
stub hostname 'echo "192.0.2.80 "'
stub openssl 'printf "%s\n" 0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef'
stub install 'a=(); while (( $# )); do case $1 in -o|-g) shift 2;; *) a+=("$1"); shift;; esac; done; exec /usr/bin/install "${a[@]}"'
stub runuser 'while [[ $1 != -- ]]; do shift; done; shift; exec "$@"'
# The service "runs" the release current pointed at when it was started, with
# the settings in config.json then. FAKE_BAD=VERSION never becomes ready.
cat > "$bin/systemctl" <<STUB
#!/usr/bin/env bash
echo "systemctl \$*" >> "$log"
case \$1 in
    restart) [[ \${FAKE_RESTART_FAILS:-0} != 1 ]] || exit 1
             readlink "$tmp_root/opt/cli/current" > "$world/running"; cp "$tmp_root/data/.magnitude/config.json" "$world/config" ;;
    stop) rm -f "$world/running" ;;
    is-active) [[ -e $world/running ]] ;;
    is-failed) [[ -e $world/running && \$(< "$world/running") == "\${FAKE_BAD:-none}" ]] ;;
esac
STUB
cat > "$bin/curl" <<STUB
#!/usr/bin/env bash
url=\${@: -1}; out=''; code=0; key=0
args=("\$@")
for (( i = 0; i < \$#; i++ )); do
    case \${args[i]} in
        -o) out=\${args[i+1]} ;; -w) code=1 ;;
        -H) [[ \$(cat "\${args[i+1]#@}") != "Authorization: Bearer 0123456789abcdef"* ]] || key=1 ;;
    esac
done
echo "curl \$url" >> "$log"
[[ "\$*" != *0123456789abcdef* ]] || echo 'KEY ON A COMMAND LINE' >> "$log"
if [[ \$url == https://github.com/* ]]; then
    [[ \${FAKE_OFFLINE:-0} != 1 ]] || exit 6
    v=\${url#*cli%40}; f=$web/\${v%%/*}/\${url##*/}
    [[ -f \$f ]] || exit 22
    if [[ -n \$out ]]; then cp "\$f" "\$out"; else cat "\$f"; fi
    exit
fi
[[ -e $world/running ]] || { [[ \$code == 0 ]] || printf 000; exit 7; }
v=\$(< "$world/running")
[[ \$v != "\${FAKE_BAD:-none}" ]] || exit 7
port=\$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["network"]["port"])' "$world/config")
[[ \$url == *":\$port/"* ]] || { [[ \$code == 0 ]] || printf 000; exit 7; }
case \$url in
    */health) printf '{"service":"magnitude-acn","version":"%s","state":{"_tag":"Ready"}}' "\$v" ;;
    http://127.0.0.1*/inference/v1/models)
        [[ "\${FAKE_DROPS_MODELS:-none}" != "\$v" ]] || { echo '{"data":[]}'; exit 0; }
        python3 -I -c 'import json,os,sys; p=sys.argv[1]; print(json.dumps({"data":[{"id":l.strip()} for l in (open(p) if os.path.exists(p) else [])]}))' "$world/installed" ;;
    */inference/v1/models)
        if (( key )) || [[ \${FAKE_OPEN_API:-none} == "\$v" ]]; then printf 200; else printf 401; fi ;;
esac
STUB
chmod +x "$bin/systemctl" "$bin/curl"

export MAGNITUDE_DIR=$tmp_root/opt MAGNITUDE_DATA_DIR=$tmp_root/data MAGNITUDE_ETC_DIR=$tmp_root/etc/magnitude-target \
    MAGNITUDE_STATE_DIR=$tmp_root/state UNIT_DIR=$tmp_root/units CLI_WRAPPER=$tmp_root/magnitude-cli VULKAN_ICD_DIR=$tmp_root/icd \
    GPU_NODES="$tmp_root/none*" DRI_NODES="$tmp_root/none*" OSR_INTERRUPT_LOG=$tmp_root/interrupt.log
mkdir -p "$tmp_root/etc" "$UNIT_DIR"
echo '{"initializing":false,"models":[]}' > "$world/recommend"
rt() {  # rt ENV=VAL... [--option]: one run; output and rc
    local -a env=()
    while [[ ${1:-} == *=* ]]; do env+=("$1"); shift; done
    : > "$log"; rc=0
    output=$(env "PATH=$bin:$PATH" MAGNITUDE_READY_TIMEOUT=2 "${env[@]}" bash "$deploy/install-target.sh" "$@" 2>&1) || rc=$?
    ! grep -q 'KEY ON A COMMAND LINE' "$log" || fail 'the API key was on a command line'
    [[ $output != *0123456789abcdef* ]] || fail 'the API key was printed'
}
good() { rt "$@"; (( rc == 0 )) || fail "run failed: $*"; }
bad() { local why=$1; shift; rt "$@"; (( rc != 0 )) || fail "run succeeded: $*"; [[ $output == *"$why"* ]] || fail "no \"$why\""; }
config() { python3 -I -c 'import json,sys; print(eval(sys.argv[2], {"c": json.load(open(sys.argv[1]))}))' "$MAGNITUDE_DATA_DIR/.magnitude/config.json" "$1"; }
running() { cat "$world/running" 2>/dev/null || echo stopped; }

# --- install --------------------------------------------------------------------------
bad 'run without --upgrade first' --upgrade
bad 'Could not fetch Magnitude 1.0.0' FAKE_OFFLINE=1 MAGNITUDE_PORT=10111
[[ -f $MAGNITUDE_ETC_DIR/pending-env ]] || fail 'no pending record after an interrupted install'
good
[[ $output == *'Resuming an interrupted install'* && $(config 'c["network"]["port"]') == 10111 ]] || fail 'an interrupted install did not keep its settings'
[[ $(running) == 1.0.0 && $(readlink "$MAGNITUDE_DIR/inference/current") == 1.0.0 ]] || fail 'the release is not in use'
[[ $(cat "$MAGNITUDE_DIR/inference/current/installation.json") == '{"schemaVersion":1,"nativeBuild":"0.1.0+src.1.0.0"}' ]] || fail 'installation.json'
[[ $(config '(c["autoDownloadUpdates"], c["pinnedVersion"], c["modelIdleTimeoutMinutes"], c["network"]["enabled"], c["network"]["requireApiKey"], c["network"]["remoteApp"])') == "(False, '1.0.0', None, True, True, False)" ]] || fail 'config.json'
[[ $(stat -c %a "$MAGNITUDE_DATA_DIR/.magnitude/config.json") == 600 && $(stat -c %a "$MAGNITUDE_ETC_DIR/api-key") == 600 ]] || fail 'the key files are not private'
[[ ! -e $MAGNITUDE_ETC_DIR/pending-env && -f $MAGNITUDE_ETC_DIR/installed-env ]] || fail 'records'
! grep -q 'libvulkan\|mesa' "$log" || fail 'a CPU-only CT got Vulkan packages'
pass 'install: resumes, unpacks the checked release, writes private settings'

good
[[ $output == *'nothing to do'* ]] || fail 'an unchanged rerun did something'
! grep -q 'systemctl stop\|systemctl restart\|github.com' "$log" || fail 'an unchanged rerun touched the service or the network'
pass 'an unchanged rerun does nothing'

rc=0; "$CLI_WRAPPER" update >/dev/null 2>&1 || rc=$?; (( rc == 1 )) || fail 'the wrapper runs the updater'
rc=0; "$CLI_WRAPPER" serve >/dev/null 2>&1 || rc=$?; (( rc == 1 )) || fail 'the wrapper starts a second server'
pass 'the magnitude command refuses update and serve'

# --- settings ---------------------------------------------------------------------------
python3 -I - "$MAGNITUDE_DATA_DIR/.magnitude/config.json" <<'PY'
import json, sys
c = json.load(open(sys.argv[1])); c["memoryLimits"] = {"host": 1}; json.dump(c, open(sys.argv[1], "w"))
PY
good MAGNITUDE_PORT=10100 MAGNITUDE_IDLE_MINUTES=60 MAGNITUDE_WEB_APP=true MAGNITUDE_ALLOWED_HOSTS=ai.lan,Mag.example.org
[[ $(config '(c["network"]["port"], c["modelIdleTimeoutMinutes"], c["network"]["remoteApp"], c["network"]["allowedHosts"], c["memoryLimits"])') == "(10100, 60, True, ['ai.lan', 'mag.example.org'], {'host': 1})" ]] || fail 'settings were not applied, or another key was lost'
good; [[ $output == *'nothing to do'* && $(config 'c["network"]["port"]') == 10100 ]] || fail 'settings were not kept'
for v in MAGNITUDE_PORT=80 MAGNITUDE_PORT=99999 MAGNITUDE_IDLE_MINUTES=0 MAGNITUDE_WEB_APP=yes MAGNITUDE_ALLOWED_HOSTS=a:1 \
         MAGNITUDE_VERSION=latest MAGNITUDE_MODEL=qwen MAGNITUDE_CONTEXT=big; do
    bad "${v%%=*} must" "$v"
    ! grep -q 'systemctl stop' "$log" || fail "$v stopped the service"
done
pass 'settings change, persist and are validated before anything stops'

# --- upgrade and rollback -----------------------------------------------------------------
echo hf:a/b/model.gguf > "$world/installed"
pin_release 1.1.0
bad 'was not stopped or changed' FAKE_OFFLINE=1 --upgrade
[[ $(running) == 1.0.0 ]] || fail 'a failed fetch stopped the service'
sed -i 's/^engine_sha256=.*/engine_sha256='"$(printf '0%.0s' {1..64})"'/' "$deploy/magnitude-release.txt"
bad 'was not stopped or changed' --upgrade
[[ $output == *'has SHA-256'* && $(running) == 1.0.0 && ! -e $MAGNITUDE_DIR/cli/1.1.0 ]] || fail 'a wrong checksum was accepted'
pass 'a failed download or checksum changes nothing'
pin_release 1.1.0

for how in FAKE_BAD=1.1.0 FAKE_DROPS_MODELS=1.1.0 FAKE_OPEN_API=1.1.0; do
    bad 'Magnitude is running 1.0.0 again' "$how" MAGNITUDE_PORT=10222 MAGNITUDE_IDLE_MINUTES=5 --upgrade
    [[ $(running) == 1.0.0 && $(readlink "$MAGNITUDE_DIR/inference/current") == 1.0.0 ]] || fail "$how: not back on 1.0.0"
    [[ $(config '(c["network"]["port"], c["modelIdleTimeoutMinutes"], c["pinnedVersion"])') == "(10100, 60, '1.0.0')" ]] || fail "$how: settings not restored"
    [[ -z $(ls "$MAGNITUDE_STATE_DIR") ]] || fail "$how: the snapshot was left behind"
    grep -qx MAGNITUDE_PORT=10100 "$MAGNITUDE_ETC_DIR/installed-env" || fail "$how: the failed settings were recorded"
done
pass 'a release that does not start, drops a model or opens the API is rolled back with its settings'

good --upgrade
[[ $(running) == 1.1.0 && $(config 'c["pinnedVersion"]') == 1.1.0 && ! -e $MAGNITUDE_DIR/cli/1.0.0 && ! -e $MAGNITUDE_DIR/inference/1.0.0 ]] || fail 'upgrade'
pass 'upgrade: the new release serves and the old one is removed'

good MAGNITUDE_VERSION=v1.2.0 --upgrade
[[ $output == *'not the release tested here'* && $(running) == 1.2.0 ]] || fail 'a release checked against its own manifest'
bad 'was not stopped or changed' MAGNITUDE_VERSION=9.9.9 --upgrade
good --upgrade; [[ $(running) == 1.1.0 ]] || fail 'back to the pin'
pass 'MAGNITUDE_VERSION installs another release by its own manifest; the next run returns to the pin'

pin_release 1.2.0
bad 'Rollback to 1.1.0 failed too' FAKE_RESTART_FAILS=1 --upgrade
[[ -s $MAGNITUDE_STATE_DIR/rollback-config.json ]] || fail 'a failed rollback dropped its snapshot'
bad 'A rollback failed earlier' --upgrade
rm -f "$MAGNITUDE_STATE_DIR/rollback-failed"
good --upgrade; [[ $(running) == 1.2.0 ]] || fail 'recovery after a failed rollback'
pass 'a failed rollback keeps the snapshot and stops later runs until it is cleared'

mv "$MAGNITUDE_ETC_DIR/installed-env" "$tmp_root/kept"; rm "$MAGNITUDE_ETC_DIR/installed-settings"
bad 'no readable settings record'
mv "$tmp_root/kept" "$MAGNITUDE_ETC_DIR/installed-env"
good
pass 'an installation without its record is refused, not reset to defaults'

# --- models -----------------------------------------------------------------------------------
bad 'Set MAGNITUDE_MODEL' --model
id=hf:unsloth/Qwen3.5-4B-MTP-GGUF/Qwen3.5-4B-UD-Q5_K_XL.gguf
rm -f "$world/installed" "$world/loaded"
bad 'recommends no model for this CT yet' MAGNITUDE_MODEL=auto --model
good MAGNITUDE_MODEL=qwen3.5-4b --model
grep -qx 'magnitude models pull qwen3.5-4b:gguf:q5 --json' "$log" || fail 'no fallback to the largest quant that fits'
[[ $output == *"Magnitude serves $id"* ]] || fail 'the model is not served'
echo '{"initializing":false,"models":[{"base":"other","model":{"modelId":"hf:o/o/o.gguf"}},{"base":"qwen3.5-4b","model":{"modelId":"'"$id"'"}}]}' > "$world/recommend"
good MAGNITUDE_MODEL=qwen3.5-4b MAGNITUDE_CONTEXT=64k MAGNITUDE_DRAFTER=none --model
grep -qx "magnitude models pull $id --json --context 64k" "$log" || fail 'Magnitude'"'"'s own choice of quant was not used'
grep -qx "magnitude models drafter $id none" "$log" || fail 'the drafter was not set'
good MAGNITUDE_MODEL=auto --model; grep -qx 'magnitude models pull hf:o/o/o.gguf --json' "$log" || fail 'auto is not the first recommendation'
good MAGNITUDE_MODEL=unsloth/x-GGUF:Q4_K_M MAGNITUDE_DRAFTER=none --model
grep -qx 'magnitude models pull unsloth/x-GGUF:Q4_K_M --json --drafter none' "$log" || fail 'a Hugging Face reference'
bad 'refused bad/x: No kernels for it.' MAGNITUDE_MODEL=bad/x --model
: > "$world/download-fails"
bad 'could not download' MAGNITUDE_MODEL=unsloth/x-GGUF --model
[[ $output == *'Retry with: MAGNITUDE_MODEL=unsloth/x-GGUF'* && $(running) == 1.2.0 ]] || fail 'a failed download'
rm "$world/download-fails"
pass 'models: auto, a catalog ID, a repository, and failures that leave the server up'

printf 'Magnitude upgrade: %s cases passed.\n' "$passed"
