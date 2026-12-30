#!/usr/bin/env bash
# install-target.sh end to end against a temporary tree with stubbed apt,
# systemd, git and Python venv: install, unchanged rerun, upgrade, rollbacks that
# succeed or fail too, key rotation. Memora itself is run by
# test-pinned-upstream.py. No root needed.
set -Eeuo pipefail
exec </dev/null
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$here/../../tests/lib/assert.sh"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/agentic-memora-install-test.XXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
export FAKE=$tmp/fake ROOT=$tmp/root
bin=$tmp/bin deploy=$tmp/deploy
mkdir -p "$bin" "$FAKE" "$ROOT/units" "$deploy"
echo weights > "$FAKE/model"
AGENTIC_MEMORA_EMBEDDING_FILE_SHA256=$(sha256sum < "$FAKE/model" | cut -d' ' -f1)
export AGENTIC_MEMORA_EMBEDDING_FILE_SHA256 AGENTIC_MEMORA_DEPLOY_DIR=$deploy AGENTIC_MEMORA_OPT=$ROOT/opt \
  AGENTIC_MEMORA_ETC=$ROOT/etc AGENTIC_MEMORA_TARGET_STATE=$ROOT/state AGENTIC_MEMORA_HOME=$ROOT/home \
  AGENTIC_MEMORA_UNIT_DIR=$ROOT/units AGENTIC_MEMORA_SBIN_DIR=$ROOT/sbin AGENTIC_MEMORA_EMBEDDING_DIR=$ROOT/model \
  AGENTIC_MEMORA_CPUINFO=$tmp/cpuinfo AGENTIC_MEMORA_HEALTH_TRIES=1 AGENTIC_MEMORA_LOCK=$tmp/lock \
  OSR_INTERRUPT_LOG=$tmp/interrupted AGENTIC_MEMORA_GATEWAY_GROUP
AGENTIC_MEMORA_GATEWAY_GROUP=$(id -gn)
printf 'flags\t\t: fpu avx f16c\n' > "$tmp/cpuinfo"

# Each stub logs its call; fail-NAME files in $FAKE make one step fail.
stub() { { printf '#!/usr/bin/env bash\nprintf "%%s\\n" "%s $*" >> "$FAKE/calls"\n' "$1"; cat; } > "$bin/$1"; chmod +x "$bin/$1"; }
for name in apt-get useradd chown sleep; do stub "$name" <<< ''; done
stub id <<< '[[ $1 != -u ]] || echo 0'
# Starting the server opens a database, as the release's version of Memora does.
stub systemctl <<'SH'
[[ ! -e $FAKE/fail-systemctl-$1 ]] || exit 1
if [[ $1 == restart && $* == *agentic-memora-server* ]]; then
  mkdir -p "$ROOT/home/stores"
  readlink "$ROOT/opt/current" > "$ROOT/home/stores/osr-health-check.db"
fi
SH
# cp: the copy that puts the databases back can fail.
stub cp <<< '[[ ! -e $FAKE/fail-restore || ${*: -1} != "$ROOT/home/stores" ]] && exec /usr/bin/cp "$@"'
stub install <<'SH'
args=()
while (( $# )); do case $1 in -o|-g) shift 2 ;; *) args+=("$1"); shift ;; esac; done
exec /usr/bin/install "${args[@]}"
SH
stub curl <<'SH'
case "$*" in
  *v1/embeddings*) [[ ! -e $FAKE/fail-embedding ]] && python3 -c 'print("{\"data\": [{\"embedding\": %s}]}" % ([0.5] * 1024))' ;;
  *127.0.0.1:8766*) exit 0 ;;
  *127.0.0.1*) [[ ! -e $FAKE/all-down ]] && [[ ! -e $FAKE/fail-health || $(readlink "$ROOT/opt/current") == "$(cat "$FAKE/good" 2>/dev/null)" ]] ;;
  *) while (( $# )); do [[ $1 != -o ]] || out=$2; shift; done; cat "$FAKE/model" > "$out" ;;
esac
SH
# git: a checkout is Memora's repository or llama.cpp, whichever was fetched last.
stub git <<'SH'
case "$*" in
  *'remote add'*) [[ $* == *agentic-box/memora.git* ]] && echo memora > "$FAKE/repo" || echo llama > "$FAKE/repo" ;;
  *checkout*)
    if [[ $(cat "$FAKE/repo") == memora ]]; then
      mkdir -p "$2/memora" "$2/graph"
      touch "$2/memora/server.py" "$2/pyproject.toml" "$2/LICENSE" "$2/.mcp.json" "$2/graph/big"
    fi ;;
  *rev-parse*) sed -n "s/^$(cat "$FAKE/repo")_commit=//p" "$AGENTIC_MEMORA_DEPLOY_DIR/install-target.sh" | tr "$(cat "$FAKE/tamper" 2>/dev/null || echo x)" 0 ;;
esac
SH
stub cmake <<'SH'
[[ $1 == --build ]] || exit 0
mkdir -p "$2/bin"; printf '#!/bin/sh\n' > "$2/bin/llama-server"
SH
stub python3 <<'SH'
case "$*" in
  *agentic-memora-proxy.py\ --probe*) [[ ! -e $FAKE/fail-probe ]] && cat "$FAKE/chosen" 2>/dev/null || { [[ ! -e $FAKE/fail-probe ]] && echo chat-model; }; exit ;;
