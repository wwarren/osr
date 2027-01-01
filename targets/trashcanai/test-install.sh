#!/usr/bin/env bash
# Exercise install-target.sh: its helpers (checkout checks, the preset for the
# cards or the RAM, the CPU build options, the served presets, the weights
# manifest), then whole-script runs against a temporary tree with stubbed git,
# cmake, vulkaninfo, systemctl, curl (Hugging Face and llama-server's API) and
# account tools. Nothing is downloaded, built, installed or started.
# The TRASHCANAI_* assignments below are read by the sourced helpers.
# shellcheck disable=SC2034
set -Eeuo pipefail
exec </dev/null
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
note() { printf '%s\n' "$*" >&2; }
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }

tmp_root=$(mktemp -d "${TMPDIR:-/tmp}/trashcanai-target-test.XXXXXX")
cleanup() {
    [[ $tmp_root == "${TMPDIR:-/tmp}"/trashcanai-target-test.* ]] || return
    rm -rf -- "$tmp_root"
}
trap cleanup EXIT
passed=0
pass() { passed=$((passed + 1)); printf 'PASS %s\n' "$1"; }

# A minimal TrashCanAI checkout: its preset file, with the presets used below as
# upstream writes them.
fixture=$tmp_root/upstream
mkdir -p "$fixture/scripts"
cat > "$fixture/scripts/trashcan-models.ini" <<'INI'
; Use with: llama-server --models-preset ~/.trashcan-models.ini --models-max 1
version = 1

[*]
threads = 12
ctx-size = 4096
parallel = 1
jinja = true

[trash-fast]
; Tier 1: Quick autocomplete
model = /home/YOUR_USER/models/qwen2.5-coder-1.5b-instruct-q8_0.gguf
n-gpu-layers = 99
split-mode = tensor
tensor-split = 1,1
flash-attn = on

[trash-heavy]
model = /home/YOUR_USER/models/qwen2.5-coder-32b-instruct-q4_k_m.gguf
n-gpu-layers = 0

[trash-vision]
model = /home/YOUR_USER/models/moondream2-text-model-f16.gguf
mmproj = /home/YOUR_USER/models/moondream2-mmproj-f16.gguf
n-gpu-layers = 99
split-mode = layer
tensor-split = 1,1
ctx-size = 2048
no-jinja = true
chat-template = vicuna

[trash-moe-qwen]
model = /home/YOUR_USER/models/Qwen3.6-35B-A3B-UD-Q4_K_M.gguf
n-gpu-layers = 0
ctx-size = 8192

[trash-qwen35-fast]
model = /home/YOUR_USER/models/Qwen3.5-2B-Q4_K_M.gguf
n-gpu-layers = 99
split-mode = tensor
tensor-split = 1,1
flash-attn = on
reasoning-budget = 0

[trash-qwen35-code]
model = /home/YOUR_USER/models/Qwen3.5-4B-Q4_K_M.gguf
n-gpu-layers = 99
split-mode = tensor
tensor-split = 1,1
flash-attn = on
reasoning-budget = 0

[trash-qwen35-9b]
model = /home/YOUR_USER/models/Qwen3.5-9B-Q4_K_M.gguf
n-gpu-layers = 99
split-mode = tensor
tensor-split = 1,1
flash-attn = on
reasoning-budget = 0
INI
ini=$fixture/scripts/trashcan-models.ini

