#!/usr/bin/env bash
# install-target.sh end to end against a temporary tree with stubbed apt,
# systemd, git, PostgreSQL programs and Python venv: install, unchanged rerun,
# upgrade, rollbacks that succeed or fail too, key rotation. Mem0 itself is run
# by test-pinned-upstream.py. No root needed.
set -Eeuo pipefail
exec </dev/null
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$here/../../tests/lib/assert.sh"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/mem0-install-test.XXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
export FAKE=$tmp/fake ROOT=$tmp/root
bin=$tmp/bin deploy=$tmp/deploy
mkdir -p "$bin" "$FAKE" "$ROOT/units" "$deploy"
echo weights > "$FAKE/model"
MEM0_EMBEDDING_FILE_SHA256=$(sha256sum < "$FAKE/model" | cut -d' ' -f1)
export MEM0_EMBEDDING_FILE_SHA256 MEM0_DEPLOY_DIR=$deploy MEM0_OPT=$ROOT/opt MEM0_ETC=$ROOT/etc MEM0_TARGET_STATE=$ROOT/state \
  MEM0_HOME=$ROOT/home MEM0_UNIT_DIR=$ROOT/units MEM0_SBIN_DIR=$ROOT/sbin MEM0_EMBEDDING_DIR=$ROOT/model MEM0_CPUINFO=$tmp/cpuinfo \
  MEM0_HEALTH_TRIES=1 MEM0_LOCK=$tmp/lock OSR_INTERRUPT_LOG=$tmp/interrupted MEM0_GATEWAY_GROUP
MEM0_GATEWAY_GROUP=$(id -gn)
printf 'flags\t\t: fpu avx f16c\n' > "$tmp/cpuinfo"

# Each stub logs its call; fail-NAME files in $FAKE make one step fail.
stub() { { printf '#!/usr/bin/env bash\nprintf "%%s\\n" "%s $*" >> "$FAKE/calls"\n' "$1"; cat; } > "$bin/$1"; chmod +x "$bin/$1"; }
for name in apt-get useradd chown sleep; do stub "$name" <<< ''; done
stub id <<< '[[ $1 != -u ]] || echo 0'
stub systemctl <<< '[[ ! -e $FAKE/fail-systemctl-$1 ]]'
stub runuser <<< 'shift 3; exec "$@"'
stub install <<'SH'
args=()
while (( $# )); do case $1 in -o|-g) shift 2 ;; *) args+=("$1"); shift ;; esac; done
exec /usr/bin/install "${args[@]}"
SH
stub psql <<'SH'
case "$*" in
  *server_version_num*) echo 170006 ;;
  *listen_addresses*) cat "$FAKE/listen" 2>/dev/null || echo localhost ;;
  *'FROM pg_roles'*|*'FROM pg_database'*) [[ ! -e $FAKE/database ]] || echo 1 ;;
  '-v ON_ERROR_STOP=1 -q') cat >> "$FAKE/sql" ;;
esac
SH
stub createdb <<< 'echo empty > "$FAKE/database"'
stub dropdb <<< 'rm -f "$FAKE/database"'
stub pg_dump <<< 'cat "$FAKE/database"'
stub pg_restore <<< '[[ ! -e $FAKE/fail-restore ]] && cat > "$FAKE/database"'
stub curl <<'SH'
case "$*" in
  *v1/embeddings*) [[ ! -e $FAKE/fail-embedding ]] && python3 -c 'print("{\"data\": [{\"embedding\": %s}]}" % ([0.5] * 1024))' ;;
  *127.0.0.1:8766*) exit 0 ;;
  *127.0.0.1*) [[ ! -e $FAKE/all-down ]] && [[ ! -e $FAKE/fail-health || $(readlink "$ROOT/opt/current") == "$(cat "$FAKE/good" 2>/dev/null)" ]] ;;
  *) while (( $# )); do [[ $1 != -o ]] || out=$2; shift; done; cat "$FAKE/model" > "$out" ;;
esac
SH
# git: a checkout is Mem0's server/ or llama.cpp, whichever was fetched last.
stub git <<'SH'
case "$*" in
  *'remote add'*) [[ $* == *mem0ai/mem0.git* ]] && echo mem0 > "$FAKE/repo" || echo llama > "$FAKE/repo" ;;
  *checkout*)
    if [[ $(cat "$FAKE/repo") == mem0 ]]; then
      mkdir -p "$2/server/alembic" "$2/server/routers" "$2/server/dashboard"
      touch "$2/server/main.py" "$2/server/alembic.ini" "$2/server/dashboard/big"
    fi ;;
  *rev-parse*) sed -n "s/^$(cat "$FAKE/repo")_commit=//p" "$MEM0_DEPLOY_DIR/install-target.sh" | tr "$(cat "$FAKE/tamper" 2>/dev/null || echo x)" 0 ;;
