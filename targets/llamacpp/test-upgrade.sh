#!/usr/bin/env bash
# Exercise install-target.sh --upgrade end to end against a temporary target
# tree. git, cmake, systemctl, curl, python3 and friends are stubs; nothing is
# built, installed system-wide, downloaded or restarted.
set -Eeuo pipefail
exec </dev/null
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
die() { printf 'Error: %s\n' "$*" >&2; exit 1; }

tmp_root=$(mktemp -d "${TMPDIR:-/tmp}/llama-target-upgrade-test.XXXXXX")
cleanup() {
    [[ $tmp_root == "${TMPDIR:-/tmp}"/llama-target-upgrade-test.* ]] || return
    rm -rf -- "$tmp_root"
}
trap cleanup EXIT
passed=0
pass() { passed=$((passed + 1)); printf 'PASS %s\n' "$1"; }

# --- helpers in isolation ----------------------------------------------------
# shellcheck disable=SC1090
source <(awk '
    /^# Build and upgrade helpers/ { capture=1; next }
    /^# End build and upgrade helpers\./ { capture=0 }
    capture { print }
' "$script_dir/install-target.sh")
source "$script_dir/speculative.sh"
for helper in valid_extra_args build_info fetch_llama_source build_llama_server install_bridge \
    write_build_info set_aside copy_aside restore_aside ensure_env_key target_healthy upgrade_unchanged \
    install_dashboard dashboard_port dashboard_healthy \
    valid_cpu_target cpu_build cpu_cmake_args installed_cpu_build valid_cuda_architectures \
    detected_cuda_architectures resolve_cuda_architectures cuda_build_covers installed_cuda_architectures; do
    declare -F "$helper" >/dev/null || die "Helper extraction failed: $helper"
done

valid_extra_args '--flash-attn on --cache-type-k q8_0' || die 'flags rejected'
valid_extra_args '' || die 'empty flags rejected'
! valid_extra_args '--x;reboot' || die 'metacharacters accepted'
! valid_extra_args '$(id)' || die 'substitution accepted'
pass 'LLAMA_EXTRA_ARGS validation'

# Speculative decoding: the GGUF header reader and the flags it leads to.
real_python=$(command -v python3)
# make_gguf PATH ARCH BLOCKS TENSOR...: a header-only GGUF (v3) with a string,
# a u32, an array and a float key, and the named tensors.
make_gguf() {
    "$real_python" - "$@" <<'PY'
import struct, sys
path, arch, blocks, *tensors = sys.argv[1:]
block_size = [int(t[6:]) for t in tensors if t.startswith("block=")]
tensors = [t for t in tensors if not t.startswith("block=")]
def s(x):
    b = x.encode()
    return struct.pack("<Q", len(b)) + b
kv = [("general.architecture", 8, s(arch)), (f"{arch}.block_count", 4, struct.pack("<I", int(blocks))),
      ("general.tags", 9, struct.pack("<IQ", 8, 2) + s("a") + s("b")), ("x.scale", 6, struct.pack("<f", 1.0))]
kv += [("dflash.block_size", 4, struct.pack("<I", n)) for n in block_size]
out = b"GGUF" + struct.pack("<IQQ", 3, len(tensors), len(kv))
for key, kind, value in kv:
    out += s(key) + struct.pack("<I", kind) + value
for name in tensors:
    out += s(name) + struct.pack("<I", 2) + struct.pack("<QQ", 4, 4) + struct.pack("<IQ", 0, 0)
open(path, "wb").write(out)
PY
}
spec=$tmp_root/spec; mkdir -p "$spec"
make_gguf "$spec/mtp.gguf" glm4moe 4 blk.0.attn_q.weight blk.3.nextn.eh_proj.weight
make_gguf "$spec/plain.gguf" llama 4 blk.0.attn_q.weight
make_gguf "$spec/small.gguf" llama 2 blk.0.attn_q.weight
make_gguf "$spec/dflash.gguf" dflash 2 fc.weight
make_gguf "$spec/dflash2.gguf" dflash 5 block=8 fc.weight selector_hidden.weight
make_gguf "$spec/dspark.gguf" dflash 5 block=7 selector_hidden.weight markov_w1.weight
make_gguf "$spec/q4exp.gguf" qwen4exp 4 blk.0.attn_q.weight
make_gguf "$spec/early.gguf" glm4moe 4 blk.1.nextn.eh_proj.weight
make_gguf "$spec/big-00001-of-00002.gguf" qwen3next 4 blk.0.attn_q.weight
make_gguf "$spec/big-00002-of-00002.gguf" qwen3next 4 blk.3.nextn.eh_proj.weight
printf 'junk' > "$spec/junk.gguf"
# shellcheck disable=SC2034  # read by the sourced gguf_spec_kind
GGUF_PYTHON=$real_python
for kind_case in 'mtp mtp' 'plain plain' 'dflash dflash' 'early plain' 'big-00001-of-00002 mtp'; do
    read -r file want <<< "$kind_case"
    [[ $(gguf_spec_kind "$spec/$file.gguf") == "$want" ]] || die "gguf_spec_kind $file: $(gguf_spec_kind "$spec/$file.gguf")"
done
[[ -z $(gguf_spec_kind "$spec/junk.gguf") && -z $(gguf_spec_kind "$spec/missing.gguf") ]] || die 'a non-GGUF was read'
spec_case() {  # MTP DRAFTER MAIN DRAFT EXPECTED (FAIL: refused)
    local got
    got=$(LLAMA_MTP=$1 LLAMA_DRAFTER=$2 MODEL_PATH=$3 LLAMA_DRAFT_MODEL=$4 llama_spec_args 2>/dev/null) || got=FAIL
    [[ $got == "$5" ]] || die "llama_spec_args $1 $2 ${3##*/} ${4##*/}: '$got', want '$5'"
}
spec_case auto auto "$spec/mtp.gguf" '' '--spec-type draft-mtp'
spec_case on auto "$spec/mtp.gguf" '' '--spec-type draft-mtp'
spec_case auto auto "$spec/big-00001-of-00002.gguf" '' '--spec-type draft-mtp'
spec_case auto auto "$spec/plain.gguf" '' ''
spec_case off auto "$spec/mtp.gguf" '' ''
spec_case off auto "$spec/plain.gguf" "$spec/small.gguf" ''
spec_case auto auto "$spec/plain.gguf" "$spec/small.gguf" "--spec-draft-model $spec/small.gguf --spec-type draft-simple"
spec_case auto draft "$spec/mtp.gguf" "$spec/dflash.gguf" "--spec-draft-model $spec/dflash.gguf"
spec_case auto draft "$spec/plain.gguf" "$spec/dflash2.gguf" "--spec-draft-model $spec/dflash2.gguf"
df2_args="--spec-draft-model $spec/dflash2.gguf --spec-type draft-dflash --spec-draft-n-max 7"
spec_case auto dflash2 "$spec/mtp.gguf" "$spec/dflash2.gguf" "$df2_args"
spec_case on dflash2 "$spec/missing.gguf" "$spec/dflash2.gguf" "$df2_args"
spec_case auto dflash2 "$spec/q4exp.gguf" "$spec/dflash2.gguf" "$df2_args"
for other in dflash dspark small mtp junk missing; do spec_case auto dflash2 "$spec/plain.gguf" "$spec/$other.gguf" FAIL; done
spec_case auto dflash2 "$spec/plain.gguf" '' FAIL
out=$(LLAMA_CPP_REF=v0.5.0 LLAMA_MTP=auto LLAMA_DRAFTER=dflash2 MODEL_PATH=$spec/q4exp.gguf LLAMA_DRAFT_MODEL=$spec/dflash2.gguf llama_spec_args 2>&1 >/dev/null)
[[ $out == *'newer than v0.5.0'* ]] || die "qwen4exp warning: $out"
out=$(LLAMA_CPP_REF=v1.2.0 LLAMA_MTP=auto LLAMA_DRAFTER=dflash2 MODEL_PATH=$spec/q4exp.gguf LLAMA_DRAFT_MODEL=$spec/dflash2.gguf llama_spec_args 2>&1 >/dev/null)
[[ -z $out ]] || die "qwen4exp warning for a current release: $out"
spec_case auto mtp "$spec/plain.gguf" "$spec/mtp.gguf" "--spec-draft-model $spec/mtp.gguf"
spec_case on auto "$spec/plain.gguf" '' FAIL
spec_case auto mtp "$spec/plain.gguf" '' FAIL
spec_case auto draft "$spec/mtp.gguf" '' FAIL
spec_case auto draft "$spec/plain.gguf" "$spec/junk.gguf" FAIL
spec_case auto draft "$spec/plain.gguf" "$spec/missing.gguf" FAIL
spec_case auto auto "$spec/missing.gguf" '' ''
spec_case on auto "$spec/missing.gguf" '' FAIL
spec_case auto mtp "$spec/missing.gguf" '' FAIL
out=$(LLAMA_MTP=auto LLAMA_DRAFTER=auto MODEL_PATH=$spec/missing.gguf LLAMA_DRAFT_MODEL='' llama_spec_args 2>&1)
[[ $out == *'is not there yet, so its MTP layer was not checked'* && $out == *'checks it when started'* ]] || die "missing GGUF note: $out"
valid_llama_mtp auto && valid_llama_mtp off && ! valid_llama_mtp yes || die 'LLAMA_MTP validation'
valid_llama_drafter draft && valid_llama_drafter dflash2 && ! valid_llama_drafter dflash || die 'LLAMA_DRAFTER validation'
unset GGUF_PYTHON
pass 'speculative decoding: GGUF MTP layers (also split), draft models, and every refusal'

# The service makes the decision again at start, including after a model was
# staged later or replaced at the same path. The recorded install-time flags
# are deliberately empty here.
fake_server=$tmp_root/fake-llama-server
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$@"\n' > "$fake_server"
chmod +x "$fake_server"
late=$spec/staged.gguf
launch() {
    MODEL_PATH=$late MODEL_ALIAS=test:latest CONTEXT_SIZE=8192 PARALLEL_SLOTS=1 THREADS=4 \
        GPU_LAYERS=0 LLAMA_MTP=${1:-auto} LLAMA_DRAFTER=auto LLAMA_DRAFT_MODEL='' LLAMA_SPEC_ARGS='' \
        LLAMA_EXTRA_ARGS='--flash-attn on' \
        LLAMA_SERVER_BIN=$fake_server GGUF_PYTHON=$real_python \
        bash "$script_dir/llama-server-launch.sh"
}
make_gguf "$late" glm4moe 4 blk.3.nextn.eh_proj.weight
out=$(launch) || die 'service launcher failed for a newly staged MTP GGUF'
[[ $out == *'--spec-type'* && $out == *'draft-mtp'* && $out == *'--metrics'* ]] &&
    grep -qx -- '--flash-attn' <<< "$out" && grep -qx -- 'on' <<< "$out" || die "staged MTP flags: $out"
out=$(launch off) || die 'service launcher failed with drafting off'
[[ $out != *'--spec-type'* ]] || die "LLAMA_MTP=off drafted: $out"
make_gguf "$late" llama 4 blk.0.attn_q.weight
out=$(launch) || die 'service launcher failed for the replacement plain GGUF'
[[ $out != *'--spec-type'* && $out == *'--slots'* ]] || die "plain GGUF retained speculative flags: $out"
pass 'service start resolves auto from the current GGUF, including a later staged model'

TARGET_ROOT=$tmp_root/h; mkdir -p "$TARGET_ROOT"
printf 'requested_ref=v1\nresolved_commit=abc\nbackend=cpu\n' > "$TARGET_ROOT/build-info.txt"
[[ $(build_info backend) == cpu && $(build_info resolved_commit) == abc && -z $(build_info nope) ]] || die 'build_info'
pass 'build_info reads keys'

# CPU_TARGET: auto is native only when the CPU has every CPU_ISA_FLAGS entry.
uname() { if [[ ${1:-} == -m ]]; then echo "${FAKE_MACHINE:-x86_64}"; else command uname "$@"; fi; }
ivy=$tmp_root/cpuinfo-ivy; haswell=$tmp_root/cpuinfo-haswell
printf 'processor\t: 0\nflags\t\t: fpu sse sse2 ssse3 sse4_1 sse4_2 popcnt avx f16c rdrand\n' > "$ivy"
printf 'flags\t\t: fpu sse4_2 avx f16c fma avx2 bmi1 bmi2\n' > "$haswell"
[[ $(CPUINFO_FILE=$ivy cpu_build auto) == portable:avx,f16c ]] || die "ivy auto: $(CPUINFO_FILE=$ivy cpu_build auto)"
[[ $(CPUINFO_FILE=$haswell cpu_build auto) == native ]] || die 'haswell auto'
[[ $(CPUINFO_FILE=$ivy cpu_build native) == native ]] || die 'explicit native'
[[ $(CPUINFO_FILE=$haswell cpu_build portable) == portable:avx,f16c,fma,avx2,bmi2 ]] || die 'haswell portable'
[[ $(FAKE_MACHINE=aarch64 cpu_build auto) == native ]] || die 'non-x86 auto'
! FAKE_MACHINE=aarch64 cpu_build portable 2>/dev/null || die 'portable accepted off x86'
! cpu_build fast 2>/dev/null || die 'an unknown CPU_TARGET was accepted'
! CPUINFO_FILE=$tmp_root/missing cpu_build auto 2>/dev/null || die 'an unreadable cpuinfo was accepted'
args=$(cpu_cmake_args portable:avx,f16c | tr '\n' ' ')
[[ $args == '-DGGML_NATIVE=OFF -DGGML_AVX=ON -DGGML_F16C=ON -DGGML_FMA=OFF -DGGML_AVX2=OFF -DGGML_BMI2=OFF -DGGML_AVX_VNNI=OFF -DGGML_AVX512=OFF ' ]] ||
    die "portable cmake args: $args"
[[ $(cpu_cmake_args native) == -DGGML_NATIVE=ON ]] || die 'native must switch GGML_NATIVE back on'
[[ $(installed_cpu_build) == native ]] || die 'an install without cpu_build is not native'
unset -f uname
pass 'CPU_TARGET: auto picks portable on an AVX-only CPU, native otherwise'

# CUDA_ARCHITECTURES=auto: the GPUs nvidia-smi sees, as a CMake list.
nvidia-smi() { printf '%s\n' ${FAKE_CAPS-8.9}; }
[[ $(FAKE_CAPS='8.9 8.6 8.9' detected_cuda_architectures) == '86;89' ]] || die 'detected architectures'
[[ $(resolve_cuda_architectures auto) == 89 && $(resolve_cuda_architectures '86;120') == '86;120' ]] || die 'resolve'
! FAKE_CAPS='' resolve_cuda_architectures auto 2>/dev/null || die 'auto without a GPU was accepted'
unset -f nvidia-smi
valid_cuda_architectures auto && valid_cuda_architectures native && valid_cuda_architectures '86;89-real' || die 'valid list rejected'
! valid_cuda_architectures '89;' && ! valid_cuda_architectures sm_89 || die 'invalid list accepted'
mkdir -p "$tmp_root/tk"
printf '#!/bin/sh\ncase $1 in --list-elf) for a in $FAKE_ELF; do echo "ELF file 1: x.1.$a.cubin"; done;; --list-ptx) for a in $FAKE_PTX; do echo "PTX file 1: x.1.$a.ptx"; done;; esac\n' > "$tmp_root/tk/cuobjdump"
chmod +x "$tmp_root/tk/cuobjdump"
covers() { FAKE_ELF=$1 FAKE_PTX=$2 CUDA_COMPILER=$tmp_root/tk/nvcc cuda_build_covers bin "$3"; }
covers sm_89 '' 89 >/dev/null || die 'sm_89 does not cover 8.9'
covers sm_86 '' 89 >/dev/null || die 'sm_86 code does not run on 8.9'
! covers sm_90 '' 89 >/dev/null || die 'sm_90 code accepted for 8.9'
! covers sm_75 '' 89 >/dev/null || die 'sm_75 code accepted for 8.9'
covers '' sm_80 89 >/dev/null || die 'PTX for 8.0 does not cover 8.9'
[[ $(covers sm_89 '' '89;120') == sm_120 ]] || die 'a second GPU without code was not reported'
CUDA_COMPILER=$tmp_root/none/nvcc cuda_build_covers bin 89 || die 'missing cuobjdump must not fail the build'
[[ $(installed_cuda_architectures) == native ]] || die 'an install without cuda_architectures is not native'
pass 'CUDA_ARCHITECTURES: auto reads nvidia-smi; a build is checked for code each GPU can run'

echo old > "$TARGET_ROOT/f"; echo older > "$TARGET_ROOT/f.prev"
set_aside "$TARGET_ROOT/f"; echo new > "$TARGET_ROOT/f"
[[ $(cat "$TARGET_ROOT/f.prev") == old ]] || die 'set_aside did not replace an older .prev'
restore_aside "$TARGET_ROOT/f"
[[ $(cat "$TARGET_ROOT/f") == old && ! -e $TARGET_ROOT/f.prev ]] || die 'restore_aside'
set_aside "$TARGET_ROOT/missing"; restore_aside "$TARGET_ROOT/missing"
pass 'set_aside / restore_aside round trip'

echo old > "$TARGET_ROOT/g"
copy_aside "$TARGET_ROOT/g"; echo edited >> "$TARGET_ROOT/g"
[[ $(cat "$TARGET_ROOT/g.prev") == old ]] || die 'copy_aside did not keep the original'
restore_aside "$TARGET_ROOT/g"
[[ $(cat "$TARGET_ROOT/g") == old && ! -e $TARGET_ROOT/g.prev ]] || die 'copy_aside / restore_aside'
pass 'copy_aside keeps the original for editing in place'

printf 'A=1\n' > "$TARGET_ROOT/env"
ensure_env_key "$TARGET_ROOT/env" A 2; ensure_env_key "$TARGET_ROOT/env" B ''
[[ $(cat "$TARGET_ROOT/env") == $'A=1\nB=' ]] || die 'ensure_env_key'
pass 'ensure_env_key adds, never rewrites'

TARGET_ETC=$tmp_root/dash-etc; mkdir -p "$TARGET_ETC"
[[ $(dashboard_port) == 8082 ]] || die 'dashboard port default'
printf 'DASHBOARD_PORT=9090\n' > "$TARGET_ETC/dashboard.env"
[[ $(dashboard_port) == 9090 ]] || die 'dashboard port from dashboard.env'
printf 'DASHBOARD_PORT=80; reboot\n' > "$TARGET_ETC/dashboard.env"
[[ $(dashboard_port) == 8082 ]] || die 'a malformed dashboard port was used'
[[ " ${TARGET_UNIT_FILES[*]} " == *' llama-dashboard.service '* && " ${DASHBOARD_FILES[*]} " == ' dashboard.py monitor.html ' ]] ||
    die 'the dashboard is not among the upgraded files'
unset TARGET_ETC
pass 'the dashboard port comes from dashboard.env (8082 otherwise); its files are upgraded with the rest'

# --- the full --upgrade run -------------------------------------------------
# install-target.sh insists on root and installs files owned by root.
if (( EUID != 0 )); then
    printf 'SKIP end-to-end upgrade cases (need root; helpers above were tested)\n'
    printf '%s upgrade cases passed. No system files, builds or services were touched.\n' "$passed"
    exit 0
fi
bin=$tmp_root/bin; mkdir -p "$bin"
log=$tmp_root/calls.log; : > "$log"
stub() { printf '#!/usr/bin/env bash\necho "%s $*" >> "%s"\n%s\n' "$1" "$log" "$2" > "$bin/$1"; chmod +x "$bin/$1"; }
stub systemd-detect-virt 'echo lxc'
stub getent 'exit 0'
stub sleep 'exit 0'
stub ldd 'echo "	linux-vdso.so.1"'
stub apt-get 'exit 0'
stub runuser 'shift 3; "$@"'   # runuser -u USER -- CMD...
stub uname 'if [[ ${1:-} == -m ]]; then echo x86_64; else exec /usr/bin/uname "$@"; fi'
# FAKE_SMI=bad: NVML cannot talk to the driver (user-space/host mismatch).
stub nvidia-smi 'if [[ ${FAKE_SMI:-ok} != ok ]]; then echo "Failed to initialize NVML: Driver/library version mismatch"; exit 9; fi
case "$*" in *compute_cap*) printf "%s\n" ${FAKE_CAPS:-8.9};; -L) echo "GPU 0: NVIDIA RTX 2000E Ada Generation";;
*) echo "| NVIDIA-SMI 580.173.02   Driver Version: 580.173.02   CUDA Version: ${FAKE_DRIVER_CUDA:-13.0} |";; esac'
# vulkaninfo --summary: a discrete GPU, or only Mesa's CPU renderer (FAKE_VK=cpu).
stub vulkaninfo 'if [[ ${FAKE_VK:-discrete} == cpu ]]; then printf "GPU0:\n\tdeviceType = PHYSICAL_DEVICE_TYPE_CPU\n\tdeviceName = llvmpipe (LLVM 19.1.7, 256 bits)\n"
else printf "GPU0:\n\tdeviceType = PHYSICAL_DEVICE_TYPE_DISCRETE_GPU\n\tdeviceName = AMD Radeon RX 7900 XTX (RADV NAVI31)\n"; fi'
stub systemctl 'case "$1" in
    show) if [[ $* == *ActiveState* ]]; then
              if [[ -n ${FAKE_ACTIVE_STATE:-} ]]; then echo "$FAKE_ACTIVE_STATE"
              elif [[ ${FAKE_ACTIVE_RC:-0} == 0 ]]; then echo active; else echo inactive; fi
          else echo not-found; fi ;;
    is-active) [[ $* == *llama-dashboard* && -n ${FAKE_DASH_ACTIVE:-} ]] && exit "$FAKE_DASH_ACTIVE"
               [[ ${FAKE_ACTIVE_STATE:-} == failed ]] && exit 3; exit "${FAKE_ACTIVE_RC:-0}" ;;
    is-enabled) exit "${FAKE_DASH_ENABLED:-0}" ;;