# --- helpers in isolation ----------------------------------------------------
# shellcheck disable=SC1090
source <(awk '
    /^# Install helpers/ { capture=1; next }
    /^# End install helpers\./ { capture=0 }
    capture { print }
' "$script_dir/install-target.sh")
for helper in preset_values validate_checkout weight_rows auto_models auto_threads cpu_cmake_args engine_id valid_models \
              validate_settings settings_env load_settings fingerprint_env saved_settings server_env served_presets \
              presets_file key_file settings_fingerprint; do
    declare -F "$helper" >/dev/null || die "Helper extraction failed: $helper"
done
source_dir=$script_dir
TRASHCANAI_DIR=$fixture TRASHCANAI_DATA_DIR=/var/lib/trashcanai TRASHCANAI_CONFIG_DIR=/etc/trashcanai
TRASHCANAI_BACKEND=vulkan TRASHCANAI_MODELS=trash-qwen35-9b TRASHCANAI_PORT=8080 TRASHCANAI_CONTEXT=auto TRASHCANAI_THREADS=12
TRASHCANAI_VERIFY=true TRASHCANAI_LLAMA_COMMIT=$(< "$script_dir/llama-commit.txt")
CPUINFO=$tmp_root/cpuinfo gpu_count=2
printf 'physical id\t: 0\ncpu cores\t: 12\nflags\t\t: fpu sse4_2 avx f16c\n' > "$CPUINFO"

validate_checkout "$fixture" || fail 'the fixture checkout was refused'
cp -a "$fixture" "$tmp_root/broken"
broken=$tmp_root/broken/scripts/trashcan-models.ini
rejects() {  # MESSAGE SED-EXPRESSION: the preset file edited like this is refused
    local out
    sed "$2" "$ini" > "$broken"
    out=$(validate_checkout "$tmp_root/broken" 2>&1) && fail "a checkout was accepted after $2"
    [[ $out == *"$1"* ]] || fail "message for $2: $out"
}
rejects 'version = 1 missing' '/^version/d'
rejects 'header version = 2' 's/^version = 1/version = 2/'
rejects 'option api-key' 's/^flash-attn = on/api-key = x/'
rejects 'option host' 's/^jinja = true/host = 0.0.0.0/'
rejects 'option chat-template' 's/= vicuna/= $(id)/'
rejects 'not the reviewed Qwen3.5-9B-Q4_K_M.gguf' 's/Qwen3.5-9B-Q4_K_M/Qwen3.5-9B-Q8_0/'
rejects 'uses no model file' 's/^\[trash-qwen35-9b\]/[renamed]/'
rm -f "$broken"
out=$(validate_checkout "$tmp_root/broken" 2>&1) && fail 'a checkout without presets was accepted'
[[ $out == *'lacks scripts/trashcan-models.ini'* ]] || fail "missing file message: $out"
pass 'a checkout must carry known preset options only and the reviewed model files'

[[ $(auto_models vulkan 6144 2) == trash-qwen35-9b && $(auto_models vulkan 12288 2) == trash-qwen35-9b &&
   $(auto_models vulkan 6144 1) == trash-qwen35-code && $(auto_models vulkan 4096 2) == trash-qwen35-code &&
   $(auto_models vulkan 3072 1) == trash-qwen35-fast && $(auto_models vulkan 2048 1) == trash-qwen35-fast &&
   $(auto_models cpu 65536) == trash-moe-qwen && $(auto_models cpu 16384) == trash-qwen35-code &&
   $(auto_models cpu 8192) == trash-qwen35-fast ]] || fail 'auto presets'
nproc() { echo 24; }
[[ $(auto_threads) == 12 ]] || fail "threads on a 12-core CPU: $(auto_threads)"
nproc() { echo 6; }
[[ $(auto_threads) == 6 ]] || fail 'threads in a 6-core CT'
unset -f nproc
pass 'the preset follows the cards together or the RAM; threads stop at the physical cores'

[[ $(cpu_cmake_args | paste -sd' ') == '-DGGML_NATIVE=OFF -DGGML_SSE42=ON -DGGML_AVX=ON -DGGML_F16C=ON -DGGML_AVX2=OFF -DGGML_BMI2=OFF -DGGML_FMA=OFF -DGGML_AVX_VNNI=OFF -DGGML_AVX512=OFF' ]] ||
    fail "Ivy Bridge build: $(cpu_cmake_args | paste -sd' ')"
ivy=$(engine_id)
printf 'flags\t\t: fpu sse4_2 avx f16c avx2 bmi2 fma\n' > "$tmp_root/haswell"
[[ $(CPUINFO=$tmp_root/haswell; cpu_cmake_args) == *-DGGML_AVX2=ON*-DGGML_FMA=ON* ]] || fail 'Haswell build'
[[ $(CPUINFO=$tmp_root/haswell; engine_id) != "$ivy" ]] || fail 'another CPU kept the engine'
[[ $(TRASHCANAI_BACKEND=cpu; engine_id) != "$ivy" ]] || fail 'another backend kept the engine'
: > "$tmp_root/noflags"
(CPUINFO=$tmp_root/noflags; cpu_cmake_args >/dev/null 2>&1) && fail 'a CPU without flags was built for'
pass 'the engine is built for exactly what the CPU lists: AVX and F16C, no AVX2 or FMA on Ivy Bridge'

# Many cores: nothing may complain of a broken pipe when SIGPIPE is ignored, as
# it is under pct exec, and the first core's flags count.
awk 'BEGIN { print "flags\t\t: fpu sse4_2 avx f16c"; for (i = 0; i < 20000; i++) print "flags\t\t: fpu avx2 fma bmi2" }' > "$tmp_root/manycores"
out=$(trap '' PIPE; CPUINFO=$tmp_root/manycores; cpu_cmake_args 2>&1) || fail 'a CPU with many cores was refused'
[[ $out == "$(cpu_cmake_args)" ]] || fail "many cores: $out"
pass 'a CPU with many cores is read without a broken pipe'

TRASHCANAI_MODELS=trash-qwen35-9b,trash-moe-qwen,trash-vision
out=$(served_presets)
expected='; Written by install-target.sh from scripts/trashcan-models.ini; do not edit.
version = 1

[*]
threads = 12
ctx-size = 4096
parallel = 1
jinja = true

[trash-vision]
model = /var/lib/trashcanai/models/moondream2-text-model-f16.gguf
mmproj = /var/lib/trashcanai/models/moondream2-mmproj-f16.gguf
n-gpu-layers = 99
split-mode = layer
tensor-split = 1,1
ctx-size = 2048
no-jinja = true
chat-template = vicuna

[trash-moe-qwen]
model = /var/lib/trashcanai/models/Qwen3.6-35B-A3B-UD-Q4_K_M.gguf
n-gpu-layers = 0
ctx-size = 8192

[trash-qwen35-9b]
load-on-startup = true
model = /var/lib/trashcanai/models/Qwen3.5-9B-Q4_K_M.gguf
n-gpu-layers = 99
split-mode = tensor
tensor-split = 1,1
flash-attn = on
reasoning-budget = 0'
[[ $out == "$expected" ]] || fail "served presets: $(diff <(echo "$expected") <(echo "$out"))"
out=$(TRASHCANAI_CONTEXT=16384 TRASHCANAI_THREADS=8; served_presets)
[[ $(grep -c '^ctx-size = 16384$' <<< "$out") == 2 && $out == *'ctx-size = 2048'* && $out == *'threads = 8'* ]] ||
    fail "context override: $out"
out=$(gpu_count=1; served_presets)
[[ $out != *tensor-split* && $(grep -c '^split-mode = none$' <<< "$out") == 2 ]] || fail "one card: $out"
out=$(TRASHCANAI_BACKEND=cpu gpu_count=0; served_presets)
[[ $out != *split* && $(grep -c '^n-gpu-layers = 0$' <<< "$out") == 3 ]] || fail "CPU: $out"
pass "only the selected presets are served, with this CT's paths, threads and cards; moondream2 keeps its 2048 tokens"

manifest=$script_dir/trashcanai-weights.txt
rows=$(weight_rows "$manifest" "${PRESET_IDS[@]}") || fail 'the shipped manifest was refused'
[[ $(wc -l <<< "$rows") == 15 ]] || fail 'the 15 files of the 14 presets'
awk '$5 !~ /\/resolve\/[0-9a-f]{40}\// { exit 1 }' <<< "$rows" || fail 'a URL is not pinned to a commit'
[[ $(weight_rows "$manifest" trash-vision | wc -l) == 2 ]] || fail 'the vision preset has two files'
weight_rows "$manifest" trash-nope >/dev/null 2>&1 && fail 'an unknown preset had weights'
sed 's/sha256:/md5:/' "$manifest" > "$tmp_root/bad-weights"
weight_rows "$tmp_root/bad-weights" trash-fast >/dev/null 2>&1 && fail 'a manifest without SHA-256 was accepted'
pass 'every preset has its files pinned by commit, size and SHA-256'

TRASHCANAI_MODELS=trash-qwen35-9b
refuses() {  # MESSAGE NAME=VALUE: the setting is refused with that message
    local out
    out=$( (printf -v "${2%%=*}" '%s' "${2#*=}"; validate_settings) 2>&1) && fail "accepted $2"
    [[ $out == *"$1"* ]] || fail "message for $2: $out"
}
validate_settings
refuses 'TRASHCANAI_BACKEND must be' TRASHCANAI_BACKEND=cuda
refuses 'TRASHCANAI_MODELS must be' TRASHCANAI_MODELS=qwen
refuses 'without repeats' TRASHCANAI_MODELS=trash-fast,trash-fast
refuses 'TRASHCANAI_MODELS must be' TRASHCANAI_MODELS=trash-fast,
refuses 'Invalid TRASHCANAI_PORT' TRASHCANAI_PORT=70000
refuses 'TRASHCANAI_CONTEXT must be' TRASHCANAI_CONTEXT=512
refuses 'TRASHCANAI_THREADS must be' TRASHCANAI_THREADS=0
settings_env > "$tmp_root/settings"
(TRASHCANAI_MODELS=x TRASHCANAI_PORT=1; load_settings "$tmp_root/settings" && [[ $TRASHCANAI_MODELS == trash-qwen35-9b && $TRASHCANAI_PORT == 8080 ]]) || fail 'settings round trip'
[[ $(fingerprint_env <(settings_fingerprint) | sort) == "$(sort "$tmp_root/settings")" ]] || fail 'the fingerprint does not name every setting'
grep -q 'api' <(server_env) && fail 'the unit environment mentions a key'
pass 'settings are validated, recorded and read back; the unit environment holds no key'

unset "${SETTING_KEYS[@]}" TRASHCANAI_DIR TRASHCANAI_DATA_DIR TRASHCANAI_CONFIG_DIR TRASHCANAI_VERIFY TRASHCANAI_LLAMA_COMMIT CPUINFO

# --- whole-script runs --------------------------------------------------------
if (( EUID != 0 )); then
    echo 'SKIP whole-script cases need root (they run against a temporary tree only)'
    printf '%s install cases passed. No system files, packages or services were touched.\n' "$passed"
    exit 0
fi
# The installer runs from a copy whose manifest lists small fixture files.
deploy=$tmp_root/deploy; mkdir -p "$deploy"
cp "$script_dir/install-target.sh" "$script_dir/trashcanai.service" "$script_dir/upstream-commit.txt" "$script_dir/llama-commit.txt" "$deploy/"
target=$deploy/install-target.sh
log=$tmp_root/calls.log
hf=$tmp_root/hf; mkdir -p "$hf"
url=https://huggingface.co/test/repo/resolve/0123456789abcdef0123456789abcdef01234567
while read -r preset name _; do
    [[ -n $preset && $preset != \#* ]] || continue
    { printf GGUF; head -c $(( 1000 + RANDOM % 1000 )) /dev/urandom; } > "$hf/$name"
    printf '%s %s %s sha256:%s %s/%s\n' "$preset" "$name" "$(stat -c %s "$hf/$name")" "$(sha256sum "$hf/$name" | cut -d' ' -f1)" "$url" "$name"
done < "$manifest" > "$deploy/trashcanai-weights.txt"
nine=Qwen3.5-9B-Q4_K_M.gguf four=Qwen3.5-4B-Q4_K_M.gguf

bin=$tmp_root/bin; mkdir -p "$bin"
stub() { printf '#!/usr/bin/env bash\necho "%s $*" >> "%s"\n%s\n' "$1" "$log" "$2" > "$bin/$1"; chmod +x "$bin/$1"; }
stub getent 'exit 2'
stub mv 'if [[ ${FAKE_METADATA_FAIL:-0} == 1 && ${*: -1} == */installed-settings ]]; then exit 1; fi; exec /usr/bin/mv "$@"'
for command_name in apt-get groupadd useradd usermod chown chgrp sleep ldd; do stub "$command_name" 'exit 0'; done
stub stat 'if [[ $1 == -c && $2 == %g ]]; then echo 44; elif [[ $1 == -c && $2 == %G ]]; then echo video; else exec /usr/bin/stat "$@"; fi'
stub systemctl 'case "$1" in is-failed) exit 1;; is-active) exit "${FAKE_INACTIVE:-0}";; esac; exit 0'
stub tar 'if [[ ${FAKE_SNAPSHOT_FAIL:-0} == 1 && $* == *"-cpf "* ]]; then exit 1; fi; exec /usr/bin/tar "$@"'
stub runuser 'while [[ $1 != -- ]]; do shift; done; shift; [[ ${FAKE_NO_GPU_ACCESS:-0} == 1 && " $* " == *" test -"[rw]" "* ]] && exit 1; exec "$@"'
stub install 'a=(); while (( $# )); do case $1 in -o|-g) shift 2;; *) a+=("$1"); shift;; esac; done; exec /usr/bin/install "${a[@]}"'
stub df 'printf "Filesystem 1-blocks Used Available Capacity Mounted\nfake 1 1 %s 1%% /\n" "${FAKE_DF_AVAIL:-1099511627776}"'
stub nproc 'echo "${FAKE_NPROC:-6}"'
# vulkaninfo: FAKE_VULKAN discrete GPUs and Mesa's CPU renderer.
stub vulkaninfo 'for ((i = 0; i < ${FAKE_VULKAN:-2}; i++)); do printf "\tdeviceType = PHYSICAL_DEVICE_TYPE_DISCRETE_GPU\n\tdeviceName = AMD Radeon HD 7900 (RADV TAHITI)\n"; done; printf "\tdeviceType = PHYSICAL_DEVICE_TYPE_CPU\n\tdeviceName = llvmpipe\n"'
# cmake: the build step makes a llama-server; FAKE_BUILD_FAIL=1 fails it.
stub cmake 'if [[ $1 == --build ]]; then [[ ${FAKE_BUILD_FAIL:-0} == 1 ]] && exit 1; mkdir -p "$2/bin"; printf "#!/bin/sh\necho version $RANDOM$RANDOM\n" > "$2/bin/llama-server"; chmod +x "$2/bin/llama-server"; fi; exit 0'
# curl: Hugging Face HEAD answers and resumable downloads, and llama-server's
# router as the served preset file sets it up. FAKE_HF_DOWN=1, FAKE_ETAG=<hex>,
# FAKE_CORRUPT=<name>, FAKE_CUT=<name>: as named. FAKE_READY=0: the server does
# not answer. FAKE_BAD_COMMIT=<commit>: at that commit the first model fails to
# load. FAKE_MUTE=<preset>: that preset gives no answer.
cat > "$bin/curl" <<STUB
#!/usr/bin/env bash
echo "curl \$*" >> "$log"
url=\${@: -1}
served=\$TRASHCANAI_CONFIG_DIR/models.ini
case \$url in
    https://huggingface.co/*)
        [[ \${FAKE_HF_DOWN:-0} == 1 ]] && exit 6
        name=\${url##*/}; src="$hf/\$name"
        [[ -f \$src ]] || exit 22
        if [[ " \$* " == *' -I '* ]]; then
            printf 'HTTP/2 302\r\nx-linked-size: %s\r\nx-linked-etag: "%s"\r\n' "\$(stat -c %s "\$src")" "\${FAKE_ETAG:-\$(sha256sum "\$src" | cut -d' ' -f1)}"
            exit 0
        fi
        out=''; from=0
        while (( \$# )); do case \$1 in -o) out=\$2; shift 2;; -C) from=\$2; shift 2;; *) shift;; esac; done
        echo "download \$name from \$from" >> "$log"
        if [[ \${FAKE_CUT:-} == "\$name" && ! -e "$tmp_root/cut-done" ]]; then
            touch "$tmp_root/cut-done"
            tail -c +\$(( from + 1 )) "\$src" | head -c 100 >> "\$out"; exit 18
        fi
        tail -c +\$(( from + 1 )) "\$src" >> "\$out"
        if [[ \${FAKE_CORRUPT:-} == "\$name" ]]; then printf 'X' | dd of="\$out" bs=1 seek=0 conv=notrunc status=none; fi
        exit 0 ;;
    */health) [[ \${FAKE_READY:-1} == 1 ]] || exit 7; echo '{"status":"ok"}' ;;
    */v1/models)
        bad=0; [[ \$(cat "\$TRASHCANAI_DIR/.git/HEAD") == "\${FAKE_BAD_COMMIT:-none}" ]] && bad=1
        awk -v bad="\$bad" 'BEGIN { printf "{\"object\":\"list\",\"data\":[" }
            /^\[trash/ { id = substr(\$0, 2, length(\$0) - 2); if (n++) printf ","; getline
                state = !/^load-on-startup/ ? "\"value\":\"unloaded\"" : bad ? "\"value\":\"unloaded\",\"failed\":true" : "\"value\":\"loaded\""
                printf "{\"id\":\"%s\",\"owned_by\":\"llamacpp\",\"status\":{%s}}", id, state }
            END { print "]}" }' "\$served" ;;
    */v1/chat/completions)
        [[ -z \${FAKE_MUTE:-} || \$* != *"\"\$FAKE_MUTE\""* ]] || exit 22
        echo '{"choices":[{"message":{"content":"Hello"}}],"usage":{"completion_tokens":2},"timings":{"predicted_per_second":14.51}}' ;;
    *) exit 22 ;;
esac
STUB
chmod +x "$bin/curl"
# git: fake shallow checkouts. Commits that were fetched or pinned with
# update-ref are "local" and can be checked out offline (the fixture tree is
# copied in). FAKE_FETCH_FAIL=1: every fetch fails.
cat > "$bin/git" <<STUB
#!/usr/bin/env bash
echo "git \$*" >> "$log"
dir=.
while [[ \$1 == -c || \$1 == -C ]]; do [[ \$1 == -C ]] && dir=\$2; shift 2; done
case \$1 in
    init) mkdir -p "\${@: -1}/.git" ;;
    remote) if [[ \$2 == add ]]; then echo "\$4" > "\$dir/.git/url"; else cat "\$dir/.git/url"; fi ;;
    fetch)
        [[ \${FAKE_FETCH_FAIL:-0} == 1 ]] && { echo 'fatal: unable to access' >&2; exit 128; }
        want=\${@: -1}
        [[ \$want =~ ^[0-9a-f]{40}\$ ]] || want=\$(printf '%s' "\$want" | sha1sum | cut -c1-40)
        echo "\$want" > "\$dir/.git/FETCH"; echo "\$want" >> "\$dir/.git/known" ;;
    update-ref) echo "\$3" >> "\$dir/.git/known" ;;
    checkout|reset)
        want=\${@: -1}
        grep -qx "\$want" "\$dir/.git/known" || { echo "fatal: reference is not a tree: \$want" >&2; exit 128; }
        echo "\$want" > "\$dir/.git/HEAD"
        cp -r "$fixture/." "\$dir/"
        if [[ \$want == "\${FAKE_ODD_COMMIT:-none}" ]]; then echo 'rpc = evil:1' >> "\$dir/scripts/trashcan-models.ini"; fi ;;
    rev-parse) if [[ \$2 == FETCH_HEAD* ]]; then cat "\$dir/.git/FETCH"; else cat "\$dir/.git/HEAD"; fi ;;
