#!/usr/bin/env bash
# The Qwen4 engine build of install-target.sh, in whole-script runs against a
# temporary tree with stubbed git, setup.sh, Strata build script, systemctl and
# account tools. Nothing is downloaded, compiled, installed or started. What
# this target shares with Strata's is tested by targets/strata/test-install.sh.
set -Eeuo pipefail
exec </dev/null
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
fail() { printf 'FAIL %s\n' "$*" >&2; [[ ! -f ${tmp:-}/out ]] || tail -n 30 "$tmp/out" >&2; exit 1; }
passed=0
pass() { passed=$((passed + 1)); printf 'PASS %s\n' "$1"; }
if (( EUID != 0 )); then
    printf 'SKIP end-to-end cases (install-target.sh needs root)\n'
    exit 0
fi
tmp=$(mktemp -d "${TMPDIR:-/tmp}/strata-avx-test.XXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
deploy=$tmp/deploy bin=$tmp/bin tree=$tmp/tree log=$tmp/calls.log
mkdir -p "$deploy" "$bin" "$tree/etc/systemd/system" "$tree/opt" "$tree/var/lib" "$tmp/cuda/bin" "$tmp/source"
cp "$here/install-target.sh" "$here/strata.service" "$here/families.sh" "$deploy/"
printf 'ID=debian\nVERSION_ID=13\n' > "$tmp/os-release"
: > "$log"
stub() { printf '#!/usr/bin/env bash\necho "%s $*" >> "%s"\n%s\n' "$1" "$log" "$2" > "$bin/$1"; chmod +x "$bin/$1"; }
for name in apt-get groupadd useradd usermod chown sleep; do stub "$name" 'exit 0'; done
stub getent 'exit 2'
stub grep 'if [[ $* == "-qm1 -w avx /proc/cpuinfo" ]]; then exit "${FAKE_NO_AVX:-0}"; fi; exec /usr/bin/grep "$@"'
stub nvidia-smi 'if [[ $* == *compute_cap* ]]; then printf "%b" "${FAKE_CAPS:-7.5\\n}"; fi; exit 0'
stub systemctl 'case $1 in is-failed) exit 1;; esac; exit 0'
stub curl 'printf "{\"status\":\"ok\",\"loaded\":true}\n"'
stub runuser 'while [[ $1 != -- ]]; do shift; done; shift; exec "$@"'
stub install 'a=(); while (( $# )); do case $1 in -o|-g) shift 2;; *) a+=("$1"); shift;; esac; done; exec /usr/bin/install "${a[@]}"'
stub cmake 'while (( $# )); do case $1 in -B|--build) mkdir -p "$2/bin"; : > "$2/bin/strata-vision";; esac; shift; done'
printf '#!/bin/sh\n' > "$tmp/cuda/bin/nvcc"; chmod +x "$tmp/cuda/bin/nvcc"
ln -s "$(command -v true)" "$bin/g++"

# The fake checkout: setup.sh, the q4_lite geometry and Strata's build script.
mkdir -p "$tmp/source/engine/include/strata/core/geometries" "$tmp/source/tools/packaging"
: > "$tmp/source/engine/include/strata/core/geometries/q4_lite.hpp"
: > "$tmp/source/requirements-build.txt"
cat > "$tmp/source/setup.sh" <<STUB
#!/usr/bin/env bash
if [[ \$1 == --help ]]; then
    mkdir -p .venv/bin; printf '#!/bin/sh\n' > .venv/bin/python; chmod +x .venv/bin/python
    echo '--setup --no-start --build --yes --model --port --host --api-key --family --context --vision --data-dir --kv'
    exit 0
fi
echo "setup.sh floor=\${STRATA_ISA_FLOOR:-} components=\${STRATA_COMPONENTS_DIR:-} feed=\${STRATA_UPDATE_FEED:-}" >> "$log"
printf '#!/bin/sh\n' > run-model.sh; chmod +x run-model.sh
echo 'start script: run-model.sh'
STUB
cat > "$tmp/source/tools/packaging/build_cuda_linux.sh" <<STUB
echo "build SHAPE=\$SHAPE ARCHS=\$ARCHS VARIANT=\$VARIANT CUDA_HOME=\$CUDA_HOME EXTRA=\$STRATA_CMAKE_EXTRA vision=\$(ls "\$BUILD_VISION_DIR/bin" 2>/dev/null)" >> "$log"
[ -z "\${FAKE_BUILD_FAIL:-}" ] || exit 1
mkdir -p "\$BUILD" "\$OUT/0.1.99-linux-x86_64-cuda-cuda13"
printf 'STRATA_ISA_FLOOR:STRING=%s\nSTRATA_PORTABLE:BOOL=OFF\n' "\${FAKE_FLOOR-avx}" > "\$BUILD/CMakeCache.txt"
cat .git/HEAD > "\$OUT/0.1.99-linux-x86_64-cuda-cuda13/engine-component.json"
STUB
cat > "$bin/git" <<STUB
#!/usr/bin/env bash
dir=.
while [[ \$1 == -c || \$1 == -C ]]; do [[ \$1 == -C ]] && dir=\$2; shift 2; done
case \$1 in
    init) mkdir -p "\${@: -1}/.git" ;;
    remote) if [[ \$2 == add ]]; then echo "\$4" > "\$dir/.git/url"; else cat "\$dir/.git/url"; fi ;;
    fetch) echo "\${@: -1}" > "\$dir/.git/FETCH" ;;
    checkout|reset) echo "\${@: -1}" > "\$dir/.git/HEAD"; cp -r "$tmp/source/." "\$dir/" ;;
    rev-parse) if [[ \$2 == FETCH_HEAD ]]; then cat "\$dir/.git/FETCH"; else cat "\$dir/.git/HEAD"; fi ;;