esac; exit 0'
# FAKE_HEALTH: ok, down, or old-only (only the previous build answers).
# FAKE_HEALTH=ctx:N: healthy unless llama-server.env sets CONTEXT_SIZE=N.
# FAKE_DASH=down: the monitor dashboard (TCP 8082) does not answer.
# /api/show answers with FAKE_SHOW, when set.
stub curl '[[ $* == *:8082/* && ${FAKE_DASH:-ok} != ok ]] && exit 7
if [[ $* == */api/show* ]]; then printf "%s" "${FAKE_SHOW:-}"; exit 0; fi
case ${FAKE_HEALTH:-ok} in ok) exit 0;; old-only) "$TARGET_ROOT/bin/llama-server" | grep -q "version old";;
    ctx:*) ! grep -qx "CONTEXT_SIZE=${FAKE_HEALTH#ctx:}" "$TARGET_ETC/llama-server.env";; *) exit 1;; esac'
stub git 'case "$*" in *"init -q "*) mkdir -p "${@: -1}";; *rev-parse*) echo "$FAKE_COMMIT";; esac; exit 0'
stub cmake 'if [[ $1 == --build ]]; then mkdir -p "$2/bin"; printf "#!/bin/sh\necho version $FAKE_COMMIT\n" > "$2/bin/llama-server"; chmod +x "$2/bin/llama-server"; fi; [[ ${FAKE_BUILD:-ok} == ok ]]'
# python3 -m venv DIR creates a venv whose python accepts pip / py_compile.
stub python3 'if [[ $1 == -m && $2 == venv ]]; then mkdir -p "$3/bin"; printf "#!/bin/sh\necho \"venv-python \$*\" >> %s\n[ \"\${FAKE_PIP:-ok}\" = ok ]\n" "'"$log"'" > "$3/bin/python"; chmod +x "$3/bin/python"; fi'