esac
STUB
chmod +x "$bin/git"

tree=$tmp_root/tree dev=$tmp_root/dev drm=$tmp_root/drm
# reset_tree: an empty CT with FAKE_CARDS (2) render nodes of FAKE_CARD_MIB (3072).
reset_tree() {
    local i node
    rm -rf "$tree" "$dev" "$drm" "$tmp_root/cut-done"
    mkdir -p "$tree/etc/systemd/system" "$dev" "$drm"
    for ((i = 0; i < ${FAKE_CARDS:-2}; i++)); do
        node=renderD$((128 + i))
        touch "$dev/$node"; mkdir -p "$drm/$node/device"
        echo $(( ${FAKE_CARD_MIB:-3072} * 1048576 )) > "$drm/$node/device/mem_info_vram_total"
    done
    printf 'MemTotal:       %s kB\n' "${FAKE_MEM_KIB:-16303104}" > "$tmp_root/meminfo"
    printf 'physical id\t: 0\ncpu cores\t: 12\nflags\t\t: fpu sse4_2 avx f16c\n' > "$tmp_root/cpuinfo"
    printf 'ID=debian\nVERSION_ID="%s"\n' "${FAKE_DEBIAN:-13}" > "$tmp_root/os-release"
    : > "$log"
}
common_env() {
    printf '%s\n' "PATH=$bin:$PATH" "TRASHCANAI_DIR=$tree/opt/trashcanai" "TRASHCANAI_DATA_DIR=$tree/var/lib/trashcanai" \
        "TRASHCANAI_ETC_DIR=$tree/etc/trashcanai-target" "TRASHCANAI_CONFIG_DIR=$tree/etc/trashcanai" \
        "TRASHCANAI_STATE_DIR=$tree/var/lib/trashcanai-target" "UNIT_DIR=$tree/etc/systemd/system" \
        "MEMINFO=$tmp_root/meminfo" "CPUINFO=$tmp_root/cpuinfo" "OS_RELEASE=$tmp_root/os-release" "DRM_SYSFS=$drm" \
        TRASHCANAI_READY_TIMEOUT=2 "TRASHCANAI_RENDER_GLOB=$dev/renderD*" "GPU_NODES=$dev/renderD*"
}
run_target() {
    local -a e
    mapfile -t e < <(common_env)
    env "${e[@]}" bash "$target" "$@"
}
contains() { grep -Fq -- "$1" "$2" || { sed -n '1,60p' "$2" >&2; fail "$2 lacks: $1"; }; }
ok() { "$@" > "$tmp_root/out" 2>&1 || { cat "$tmp_root/out"; fail "failed: $*"; }; }
not_ok() { if "$@" > "$tmp_root/out" 2>&1; then cat "$tmp_root/out"; fail "succeeded: $*"; fi; }
lacks() { if grep -qE -- "$1" "$2"; then fail "$3"; fi; }
etc=$tree/etc/trashcanai-target state=$tree/var/lib/trashcanai-target models=$tree/var/lib/trashcanai/models
served=$tree/etc/trashcanai/models.ini unit=$tree/etc/systemd/system/trashcanai.service head=$tree/opt/trashcanai/.git/HEAD
engine=$tree/opt/trashcanai/.osr/llama-server record=$tree/etc/trashcanai-target/installed-env
pin=$(< "$script_dir/upstream-commit.txt")

