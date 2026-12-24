#!/usr/bin/env bash
# install-target.sh end to end against a temporary tree with stubbed apt,
# systemd, PostgreSQL programs and Python venv: install, unchanged rerun,
# upgrade, rollbacks that succeed or fail too, key rotation, the local embedding
# model. The application itself is tested by tests/rag. No root needed.
set -Eeuo pipefail
exec </dev/null
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$here/../../tests/lib/assert.sh"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/rag-install-test.XXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
export FAKE=$tmp/fake ROOT=$tmp/root
bin=$tmp/bin deploy=$tmp/deploy
mkdir -p "$bin" "$FAKE" "$ROOT" "$deploy"
export RAG_DEPLOY_DIR=$deploy RAG_OPT=$ROOT/opt RAG_ETC=$ROOT/etc RAG_TARGET_STATE=$ROOT/state RAG_IMPORT_DIR=$ROOT/srv/import \
  RAG_UNIT_DIR=$ROOT/units RAG_SBIN_DIR=$ROOT/sbin RAG_EMBEDDING_DIR=$ROOT/model RAG_CPUINFO=$tmp/cpuinfo RAG_HEALTH_TRIES=1 \
  RAG_LOCK=$tmp/lock OSR_INTERRUPT_LOG=$tmp/interrupted
mkdir -p "$ROOT/units"
printf 'flags\t\t: fpu avx f16c\n' > "$tmp/cpuinfo"

# Each stub logs its call; fail-NAME files in $FAKE make one step fail.
stub() { { printf '#!/usr/bin/env bash\nprintf "%%s\\n" "%s $*" >> "$FAKE/calls"\n' "$1"; cat; } > "$bin/$1"; chmod +x "$bin/$1"; }
for name in apt-get groupadd useradd usermod chown sleep; do stub "$name" <<< ''; done
stub env <<< 'exec /usr/bin/env "$@"'
stub id <<< '[[ $1 != -u ]] || echo 0'
stub getent <<< 'exit 0'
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
  *pg_available_extensions*) cat "$FAKE/pgvector" 2>/dev/null || echo 0.8.0 ;;
  *listen_addresses*) cat "$FAKE/listen" 2>/dev/null || echo localhost ;;
  *pg_roles*|*'FROM pg_database'*) [[ ! -e $FAKE/database ]] || echo 1 ;;
  *to_regclass*) echo t ;;
  *'FROM collections'*) cat "$FAKE/other-model" 2>/dev/null || true ;;
esac
SH
stub createdb <<< 'echo empty > "$FAKE/database"'
stub dropdb <<< 'rm -f "$FAKE/database"'
stub pg_dump <<< 'cat "$FAKE/database"'
stub pg_restore <<< '[[ ! -e $FAKE/fail-restore ]] && cat > "$FAKE/database"'
stub curl <<'SH'
case "$*" in
  *127.0.0.1:8766*) exit 0 ;;
  *127.0.0.1*) [[ ! -e $FAKE/all-down ]] && ! grep -qxF "$(readlink "$ROOT/opt/current")" "$FAKE/bad" 2>/dev/null ;;
  *) while (( $# )); do [[ $1 != -o ]] || out=$2; shift; done; cat "$FAKE/model" > "$out" ;;
esac
SH
stub git <<< '[[ $* != *rev-parse* ]] || cat "$FAKE/llama-commit"'
stub cmake <<'SH'
[[ $1 == --build ]] || exit 0
mkdir -p "$2/bin"; printf '#!/bin/sh\n' > "$2/bin/llama-server"
SH
stub python3 <<'SH'
[[ $1 == -m && $2 == venv ]] || exec /usr/bin/python3 "$@"
mkdir -p "$3/bin" "$3/site"
cat > "$3/bin/python" <<'PY'
#!/usr/bin/env bash
printf 'venv %s [%s]\n' "$*" "${RAG_EMBEDDING_URL:-}" >> "$FAKE/calls"
case "$*" in
  -c*) echo "$(dirname "$(dirname "$0")")/site" ;;
  *pip*) [[ ! -e $FAKE/fail-pip ]] ;;
  *osr_rag.migrate*) [[ ! -e $FAKE/fail-migrate ]] && echo migrated >> "$FAKE/database" ;;
  *'osr_rag.check collection'*) echo created ;;
  *'osr_rag.check service'*) [[ ! -e $FAKE/fail-service ]] ;;
  *'osr_rag.check embedding'*) [[ ! -e $FAKE/fail-embedding ]] ;;
