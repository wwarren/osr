#!/usr/bin/env bash
# Proxmox host entry point for the AVX-floor Strata build.
set -Eeuo pipefail
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

export STRATA_SOURCE_DIR=$here STRATA_TARGET_TAG=strata-avx
export CT_HOSTNAME=${CT_HOSTNAME:-strata-avx-target}
export STRATA_FAMILY=${STRATA_FAMILY:-qwen4-35b-a3b}
# Refused here, before a CT exists; the guest checks it again.
source "$here/families.sh"
case $(strata_family_engine "$STRATA_FAMILY" 2>/dev/null) in
    qwen4|flash|q36) ;;
    *) printf "Error: strata-avx cannot compile the %s family's engine for a CPU without AVX2. Choose qwen4-35b-a3b, qwen, swift, coder, unsloth, gyro, nvfp4, qwen36 or ornith.\n" "$STRATA_FAMILY" >&2; exit 1 ;;
esac
# UD-IQ4_XS is a Qwen4 size; another family gets its own default (families.sh).
[[ $STRATA_FAMILY != qwen4-35b-a3b ]] || export STRATA_MODEL=${STRATA_MODEL:-UD-IQ4_XS}
export STRATA_CONTEXT=${STRATA_CONTEXT:-131072}

# The router installer uses target-specific presets; the shared Strata
# provisioner and guest use STRATA_* settings.
for name in MODEL CONTEXT PARALLEL KV MTP DRAFTER VISION PORT READY_TIMEOUT COMMIT REF; do
    avx_var=STRATA_AVX_$name
    [[ -n ${!avx_var:-} ]] && export "STRATA_$name=${!avx_var}"
done
[[ -z ${STRATA_AVX_MEMORY_MB:-} ]] || export MEMORY_MB=$STRATA_AVX_MEMORY_MB
[[ -z ${STRATA_AVX_ROOTFS_GB:-} ]] || export ROOTFS_GB=$STRATA_AVX_ROOTFS_GB

exec bash "$here/../strata/provision-lxc.sh" "$@"