reset_tree
ok run_target
cmp -s "$unit" "$script_dir/trashcanai.service" || fail 'unit not installed'
key=$(< "$etc/api-key")
[[ $key =~ ^[0-9a-f]{64}$ && $(stat -c %a "$etc/api-key") == 600 ]] || fail 'the generated key'
[[ $(< "$tree/etc/trashcanai/api-key") == "$key" && $(stat -c %a "$tree/etc/trashcanai/api-key") == 640 && $(stat -c %a "$served") == 640 ]] || fail "the server's files"
for f in "$tmp_root/out" "$etc/trashcanai.env" "$log" "$served"; do lacks "$key" "$f" "the key is in $f"; done
[[ $(< "$head") == "$pin" ]] || fail 'not the pinned commit'
contains 'GPUs: 2, 6144 MiB together.' "$tmp_root/out"
contains 'Preset for these cards: trash-qwen35-9b.' "$tmp_root/out"
contains 'trash-qwen35-9b answers (2 tokens, 14.5 tokens/s).' "$tmp_root/out"
contains '-DGGML_AVX2=OFF' "$log"; contains '-DGGML_VULKAN=ON' "$log"; contains 'mesa-vulkan-drivers' "$log"
contains "fetch -q --depth 1 origin $(< "$script_dir/llama-commit.txt")" "$log"
contains 'usermod -aG video trashcanai' "$log"
contains "model = $models/$nine" "$served"
contains 'threads = 6' "$served"
contains 'TRASHCANAI_MODELS=trash-qwen35-9b' "$record"
[[ -x $engine && ! -e $tree/var/lib/trashcanai/engine && ! -e $tree/var/lib/trashcanai/build ]] || fail 'the engine, or build leftovers'
pass 'fresh install on two D500: the 9B preset, an Ivy Bridge Vulkan engine, the key only in private files'

