#!/usr/bin/env bash
# install-target.sh end to end against a temporary tree with stubbed apt,
# systemd, git, curl and Python venv: install, unchanged rerun, upgrade,
# rollbacks that succeed or fail too, key rotation, the embedding model. The
# application itself is tested by tests/memora. No root needed.
set -Eeuo pipefail
exec </dev/null
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$here/../../tests/lib/assert.sh"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/memora-install-test.XXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
export FAKE=$tmp/fake ROOT=$tmp/root
bin=$tmp/bin deploy=$tmp/deploy
mkdir -p "$bin" "$FAKE" "$ROOT/units" "$deploy"
export MEMORA_DEPLOY_DIR=$deploy MEMORA_OPT=$ROOT/opt MEMORA_ETC=$ROOT/etc MEMORA_TARGET_STATE=$ROOT/state MEMORA_DATA=$ROOT/data \
  MEMORA_UNIT_DIR=$ROOT/units MEMORA_SBIN_DIR=$ROOT/sbin MEMORA_EMBEDDING_DIR=$ROOT/model MEMORA_CPUINFO=$tmp/cpuinfo \
  MEMORA_HEALTH_TRIES=1 MEMORA_LOCK=$tmp/lock OSR_INTERRUPT_LOG=$tmp/interrupted ROUTER_URL=http://192.0.2.80:8000
printf 'flags\t\t: fpu avx f16c\n' > "$tmp/cpuinfo"