esac
STUB
chmod +x "$bin/git"
run_target() {
    env -u STRATA_FAMILY -u STRATA_MODEL PATH="$bin:$PATH" STRATA_DIR="$tree/opt/strata" STRATA_DATA_DIR="$tree/var/lib/strata" \
        STRATA_ETC_DIR="$tree/etc/strata-target" STRATA_STATE_DIR="$tree/var/lib/strata-target" UNIT_DIR="$tree/etc/systemd/system" \
        STRATA_OS_RELEASE="$tmp/os-release" STRATA_NVCC="$tmp/cuda/bin/nvcc" GPU_NODES="$tmp/no-gpu-node" STRATA_READY_TIMEOUT=2 \
        "$@" bash "$deploy/install-target.sh" ${mode:-} > "$tmp/out" 2>&1
}
has() { grep -qF -- "$1" "$2" || fail "missing: $1"; }
lacks() { if grep -qF -- "$1" "$2"; then fail "unexpected: $1"; fi; }
components=$tree/opt/strata/.osr-components
package=$components/shapes/q4_lite/engine/0.1.99-linux-x86_64-cuda-cuda13/engine-component.json
one=1111111111111111111111111111111111111111 two=2222222222222222222222222222222222222222

if run_target FAKE_NO_AVX=1; then fail 'a CPU without AVX was accepted'; fi
has 'needs a host CPU with AVX' "$tmp/out"
if run_target STRATA_FAMILY=nemochonk; then fail 'a family without an AVX engine was accepted'; fi
has "cannot compile the nemochonk family's engine" "$tmp/out"
[[ ! -e $tree/opt/strata ]] || fail 'a refused run changed something'
if run_target STRATA_COMMIT=$one 'FAKE_CAPS=6.1\n'; then fail 'a GPU below 7.5 was accepted'; fi
has 'compute capability 7.5 or newer' "$tmp/out"
lacks 'setup.sh floor' "$log"
pass 'a CPU without AVX, a family without an AVX engine and an older GPU are refused before setup'

if run_target STRATA_COMMIT=$one FAKE_BUILD_FAIL=1; then fail 'a failed build installed'; fi
has "Could not compile Strata's Qwen4 engine" "$tmp/out"
lacks 'setup.sh floor' "$log"
if run_target STRATA_COMMIT=$one FAKE_FLOOR=; then fail 'an engine without the AVX floor was installed'; fi
has 'not configured for an AVX CPU' "$tmp/out"
[[ ! -e $package ]] || fail 'an engine without the AVX floor is in place'
pass 'a failed build, or one without the AVX floor, stops the install before setup can fetch an engine'