esac
PY
chmod +x "$3/bin/python"
SH
stage() { # stage VERSION: what the provisioner pushes
  mkdir -p "$tmp/src/osr_rag"; printf '%s\n' "$1" > "$tmp/src/osr_rag/version"
  tar -C "$tmp/src" --mtime=@0 -cf "$deploy/app.tar" osr_rag
  cp "$here/../../services/rag/requirements.lock" "$here/../../env/rag.env" "$here/install-target.sh" "$here"/osr-rag-*.service "$deploy/"
}
run() { # run [NAME=VALUE...]: sets $out and $rc
  : > "$FAKE/calls"
  rc=0; out=$(/usr/bin/env "PATH=$bin:$PATH" "$@" bash "$deploy/install-target.sh" 2>&1) || rc=$?
}
calls() { cat "$FAKE/calls"; }
current() { readlink "$ROOT/opt/current" 2>/dev/null || true; }
state() { (cd "$ROOT" && find etc units sbin -type f ! -name '*.lock' -exec sha256sum {} + | sort -k2; current; cat "$FAKE/database"); }
endpoint=RAG_EMBEDDING_URL=http://192.0.2.90:8080/v1

describe first_install
stage one
touch "$FAKE/fail-service"
run "$endpoint"
assert_ne "a failed first install fails" 0 "$rc"
assert_contains "packages come from the hash lock" '--require-hashes --no-deps' "$(calls)"
assert_contains "the database role cannot create anything" 'NOSUPERUSER NOCREATEDB NOCREATEROLE' "$(calls)"
assert_contains "and says how to go on" '--reconfigure' "$out"
assert_eq "leaving no release in use" '' "$(current)"
rm "$FAKE/fail-service"
printf 'embed-secret-1\n' > "$deploy/embedding-key"
run "$endpoint"
assert_eq "the next run installs" 0 "$rc"
assert_eq "the embedding key is kept for the services" 'RAG_EMBEDDING_API_KEY=embed-secret-1' "$(cat "$ROOT/etc/embedding.secrets.env")"
assert_fail "and its pushed copy removed" test -e "$deploy/embedding-key"
assert_not_contains "no key is on a command line" embed-secret "$(calls)"
assert_not_contains "nor in the output" embed-secret "$out"
for file in secrets.env embedding.secrets.env admin-api-key openwebui-key; do
  assert_eq "$file is root's alone" 600 "$(stat -c %a "$ROOT/etc/$file")"
done
assert_contains "migrations run as the owner, not the service" 'runuser -u postgres -- '"$ROOT"'/opt/releases' "$(calls)"
order=$(grep -oE '^venv -m osr_rag\.(migrate|check service)|^systemctl restart osr-rag-mcp' "$FAKE/calls" | awk '{print $NF}' | paste -sd'|')
assert_eq "migrate, start, then check through the ports" 'osr_rag.migrate|osr-rag-mcp|service' "$order"
assert_fail "another endpoint needs no local model" test -e "$ROOT/units/osr-rag-embedding.service"
assert_fail "nothing is left set aside" test -e "$ROOT/state/rollback"

describe unchanged_rerun
before=$(state)
run
assert_eq "a rerun succeeds" 0 "$rc"
assert_contains "with nothing to do" 'nothing to do' "$out"
assert_not_contains "without stopping anything" 'systemctl stop' "$(calls)"
assert_eq "or changing it" "$before" "$(state)"
touch "$FAKE/all-down"; run; assert_not_contains "a service that is down is set up again" 'nothing to do' "$out"; rm "$FAKE/all-down"; rm -rf "$ROOT/state/rollback"
run RAG_HEALTH_TRIES=1; assert_eq "and recovers" 0 "$rc"

describe upgrade_and_rollback
before=$(state) old=$(current)
stage two
for step in pip embedding migrate service; do
  touch "$FAKE/fail-$step"
  run
  rm "$FAKE/fail-$step"
  assert_ne "a failed $step fails the upgrade" 0 "$rc"
  assert_eq "and changes nothing ($step)" "$before" "$(state)"
  assert_fail "with nothing left set aside ($step)" test -e "$ROOT/state/rollback"