cmp -s "$models/$nine" "$hf/$nine" || fail 'the 9B differs'
[[ $(ls -A "$models") == "$nine" ]] || fail "extra model files: $(ls -A "$models")"
pass 'only the selected preset is downloaded and verified'

: > "$log"
FAKE_HF_DOWN=1 ok run_target
contains 'nothing to do' "$tmp_root/out"
lacks 'systemctl (stop|restart)|^cmake|huggingface.co|sha256sum|^apt-get' "$log" 'an unchanged rerun did work'
pass 'an unchanged, healthy install is left running, with no build, download or rehash'

next=123456789abcdef0123456789abcdef012345678
: > "$log"
TRASHCANAI_COMMIT=$next ok run_target --upgrade
[[ $(< "$head") == "$next" && $(< "$etc/api-key") == "$key" ]] || fail 'upgrade'
lacks '^cmake' "$log" 'an upgrade with the same engine built it again'
[[ -z $(ls -A "$state") ]] || fail "snapshot left behind: $(ls -A "$state")"
pass 'a new upstream commit is applied without rebuilding llama.cpp, keeping the key'

: > "$log"
TRASHCANAI_COMMIT=$next FAKE_INACTIVE=3 ok run_target
contains 'Re-applying TrashCanAI' "$tmp_root/out"; contains 'systemctl restart trashcanai.service' "$log"
TRASHCANAI_COMMIT=$next TRASHCANAI_CONTEXT=8192 ok run_target
contains 'ctx-size = 8192' "$served"; contains 'TRASHCANAI_CONTEXT=8192' "$record"
echo 'port = 1' >> "$served"
TRASHCANAI_COMMIT=$next ok run_target
contains 'Re-applying TrashCanAI' "$tmp_root/out"; lacks '^port = 1' "$served" 'a hand edit survived'
contains 'ctx-size = 8192' "$served"
pass 'a stopped service, a changed setting or a hand-edited preset file is re-applied, and the setting is kept'