# Each stub logs its call; fail-NAME files in $FAKE make one step fail.
stub() { { printf '#!/usr/bin/env bash\nprintf "%%s\\n" "%s $*" >> "$FAKE/calls"\n' "$1"; cat; } > "$bin/$1"; chmod +x "$bin/$1"; }
for name in apt-get useradd chown sleep; do stub "$name" <<< ''; done
stub id <<< '[[ $1 != -u ]] || echo 0'
stub systemctl <<'SH'
# The service writes to its data when it starts.
case "$*" in restart*' osr-memora.service'*) mkdir -p "$ROOT/data"; readlink "$ROOT/opt/current" >> "$ROOT/data/memories" ;; esac
[[ ! -e $FAKE/fail-systemctl-$1 ]]
SH
stub install <<'SH'
args=()
while (( $# )); do case $1 in -o|-g) shift 2 ;; *) args+=("$1"); shift ;; esac; done
exec /usr/bin/install "${args[@]}"
SH
stub curl <<'SH'
case "$*" in
  *127.0.0.1:8095*) [[ ! -e $FAKE/all-down ]] ;;
  *127.0.0.1*) ;;
  *) while (( $# )); do [[ $1 != -o ]] || out=$2; shift; done; cat "$FAKE/model" > "$out" ;;
esac
SH
stub git <<'SH'
case "$*" in
  */releases/*/memora\ rev-parse*) cat "$FAKE/memora-commit" ;;
  *rev-parse*) cat "$FAKE/llama-commit" ;;
  */releases/*/memora\ checkout*) mkdir -p "$2/src/memora/core"; echo x > "$2/src/memora/core/memory.py" ;;
esac
SH
stub cmake <<'SH'
[[ $1 == --build ]] || exit 0
mkdir -p "$2/bin"; printf '#!/bin/sh\n' > "$2/bin/llama-server"
SH
stub python3 <<'SH'
if [[ $* == *memora-proxy.py\ --probe* ]]; then
  [[ ! -e $FAKE/fail-probe ]] || { echo 'no model' >&2; exit 1; }
  echo "${FAKE_MODEL:-qwen3:8b}"; exit
fi
[[ $1 == -m && $2 == venv ]] || exec /usr/bin/python3 "$@"
mkdir -p "$3/bin" "$3/site"
cat > "$3/bin/python" <<'PY'
#!/usr/bin/env bash
printf 'venv %s\n' "$*" >> "$FAKE/calls"
case "$*" in
  -c*) echo "$(dirname "$(dirname "$0")")/site" ;;
  *pip*) [[ ! -e $FAKE/fail-pip ]] ;;
  *import-key*) [[ ! -e $FAKE/fail-key ]] && cp "${@: -1}" "$ROOT/etc/clients.json" ;;
  *'check models'*) [[ ! -e $FAKE/fail-models ]] ;;
  *'check service'*) [[ $(cat) == "$(cat "$ROOT/etc/openwebui-key")" && ! -e $FAKE/fail-service ]] ;;
esac
PY
chmod +x "$3/bin/python"
SH
sed -n 's/^llama_commit=//p' "$here/install-target.sh" > "$FAKE/llama-commit"
sed -n 's/^memora_commit=//p' "$here/install-target.sh" > "$FAKE/memora-commit"
echo weights > "$FAKE/model"
sha=$(sha256sum < "$FAKE/model" | cut -d' ' -f1)
export MEMORA_EMBEDDING_FILE_SHA256=$sha
stage() { # stage VERSION: what the provisioner pushes
  mkdir -p "$tmp/src/osr_memora"; printf '%s\n' "$1" > "$tmp/src/osr_memora/version"
  tar -C "$tmp/src" --mtime=@0 -cf "$deploy/app.tar" osr_memora
  cp "$here/../../services/memora/requirements.lock" "$here/../../env/memora.env" "$here/install-target.sh" "$here/memora-proxy.py" \
    "$here/../honcho/direct_dispatch.py" "$here"/osr-memora*.service "$deploy/"
}
run() { # run [NAME=VALUE...]: sets $out and $rc
  : > "$FAKE/calls"
  printf 'router-secret-1\n' > "$deploy/router-api-key"; printf 'STRATA_API_KEY=backend-secret-1\n' > "$deploy/backend-keys"
  rc=0; out=$(/usr/bin/env "PATH=$bin:$PATH" "$@" bash "$deploy/install-target.sh" 2>&1) || rc=$?
}
calls() { cat "$FAKE/calls"; }
current() { readlink "$ROOT/opt/current" 2>/dev/null || true; }
state() { (cd "$ROOT" && find etc units sbin -type f -exec sha256sum {} + | sort -k2; current); }

describe first_install
stage one
cp "$FAKE/memora-commit" "$tmp/commit"; echo 0123 > "$FAKE/memora-commit"
run
assert_contains "another Memora commit than the tested one is refused" 'refusing to use it' "$out"
cp "$tmp/commit" "$FAKE/memora-commit"; cp "$FAKE/llama-commit" "$tmp/commit"; echo 0123 > "$FAKE/llama-commit"
run
assert_contains "so is another llama.cpp" 'refusing to build it' "$out"
cp "$tmp/commit" "$FAKE/llama-commit"
run MEMORA_EMBEDDING_FILE_SHA256="${sha//[0-9]/0}"
assert_contains "and another embedding file" 'does not match its pinned SHA-256' "$out"
touch "$FAKE/fail-probe"; run; rm "$FAKE/fail-probe"
assert_contains "no usable chat model stops the run" 'No chat model for Memora' "$out"
assert_not_contains "before anything is built" '-m venv' "$(calls)"
touch "$FAKE/fail-service"; run; rm "$FAKE/fail-service"
assert_ne "a failed first install fails" 0 "$rc"
assert_contains "and says how to go on" '--reconfigure' "$out"
assert_eq "leaving no release in use" '' "$(current)"
assert_fail "and nothing set aside" test -e "$ROOT/state/rollback"
run
assert_eq "the next run installs" 0 "$rc"
assert_eq "the probed model is kept" RESOLVED_MODEL=qwen3:8b "$(grep RESOLVED "$ROOT/etc/proxy.settings")"
assert_eq "Open WebUI's key is root's alone" 600 "$(stat -c %a "$ROOT/etc/openwebui-key")"
assert_eq "the router's key is for the proxy account" 640 "$(stat -c %a "$ROOT/etc/router-api-key")"
assert_contains "and no other" 'chown root:osr-memora-proxy '"$ROOT"'/etc/router-api-key' "$(sed '/router-api-key/!d; s/\.new$//' "$FAKE/calls")"
assert_fail "its pushed copies are removed" test -e "$deploy/router-api-key" -o -e "$deploy/backend-keys"
assert_not_contains "no key is on a command line" secret-1 "$(calls)"
assert_not_contains "nor in the output" secret-1 "$out"
assert_eq "the application and Memora are on the path" 2 "$(wc -l < "$ROOT/opt/$(current)/venv/site/osr-memora.pth")"
assert_contains "the service waits as long as the router" MEMORA_CHAT_TIMEOUT=3900 "$(cat "$ROOT/etc/site.env")"
assert_fail "nothing is left set aside" test -e "$ROOT/state/rollback"
for unit in osr-memora osr-memora-proxy osr-memora-embedding; do assert_ok "$unit has its unit" test -f "$ROOT/units/$unit.service"; done

describe unchanged_rerun
before=$(state) data=$(cat "$ROOT/data/memories")
run
assert_eq "a rerun succeeds" 0 "$rc"
assert_contains "with nothing to do" 'nothing to do' "$out"
assert_not_contains "without stopping anything" 'systemctl stop' "$(calls)"
assert_eq "or changing it" "$before" "$(state)"
touch "$FAKE/fail-models"; run; rm "$FAKE/fail-models"
assert_not_contains "a chat model that is gone is chosen again" 'nothing to do' "$out"
run FAKE_MODEL=qwen4:4b; assert_eq "and the service recovers" 0 "$rc"

describe upgrade_and_rollback
run; before=$(state) old=$(current) data=$(cat "$ROOT/data/memories")
stage two
for step in pip key models service; do
  touch "$FAKE/fail-$step"; run; rm "$FAKE/fail-$step"
  assert_ne "a failed $step fails the upgrade" 0 "$rc"
  assert_eq "and changes nothing ($step)" "$before" "$(state)"
  assert_eq "nor the memories ($step)" "$data" "$(head -n "$(wc -l <<< "$data")" "$ROOT/data/memories")"
  assert_not_contains "that the new release wrote ($step)" "$(tail -n1 <<< "$data")x" "$(sed "s#^$old\$##" "$ROOT/data/memories")x"
  assert_fail "with nothing left set aside ($step)" test -e "$ROOT/state/rollback"
done
assert_contains "the previous release is back" 'is running again' "$out"
run MEMORA_MODEL='bad model'; assert_contains "a bad setting is refused first" 'Invalid MEMORA_MODEL' "$out"
run MEMORA_QUERY_THRESHOLD=1.5; assert_contains "a threshold too" 'number from 0 to 1' "$out"
assert_eq "all without a change" "$before" "$(state)"
run MEMORA_QUERY_THRESHOLD=0.5
assert_eq "the upgrade succeeds" 0 "$rc"
assert_ne "with another release" "$old" "$(current)"
assert_ok "the release before stays" test -d "$ROOT/opt/$old"
stage three; run
assert_contains "settings are kept" MEMORA_QUERY_THRESHOLD=0.5 "$(cat "$ROOT/etc/site.env")"
assert_fail "an older release goes" test -d "$ROOT/opt/$old"
run MEMORA_QUERY_THRESHOLD=
assert_not_contains "an empty one returns to the default" THRESHOLD "$(cat "$ROOT/etc/site.env")"
assert_contains "the embedding server is built for this CPU, once" '-DGGML_AVX=ON -DGGML_F16C=ON -DGGML_FMA=OFF' "$(cat "$ROOT/opt/llama/build-info")"

describe rollback_that_fails
stage four
touch "$FAKE/fail-service" "$FAKE/all-down"; run; rm "$FAKE/fail-service" "$FAKE/all-down"
assert_contains "it says so" 'did not come back either' "$out"
assert_ok "and keeps the memories" test -s "$ROOT/state/rollback/data/memories"
run
assert_contains "the next run stops at it" 'that rollback did not complete' "$out"
rm -rf "$ROOT/state/rollback"
run; assert_eq "until it is removed" 0 "$rc"

describe key_rotation
cp "$ROOT/etc/openwebui-key" "$tmp/key"
touch "$FAKE/fail-service"; run MEMORA_ROTATE_KEYS=true; rm "$FAKE/fail-service"
assert_ok "a failed rotation puts the old key back" cmp -s "$tmp/key" "$ROOT/etc/openwebui-key"
run MEMORA_ROTATE_KEYS=true
assert_eq "a rotation runs on a current install" 0 "$rc"
assert_fail "and changes the key" cmp -s "$tmp/key" "$ROOT/etc/openwebui-key"

describe interrupted_upgrade
stage five; before=$(state)
cat > "$bin/openssl" <<'SH'
#!/bin/sh
SH
stub systemctl <<'SH'
[[ $1 != enable || -e $FAKE/killed ]] || { touch "$FAKE/killed"; kill -TERM "$PPID"; }
SH
run
assert_ne "a killed upgrade fails" 0 "$rc"
assert_eq "and is rolled back" "$before" "$(state)"

summary