esac
SH
stub cmake <<'SH'
[[ $1 == --build ]] || exit 0
mkdir -p "$2/bin"; printf '#!/bin/sh\n' > "$2/bin/llama-server"
SH
stub python3 <<'SH'
case "$*" in
  *mem0-proxy.py\ --probe*) [[ ! -e $FAKE/fail-probe ]] && cat "$FAKE/chosen" 2>/dev/null || { [[ ! -e $FAKE/fail-probe ]] && echo chat-model; }; exit ;;
esac
[[ $1 == -m && $2 == venv ]] || exec /usr/bin/python3 "$@"
mkdir -p "$3/bin"
cat > "$3/bin/python" <<'PY'
#!/usr/bin/env bash
printf 'venv %s\n' "$*" >> "$FAKE/calls"
case "$*" in
  *pip*) [[ ! -e $FAKE/fail-pip ]] ;;
  *mem0-check.py*) [[ ! -e $FAKE/fail-check && ${#MEM0_ADMIN_API_KEY} == 64 ]] ;;
esac
PY
cat > "$3/bin/alembic" <<'PY'
#!/usr/bin/env bash
printf 'alembic %s in %s for %s\n' "$*" "${PWD##*/}" "$POSTGRES_DB" >> "$FAKE/calls"
[[ ! -e $FAKE/fail-migrate ]] && echo migrated >> "$FAKE/database"
PY
chmod +x "$3/bin/python" "$3/bin/alembic"
SH
files=(install-target.sh requirements.lock mem0-server.py mem0-check.py mem0-proxy.py direct_dispatch.py mem0-gateway.py mem0-clients
  mem0-embedding.service mem0-proxy.service mem0-api.service mem0-gateway.service)
stage() { # stage VERSION: what the provisioner pushes
  local file
  for file in "${files[@]}"; do cp "$here/$file" "$deploy/$file"; done
  printf '# %s\n' "$1" >> "$deploy/mem0-server.py"
}
run() { # run [NAME=VALUE...]: sets $out and $rc
  : > "$FAKE/calls"
  printf 'router-secret-1\n' > "$deploy/router-api-key"
  printf 'STRATA_API_KEY=backend-secret-1\n' > "$deploy/backend-keys"
  rc=0; out=$(env "PATH=$bin:$PATH" ROUTER_URL=http://192.0.2.80:8000 "$@" bash "$deploy/install-target.sh" 2>&1) || rc=$?
}
calls() { cat "$FAKE/calls"; }
current() { readlink "$ROOT/opt/current" 2>/dev/null || true; }
state() { (cd "$ROOT" && find etc units sbin home -type f ! -name '*.lock' -exec sha256sum {} + | sort -k2; current; cat "$FAKE/database"); }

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
assert_contains "the database role cannot create anything" 'NOSUPERUSER NOCREATEDB NOCREATEROLE' "$(cat "$here/install-target.sh")"
assert_contains "Mem0's migrations run in its server directory" 'alembic upgrade head in server for mem0' "$(calls)"
assert_not_contains "no key is on a command line" "$(cat "$ROOT/etc/admin-api-key")" "$(calls)"
assert_not_contains "nor the database password" "$(cat "$ROOT/etc/db-password")" "$(calls)"
assert_contains "which goes in on stdin" "$(cat "$ROOT/etc/db-password")" "$(cat "$FAKE/sql")"
assert_not_contains "and no key in the output" secret "$out"
for file in mem0.env gateway.env admin-api-key openwebui-key db-password jwt-secret; do
  assert_eq "$file is root's alone" 600 "$(stat -c %a "$ROOT/etc/$file")"
done
assert_contains "the proxy's keys are its group's" 'chown root:mem0-proxy' "$(calls)"
assert_fail "the pushed keys are removed" test -e "$deploy/router-api-key"
assert_ok "Open WebUI's client is per-user" grep -q '"per_user": true' "$ROOT/etc/clients.json"
assert_file_contains "usage reports are off" 'MEM0_TELEMETRY=false' "$ROOT/etc/mem0.env"
assert_file_contains "Mem0 asks for the tier" 'MEM0_DEFAULT_LLM_MODEL=small' "$ROOT/etc/mem0.env"
assert_file_contains "which the proxy resolves" 'RESOLVED_MODEL=chat-model' "$ROOT/etc/proxy.settings"
assert_file_contains "the chat client outlasts the proxy" 'MEM0_CHAT_TIMEOUT=7200' "$ROOT/etc/mem0.env"
assert_file_contains "and the gateway outlasts both" 'MEM0_GATEWAY_UPSTREAM_TIMEOUT=7320' "$ROOT/etc/gateway.env"
assert_contains "llama.cpp is built for this CPU" '-DGGML_AVX=ON -DGGML_F16C=ON -DGGML_FMA=OFF -DGGML_AVX2=OFF' "$(cat "$ROOT/opt/llama/build-info")"
assert_fail "upstream's dashboard is left out" test -e "$ROOT/opt/current/server/dashboard"
assert_ok "its server is not" test -d "$ROOT/opt/current/server/alembic"
echo history > "$ROOT/home/history.db"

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
run MEM0_MODEL=qwen3:8b
assert_file_contains "a model can be named" 'MEM0_DEFAULT_LLM_MODEL=qwen3:8b' "$ROOT/etc/mem0.env"
run; assert_contains "and is kept" 'nothing to do' "$out"
run MEM0_MODEL=
assert_file_contains "until it is set empty" 'MEM0_DEFAULT_LLM_MODEL=small' "$ROOT/etc/mem0.env"

describe refused_before_any_change
before=$(state)
run MEM0_MODEL='bad model'; assert_contains "a bad model name" 'Invalid MEM0_MODEL' "$out"
run ROUTER_URL=; assert_contains "no router" 'Set ROUTER_URL' "$out"
touch "$FAKE/fail-probe"; run; rm "$FAKE/fail-probe"
assert_contains "no usable chat model" 'Nothing was changed' "$out"
stage other
echo '*' > "$FAKE/listen"; run; rm "$FAKE/listen"; assert_contains "a PostgreSQL open to the network" 'nowhere else' "$out"
echo 94c3 > "$FAKE/tamper"; run; rm "$FAKE/tamper"; assert_contains "a tag that moved to another commit" 'refusing to use it' "$out"
assert_not_contains "all while the service runs" 'systemctl stop' "$(calls)"
assert_eq "and without a change" "$before" "$(state)"

describe upgrade_and_rollback
old=$(current); echo "$old" > "$FAKE/good"
stage two
for step in pip embedding migrate check health; do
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
dump=$(grep -n '^pg_dump' "$FAKE/calls" | cut -d: -f1); stop=$(grep -n 'systemctl stop' "$FAKE/calls" | head -n1 | cut -d: -f1)
assert_ok "the services stop before the dump" test "$stop" -lt "$dump"
assert_ok "the release before stays" test -d "$ROOT/opt/$old"
stage three; run
assert_fail "an older one goes" test -d "$ROOT/opt/$old"

describe rollback_that_fails
stage four
touch "$FAKE/fail-check" "$FAKE/fail-restore"
run
rm "$FAKE/fail-check" "$FAKE/fail-restore"
assert_contains "it says so" 'did not come back either' "$out"
assert_ok "and keeps the database dump" test -s "$ROOT/state/rollback/mem0.dump"
assert_ok "and the history" test -s "$ROOT/state/rollback/history.db"
run
assert_contains "the next run stops at it" 'that rollback did not complete' "$out"
rm -rf "$ROOT/state/rollback"; echo empty > "$FAKE/database"
run; assert_eq "until it is removed" 0 "$rc"

describe key_rotation
cp "$ROOT/etc/admin-api-key" "$tmp/admin"; cp "$ROOT/etc/openwebui-key" "$tmp/webui"; cp "$ROOT/etc/db-password" "$tmp/password"
PATH=$PATH "$ROOT/sbin/mem0-clients" issue hermes-201 > "$tmp/agent"
touch "$FAKE/fail-check"; run MEM0_ROTATE_KEYS=true; rm "$FAKE/fail-check"
assert_ok "a failed rotation puts the old keys back" cmp -s "$tmp/admin" "$ROOT/etc/admin-api-key"
run MEM0_ROTATE_KEYS=true
assert_eq "a rotation runs on a current install" 0 "$rc"
assert_fail "Mem0's key changes" cmp -s "$tmp/admin" "$ROOT/etc/admin-api-key"
assert_fail "and Open WebUI's" cmp -s "$tmp/webui" "$ROOT/etc/openwebui-key"
assert_ok "not the database password" cmp -s "$tmp/password" "$ROOT/etc/db-password"
assert_ok "nor an agent's key" "$ROOT/sbin/mem0-clients" has hermes-201 "$(tr -d '\n' < "$tmp/agent" | sha256sum | cut -d' ' -f1)"

describe interrupted_upgrade
stage five; before=$(state)
cat > "$bin/pg_dump" <<'SH'
#!/usr/bin/env bash
cat "$FAKE/database"; kill -TERM "$PPID"; kill -TERM "$(ps -o ppid= -p "$PPID" | tr -d ' ')" 2>/dev/null
SH
run
assert_ne "a killed upgrade fails" 0 "$rc"
assert_eq "and is rolled back" "$before" "$(state)"

summary
