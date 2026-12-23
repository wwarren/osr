#!/usr/bin/env bash
# Offline contract checks for the AVX target's host and guest dry runs.
set -Eeuo pipefail
exec </dev/null
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

plan=$(CT_ID=241 TEMPLATE=local:vztmpl/debian-13-standard_13.0-1_amd64.tar.zst \
    STORAGE=local-lvm IP_CIDR=192.0.2.41/24 GATEWAY=192.0.2.1 \
    PVE_ACCEPT_DEFAULTS=true PVE_CONFIRM=false bash "$here/provision-lxc.sh" --dry-run 2>&1)
[[ $plan == *'strata-avx-target'* && $plan == *'osr-target\;strata-avx'* ]] || {
    printf 'AVX CT name or target tag is missing from the plan.\n' >&2; exit 1;
}
[[ $plan == *'qwen4-35b-a3b UD-IQ4_XS'* ]] || {
    printf 'AVX model defaults are missing from the plan.\n' >&2; exit 1;
}
[[ $plan == *'targets/strata-avx/install-target.sh'* ]] || {
    printf 'The plan does not deploy the AVX guest installer.\n' >&2; exit 1;
}
other_family=$(CT_ID=241 TEMPLATE=local:vztmpl/debian-13-standard_13.0-1_amd64.tar.zst \
    STORAGE=local-lvm IP_CIDR=192.0.2.41/24 GATEWAY=192.0.2.1 STRATA_FAMILY=qwen \
    PVE_ACCEPT_DEFAULTS=true PVE_CONFIRM=false bash "$here/provision-lxc.sh" --dry-run 2>&1)
[[ $other_family == *'STRATA_MODEL=IQ2_XS'* ]] || {
    printf 'Another family does not get its own default size.\n' >&2; exit 1;
}
if refused=$(CT_ID=241 TEMPLATE=local:vztmpl/debian-13-standard_13.0-1_amd64.tar.zst \
    STORAGE=local-lvm IP_CIDR=192.0.2.41/24 GATEWAY=192.0.2.1 STRATA_FAMILY=ling-3.2-air \
    PVE_ACCEPT_DEFAULTS=true PVE_CONFIRM=false bash "$here/provision-lxc.sh" --dry-run 2>&1) ||
    [[ $refused != *"cannot compile the ling-3.2-air family's engine"* ]]; then
    printf 'A family without an AVX engine is not refused.\n' >&2; exit 1
fi

guest_plan=$(bash "$here/install-target.sh" --dry-run 2>&1)
[[ $guest_plan == *'STRATA_ISA_FLOOR=avx bash setup.sh --setup --no-start --build'* ]] || {
    printf 'The guest plan does not require an AVX source build.\n' >&2; exit 1;
}
[[ $guest_plan == *'SHAPE=q4_lite STRATA_CMAKE_EXTRA="-DSTRATA_PORTABLE=OFF -DSTRATA_ISA_FLOOR=avx'* ]] || {
    printf 'The guest plan does not compile the Qwen4 engine for AVX.\n' >&2; exit 1;
}
flash_plan=$(STRATA_FAMILY=qwen bash "$here/install-target.sh" --dry-run 2>&1)
[[ $flash_plan != *SHAPE=q4_lite* ]] || {
    printf 'A Flash-Next family compiles the Qwen4 engine.\n' >&2; exit 1;
}
printf 'strata-avx dry-run contract passed\n'