: > "$log"
other=7777777777777777777777777777777777777777
cp "$engine" "$tmp_root/old-engine"
FAKE_BUILD_FAIL=1 TRASHCANAI_COMMIT=$next TRASHCANAI_LLAMA_COMMIT=$other not_ok run_target --upgrade
contains 'was not stopped or changed' "$tmp_root/out"; lacks 'systemctl stop' "$log" 'a failed build stopped the service'
FAKE_FETCH_FAIL=1 TRASHCANAI_COMMIT=$other not_ok run_target --upgrade
contains 'was not stopped or changed' "$tmp_root/out"; lacks 'systemctl stop' "$log" 'a failed fetch stopped the service'
cmp -s "$engine" "$tmp_root/old-engine" || fail 'a failed build changed the engine'
pass 'a failed fetch or engine build leaves the running service untouched'

: > "$log"
bad=fedcba9876543210fedcba9876543210fedcba98
cp "$served" "$tmp_root/good.ini"; cp "$etc/installed-settings" "$tmp_root/good-settings"
FAKE_BAD_COMMIT=$bad TRASHCANAI_COMMIT=$bad TRASHCANAI_LLAMA_COMMIT=$other TRASHCANAI_PORT=8123 TRASHCANAI_CONTEXT=4096 not_ok run_target --upgrade
contains 'could not be loaded' "$tmp_root/out"; contains "TrashCanAI is running $next again" "$tmp_root/out"
[[ $(< "$head") == "$next" ]] || fail 'rollback did not restore HEAD'
cmp -s "$engine" "$tmp_root/old-engine" || fail 'rollback kept the new engine'
cmp -s "$served" "$tmp_root/good.ini" || fail 'rollback kept the new presets'
cmp -s "$etc/installed-settings" "$tmp_root/good-settings" || fail 'a failed upgrade changed the record'
contains 'TRASHCANAI_PORT=8080' "$etc/trashcanai.env"
[[ $(grep '^curl ' "$log" | tail -n1) == *':8080/'* ]] || fail 'the rollback was not checked on the recorded port'
[[ $(grep -c '^cmake --build' "$log") == 1 && $(awk '/^git .* reset / {r=1} r && /^(cmake|git .* fetch)/' "$log") == '' ]] || fail 'the rollback built or fetched'
: > "$log"
TRASHCANAI_COMMIT=$next TRASHCANAI_LLAMA_COMMIT=$other ok run_target --upgrade
contains 'built earlier' "$tmp_root/out"; lacks '^cmake' "$log" 'the staged engine was built again'
cmp -s "$engine" "$tmp_root/old-engine" && fail 'the new engine was not installed'
pass 'a failed upgrade returns to the previous commit, engine, presets and port offline; its built engine is reused'