esac
[[ $1 == -m && $2 == venv ]] || exec /usr/bin/python3 "$@"
mkdir -p "$3/bin"
cat > "$3/bin/python" <<'PY'
#!/usr/bin/env bash
printf 'venv %s\n' "$*" >> "$FAKE/calls"
case "$*" in
  *pip*) [[ ! -e $FAKE/fail-pip ]] ;;
  *agentic-memora-check.py*) [[ ! -e $FAKE/fail-check && ${#AGENTIC_MEMORA_SERVER_KEY} == 64 ]] ;;
esac
PY
chmod +x "$3/bin/python"
SH
files=(install-target.sh requirements.lock agentic-memora-server.py agentic-memora-check.py agentic-memora-proxy.py
  direct_dispatch.py agentic-memora-gateway.py agentic-memora-clients agentic-memora-embedding.service
  agentic-memora-proxy.service agentic-memora-server.service agentic-memora-gateway.service)
stage() { # stage VERSION: what the provisioner pushes
  local file
  for file in "${files[@]}"; do cp "$here/$file" "$deploy/$file"; done
  printf '# %s\n' "$1" >> "$deploy/agentic-memora-server.py"
}
run() { # run [NAME=VALUE...]: sets $out and $rc
  : > "$FAKE/calls"
  printf 'router-secret-1\n' > "$deploy/router-api-key"
  printf 'STRATA_API_KEY=backend-secret-1\n' > "$deploy/backend-keys"
  rc=0; out=$(env "PATH=$bin:$PATH" ROUTER_URL=http://192.0.2.80:8000 "$@" bash "$deploy/install-target.sh" 2>&1) || rc=$?
}
calls() { cat "$FAKE/calls"; }
current() { readlink "$ROOT/opt/current" 2>/dev/null || true; }
state() { (cd "$ROOT" && find etc units sbin home -type f ! -name '*.lock' -exec sha256sum {} + | sort -k2; current); }

describe first_install
stage one
touch "$FAKE/fail-check"
run
assert_ne "a failed first install fails" 0 "$rc"
assert_contains "and says how to go on" '--reconfigure' "$out"
assert_eq "leaving no release in use" '' "$(current)"
assert_fail "and nothing set aside" test -e "$ROOT/state/rollback"
rm "$FAKE/fail-check"
run
assert_eq "the next run installs" 0 "$rc"
assert_contains "packages come from the hash lock" '--require-hashes --no-deps' "$(cat "$here/install-target.sh")"
assert_not_contains "no key is on a command line" "$(cat "$ROOT/etc/server-key")" "$(calls)"
assert_not_contains "and no key in the output" secret "$out"
for file in server.env gateway.env server-key openwebui-key; do
  assert_eq "$file is root's alone" 600 "$(stat -c %a "$ROOT/etc/$file")"
done
assert_contains "the proxy's keys are its group's" 'chown root:agentic-memora-proxy' "$(calls)"
assert_fail "the pushed keys are removed" test -e "$deploy/router-api-key"
assert_ok "Open WebUI's client is per-user" grep -q '"per_user": true' "$ROOT/etc/clients.json"
assert_eq "server and gateway share a key" "$(grep '^AGENTIC_MEMORA_SERVER_KEY=' "$ROOT/etc/server.env")" \
  "$(grep '^AGENTIC_MEMORA_SERVER_KEY=' "$ROOT/etc/gateway.env")"
assert_file_contains "Memora asks for the tier" 'AGENTIC_MEMORA_CHAT_MODEL=small' "$ROOT/etc/server.env"
assert_file_contains "which the proxy resolves" 'RESOLVED_MODEL=chat-model' "$ROOT/etc/proxy.settings"
assert_file_contains "the chat client outlasts the proxy" 'AGENTIC_MEMORA_CHAT_TIMEOUT=7200' "$ROOT/etc/server.env"
assert_file_contains "and the gateway outlasts both" 'AGENTIC_MEMORA_GATEWAY_UPSTREAM_TIMEOUT=7320' "$ROOT/etc/gateway.env"
assert_contains "llama.cpp is built for this CPU" '-DGGML_AVX=ON -DGGML_F16C=ON -DGGML_FMA=OFF -DGGML_AVX2=OFF' "$(cat "$ROOT/opt/llama/build-info")"
assert_ok "Memora's package is installed" test -f "$ROOT/opt/current/server/memora/server.py"
assert_ok "with the file that has its version" test -f "$ROOT/opt/current/server/pyproject.toml"
assert_fail "its graph page is left out" test -e "$ROOT/opt/current/server/graph"
assert_fail "and a .mcp.json, which it would take settings from" test -e "$ROOT/opt/current/server/.mcp.json"
echo memories > "$ROOT/home/stores/hermes-201.db"

describe unchanged_rerun
before=$(state)
run
assert_eq "a rerun succeeds" 0 "$rc"
assert_contains "with nothing to do" 'nothing to do' "$out"
assert_not_contains "without stopping anything" 'systemctl stop' "$(calls)"
assert_eq "or changing it" "$before" "$(state)"
assert_fail "and the pushed keys go too" test -e "$deploy/router-api-key"
echo better-model > "$FAKE/chosen"; run
assert_not_contains "another model for the tier is a change" 'nothing to do' "$out"
assert_file_contains "which is taken up" 'RESOLVED_MODEL=better-model' "$ROOT/etc/proxy.settings"
run AGENTIC_MEMORA_MODEL=qwen3:8b
assert_file_contains "a model can be named" 'AGENTIC_MEMORA_CHAT_MODEL=qwen3:8b' "$ROOT/etc/server.env"
run; assert_contains "and is kept" 'nothing to do' "$out"
run AGENTIC_MEMORA_MODEL=
assert_file_contains "until it is set empty" 'AGENTIC_MEMORA_CHAT_MODEL=small' "$ROOT/etc/server.env"

describe refused_before_any_change
before=$(state)
run AGENTIC_MEMORA_MODEL='bad model'; assert_contains "a bad model name" 'Invalid AGENTIC_MEMORA_MODEL' "$out"
run ROUTER_URL=; assert_contains "no router" 'Set ROUTER_URL' "$out"
touch "$FAKE/fail-probe"; run; rm "$FAKE/fail-probe"
assert_contains "no usable chat model" 'Nothing was changed' "$out"
stage other
echo 8689 > "$FAKE/tamper"; run; rm "$FAKE/tamper"; assert_contains "a tag that moved to another commit" 'refusing to use it' "$out"
assert_not_contains "all while the service runs" 'systemctl stop' "$(calls)"
assert_eq "and without a change" "$before" "$(state)"

describe upgrade_and_rollback
old=$(current); echo "$old" > "$FAKE/good"
stage two
for step in pip embedding check health; do
  touch "$FAKE/fail-$step"
  run
  rm "$FAKE/fail-$step"
  assert_ne "a failed $step fails the upgrade" 0 "$rc"
  assert_eq "and changes nothing ($step)" "$before" "$(state)"
  assert_fail "with nothing left set aside ($step)" test -e "$ROOT/state/rollback"
done
assert_contains "the previous release is back" 'is running again' "$out"
run
assert_eq "the upgrade succeeds" 0 "$rc"
assert_ne "with another release" "$old" "$(current)"
copy=$(grep -n "^cp .*$ROOT/state/rollback/stores\$" "$FAKE/calls" | cut -d: -f1); stop=$(grep -n 'systemctl stop' "$FAKE/calls" | head -n1 | cut -d: -f1)
assert_ok "the services stop before the databases are copied" test "$stop" -lt "$copy"
assert_eq "the memories stay" memories "$(cat "$ROOT/home/stores/hermes-201.db")"
assert_ok "the release before stays" test -d "$ROOT/opt/$old"
stage three; run
assert_fail "an older one goes" test -d "$ROOT/opt/$old"

describe rollback_that_fails
stage four
touch "$FAKE/fail-check" "$FAKE/fail-restore"
run
rm "$FAKE/fail-check" "$FAKE/fail-restore"
assert_contains "it says so" 'did not come back either' "$out"
assert_eq "and keeps the databases" memories "$(cat "$ROOT/state/rollback/stores/hermes-201.db")"
run
assert_contains "the next run stops at it" 'that rollback did not complete' "$out"
cp -a "$ROOT/state/rollback/stores" "$ROOT/home/"; rm -rf "$ROOT/state/rollback"
run; assert_eq "until it is removed" 0 "$rc"

describe key_rotation
cp "$ROOT/etc/server-key" "$tmp/server"; cp "$ROOT/etc/openwebui-key" "$tmp/webui"
PATH=$PATH "$ROOT/sbin/agentic-memora-clients" issue hermes-201 > "$tmp/agent"
touch "$FAKE/fail-check"; run AGENTIC_MEMORA_ROTATE_KEYS=true; rm "$FAKE/fail-check"
assert_ok "a failed rotation puts the old keys back" cmp -s "$tmp/server" "$ROOT/etc/server-key"
run AGENTIC_MEMORA_ROTATE_KEYS=true
assert_eq "a rotation runs on a current install" 0 "$rc"
assert_fail "the server's key changes" cmp -s "$tmp/server" "$ROOT/etc/server-key"
assert_fail "and Open WebUI's" cmp -s "$tmp/webui" "$ROOT/etc/openwebui-key"
assert_ok "not an agent's key" "$ROOT/sbin/agentic-memora-clients" has hermes-201 "$(tr -d '\n' < "$tmp/agent" | sha256sum | cut -d' ' -f1)"

describe interrupted_upgrade
stage five; before=$(state)
cat > "$bin/cp" <<'SH'
#!/usr/bin/env bash
/usr/bin/cp "$@"
[[ ${*: -1} != "$ROOT/state/rollback/stores" ]] || kill -TERM "$PPID"
SH
run
assert_ne "a killed upgrade fails" 0 "$rc"
assert_eq "and is rolled back" "$before" "$(state)"

summary
