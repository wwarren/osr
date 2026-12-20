#!/usr/bin/env bash
# install-target.sh and the provisioner's upgrade path against stubs: no CT,
# network or Circuit Breaker. Needs root, as both scripts do.
set -Eeuo pipefail
exec </dev/null
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
if [[ $EUID != 0 ]]; then
    printf 'SKIP Circuit Breaker install cases (install-target.sh needs root)\n'
    exit 0
fi
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
pass() { printf 'PASS %s\n' "$*"; }
contains() { grep -qF -- "$1" "$2" || fail "$2 lacks: $1 ($(cat "$2"))"; }
lacks() { ! grep -qF -- "$1" "$2" || fail "$2 has: $1 ($(cat "$2"))"; }

bin=$tmp/bin log=$tmp/log
mkdir -p "$bin" "$tmp/state"
# curl: records the URL and saves the fake upstream installer at -o.
cat > "$bin/curl" <<'STUB'
#!/usr/bin/env bash
out='' url=''
while (( $# )); do
    case $1 in -o) out=$2; shift ;; https://*) url=$1 ;; esac
    shift
done
printf 'CURL %s\n' "$url" >> "$CB_TEST_LOG"
cp "$CB_TEST_DIR/fake-install.sh" "$out"
STUB
# The fake upstream installer: records the umask it runs under and its
# arguments, then "installs" cb at the requested version.
cat > "$tmp/fake-install.sh" <<'STUB'
printf 'INSTALLER umask=%s args=%s\n' "$(umask)" "$*" >> "$CB_TEST_LOG"
[[ ! -e $CB_TEST_DIR/installer-fails ]] || exit 3
version=''
while (( $# )); do [[ $1 != --version ]] || version=$2; shift; done
printf '%s\n' "$version" > "$CB_TEST_DIR/state/version"
cp "$CB_TEST_DIR/cb" "$CB_TEST_DIR/bin/cb"
STUB
cat > "$tmp/cb" <<'STUB'
#!/usr/bin/env bash
case $1 in
    version) printf 'Circuit Breaker v%s\n' "$(cat "$CB_TEST_DIR/state/version")" ;;
    status) printf 'CB_STATUS\n' >> "$CB_TEST_LOG" ;;
esac
STUB
printf '#!/bin/sh\nexit 0\n' > "$bin/openssl"
chmod 0755 "$bin/curl" "$bin/openssl" "$tmp/cb"
export CB_TEST_LOG=$log CB_TEST_DIR=$tmp
# run [VAR=value...] [ARG...]: install-target.sh with the stubs first on PATH.
run() {
    local -a vars=()
    while (( $# )) && [[ $1 == *=* ]]; do vars+=("$1"); shift; done
    env "PATH=$bin:$PATH" CB_TEST_LOG="$log" CB_TEST_DIR="$tmp" "${vars[@]}" bash "$here/install-target.sh" "$@"
}
leftovers() { find /tmp -maxdepth 1 -name 'osr-circuitbreaker-install.*' | wc -l; }
before=$(leftovers)

# A fresh install: the pinned release's installer, run under umask 022 (which
# upstream assumes; its services run as breaker), while the wrapper's own
# download stays private and is removed.
: > "$log"
run > "$tmp/out" 2>&1 || { cat "$tmp/out"; fail 'fresh install'; }
pin=$(sed -n 's/^CB_DEFAULT_VERSION=//p' "$here/install-target.sh")
contains "CURL https://raw.githubusercontent.com/BlkLeg/CircuitBreaker/v$pin/install.sh" "$log"
contains "INSTALLER umask=0022 args=--unattended --version $pin" "$log"
contains 'CB_STATUS' "$log"
[[ $(leftovers) == "$before" ]] || fail 'the downloaded installer was left in /tmp'
pass 'a fresh install runs the pinned upstream installer under umask 022 and removes its download'

# The same release again with --upgrade: nothing to do, nothing run.
: > "$log"
run --upgrade > "$tmp/out" 2>&1 || { cat "$tmp/out"; fail 'unchanged upgrade'; }
contains "Circuit Breaker $pin is already installed; nothing to do." "$tmp/out"
lacks 'INSTALLER' "$log"
lacks 'CURL' "$log"
pass 'an unchanged upgrade does nothing'

# Another release: the upstream installer in upgrade mode, again under 022.
: > "$log"
run CB_VERSION=9.9.9 --upgrade > "$tmp/out" 2>&1 || { cat "$tmp/out"; fail 'upgrade'; }
contains 'CURL https://raw.githubusercontent.com/BlkLeg/CircuitBreaker/v9.9.9/install.sh' "$log"
contains 'INSTALLER umask=0022 args=--unattended --version 9.9.9 --upgrade' "$log"
pass 'an upgrade runs the upstream installer with --upgrade under umask 022'

# A failing upstream installer fails the wrapper and still removes the download.
touch "$tmp/installer-fails"
: > "$log"
if run CB_VERSION=9.9.8 --upgrade > "$tmp/out" 2>&1; then fail 'a failed upstream installer was reported as success'; fi
lacks 'CB_STATUS' "$log"
[[ $(leftovers) == "$before" ]] || fail 'a failed run left its download in /tmp'
rm "$tmp/installer-fails"
pass 'a failed upstream installer fails the run'

for bad in 'CB_VERSION=main' 'CB_VERSION=v0.4.7' 'CB_VERSION=1.0.0-rc.4'; do
    if run "$bad" > "$tmp/out" 2>&1; then fail "accepted $bad"; fi
    contains 'CB_VERSION must be a stable release version' "$tmp/out"
done
if env "PATH=$bin:$PATH" bash "$here/install-target.sh" --bogus > "$tmp/out" 2>&1; then fail 'accepted --bogus'; fi
contains 'Usage: bash install-target.sh [--upgrade]' "$tmp/out"
pass 'a release that is not stable, or an unknown option, is refused'

# The provisioner's upgrade path: a stub pct reports the CT's tags and status.
pbin=$tmp/pbin
mkdir -p "$pbin" "$tmp/lxc"
cat > "$pbin/pct" <<'STUB'
#!/usr/bin/env bash
case $1 in
    config) printf 'hostname: circuitbreaker\ntags: %s\n' "$PCT_TAGS" ;;
    status) printf 'status: %s\n' "$PCT_STATUS" ;;
    push|exec) printf 'PCT %s\n' "$*" >> "$CB_TEST_LOG" ;;