FAKE_MUTE=trash-qwen35-9b TRASHCANAI_COMMIT=$bad TRASHCANAI_LLAMA_COMMIT=$other not_ok run_target --upgrade
contains 'trash-qwen35-9b did not answer' "$tmp_root/out"; contains "TrashCanAI is running $next again" "$tmp_root/out"
FAKE_ODD_COMMIT=$bad TRASHCANAI_COMMIT=$bad TRASHCANAI_LLAMA_COMMIT=$other not_ok run_target --upgrade
contains 'option rpc' "$tmp_root/out"; contains "TrashCanAI is running $next again" "$tmp_root/out"
: > "$log"
FAKE_SNAPSHOT_FAIL=1 TRASHCANAI_COMMIT=$bad TRASHCANAI_LLAMA_COMMIT=$other not_ok run_target --upgrade
contains 'Runtime snapshot failed; the previous service is running again.' "$tmp_root/out"
[[ $(< "$head") == "$next" ]] || fail 'a failed snapshot moved the checkout'
pass 'a preset that gives no answer, an unknown preset option or a failed snapshot keeps the previous release'

rm -f "$record"
FAKE_BAD_COMMIT=$bad TRASHCANAI_COMMIT=$bad TRASHCANAI_LLAMA_COMMIT=$other TRASHCANAI_PORT=8123 not_ok run_target --upgrade
contains 'No record of the previous settings' "$tmp_root/out"; contains "TrashCanAI is running $next again" "$tmp_root/out"
TRASHCANAI_COMMIT=$next TRASHCANAI_LLAMA_COMMIT=$other ok run_target
contains 'nothing to do' "$tmp_root/out"; [[ -f $record ]] || fail 'the settings record was not backfilled'
pass 'an install without its settings record still rolls back, and a healthy rerun writes it again'

FAKE_READY=0 TRASHCANAI_COMMIT=$bad TRASHCANAI_LLAMA_COMMIT=$other not_ok run_target --upgrade
contains "Rollback to $next failed too" "$tmp_root/out"; contains 'the snapshot is kept in' "$tmp_root/out"
[[ -s $state/rollback-runtime.tar && -e $state/rollback-failed ]] || fail 'a failed rollback kept no snapshot or marker'
: > "$log"
TRASHCANAI_COMMIT=$next not_ok run_target
contains 'A rollback failed earlier' "$tmp_root/out"; [[ ! -s $log ]] || fail 'a refused run did something'
pass 'a failed rollback keeps its snapshot, and the next run stops until someone has looked'

# --- cards, CPU and refusals ----------------------------------------------------
FAKE_CARD_MIB=2048 reset_tree
TRASHCANAI_MODELS=trash-qwen35-code,trash-fast ok run_target
contains 'Checking trash-fast...' "$tmp_root/out"
[[ $(grep '^Checking trash' "$tmp_root/out" | tail -n1) == 'Checking trash-qwen35-code...' ]] || fail 'the first preset was not left loaded'
[[ $(ls "$models" | wc -l) == 2 ]] || fail 'the files of both presets'
FAKE_CARD_MIB=2048 reset_tree
ok run_target
contains 'Preset for these cards: trash-qwen35-code.' "$tmp_root/out"
pass 'two D300 get the 4B; a list installs and checks every preset, the first one last'

FAKE_CARDS=0 FAKE_MEM_KIB=67108864 reset_tree
ok run_target
contains 'Preset for the CPU with this RAM: trash-moe-qwen.' "$tmp_root/out"
lacks 'vulkan' "$log" 'a CPU install used Vulkan'
lacks 'split' "$served" 'a CPU install splits over cards'
contains 'TRASHCANAI_BACKEND=cpu' "$record"
pass 'without a card the CPU serves a MoE preset, without Vulkan'

refused() { local message=$1; shift; not_ok env "$@" bash "$target"; contains "$message" "$tmp_root/out"; lacks '^(apt-get|git|cmake|download|systemctl)' "$log" "something ran before: $message"; }
mapfile -t base < <(common_env)
FAKE_DEBIAN=12 reset_tree; refused 'needs a Debian 13 CT' "${base[@]}"
FAKE_CARDS=3 reset_tree; refused 'at most two cards' "${base[@]}"
FAKE_CARDS=0 reset_tree; refused 'No GPU render node' "${base[@]}" TRASHCANAI_BACKEND=vulkan
reset_tree; rm "$drm/renderD129/device/mem_info_vram_total"; refused "Cannot read the cards' memory" "${base[@]}"
reset_tree; printf 'MemTotal: 2097152 kB\n' > "$tmp_root/meminfo"; refused 'has 2048 MiB of RAM' "${base[@]}"
refused 'Invalid TRASHCANAI_COMMIT' "${base[@]}" TRASHCANAI_COMMIT=main
refused 'Invalid TRASHCANAI_LLAMA_COMMIT' "${base[@]}" TRASHCANAI_LLAMA_COMMIT=v1.2.0
pass 'an unsuitable CT is refused before anything is installed'