done
assert_contains "the previous release is back" 'is running again' "$out"
run RAG_COLLECTION='Bad Name'; assert_contains "a bad setting is refused first" 'RAG_COLLECTION is' "$out"
echo bge-m3 > "$FAKE/other-model"; run; rm "$FAKE/other-model"
assert_contains "a change of model is refused" 'indexed with bge-m3' "$out"
assert_not_contains "while the service runs" 'systemctl stop' "$(calls)"
echo 0.7.4 > "$FAKE/pgvector"; run; rm "$FAKE/pgvector"; assert_contains "an old pgvector is refused" 'needs 0.8' "$out"
echo '*' > "$FAKE/listen"; run; rm "$FAKE/listen"; assert_contains "so is a PostgreSQL open to the network" 'must stay on loopback' "$out"
assert_eq "all without a change" "$before" "$(state)"
run
assert_eq "the upgrade succeeds" 0 "$rc"
assert_ne "with another release" "$old" "$(current)"
dump=$(grep -n '^pg_dump' "$FAKE/calls" | cut -d: -f1); stop=$(grep -n 'systemctl stop' "$FAKE/calls" | head -n1 | cut -d: -f1)
assert_ok "the services stop before the dump" test "$stop" -lt "$dump"
assert_eq "the endpoint is kept" "RAG_EMBEDDING_URL=http://192.0.2.90:8080/v1" "$(grep EMBEDDING_URL "$ROOT/etc/site.env")"
assert_ok "the release before stays" test -d "$ROOT/opt/$old"
stage three; run
assert_fail "an older one goes" test -d "$ROOT/opt/$old"

describe rollback_that_fails
stage four
touch "$FAKE/fail-service" "$FAKE/fail-restore"
run
rm "$FAKE/fail-service" "$FAKE/fail-restore"
assert_contains "it says so" 'did not come back either' "$out"
assert_ok "and keeps the database dump" test -s "$ROOT/state/rollback/osr_rag.dump"
run
assert_contains "the next run stops at it" 'that rollback did not complete' "$out"
rm -rf "$ROOT/state/rollback"; echo empty > "$FAKE/database"
run; assert_eq "until it is removed" 0 "$rc"

describe key_rotation
cp "$ROOT/etc/admin-api-key" "$tmp/admin"; cp "$ROOT/etc/secrets.env" "$tmp/internal"
touch "$FAKE/fail-service"; run RAG_ROTATE_KEYS=true; rm "$FAKE/fail-service"
assert_ok "a failed rotation puts the old keys back" cmp -s "$tmp/admin" "$ROOT/etc/admin-api-key"
run RAG_ROTATE_KEYS=true
assert_eq "a rotation runs on a current install" 0 "$rc"
assert_fail "the administrator key changes" cmp -s "$tmp/admin" "$ROOT/etc/admin-api-key"
assert_fail "and the internal one" cmp -s "$tmp/internal" "$ROOT/etc/secrets.env"

describe local_embedding
sed -n 's/^llama_commit=//p' "$here/install-target.sh" > "$FAKE/llama-commit"
echo weights > "$FAKE/model"
sha=$(sha256sum < "$FAKE/model" | cut -d' ' -f1)
before=$(state)
run RAG_EMBEDDING_URL= RAG_EMBEDDING_FILE_SHA256="${sha//[0-9]/0}"
assert_contains "another file than the pinned one is refused" 'does not match its pinned SHA-256' "$out"
echo 0123 > "$FAKE/other"; cp "$FAKE/llama-commit" "$tmp/commit"; rm -rf "$ROOT/opt/llama"; cp "$FAKE/other" "$FAKE/llama-commit"
run RAG_EMBEDDING_URL= RAG_EMBEDDING_FILE_SHA256="$sha"
assert_contains "and another commit than the tested one" 'refusing to build it' "$out"
assert_eq "the running service is untouched" "$before" "$(state)"
cp "$tmp/commit" "$FAKE/llama-commit"
run RAG_EMBEDDING_URL= RAG_EMBEDDING_FILE_SHA256="$sha"
assert_eq "an empty setting returns to the CT's own model" 0 "$rc"
assert_contains "built for this CPU" '-DGGML_AVX=ON -DGGML_F16C=ON -DGGML_FMA=OFF -DGGML_AVX2=OFF' "$(calls)"
assert_ok "with its unit" test -f "$ROOT/units/osr-rag-embedding.service"
assert_contains "in small batches" RAG_EMBEDDING_BATCH=4 "$(cat "$ROOT/etc/site.env")"
run "$endpoint" RAG_EMBEDDING_FILE_SHA256="$sha"
assert_fail "and the unit goes with another endpoint" test -f "$ROOT/units/osr-rag-embedding.service"

describe interrupted_upgrade
stage five; before=$(state)
cat > "$bin/pg_dump" <<'SH'
#!/usr/bin/env bash
cat "$FAKE/database"; kill -TERM "$PPID"; kill -TERM "$(ps -o ppid= -p "$PPID" | tr -d ' ')" 2>/dev/null
SH
run RAG_EMBEDDING_FILE_SHA256="$sha"
assert_ne "a killed upgrade fails" 0 "$rc"
assert_eq "and is rolled back" "$before" "$(state)"

summary