make_install() {
    rm -rf "${tmp_root:?}/opt" "${tmp_root:?}/etc" "${tmp_root:?}/units"
    mkdir -p "$tmp_root/opt/bin" "$tmp_root/opt/src" "$tmp_root/opt/venv/bin" "$tmp_root/etc" "$tmp_root/units" "$tmp_root/run"
    printf '#!/bin/sh\necho version old\n' > "$tmp_root/opt/bin/llama-server"; chmod +x "$tmp_root/opt/bin/llama-server"
    echo 'old bridge' > "$tmp_root/opt/bridge.py"; echo 'old venv' > "$tmp_root/opt/venv/marker"
    printf 'requested_ref=v0.4.0\nresolved_commit=%s\nbackend=cpu\n' "${1:-oldcommit}" > "$tmp_root/opt/build-info.txt"
    printf 'MODEL_PATH=/m.gguf\nMODEL_ALIAS=m:latest\nCONTEXT_SIZE=8192\nPARALLEL_SLOTS=2\n' > "$tmp_root/etc/llama-server.env"
    printf 'MODEL_ALIAS=m:latest\n' > "$tmp_root/etc/bridge.env"
    echo 'old unit' > "$tmp_root/units/llama-server.service"
    printf 'ID=debian\nVERSION_ID=12\n' > "$tmp_root/os-release"
    printf 'flags\t\t: fpu sse4_2 avx f16c fma avx2 bmi1 bmi2\n' > "$tmp_root/cpuinfo"
    echo 'NVRM version: NVIDIA UNIX x86_64 Kernel Module  580.173.02  Release Build' > "$tmp_root/nvidia-version"
    : > "$log"
}
upgrade() {
    env -i "PATH=$bin:/usr/bin:/bin" TARGET_ROOT="$tmp_root/opt" TARGET_ETC="$tmp_root/etc" \
        TARGET_UNITS="$tmp_root/units" SYSTEMD_RUN_DIR="$tmp_root/run" OS_RELEASE_FILE="$tmp_root/os-release" \
        FAKE_SHOW="${FAKE_SHOW:-}" LLAMA_CPP_REF=v0.5.0 FAKE_COMMIT="${FAKE_COMMIT:-newcommit}" FAKE_HEALTH="${FAKE_HEALTH:-ok}" \
        FAKE_BUILD="${FAKE_BUILD:-ok}" FAKE_PIP="${FAKE_PIP:-ok}" FAKE_ACTIVE_RC="${FAKE_ACTIVE_RC:-0}" \
        BACKEND="${BACKEND:-}" FAKE_ACTIVE_STATE="${FAKE_ACTIVE_STATE:-}" \
        FORCE_REBUILD="${FORCE_REBUILD:-false}" UPGRADE_HEALTH_TIMEOUT=10 \
        FAKE_DASH="${FAKE_DASH:-ok}" FAKE_DASH_ACTIVE="${FAKE_DASH_ACTIVE:-}" FAKE_DASH_ENABLED="${FAKE_DASH_ENABLED:-0}" \
        DASHBOARD_HEALTH_TIMEOUT=4 \
        GPU_LAYERS="${GPU_LAYERS:-}" CUDA_COMPILER="${CUDA_COMPILER:-}" \
        DRI_DIR="$tmp_root/dri" FAKE_VK="${FAKE_VK:-discrete}" \
        CPUINFO_FILE="$tmp_root/cpuinfo" CPU_TARGET="${CPU_TARGET:-}" \
        CUDA_ARCHITECTURES="${CUDA_ARCHITECTURES:-}" FAKE_CAPS="${FAKE_CAPS:-8.9}" FAKE_SMI="${FAKE_SMI:-ok}" \
        FAKE_DRIVER_CUDA="${FAKE_DRIVER_CUDA:-13.0}" FAKE_ELF="${FAKE_ELF:-sm_89}" FAKE_PTX='' \
        NVIDIA_VERSION_FILE="${NVIDIA_VERSION_FILE:-$tmp_root/nvidia-version}" \
        bash "$script_dir/install-target.sh" "${MODE_FLAG:---upgrade}"
}

# A settings reconfigure uses the installed model and bridge metadata, without
# fetching or rebuilding llama.cpp. The GGUF must sit where the model-store
# rules allow (not /tmp, /var/tmp, /root or /home); /dev/shm is writable by
# anyone and is not a system directory.
model_fixture=$(mktemp -d /dev/shm/llama-reconfigure-test.XXXXXX)
cleanup_model_fixture() {
    [[ $model_fixture == /dev/shm/llama-reconfigure-test.* ]] && rm -rf -- "$model_fixture"
}
trap 'cleanup_model_fixture; cleanup' EXIT
printf 'GGUF' > "$model_fixture/model.gguf"
printf 'GGUF' > "$model_fixture/second.gguf"
ln -s "$model_fixture" "$model_fixture/via"
reconfigure() {
    env -i "PATH=$bin:/usr/bin:/bin" TARGET_ROOT="$tmp_root/opt" TARGET_ETC="$tmp_root/etc" \
        TARGET_UNITS="$tmp_root/units" SYSTEMD_RUN_DIR="$tmp_root/run" OS_RELEASE_FILE="$tmp_root/os-release" \
        FAKE_ACTIVE_RC="${FAKE_ACTIVE_RC:-0}" FAKE_HEALTH="${FAKE_HEALTH:-ok}" FAKE_SHOW="${FAKE_SHOW:-}" \
        UPGRADE_HEALTH_TIMEOUT=10 "$@" bash "$script_dir/install-target.sh" --reconfigure
}
reconfigure_install() {
    make_install
    sed -i "s|/m.gguf|$model_fixture/model.gguf|g" "$tmp_root/etc/llama-server.env" "$tmp_root/etc/bridge.env"
    printf 'THREADS=4\nGPU_LAYERS=0\nLLAMA_EXTRA_ARGS=\n' >> "$tmp_root/etc/llama-server.env"
    printf 'MODEL_PATH=%s/model.gguf\nMODEL_PARAMETER_SIZE=8B\nMODEL_FAMILY=llama\nMODEL_QUANTIZATION=Q4_K_M\nMODEL_CAPABILITIES=completion\nCONTEXT_SIZE=8192\nPARALLEL_SLOTS=2\nREQUEST_TIMEOUT_SECONDS=600\n' "$model_fixture" >> "$tmp_root/etc/bridge.env"
    cp "$tmp_root/etc/llama-server.env" "$tmp_root/server-before"
    cp "$tmp_root/etc/bridge.env" "$tmp_root/bridge-before"
}
settings_unchanged() {
    cmp -s "$tmp_root/etc/llama-server.env" "$tmp_root/server-before" && cmp -s "$tmp_root/etc/bridge.env" "$tmp_root/bridge-before"
}