reset_tree
FAKE_VULKAN=1 not_ok run_target
contains 'Vulkan sees 1 of the 2 passed-through GPUs' "$tmp_root/out"; contains 'amdgpu.si_support=1 radeon.si_support=0' "$tmp_root/out"
lacks '^(git|cmake|download)' "$log" 'a GPU Vulkan cannot see was built for'
reset_tree
FAKE_NO_GPU_ACCESS=1 not_ok run_target
contains 'cannot read and write' "$tmp_root/out"
pass 'a card the service cannot use stops the install, naming the host setting'

# --- weights ----------------------------------------------------------------------
reset_tree
FAKE_CUT=$nine ok run_target
contains "download $nine from 100" "$log"; cmp -s "$models/$nine" "$hf/$nine" || fail 'the resumed download differs'
reset_tree
TRASHCANAI_MODELS=trash-qwen35-code FAKE_CORRUPT=$four not_ok run_target
contains "Checksum mismatch for $four" "$tmp_root/out"; [[ ! -e $models/.$four.part && ! -e $unit ]] || fail 'corrupt leftovers'
ok run_target
contains 'Resuming an interrupted install' "$tmp_root/out"; contains 'TRASHCANAI_MODELS=trash-qwen35-code' "$record"
reset_tree
FAKE_ETAG=$(printf 'f%.0s' {1..64}) not_ok run_target
contains 'not the reviewed' "$tmp_root/out"; lacks '^download ' "$log" 'downloaded before the hashes were checked'
reset_tree
FAKE_DF_AVAIL=1073741824 not_ok run_target
contains 'pct resize' "$tmp_root/out"; lacks '^download ' "$log" 'downloaded without room'
pass 'downloads resume, are verified, and are refused when changed upstream or without disk space'

# --- saved settings ---------------------------------------------------------------
reset_tree
TRASHCANAI_PORT=8123 TRASHCANAI_CONTEXT=8192 TRASHCANAI_MODELS=trash-qwen35-code ok run_target
cp "$record" "$tmp_root/custom"
ok run_target --upgrade; contains 'nothing to do' "$tmp_root/out"
TRASHCANAI_PORT='' ok run_target; contains 'nothing to do' "$tmp_root/out"
cmp -s "$record" "$tmp_root/custom" || fail 'a bare rerun changed saved settings'
TRASHCANAI_PORT=8124 ok run_target --upgrade
cmp -s "$record" <(sed 's/^TRASHCANAI_PORT=.*/TRASHCANAI_PORT=8124/' "$tmp_root/custom") || fail 'an override reset another setting'
pass 'reruns keep saved settings; an explicit value overrides only itself'

cp "$record" "$tmp_root/current"
sed -i 's/^TRASHCANAI_PORT=.*/TRASHCANAI_PORT=99999/' "$record"; : > "$log"
not_ok run_target; contains 'Invalid or incomplete' "$tmp_root/out"; [[ ! -s $log ]] || fail 'invalid settings touched the installation'
rm -f "$record"
ok run_target; contains 'Using the settings recorded in' "$tmp_root/out"
cmp -s "$record" "$tmp_root/current" || fail 'the fingerprint lost a setting'
rm -f "$record" "$etc/installed-settings"; : > "$log"
not_ok run_target; contains 'no readable settings record' "$tmp_root/out"; [[ ! -s $log ]] || fail 'lost records touched the installation'
mapfile -t recovery < "$tmp_root/current"
ok env "${base[@]}" "${recovery[@]}" bash "$target" --upgrade
cmp -s "$record" "$tmp_root/current" || fail 'explicit recovery changed a setting'
pass 'damaged or lost records are refused, never replaced by defaults; explicit settings recover them'

ok env "${base[@]}" TRASHCANAI_BACKEND=cpu bash "$target"
contains 'TRASHCANAI_BACKEND=cpu' "$record"; contains 'TRASHCANAI_MODELS=trash-qwen35-code' "$record"; contains 'TRASHCANAI_PORT=8124' "$record"
contains '-DGGML_AVX=ON' "$log"
pass 'a backend switch chooses the preset again and rebuilds the engine'

reset_tree
FAKE_METADATA_FAIL=1 TRASHCANAI_PORT=8123 not_ok run_target
[[ -f $etc/pending-env && -s $record && ! -e $etc/installed-settings ]] || fail 'an interrupted publication lost its records'
ok run_target
contains 'TRASHCANAI_PORT=8123' "$record"; [[ ! -e $etc/pending-env ]] || fail 'the checkpoint was kept'
pass 'a rerun recovers from an interruption between the two records'

out=$(env -i PATH="$PATH" bash "$target" --dry-run 2>&1) || fail "dry run: $out"
[[ $out == *"$pin"* && $out == *'the key [redacted]'* && $out == *'mesa-vulkan-drivers'* ]] || fail "dry run: $out"
out=$(env -i PATH="$PATH" TRASHCANAI_BACKEND=cpu TRASHCANAI_MODELS=trash-maple bash "$target" --dry-run --upgrade 2>&1) || fail "dry run: $out"
[[ $out == *'nothing to do'* && $out == *'trash-maple, cpu'* ]] || fail "dry-run upgrade: $out"
pass 'the dry runs show the pins and no key'

bash "$script_dir/../../tests/lib/check-target-records.sh" "$script_dir/install-target.sh" "$tmp_root/record-failures" ||
    fail 'atomic settings record failure tests'
pass 'failed and interrupted metadata writes preserve complete settings records'

printf '%s install cases passed. No system files, packages or services were touched.\n' "$passed"