esac
STUB
chmod 0755 "$pbin/pct"
upgrade() {
    env -i "PATH=$pbin:$PATH" CB_TEST_LOG="$log" PVE_LXC_DIR="$tmp/lxc" NONINTERACTIVE=true \
        CT_ID=295 CB_VERSION=9.9.9 "$@" bash "$here/provision-lxc.sh" --upgrade
}
: > "$log"
upgrade PCT_TAGS='ai;ai-tools;osr-target;circuitbreaker' PCT_STATUS=running > "$tmp/out" 2>&1 || { cat "$tmp/out"; fail 'provisioner upgrade'; }
contains 'PCT push 295' "$log"
contains 'PCT exec 295 -- env CB_VERSION=9.9.9 bash /root/osr-circuitbreaker-install.sh --upgrade' "$log"
pass 'the provisioner upgrades a running CT tagged circuitbreaker'
# Its only tag, or tags written with spaces or commas, count too.
for tags in 'circuitbreaker' 'circuitbreaker;osr-target' 'osr-target circuitbreaker' 'osr-target,circuitbreaker'; do
    : > "$log"
    upgrade PCT_TAGS="$tags" PCT_STATUS=running > "$tmp/out" 2>&1 || { cat "$tmp/out"; fail "tags '$tags' were not recognised"; }
    contains 'PCT exec 295' "$log"
done
pass "the tag is found alone, first, last, and with space or comma separators"
# Another tag that merely contains the name, or a stopped CT, is refused before anything is pushed.
for case in 'ai;circuitbreaker-old|running|is not tagged circuitbreaker' \
            'ai;osr-target;mycircuitbreaker|running|is not tagged circuitbreaker' \
            'ai;osr-target;circuitbreaker|stopped|must be running'; do
    IFS='|' read -r tags status reason <<< "$case"
    : > "$log"
    if upgrade PCT_TAGS="$tags" PCT_STATUS="$status" > "$tmp/out" 2>&1; then fail "upgraded with tags '$tags', status $status"; fi
    contains "$reason" "$tmp/out"
    lacks 'PCT ' "$log"
done
pass 'a CT without the exact tag, or one that is not running, is refused before anything is pushed'
printf 'Circuit Breaker install cases passed. No CT or network was used.\n'