reconfigure_install
out=$(reconfigure CONTEXT_SIZE=32768 MODEL_CAPABILITIES=completion,tools 2>&1) || die "settings reconfigure failed: $out"
grep -q '^CONTEXT_SIZE=32768$' "$tmp_root/etc/llama-server.env" || die 'server context not reconfigured'
grep -q '^CONTEXT_SIZE=32768$' "$tmp_root/etc/bridge.env" || die 'bridge context not reconfigured'
grep -q '^MODEL_CAPABILITIES=completion,tools$' "$tmp_root/etc/bridge.env" || die 'bridge capabilities not reconfigured'
grep -q '^THREADS=4$' "$tmp_root/etc/llama-server.env" && grep -q '^MODEL_FAMILY=llama$' "$tmp_root/etc/bridge.env" || die 'omitted setting was lost'
[[ $("$tmp_root/opt/bin/llama-server") == 'version old' ]] || die 'reconfigure rebuilt the server'
grep -A1 'systemctl reset-failed llama-server.service' "$log" | grep -q 'systemctl restart llama-server.service' ||
    die "a restart did not clear the start limit first: $(cat "$log")"
[[ $out == *'the target is healthy'* && $out != *'Point the router'* ]] || die "settings reconfigure output: $out"
cmp -s "$tmp_root/etc/llama-server.env.prev" "$tmp_root/server-before" || die 'previous server settings not kept as .prev'
pass 'reconfigure changes selected settings, keeps the rest, the model and binary, and restarts after reset-failed'

cp "$tmp_root/etc/llama-server.env" "$tmp_root/server-before"; cp "$tmp_root/etc/bridge.env" "$tmp_root/bridge-before"
: > "$log"
out=$(reconfigure CONTEXT_SIZE=32768 2>&1) || die "unchanged reconfigure failed: $out"
[[ $out == *'unchanged; nothing to do'* ]] || die "unchanged reconfigure: $out"
grep -q 'systemctl restart' "$log" && die 'an unchanged reconfigure restarted the services'
out=$(reconfigure "MODEL_PATH=$model_fixture/via/model.gguf" 2>&1) || die "symlinked path reconfigure failed: $out"
[[ $out == *'unchanged; nothing to do'* ]] && settings_unchanged || die "the same GGUF through a symlink counted as a new model: $out"
pass 'reconfigure with nothing new, or the same GGUF through a symlink, does nothing'