: > "$log"
run_target STRATA_COMMIT=$one 'FAKE_CAPS=8.6\n7.5\n6.1\n8.6\n' || fail 'install'
has "build SHAPE=q4_lite ARCHS=75;86 VARIANT=cuda13 CUDA_HOME=$tmp/cuda EXTRA=-DSTRATA_PORTABLE=OFF -DSTRATA_ISA_FLOOR=avx" "$log"
has "setup.sh floor=avx components=$components feed=$components/no-feed" "$log"
[[ $(grep -n '^build ' "$log" | cut -d: -f1) -lt $(grep -n '^setup.sh' "$log" | cut -d: -f1) ]] || fail 'setup ran before the build'
[[ -f $package ]] || fail 'the engine package is not in the component folder'
[[ ! -e $components/no-feed && ! -e $tree/var/lib/strata/avx-build ]] || fail 'build leftovers'
has "STRATA_COMPONENTS_DIR=$components" "$tree/etc/strata-target/strata.env"
has "STRATA_UPDATE_FEED=$components/no-feed" "$tree/etc/strata-target/strata.env"
pass 'the engine is compiled for every usable GPU, installed, and used by setup and the service'

: > "$log"
run_target STRATA_COMMIT=$one 'FAKE_CAPS=7.5\n8.6\n' || fail 'unchanged rerun'
has 'nothing to do' "$tmp/out"; lacks 'build SHAPE=' "$log"
run_target STRATA_COMMIT=$one 'FAKE_CAPS=7.5\n8.6\n' STRATA_CONTEXT=65536 || fail 'settings rerun'
has 'already installed for this commit and GPU' "$tmp/out"; lacks 'build SHAPE=' "$log"; has 'setup.sh floor=avx' "$log"
pass 'reruns and setting changes do not compile it again'

: > "$log"
run_target STRATA_COMMIT=$one 'FAKE_CAPS=8.9\n' || fail 'another GPU'
has 'ARCHS=89 ' "$log"
rm "$components/osr-build"; : > "$log"
run_target STRATA_COMMIT=$one 'FAKE_CAPS=8.9\n' || fail 'an install without the engine record'
has 'ARCHS=89 ' "$log"
pass 'another GPU, or an install from before this build, compiles it on an otherwise unchanged rerun'

: > "$log"
if mode=--upgrade run_target STRATA_COMMIT=$two 'FAKE_CAPS=8.9\n' FAKE_BUILD_FAIL=1; then fail 'a failed upgrade succeeded'; fi
has "Strata is running $one again" "$tmp/out"
[[ $(< "$package") == "$one" ]] || fail 'the previous engine was not restored'
has "commit=$one" "$components/osr-build"
mode=--upgrade run_target STRATA_COMMIT=$two 'FAKE_CAPS=8.9\n' || fail 'upgrade'
[[ $(< "$package") == "$two" ]] || fail 'the upgrade kept the previous engine'
pass 'an upgrade compiles the new version; a failed one restores the previous engine'

: > "$log"
run_target STRATA_COMMIT=$two 'FAKE_CAPS=8.9\n' STRATA_VISION=yes || fail 'vision'
has 'cmake -G Ninja' "$log"; has '-DSTRATA_ISA_FLOOR=avx -DCMAKE_CUDA_ARCHITECTURES=89-real;89-virtual' "$log"
has 'vision=strata-vision' "$log"
pass 'pictures compile the reader for AVX too and pack it with the engine'

: > "$log"
run_target STRATA_COMMIT=$two 'FAKE_CAPS=8.9\n' STRATA_FAMILY=qwen STRATA_VISION=no || fail 'a Flash-Next family'
lacks 'build SHAPE=' "$log"; has 'setup.sh floor=avx components= feed=' "$log"
lacks STRATA_COMPONENTS_DIR "$tree/etc/strata-target/strata.env"
pass "a Flash-Next family leaves the engine to setup's own AVX build"
printf '%s strata-avx install cases passed. No system files, packages or services were touched.\n' "$passed"