reconfigure_install
out=$(reconfigure MODEL_DOWNLOAD_URL=https://huggingface.co/org/repo/resolve/main/second.gguf 2>&1) || die "URL-only reconfigure failed: $out"
grep -q "^MODEL_PATH=$model_fixture/second.gguf$" "$tmp_root/etc/llama-server.env" || die 'URL-only reconfigure did not select the new GGUF'
grep -q '^MODEL_PARAMETER_SIZE=unknown$' "$tmp_root/etc/bridge.env" || die 'new model kept stale size'
grep -q '^MODEL_CAPABILITIES=completion$' "$tmp_root/etc/bridge.env" || die 'new model kept stale tool support'
pass 'URL-only reconfigure selects the new GGUF and resets old model metadata'

# An installed bridge from before MODEL_CAPABILITIES=auto would report "auto".
reconfigure_install
out=$(reconfigure MODEL_CAPABILITIES=auto 2>&1) && die 'auto was written for a bridge that does not know it'
[[ $out == *'from before MODEL_CAPABILITIES=auto'*'--upgrade first'* ]] && settings_unchanged || die "auto on an old bridge: $out"
cp "$script_dir/bridge.py" "$tmp_root/opt/bridge.py"
out=$(FAKE_SHOW='{"details":{},"capabilities":["completion","tools"],"model_info":{}}' reconfigure MODEL_CAPABILITIES=auto 2>&1) ||
    die "reconfigure to auto failed: $out"
grep -q '^MODEL_CAPABILITIES=auto$' "$tmp_root/etc/bridge.env" || die 'auto not written'
[[ $out == *'reported to the router: completion,tools (MODEL_CAPABILITIES=auto)'* ]] || die "reported capabilities not shown: $out"
out=$(reconfigure MODEL_CAPABILITIES=auto,tools 2>&1) && die 'auto was accepted inside a list'
[[ $out == *'Invalid MODEL_CAPABILITIES: use auto, or a list'* ]] || die "auto in a list: $out"
pass 'reconfigure accepts auto once the bridge knows it, and shows what the bridge reports'

reconfigure_install
cp "$script_dir/bridge.py" "$tmp_root/opt/bridge.py"
sed -i 's/^MODEL_CAPABILITIES=.*/MODEL_CAPABILITIES=completion,tools/' "$tmp_root/etc/bridge.env"
out=$(reconfigure CONTEXT_SIZE=16384 2>&1) || die "reconfigure failed: $out"
grep -q '^MODEL_CAPABILITIES=completion,tools$' "$tmp_root/etc/bridge.env" || die 'listed capabilities lost with the same model'
out=$(reconfigure MODEL_DOWNLOAD_URL=https://huggingface.co/org/repo/resolve/main/second.gguf 2>&1) || die "new model failed: $out"
grep -q '^MODEL_CAPABILITIES=auto$' "$tmp_root/etc/bridge.env" || die 'a new model did not go back to auto'
pass 'a new model resets listed capabilities to auto; the same model keeps them'

reconfigure_install
out=$(reconfigure MODEL_ALIAS=other MODEL_CAPABILITIES=completion,tools MODEL_PARAMETER_SIZE=7B 2>&1) || die "alias reconfigure failed: $out"
grep -q '^MODEL_ALIAS=other:latest$' "$tmp_root/etc/llama-server.env" && grep -q '^MODEL_ALIAS=other:latest$' "$tmp_root/etc/bridge.env" ||
    die 'the new alias was not written to both files'
grep -q '^MODEL_CAPABILITIES=completion,tools$' "$tmp_root/etc/bridge.env" && grep -q '^MODEL_PARAMETER_SIZE=7B$' "$tmp_root/etc/bridge.env" ||
    die 'metadata given with the new model was reset'
grep -q '^MODEL_FAMILY=unknown$' "$tmp_root/etc/bridge.env" || die 'metadata not given kept the old model value'
[[ $out == *'now served as other:latest (was m:latest)'*'set-model <tier> other:latest'* ]] || die "no router reminder: $out"
pass 'a new alias keeps the metadata given with it, resets the rest, and reminds to update the router'

reconfigure_install
: > "$log"
out=$(FAKE_ACTIVE_RC=3 reconfigure CONTEXT_SIZE=16384 2>&1) || die "stopped reconfigure failed: $out"
grep -q '^CONTEXT_SIZE=16384$' "$tmp_root/etc/llama-server.env" || die 'stopped target not reconfigured'
grep -qE 'systemctl (restart|start)' "$log" && die 'stopped services were started'
[[ $out == *'stay stopped'* ]] || die "stopped reconfigure output: $out"
pass 'stopped services stay stopped; the settings are still changed'

reconfigure_install
out=$(reconfigure BACKEND=cuda CONTEXT_SIZE=16384 2>&1) && die 'a backend change was accepted'
[[ $out == *'Changing BACKEND requires --upgrade'* ]] && settings_unchanged || die "backend change: $out"
out=$(reconfigure MODEL_PATH=/root/models/model.gguf 2>&1) && die 'a model under /root was accepted'
[[ $out == *'Invalid MODEL_PATH'* ]] && settings_unchanged || die "model under /root: $out"
out=$(reconfigure "MODEL_PATH=$model_fixture/missing.gguf" 2>&1) && die 'a missing GGUF was accepted'
[[ $out == *'GGUF is missing'* ]] && settings_unchanged || die "missing GGUF: $out"
pass 'reconfigure refuses a backend change, a model under /root and a missing GGUF before changing anything'

reconfigure_install
: > "$log"
out=$(FAKE_HEALTH=ctx:65536 reconfigure CONTEXT_SIZE=65536 2>&1) && die 'unhealthy reconfigure reported success'
settings_unchanged || die 'settings were not restored after an unhealthy reconfigure'
[[ $out == *'previous settings are restored and the target is running again'* ]] || die "rollback report: $out"
[[ $(grep -c 'systemctl reset-failed' "$log") -ge 2 && $(grep -c 'systemctl restart' "$log") -ge 2 ]] ||
    die "the rollback did not clear the start limit and restart: $(cat "$log")"
reconfigure_install
out=$(FAKE_HEALTH=down reconfigure CONTEXT_SIZE=16384 2>&1) && die 'unhealthy reconfigure reported success'
settings_unchanged || die 'settings were not restored when the rollback stayed unhealthy too'
[[ $out == *'did not become healthy on the previous settings either'* ]] || die "failed rollback report: $out"
pass 'unhealthy reconfigure restores both settings files, restarts them after reset-failed and reports whether they serve'

make_install
out=$(upgrade 2>&1) || die "healthy upgrade failed: $out"
[[ $("$tmp_root/opt/bin/llama-server") == 'version newcommit' ]] || die 'new binary not installed'
[[ $(cat "$tmp_root/opt/bin/llama-server.prev") == *'version old'* ]] || die 'old binary not kept as .prev'
grep -q '^resolved_commit=newcommit$' "$tmp_root/opt/build-info.txt" || die 'build-info not updated'
grep -q '^backend=cpu$' "$tmp_root/opt/build-info.txt" || die 'backend not carried over'
grep -q '^cpu_build=native$' "$tmp_root/opt/build-info.txt" || die 'native CPU build not recorded'
grep -q 'cmake .*-DGGML_NATIVE=OFF' "$log" && die 'an AVX2 CPU got a portable build'
grep -q '^LLAMA_EXTRA_ARGS=$' "$tmp_root/etc/llama-server.env" || die 'LLAMA_EXTRA_ARGS not added'
grep -q '^CONTEXT_SIZE=8192$' "$tmp_root/etc/bridge.env" || die 'bridge context fallback not added'
grep -q '^PARALLEL_SLOTS=2$' "$tmp_root/etc/bridge.env" || die 'bridge slot count not added'
grep -q '^MODEL_PATH=/m.gguf$' "$tmp_root/etc/llama-server.env" || die 'existing settings touched'
cmp -s "$script_dir/bridge.py" "$tmp_root/opt/bridge.py" || die 'bridge.py not refreshed'
cmp -s "$script_dir/llama-server.service" "$tmp_root/units/llama-server.service" || die 'unit not refreshed'
grep -q 'systemctl restart llama-server.service llama-ollama-bridge.service' "$log" || die 'services not restarted'
pass 'healthy upgrade: rebuilds, refreshes bridge and units, keeps settings, restarts'

# Capabilities: auto where unset, the old default moved once, choices kept.
grep -q '^MODEL_CAPABILITIES=auto$' "$tmp_root/etc/bridge.env" || die 'capabilities default not added'
fixed_install() {
    make_install
    printf 'MODEL_CAPABILITIES=%s\n' "$1" >> "$tmp_root/etc/bridge.env"
}
fixed_install completion
out=$(FAKE_SHOW='{"capabilities":["completion","tools"]}' upgrade 2>&1) || die "upgrade with the old default failed: $out"
grep -q '^MODEL_CAPABILITIES=auto$' "$tmp_root/etc/bridge.env" || die 'the old default was not moved to auto'
[[ $out == *'completion (the old default) -> auto'*'reported to the router: completion,tools (MODEL_CAPABILITIES=auto)'* ]] ||
    die "the move to auto was not reported: $out"
sed -i 's/^MODEL_CAPABILITIES=.*/MODEL_CAPABILITIES=completion/' "$tmp_root/etc/bridge.env"
out=$(FORCE_REBUILD=true upgrade 2>&1) || die "second upgrade failed: $out"
grep -q '^MODEL_CAPABILITIES=completion$' "$tmp_root/etc/bridge.env" || die 'completion set on purpose was changed by a later upgrade'
fixed_install completion,vision
out=$(upgrade 2>&1) || die "upgrade with listed capabilities failed: $out"
grep -q '^MODEL_CAPABILITIES=completion,vision$' "$tmp_root/etc/bridge.env" && [[ $out != *'old default'* ]] ||
    die "listed capabilities were changed: $out"
fixed_install completion
out=$(FAKE_HEALTH=old-only upgrade 2>&1) && die 'an unhealthy upgrade reported success'
grep -q '^MODEL_CAPABILITIES=completion$' "$tmp_root/etc/bridge.env" || die 'the rollback did not restore the capabilities'
pass 'upgrade moves the old capabilities default to auto once, keeps every other value, and rolls it back'
make_install
out=$(upgrade 2>&1) || die "healthy upgrade failed: $out"

# make_install is a target from before the dashboard: the upgrade added it.
for file in dashboard.py monitor.html; do
    cmp -s "$script_dir/$file" "$tmp_root/opt/dashboard/$file" || die "dashboard $file not installed"
done
cmp -s "$script_dir/llama-dashboard.service" "$tmp_root/units/llama-dashboard.service" || die 'dashboard unit not installed'
grep -q -- '--metrics --slots' "$script_dir/llama-server-launch.sh" || die 'llama-server does not serve the metrics and slots'
grep -q 'venv-python -m py_compile .*/opt/dashboard/dashboard.py' "$log" || die 'dashboard.py not compiled'
grep -q 'systemctl enable llama-dashboard.service' "$log" || die 'a new dashboard was not enabled'
grep -q 'systemctl restart llama-dashboard.service' "$log" || die 'a new dashboard was not started on a running target'
[[ $out == *'Installed the llama.cpp Monitor Dashboard (llama-dashboard.service, TCP 8082)'*'Monitor dashboard: http://<this CT>:8082/'* ]] ||
    die "new dashboard report: $out"
pass 'a target without the dashboard gets it: installed, enabled and started with the running target'

# A second upgrade to the same ref, bridge, units and settings changes nothing.
: > "$log"
cp "$tmp_root/opt/bin/llama-server.prev" "$tmp_root/prev-before"
out=$(upgrade 2>&1) || die "unchanged upgrade failed: $out"
[[ $out == *'unchanged and the target is healthy; nothing to do'* ]] || die "unchanged upgrade did work: $out"
! grep -qE 'systemctl (stop|restart|start)|cmake|venv-python' "$log" || die "an unchanged upgrade touched the target: $(cat "$log")"
cmp -s "$tmp_root/opt/bin/llama-server.prev" "$tmp_root/prev-before" || die 'an unchanged upgrade replaced the kept .prev'
[[ ! -e $tmp_root/opt/src/llama.cpp.new ]] || die 'the fetched source was left behind'
out=$(FAKE_ACTIVE_RC=3 upgrade 2>&1) || die "unchanged upgrade of stopped services failed: $out"
[[ $out == *'nothing to do (the services stay stopped)'* ]] || die "stopped no-op: $out"
pass 'an unchanged upgrade does nothing, running or stopped, and keeps the previous .prev'

: > "$log"
out=$(FAKE_ACTIVE_STATE=failed upgrade 2>&1) || die "failed service recovery: $out"
grep -q 'systemctl restart' "$log" || die 'a failed service was mistaken for stopped'
pass 'an unchanged failed service is restarted'

: > "$log"
sed -i "s/^backend=cpu$/backend=cuda/" "$tmp_root/opt/build-info.txt"
out=$(BACKEND=cpu upgrade 2>&1) || die "backend change failed: $out"
grep -q 'cmake ' "$log" || die 'a backend change did not rebuild'
grep -q '^backend=cpu$' "$tmp_root/opt/build-info.txt" || die 'backend not recorded'
pass 'a backend change on the same commit rebuilds the executable'


: > "$log"
out=$(FAKE_HEALTH=old-only upgrade 2>&1) && die 'an unhealthy re-apply reported success'
[[ $out == *'not healthy; re-applying'* ]] || die "unhealthy unchanged target was not re-applied: $out"
grep -q 'systemctl restart' "$log" || die 'the re-apply did not restart'
: > "$log"
out=$(FORCE_REBUILD=true upgrade 2>&1) || die "forced rebuild failed: $out"
grep -q 'cmake' "$log" || die 'FORCE_REBUILD=true did not rebuild an unchanged target'
pass 'an unchanged but unhealthy target is re-applied; FORCE_REBUILD=true always rebuilds'

# An install from before CPU_TARGET (native) on an AVX-only CPU: --upgrade
# rebuilds it portable on the same commit, records it, and then stays put.
make_install newcommit
printf 'flags\t\t: fpu sse4_2 avx f16c\n' > "$tmp_root/cpuinfo"
out=$(upgrade 2>&1) || die "AVX-only upgrade failed: $out"
grep -q 'cmake .*-DGGML_NATIVE=OFF -DGGML_AVX=ON -DGGML_F16C=ON -DGGML_FMA=OFF -DGGML_AVX2=OFF -DGGML_BMI2=OFF' "$log" ||
    die "AVX-only build flags: $(grep cmake "$log")"
grep -q '^cpu_build=portable:avx,f16c$' "$tmp_root/opt/build-info.txt" || die 'portable CPU build not recorded'
grep -q '^cpu_target=auto$' "$tmp_root/opt/build-info.txt" || die 'CPU_TARGET not recorded'
: > "$log"
out=$(upgrade 2>&1) || die "AVX-only re-run failed: $out"
grep -q 'cmake' "$log" && die 'an unchanged portable build was rebuilt'
: > "$log"
out=$(CPU_TARGET=native upgrade 2>&1) || die "switch to native failed: $out"
grep -q 'cmake' "$log" || die 'CPU_TARGET=native did not rebuild'
grep -q 'cmake .*-DGGML_NATIVE=OFF' "$log" && die 'CPU_TARGET=native still built portable'
grep -q '^cpu_target=native$' "$tmp_root/opt/build-info.txt" || die 'CPU_TARGET=native not recorded'
: > "$log"
out=$(upgrade 2>&1) || die "kept native re-run failed: $out"
grep -q 'cmake' "$log" && die 'the recorded CPU_TARGET=native was not kept'
out=$(CPU_TARGET=fast upgrade 2>&1) && die 'an invalid CPU_TARGET was accepted'
pass 'CPU_TARGET: an AVX-only CPU is rebuilt portable once; the chosen target is recorded and kept'

# A backend switch sets GPU_LAYERS for the new backend (the upgrade otherwise
# never rewrites a setting); GPU_LAYERS overrides; a rollback restores it.
printf '#!/bin/sh\necho "Cuda compilation tools, release 13.0"\n' > "$tmp_root/nvcc"; chmod +x "$tmp_root/nvcc"
layers() { sed -n 's/^GPU_LAYERS=//p' "$tmp_root/etc/llama-server.env"; }
make_install
echo 'GPU_LAYERS=0' >> "$tmp_root/etc/llama-server.env"
out=$(BACKEND=cuda CUDA_COMPILER=$tmp_root/nvcc upgrade 2>&1) || die "cpu->cuda upgrade failed: $out"
[[ $(layers) == auto ]] || die "cpu->cuda left GPU_LAYERS=$(layers): $out"
[[ $out == *'setting GPU_LAYERS=auto (was 0)'* ]] || die "GPU_LAYERS change not reported: $out"
grep -q '^MODEL_PATH=/m.gguf$' "$tmp_root/etc/llama-server.env" || die 'other settings touched'
make_install
echo 'GPU_LAYERS=0' >> "$tmp_root/etc/llama-server.env"
out=$(BACKEND=cuda GPU_LAYERS=40 CUDA_COMPILER=$tmp_root/nvcc upgrade 2>&1) || die "cpu->cuda with GPU_LAYERS failed: $out"
[[ $(layers) == 40 ]] || die "GPU_LAYERS=40 not applied: $(layers)"
make_install
sed -i 's/^backend=cpu$/backend=cuda/' "$tmp_root/opt/build-info.txt"
echo 'GPU_LAYERS=auto' >> "$tmp_root/etc/llama-server.env"
out=$(BACKEND=cpu upgrade 2>&1) || die "cuda->cpu upgrade failed: $out"
[[ $(layers) == 0 && $(grep -c '^GPU_LAYERS=' "$tmp_root/etc/llama-server.env") == 1 ]] || die "cuda->cpu left GPU_LAYERS=$(layers)"
make_install
sed -i 's/^backend=cpu$/backend=cuda/' "$tmp_root/opt/build-info.txt"
: > "$log"
out=$(BACKEND=cpu GPU_LAYERS=20 upgrade 2>&1) && die 'a CPU build with GPU layers was accepted'
[[ $out == *'A CPU build requires GPU_LAYERS=0'* ]] || die "cpu GPU_LAYERS message: $out"
grep -qE 'cmake|systemctl (stop|restart)' "$log" && die 'a refused GPU_LAYERS touched the target'
make_install
echo 'GPU_LAYERS=0' >> "$tmp_root/etc/llama-server.env"
cp "$tmp_root/etc/llama-server.env" "$tmp_root/settings-before"
out=$(BACKEND=cuda CUDA_COMPILER=$tmp_root/nvcc FAKE_HEALTH=old-only upgrade 2>&1) && die 'an unhealthy backend switch reported success'
cmp -s "$tmp_root/etc/llama-server.env" "$tmp_root/settings-before" || die "rollback kept GPU_LAYERS=$(layers)"
pass 'a backend switch sets GPU_LAYERS for the new backend (GPU_LAYERS overrides), and rollback restores it'
make_install
printf 'GPU_LAYERS=0\n  GPU_LAYERS = 0\n\tGPU_LAYERS = "12"\n' >> "$tmp_root/etc/llama-server.env"
out=$(BACKEND=cuda CUDA_COMPILER=$tmp_root/nvcc upgrade 2>&1) || die "spaced GPU_LAYERS upgrade failed: $out"
[[ $out == *'setting GPU_LAYERS=auto (was 12)'* ]] || die "the message did not show the effective (last) value: $out"
[[ $(layers) == auto ]] || die "spaced GPU_LAYERS was not rewritten: $(layers)"
[[ $(grep -cE '^[[:space:]]*GPU_LAYERS[[:space:]]*=' "$tmp_root/etc/llama-server.env") == 1 ]] ||
    die 'a whitespace-prefixed GPU_LAYERS duplicate survived'
grep -q '^MODEL_PATH=/m.gguf$' "$tmp_root/etc/llama-server.env" || die 'unrelated settings changed'
pass 'a backend switch rewrites whitespace-prefixed settings and drops all duplicates'


make_install newcommit
out=$(upgrade 2>&1) || die "same-commit upgrade failed: $out"
[[ $out == *'not rebuilding'* ]] || die 'same commit was rebuilt'
! grep -q 'cmake' "$log" || die 'cmake ran for an unchanged commit'
cmp -s "$script_dir/bridge.py" "$tmp_root/opt/bridge.py" || die 'bridge.py not refreshed on a bridge-only upgrade'
pass 'unchanged llama.cpp commit: bridge-only upgrade, no rebuild'

make_install
cp "$tmp_root/etc/llama-server.env" "$tmp_root/settings-before"
out=$(FAKE_HEALTH=old-only upgrade 2>&1) && die 'an unhealthy upgrade reported success'
[[ $("$tmp_root/opt/bin/llama-server") == 'version old' ]] || die 'binary not rolled back'
[[ $(cat "$tmp_root/opt/bridge.py") == 'old bridge' ]] || die 'bridge.py not rolled back'
[[ -f $tmp_root/opt/venv/marker ]] || die 'venv not rolled back'
grep -q '^resolved_commit=oldcommit$' "$tmp_root/opt/build-info.txt" || die 'build-info not rolled back'
[[ $(cat "$tmp_root/units/llama-server.service") == 'old unit' ]] || die 'unit not rolled back'
cmp -s "$tmp_root/etc/llama-server.env" "$tmp_root/settings-before" || die 'settings file not rolled back'
[[ ! -e $tmp_root/opt/bin/llama-server.prev && ! -e $tmp_root/etc/llama-server.env.prev ]] || die 'rollback left a .prev behind'
[[ $out == *'the previous installation is running again'* ]] || die "rollback outcome not reported: $out"
pass 'unhealthy upgrade: code, units and settings are rolled back, and the old build is checked healthy'

make_install
out=$(FAKE_HEALTH=down upgrade 2>&1) && die 'an unhealthy upgrade reported success'
[[ $out == *'did not become healthy either'* ]] || die "failed rollback not reported: $out"
pass 'a rollback that does not become healthy is reported as such'

make_install
FAKE_BUILD=fail upgrade >/dev/null 2>&1 && die 'a failed build reported success'
[[ $("$tmp_root/opt/bin/llama-server") == 'version old' && $(cat "$tmp_root/opt/bridge.py") == 'old bridge' ]] || die 'failed build changed the install'
pass 'failed build: installation untouched'

make_install
echo 'stale from an earlier upgrade' > "$tmp_root/opt/bin/llama-server.prev"
FAKE_COMMIT=oldcommit FAKE_PIP=fail upgrade >/dev/null 2>&1 && die 'a failed pip install reported success'
[[ $("$tmp_root/opt/bin/llama-server") == 'version old' ]] || die 'a stale .prev was restored over the untouched binary'
pass 'rollback restores only what this run replaced'

# A failure inside a subshell (pip in install_bridge) must not fire the ERR
# trap twice: the second pass would stop the restored services and wait again.
make_install
: > "$log"
out=$(FAKE_PIP=fail upgrade 2>&1) && die 'a failed pip install reported success'
[[ $(grep -c 'restoring the previous installation' <<< "$out") == 1 ]] || die "pip failure rolled back more than once: $out"
[[ $(grep -c '^systemctl start' "$log") == 1 ]] || die "the restored services were restarted more than once: $(grep systemctl "$log")"
[[ $("$tmp_root/opt/bin/llama-server") == 'version old' && $(cat "$tmp_root/opt/bridge.py") == 'old bridge' ]] || die 'pip failure: install not restored'
[[ $out == *'the previous installation is running again'* ]] || die "rollback outcome not reported: $out"
pass 'a failure inside a subshell rolls back exactly once'

make_install
FAKE_ACTIVE_RC=3 upgrade >/dev/null 2>&1 || die 'upgrade of stopped services failed'
! grep -q 'systemctl restart' "$log" || die 'stopped services were started'
make_install
out=$(FAKE_ACTIVE_RC=3 FAKE_PIP=fail upgrade 2>&1) && die 'a failed upgrade of stopped services reported success'
[[ $out == *'services stay stopped as they were'* ]] || die "stopped rollback not reported: $out"
! grep -q 'systemctl start' "$log" || die 'a rollback started services that were stopped'
pass 'stopped services stay stopped, on success and on rollback'

rm -rf "$tmp_root/opt/bin/llama-server"
upgrade >/dev/null 2>&1 && die 'upgrade without an installation succeeded'
pass 'upgrade refuses a target that is not installed'

# --- the monitor dashboard ----------------------------------------------------
with_dashboard() {  # an installed target that already has the dashboard (from an older copy)
    make_install
    upgrade >/dev/null 2>&1 || die 'setting up a target with the dashboard failed'
    echo '# from an older copy' >> "$tmp_root/opt/dashboard/dashboard.py"
    cp "$tmp_root/opt/dashboard/dashboard.py" "$tmp_root/dashboard-before"
    : > "$log"
}
with_dashboard
out=$(upgrade 2>&1) || die "dashboard refresh failed: $out"
cmp -s "$script_dir/dashboard.py" "$tmp_root/opt/dashboard/dashboard.py" || die 'dashboard.py not refreshed'
cmp -s "$tmp_root/opt/dashboard.prev/dashboard.py" "$tmp_root/dashboard-before" || die 'the previous dashboard was not kept as .prev'
grep -q 'systemctl enable llama-dashboard' "$log" && die 'an existing dashboard was enabled again'
grep -q 'systemctl restart llama-dashboard.service' "$log" || die 'a running dashboard was not restarted'
[[ $out != *'Installed the llama.cpp Monitor Dashboard'* ]] || die 'an existing dashboard was reported as new'
pass 'an existing dashboard is refreshed, kept as .prev and restarted, not enabled again'

with_dashboard
out=$(FAKE_DASH_ACTIVE=3 FAKE_DASH_ENABLED=1 upgrade 2>&1) || die "upgrade with a disabled dashboard failed: $out"
grep -qE 'systemctl (enable|start|restart|reset-failed) llama-dashboard' "$log" && die "a disabled dashboard was enabled or started: $(cat "$log")"
[[ $out == *'is disabled and stays disabled'* ]] || die "disabled dashboard: $out"
pass 'a dashboard you disabled stays disabled'

make_install
out=$(FAKE_DASH=down upgrade 2>&1) || die "a dashboard that does not answer failed the upgrade: $out"
[[ $out == *'Warning: the monitor dashboard does not answer on TCP 8082; inference is unaffected.'* && $out == *'Upgrade complete'* ]] ||
    die "silent dashboard: $out"
[[ $out != *'Upgrade failed'* && -e $tmp_root/units/llama-dashboard.service ]] || die 'a silent dashboard rolled the upgrade back'
pass 'a dashboard that does not answer is reported and does not roll back a serving upgrade'

make_install
out=$(FAKE_HEALTH=down upgrade 2>&1) && die 'an unhealthy upgrade reported success'
[[ ! -e $tmp_root/units/llama-dashboard.service && ! -e $tmp_root/opt/dashboard && ! -e $tmp_root/opt/dashboard.prev ]] ||
    die 'a dashboard added by a failed upgrade was left behind'
grep -q 'systemctl disable llama-dashboard.service' "$log" || die 'the added dashboard was not disabled again'
grep -q 'systemctl start llama-dashboard' "$log" && die 'a dashboard that was not there before was started'
pass 'a failed upgrade removes the dashboard it added'

with_dashboard
out=$(FAKE_HEALTH=down upgrade 2>&1) && die 'an unhealthy upgrade reported success'
cmp -s "$tmp_root/opt/dashboard/dashboard.py" "$tmp_root/dashboard-before" || die 'the previous dashboard was not restored'
grep -q 'systemctl disable llama-dashboard' "$log" && die 'a dashboard from before was disabled'
grep -q 'systemctl start llama-dashboard.service' "$log" || die 'the dashboard that ran before was not started again'
pass 'a failed upgrade restores the previous dashboard and starts it again'

make_install
out=$(FAKE_ACTIVE_RC=3 upgrade 2>&1) || die "stopped upgrade failed: $out"
grep -q 'systemctl enable llama-dashboard.service' "$log" || die 'the new dashboard was not enabled on a stopped target'
grep -qE 'systemctl (start|restart) llama-dashboard' "$log" && die 'the dashboard was started on a stopped target'
[[ $out == *'The dashboard starts with the other services: systemctl start llama-dashboard'* ]] || die "stopped dashboard: $out"
pass 'on a stopped target the new dashboard is enabled and left stopped'

# Vulkan (AMD Radeon, Intel Arc) needs Debian 13; CUDA stays on Debian 12.
mkdir -p "$tmp_root/dri"; : > "$tmp_root/dri/renderD128"
make_install
printf 'ID=debian\nVERSION_ID=13\n' > "$tmp_root/os-release"
echo 'GPU_LAYERS=0' >> "$tmp_root/etc/llama-server.env"
out=$(BACKEND=vulkan upgrade 2>&1) || die "cpu->vulkan upgrade failed: $out"
grep -q 'apt-get install --no-install-recommends -y mesa-vulkan-drivers libvulkan1 libvulkan-dev glslc spirv-headers vulkan-tools' "$log" ||
    die "Vulkan packages: $(cat "$log")"
grep -q 'cmake .*-DGGML_CUDA=OFF -DGGML_VULKAN=ON' "$log" || die "Vulkan build flags: $(grep cmake "$log")"
grep -q '^backend=vulkan$' "$tmp_root/opt/build-info.txt" || die 'vulkan backend not recorded'
[[ $(layers) == auto && $out == *'RX 7900 XTX'* ]] || die "cpu->vulkan: GPU_LAYERS=$(layers) $out"
: > "$log"
out=$(upgrade 2>&1) || die "vulkan re-run failed: $out"
grep -q 'apt-get install' "$log" && die 'an unchanged Vulkan target reinstalled packages'
pass 'cpu -> vulkan on Debian 13: Mesa, Vulkan headers and glslc, a Vulkan build, GPU layers on'

make_install
printf 'ID=debian\nVERSION_ID=13\n' > "$tmp_root/os-release"
out=$(FAKE_VK=cpu BACKEND=vulkan upgrade 2>&1) && die 'Vulkan without a GPU was accepted'
[[ $out == *'Vulkan sees no discrete GPU (only: deviceName = llvmpipe'* ]] || die "no GPU: $out"
grep -q 'cmake' "$log" && die 'built without a GPU'
rm -f "$tmp_root/dri/renderD128"
out=$(BACKEND=vulkan upgrade 2>&1) && die 'Vulkan without a render node was accepted'
[[ $out == *'cannot open a GPU render node'* ]] || die "no render node: $out"
: > "$tmp_root/dri/renderD128"
make_install
out=$(BACKEND=vulkan upgrade 2>&1) && die 'Vulkan on Debian 12 was accepted'
[[ $out == *'The Vulkan build targets a Debian 13 guest'* ]] || die "debian 12 vulkan: $out"
make_install
printf 'ID=debian\nVERSION_ID=13\n' > "$tmp_root/os-release"
out=$(BACKEND=cuda CUDA_COMPILER=$tmp_root/nvcc upgrade 2>&1) || die "cpu->cuda on Debian 13 failed: $out"
grep -q 'cmake .*-DGGML_CUDA=ON' "$log" || die "Debian 13 CUDA build flags: $(grep cmake "$log")"
grep -q '^backend=cuda$' "$tmp_root/opt/build-info.txt" || die 'cuda backend not recorded on Debian 13'
make_install
printf 'ID=debian\nVERSION_ID=11\n' > "$tmp_root/os-release"
out=$(BACKEND=cuda CUDA_COMPILER=$tmp_root/nvcc upgrade 2>&1) && die 'Debian 11 was accepted'
grep -qE 'cmake|systemctl (stop|restart)' "$log" && die 'a refused guest touched the target'
pass 'Vulkan needs a discrete GPU through a render node, and Debian 13; CUDA runs on Debian 12 or 13'


# --- --rebuild: the CT moved to a host with another CPU and GPU ------------
printf '#!/bin/sh\necho "Cuda compilation tools, release 13.0"\n' > "$tmp_root/nvcc"; chmod +x "$tmp_root/nvcc"
printf '#!/bin/sh\ncase $1 in --list-elf) for a in $FAKE_ELF; do echo "ELF file 1: x.1.$a.cubin"; done;; esac\n' > "$tmp_root/cuobjdump"
chmod +x "$tmp_root/cuobjdump"
rebuild() { MODE_FLAG=--rebuild CUDA_COMPILER=$tmp_root/nvcc upgrade; }
moved_install() {   # a CUDA build from an AVX2 host with an Ampere (8.6) GPU
    make_install oldcommit
    printf 'requested_ref=v0.5.0\nresolved_commit=oldcommit\nbackend=cuda\ncpu_target=auto\ncpu_build=native\ncuda_target=auto\ncuda_architectures=86\n' \
        > "$tmp_root/opt/build-info.txt"
    mkdir -p "$tmp_root/opt/src/llama.cpp"; : > "$tmp_root/opt/src/llama.cpp/CMakeLists.txt"
    printf 'flags\t\t: fpu sse4_2 avx f16c\n' > "$tmp_root/cpuinfo"
}

moved_install
out=$(FAKE_ACTIVE_STATE=failed rebuild 2>&1) || die "rebuild after a move failed: $out"
grep -q 'cmake .*-DGGML_NATIVE=OFF -DGGML_AVX=ON -DGGML_F16C=ON -DGGML_FMA=OFF -DGGML_AVX2=OFF' "$log" || die "rebuild CPU flags: $(grep cmake "$log")"
grep -q 'cmake .*-DCMAKE_CUDA_ARCHITECTURES=89' "$log" || die "rebuild CUDA flags: $(grep cmake "$log")"
grep -q 'git ' "$log" && die 'a rebuild with the source present used the network'
[[ $("$tmp_root/opt/bin/llama-server") == 'version newcommit' && $(cat "$tmp_root/opt/bin/llama-server.prev") == *'version old'* ]] ||
    die 'rebuilt binary not installed with the previous kept'
for line in resolved_commit=oldcommit requested_ref=v0.5.0 cpu_build=portable:avx,f16c cuda_target=auto cuda_architectures=89; do
    grep -qx "$line" "$tmp_root/opt/build-info.txt" || die "build-info lacks $line: $(cat "$tmp_root/opt/build-info.txt")"
done
grep -q 'systemctl start llama-server.service llama-ollama-bridge.service' "$log" || die 'a failed service was not started after the rebuild'
grep -q '^MODEL_PATH=/m.gguf$' "$tmp_root/etc/llama-server.env" && cmp -s "$tmp_root/opt/bridge.py" <(echo 'old bridge') ||
    die 'a rebuild touched the settings or the bridge'
pass 'rebuild after a move: new CPU and GPU detected, offline, recorded, services started'

: > "$log"
out=$(rebuild 2>&1) || die "unchanged rebuild failed: $out"
[[ $out == *'already suits this host and the target is healthy; nothing to do'* ]] || die "unchanged rebuild: $out"
grep -qE 'cmake|systemctl (stop|start|restart)' "$log" && die 'an unchanged rebuild touched the target'
out=$(FAKE_ACTIVE_RC=3 rebuild 2>&1) || die "unchanged stopped rebuild failed: $out"
[[ $out == *'nothing to do (the services stay stopped)'* ]] || die "stopped unchanged rebuild: $out"
: > "$log"
out=$(FAKE_ACTIVE_STATE=failed rebuild 2>&1) || die "unchanged failed-service rebuild failed: $out"
grep -q 'cmake' "$log" && die 'a suitable build was rebuilt'
grep -q 'systemctl restart' "$log" || die 'a failed service with a suitable build was not restarted'
: > "$log"
out=$(FORCE_REBUILD=true rebuild 2>&1) || die "forced rebuild failed: $out"
grep -q 'cmake' "$log" || die 'FORCE_REBUILD=true did not rebuild'
pass 'rebuild on the same host: nothing to do, stopped stays stopped, failed is restarted, FORCE_REBUILD rebuilds'

moved_install
out=$(FAKE_BUILD=fail rebuild 2>&1) && die 'a failed rebuild reported success'
[[ $("$tmp_root/opt/bin/llama-server") == 'version old' && ! -e $tmp_root/opt/bin/llama-server.prev ]] || die 'a failed build changed the binary'
grep -q '^cuda_architectures=86$' "$tmp_root/opt/build-info.txt" || die 'a failed build changed build-info'
grep -qE 'systemctl (stop|start)' "$log" && die 'a failed build touched the services'
[[ $out == *'the installed llama-server was not changed'* ]] || die "failed build message: $out"
moved_install
out=$(FAKE_ELF=sm_75 rebuild 2>&1) && die 'a build without code for the GPU was installed'
[[ $out == *'no GPU code'*'sm_89'* && $("$tmp_root/opt/bin/llama-server") == 'version old' ]] || die "uncovered GPU: $out"
moved_install
out=$(FAKE_HEALTH=down rebuild 2>&1) && die 'an unhealthy rebuild reported success'
[[ $("$tmp_root/opt/bin/llama-server") == 'version old' ]] || die 'an unhealthy rebuild was not rolled back'
grep -q '^cuda_architectures=86$' "$tmp_root/opt/build-info.txt" || die 'build-info not rolled back'
pass 'rebuild failures: a failed build or one without code for the GPU changes nothing; an unhealthy one is rolled back'

moved_install
out=$(FAKE_SMI=bad rebuild 2>&1) && die 'a CT whose NVIDIA user-space does not match the host was rebuilt'
[[ $out == *'does not match the host driver 580.173.02'*'update-gpu-drivers.sh'*'DRIVER_VERSION=580.173.02'* ]] || die "mismatch message: $out"
grep -q 'cmake' "$log" && die 'built with a broken GPU'
moved_install
out=$(FAKE_DRIVER_CUDA=12.8 rebuild 2>&1) && die 'a toolkit newer than the driver was accepted'
[[ $out == *'CUDA 13 toolkit'*'supports CUDA 12'* ]] || die "old driver: $out"
moved_install
rm -f "$tmp_root/nvidia-version"
out=$(rebuild 2>&1) && die 'a CUDA rebuild on a host without NVIDIA was accepted'
[[ $out == *'sees no NVIDIA driver'*'BACKEND=vulkan|cpu'* ]] || die "no NVIDIA: $out"
grep -q 'cmake' "$log" && die 'built without an NVIDIA driver'
pass 'rebuild checks the GPU first: user-space mismatch, an old host driver, no NVIDIA at all'

# Speculative decoding on an upgrade: an older target keeps running without it.
make_install
out=$(upgrade 2>&1) || die "upgrade adding the speculative keys failed: $out"
for line in LLAMA_MTP=off LLAMA_DRAFTER=auto LLAMA_DRAFT_MODEL= LLAMA_SPEC_ARGS=; do
    grep -qx "$line" "$tmp_root/etc/llama-server.env" || die "upgrade did not add $line: $(cat "$tmp_root/etc/llama-server.env")"
done
grep -q 'ExecStart=/opt/llama-target/bin/llama-server-launch.sh' "$tmp_root/units/llama-server.service" || die 'the unit lacks the runtime launcher'
[[ -f $tmp_root/opt/bin/speculative.sh && -x $tmp_root/opt/bin/llama-server-launch.sh ]] || die 'upgrade did not install the runtime drafting helpers'
pass 'an upgrade adds LLAMA_MTP=off and installs the runtime drafting launcher'

# Speculative decoding on a reconfigure: the GGUF's MTP layer, a draft model,
# back to auto, off; a choice the GGUF cannot meet changes nothing; an older
# env file with nothing else changed stays a no-op.
reconfigure_install
: > "$log"
out=$(reconfigure 2>&1) || die "legacy reconfigure failed: $out"
[[ $out == *'unchanged; nothing to do'* ]] || die "an env file without the speculative keys was changed: $out"
make_gguf "$model_fixture/model.gguf" glm4moe 4 blk.0.attn_q.weight blk.3.nextn.eh_proj.weight
make_gguf "$model_fixture/draft.gguf" llama 2 blk.0.attn_q.weight
spec_reconfigure() { reconfigure GGUF_PYTHON="$real_python" "$@"; }
# A target not yet upgraded runs a unit without the launcher (make_install's
# 'old unit'): drafting would be ignored there, so it is refused before
# anything changes, and the refusal says to upgrade first. Off still works.
: > "$log"
out=$(spec_reconfigure LLAMA_MTP=auto 2>&1) && die 'drafting was accepted on a unit without the launcher'
[[ $out == *'without the speculative-decoding launcher'* && $out == *'--upgrade first'* ]] || die "old unit message: $out"
settings_unchanged || die 'a refused drafting reconfigure changed the settings'
grep -q 'systemctl restart' "$log" && die 'a refused drafting reconfigure restarted the services'
out=$(spec_reconfigure LLAMA_MTP=on LLAMA_DRAFTER=draft LLAMA_DRAFT_MODEL_URL=https://huggingface.co/org/repo/resolve/main/d.gguf 2>&1) &&
    die 'a draft model was accepted on a unit without the launcher'
[[ $out == *'--upgrade first'* ]] || die "old unit draft message: $out"
[[ ! -e $model_fixture/d.gguf && ! -e $model_fixture/d.gguf.part ]] || die 'a refused drafting reconfigure downloaded the draft model'
grep -q '^curl ' "$log" && die 'a refused drafting reconfigure fetched something'
out=$(spec_reconfigure LLAMA_MTP=off CONTEXT_SIZE=16384 2>&1) || die "an off reconfigure on the old unit failed: $out"
grep -qx 'CONTEXT_SIZE=16384' "$tmp_root/etc/llama-server.env" || die 'the off reconfigure on the old unit was not applied'
# The launcher alone is not enough: the unit must start it.
reconfigure_install
cp "$script_dir/llama-server-launch.sh" "$script_dir/speculative.sh" "$tmp_root/opt/bin/"
chmod 0755 "$tmp_root/opt/bin/llama-server-launch.sh"
out=$(spec_reconfigure LLAMA_MTP=auto 2>&1) && die 'drafting was accepted with the launcher but the old unit'
[[ $out == *'--upgrade first'* ]] || die "launcher without the unit: $out"
# An upgraded target (the launcher and the unit that starts it) takes them.
cp "$script_dir/llama-server.service" "$tmp_root/units/llama-server.service"
pass 'reconfigure refuses drafting on a target whose unit predates the launcher, before downloading or writing'
out=$(spec_reconfigure LLAMA_MTP=auto 2>&1) || die "MTP reconfigure failed: $out"
grep -qx 'LLAMA_SPEC_ARGS=--spec-type draft-mtp' "$tmp_root/etc/llama-server.env" || die "MTP not applied: $(cat "$tmp_root/etc/llama-server.env")"
grep -qx 'LLAMA_MTP=auto' "$tmp_root/etc/llama-server.env" || die 'LLAMA_MTP not recorded'
[[ $out == *'Speculative decoding: --spec-type draft-mtp'* && $out == *'the target is healthy'* ]] || die "MTP reconfigure output: $out"
out=$(spec_reconfigure LLAMA_DRAFTER=draft LLAMA_DRAFT_MODEL="$model_fixture/draft.gguf" 2>&1) || die "draft reconfigure failed: $out"
grep -qx "LLAMA_SPEC_ARGS=--spec-draft-model $model_fixture/draft.gguf --spec-type draft-simple" "$tmp_root/etc/llama-server.env" ||
    die "draft model not applied: $(cat "$tmp_root/etc/llama-server.env")"
out=$(spec_reconfigure 2>&1) || die "kept draft reconfigure failed: $out"
[[ $out == *'unchanged; nothing to do'* ]] || die "the recorded draft model did not stay: $out"
out=$(spec_reconfigure LLAMA_DRAFTER=auto LLAMA_DRAFT_MODEL=none 2>&1) || die "back to auto failed: $out"
grep -qx 'LLAMA_SPEC_ARGS=--spec-type draft-mtp' "$tmp_root/etc/llama-server.env" && grep -qx 'LLAMA_DRAFT_MODEL=' "$tmp_root/etc/llama-server.env" ||
    die "auto without a draft model: $(cat "$tmp_root/etc/llama-server.env")"
cp "$tmp_root/etc/llama-server.env" "$tmp_root/server-spec"
out=$(spec_reconfigure LLAMA_MTP=off LLAMA_DRAFTER=mtp 2>&1) && die 'LLAMA_MTP=off with LLAMA_DRAFTER=mtp was accepted'
[[ $out == *'needs speculative decoding: LLAMA_MTP=off starts without a drafter'* ]] || die "off/mtp message: $out"
make_gguf "$model_fixture/model.gguf" llama 4 blk.0.attn_q.weight
out=$(spec_reconfigure LLAMA_MTP=on 2>&1) && die 'LLAMA_MTP=on without an MTP layer was accepted'
[[ $out == *'has no MTP layer and no LLAMA_DRAFT_MODEL is set'* ]] || die "on without MTP: $out"
cmp -s "$tmp_root/etc/llama-server.env" "$tmp_root/server-spec" || die 'a refused speculative setting changed the env file'
out=$(spec_reconfigure LLAMA_MTP=off 2>&1) || die "off reconfigure failed: $out"
grep -qx 'LLAMA_SPEC_ARGS=' "$tmp_root/etc/llama-server.env" && grep -qx 'LLAMA_MTP=off' "$tmp_root/etc/llama-server.env" ||
    die "off not applied: $(cat "$tmp_root/etc/llama-server.env")"
printf 'GGUF' > "$model_fixture/model.gguf"; rm -f "$model_fixture/draft.gguf"
pass 'reconfigure applies the MTP layer, a draft model, auto and off; refuses what the GGUF cannot do; leaves older targets alone'

printf '%s upgrade cases passed. No system files, builds or services were touched.\n' "$passed"
