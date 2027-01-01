#!/usr/bin/env bash
# Run as root inside the dedicated Mem0 LXC. provision-lxc.sh pushes this
# target's files and the router key to the deploy directory before calling it.
#
# A rerun with the same files, settings and chat model changes nothing.
# Otherwise the new release is built beside the running one; then the services
# stop, the database is dumped and the history copied, migrations run and the
# release link moves. Any failure after that restores all of it.
set -Eeuo pipefail
umask 077

# Test hooks: the tests point these into a temporary tree.
deploy=${MEM0_DEPLOY_DIR:-/root/mem0-deploy}
opt=${MEM0_OPT:-/opt/mem0}
etc=${MEM0_ETC:-/etc/mem0-target}
state=${MEM0_TARGET_STATE:-/var/lib/mem0-target}
home=${MEM0_HOME:-/var/lib/mem0}
unit_dir=${MEM0_UNIT_DIR:-/etc/systemd/system}
sbin_dir=${MEM0_SBIN_DIR:-/usr/local/sbin}
embedding_dir=${MEM0_EMBEDDING_DIR:-/var/lib/mem0-embedding}
llama_dir=$opt/llama
cpuinfo=${MEM0_CPUINFO:-/proc/cpuinfo}
health_tries=${MEM0_HEALTH_TRIES:-60}

# The Mem0 release: its server/ directory comes from the repository at this
# commit, its library from requirements.lock (the same release).
mem0_ref=v2.2.1
mem0_commit=94c3fe9f238f3dbf29c9ce98643bd71eb13077cd
# The local embedding model and its server: the pins of targets/honcho
# (tests/test-repo.sh keeps them equal).
llama_ref=v1.2.0
llama_commit=7b923e60af99239b876f33c192b736623ab573cf
embedding_file=Qwen3-Embedding-0.6B-Q8_0.gguf
embedding_file_url=${MEM0_EMBEDDING_FILE_URL:-https://huggingface.co/Qwen/Qwen3-Embedding-0.6B-GGUF/resolve/370f27d7550e0def9b39c1f16d3fbaa13aa67728/Qwen3-Embedding-0.6B-Q8_0.gguf}
embedding_file_sha256=${MEM0_EMBEDDING_FILE_SHA256:-06507c7b42688469c4e7298b0a1e16deff06caf291cf0a5b278c308249c3e439}

units=(mem0-embedding mem0-proxy mem0-api mem0-gateway)
programs=(mem0-server.py mem0-check.py mem0-proxy.py direct_dispatch.py mem0-gateway.py mem0-clients)
die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
note() { printf '%s\n' "$*" >&2; }

if [[ ${1:-} == --help ]]; then
  cat <<'USAGE'
Usage: bash install-target.sh

Run as root inside an existing Mem0 CT after targets/mem0/provision-lxc.sh
staged its files. Settings:
  ROUTER_URL             the router's base URL, http://address:port (required)
  MEM0_MODEL             the chat model that picks facts out of messages: a tier
                         (small, the default) or a model name. Kept between runs
                         when unset; set and empty returns to the default
  MEM0_SKIP_CHAT_PROBE   true: do not test the model's JSON output
MEM0_ROTATE_KEYS=true replaces Mem0's internal keys and Open WebUI's key.
USAGE
  exit 0
fi
[[ $(id -u) == 0 ]] || die 'Run as root in the Mem0 CT.'

# --- settings ---------------------------------------------------------------
if [[ -f $etc/settings && -z ${MEM0_MODEL+set} ]]; then
  MEM0_MODEL=$(sed -n 's/^MEM0_MODEL=//p' "$etc/settings" | head -n1)
fi
# "fast" is what the small tier was called before.
[[ ${MEM0_MODEL:-} != fast ]] || MEM0_MODEL=small
model=${MEM0_MODEL:-small}
router_url=${ROUTER_URL:-}
skip_probe=${MEM0_SKIP_CHAT_PROBE:-false}
rotate_keys=${MEM0_ROTATE_KEYS:-false}
kindi_timeout=${KINDI_READ_TIMEOUT_SECONDS:-3600}
[[ $router_url =~ ^https?://[A-Za-z0-9][A-Za-z0-9._-]*:[0-9]{1,5}$ ]] || die 'Set ROUTER_URL to the OSR base URL, http://address:port.'
[[ $model =~ ^[A-Za-z0-9][A-Za-z0-9._:/+-]*$ ]] || die 'Invalid MEM0_MODEL.'
[[ $skip_probe =~ ^(true|false)$ && $rotate_keys =~ ^(true|false)$ ]] || die 'MEM0_SKIP_CHAT_PROBE and MEM0_ROTATE_KEYS are true or false.'
[[ $kindi_timeout =~ ^[1-9][0-9]{0,5}$ ]] || die 'Invalid KINDI_READ_TIMEOUT_SECONDS.'
for file in requirements.lock router-api-key "${programs[@]}" "${units[@]/%/.service}"; do
  [[ -s $deploy/$file ]] || die "Missing $deploy/$file."
done
[[ -f $deploy/backend-keys ]] || : > "$deploy/backend-keys"

exec {lock_fd}>"${MEM0_LOCK:-/run/lock/mem0-target.lock}"
flock -n "$lock_fd" || die 'Another run of this installer is in progress.'
backup=$state/rollback
if [[ -e $backup ]]; then
  die "Rollback data of an earlier run remains in $backup: that rollback did not complete.
It holds the configuration, keys and units from before that run, the database as mem0.dump and history.db. See 'When a
rollback does not complete' in targets/mem0/README.md. Remove the directory when the service is healthy, then run
this again. Nothing was changed by this run."
fi

# --- the chat model -----------------------------------------------------------
# Chosen and tested before anything changes. A tier picks again on every run.
if ! command -v python3 >/dev/null; then
  apt-get update
  DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends python3 ca-certificates
fi
printf 'ROUTER_URL=%s\nMEM0_MODEL=%s\nMEM0_SKIP_CHAT_PROBE=%s\n' "$router_url" "$model" "$skip_probe" > "$deploy/proxy.settings"
resolved=$(python3 "$deploy/mem0-proxy.py" --probe "$deploy") || die 'No chat model could be used for Mem0 (above). Nothing was changed.'
[[ $resolved =~ ^[A-Za-z0-9][A-Za-z0-9._:/+-]*$ ]] || die 'The Mem0 proxy chose an invalid model name.'
printf 'RESOLVED_MODEL=%s\n' "$resolved" >> "$deploy/proxy.settings"
note "Mem0 uses the chat model $resolved ($model)."

release_id=$( { printf '%s\n' "$mem0_commit"; cd -- "$deploy" && cat requirements.lock "${programs[@]}"; } | sha256sum | cut -c1-16)
release=$opt/releases/$release_id
fingerprint() {
  local file
  printf 'release=%s\nllama=%s\nmodel=%s\ntimeout=%s\n' "$release_id" "$llama_commit" "$embedding_file_sha256" "$kindi_timeout"
  for file in proxy.settings router-api-key backend-keys install-target.sh "${units[@]/%/.service}"; do sha256sum < "$deploy/$file"; done
}
healthy() {
  local _
  for (( _ = 0; _ < health_tries; _++ )); do
    if curl -fsS --max-time 5 http://127.0.0.1:8766/health >/dev/null 2>&1 &&
       curl -fsS --max-time 5 http://127.0.0.1:8765/healthz >/dev/null 2>&1 &&
       curl -fsS --max-time 15 http://127.0.0.1:8888/health >/dev/null 2>&1; then return 0; fi
    sleep 2
  done
  return 1
}
forget_staged_keys() { rm -f -- "${deploy:?}/router-api-key" "${deploy:?}/backend-keys"; }
if [[ $rotate_keys == false && -f $etc/installed && $(fingerprint) == "$(cat "$etc/installed")" ]] &&
   health_tries=1 healthy; then
  forget_staged_keys
  echo 'Mem0 is current and healthy; nothing to do.'
  exit 0
fi

# --- packages and accounts --------------------------------------------------
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
  ca-certificates curl git openssl python3 python3-venv postgresql postgresql-client build-essential cmake ninja-build
systemctl enable --now postgresql
# postgres starts in /, which every account can enter.
as_postgres() { ( cd / && runuser -u postgres -- "$@" ); }
pg_major=$(as_postgres psql -Atqc 'SHOW server_version_num' | cut -c1-2)
[[ $pg_major =~ ^[0-9]{2}$ ]] || die 'PostgreSQL did not start.'
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "postgresql-${pg_major}-pgvector" ||
  die "There is no postgresql-${pg_major}-pgvector package. Use a Debian 13 template."
listen=$(as_postgres psql -Atqc 'SHOW listen_addresses')
[[ $listen =~ ^(localhost|127\.0\.0\.1)$ ]] || die "PostgreSQL listens on ${listen:-its socket only}; Mem0 needs it on loopback and nowhere else."
for account in mem0 mem0-proxy mem0-gateway mem0-embedding; do
  id "$account" >/dev/null 2>&1 || useradd --system --user-group --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin "$account"
done
install -d -m 0755 "$opt" "$opt/releases" "$sbin_dir"
install -d -m 0700 "$state"
install -d -m 0711 "$etc"
install -d -m 0700 -o mem0 -g mem0 "$home"

# --- the new release, beside the running one ---------------------------------
# checkout DIR URL REF COMMIT: DIR holds COMMIT, which the tag REF must be.
checkout() {
  git init -q "$1"
  git -C "$1" remote add origin "$2"
  git -C "$1" fetch -q --depth 1 origin "refs/tags/$3"
  git -C "$1" checkout -q --detach FETCH_HEAD
  [[ $(git -C "$1" rev-parse HEAD) == "$4" ]] || die "$2 $3 is not commit $4; refusing to use it."
}
if [[ ! -f $release/.complete ]]; then
  rm -rf -- "${opt:?}/releases/${release_id:?}"
  src=$(mktemp -d "${TMPDIR:-/tmp}/mem0-src.XXXXXX")
  checkout "$src" https://github.com/mem0ai/mem0.git "$mem0_ref" "$mem0_commit"
  # Services read it as other accounts.
  ( umask 022
    mkdir -p "$release/osr" "$release/server"
    ( cd -- "$src/server" && cp -R -- ./*.py alembic alembic.ini routers "$release/server/" )
    for file in "${programs[@]}"; do install -m 0755 "$deploy/$file" "$release/osr/$file"; done
    python3 -m venv "$release/venv"
    "$release/venv/bin/python" -m pip install --quiet --no-cache-dir --disable-pip-version-check --require-hashes --no-deps \
      -r "$deploy/requirements.lock"
    "$release/venv/bin/python" -m compileall -q "$release/server" "$release/osr"
  )
  rm -rf -- "${src:?}"
  chmod -R go+rX,go-w -- "$release"
  : > "$release/.complete"
fi

# --- the local embedding model: llama.cpp on the CPU -------------------------
# A fixed list of instruction sets instead of a native build. FMA, AVX2 and BMI2
# are never used, so the CT also runs after a move to an older node; AVX and
# F16C are used where this CPU has them.
cpu_flags() {
  local line flag
  # sed stops at the first core itself: piped into head, it would report a
  # broken pipe on a CPU with many cores.
  line=$(sed -n '/^flags[[:space:]]*:/{s/^flags[[:space:]]*:[[:space:]]*//p;q;}' "$cpuinfo")
  printf '%s\n' -DGGML_NATIVE=OFF
  for flag in avx f16c; do
    if [[ " $line " == *" $flag "* ]]; then printf -- '-DGGML_%s=ON\n' "${flag^^}"
    else printf -- '-DGGML_%s=OFF\n' "${flag^^}"; fi
  done
  printf '%s\n' -DGGML_FMA=OFF -DGGML_AVX2=OFF -DGGML_BMI2=OFF
}
mapfile -t llama_cpu_flags < <(cpu_flags)
llama_build="$llama_commit ${llama_cpu_flags[*]}"
if [[ ! -x $llama_dir/bin/llama-server || $(cat "$llama_dir/build-info" 2>/dev/null) != "$llama_build" ]]; then
  note "Building llama.cpp $llama_ref (llama-server for the CPU) for the local embedding model; this takes a few minutes."
  src=$(mktemp -d "${TMPDIR:-/tmp}/mem0-llama.XXXXXX")
  checkout "$src" https://github.com/ggml-org/llama.cpp.git "$llama_ref" "$llama_commit"
  cmake -S "$src" -B "$src/build" -G Ninja -DCMAKE_BUILD_TYPE=Release \
    -DBUILD_SHARED_LIBS=OFF -DLLAMA_BUILD_SERVER=ON -DLLAMA_BUILD_TESTS=OFF -DLLAMA_BUILD_EXAMPLES=OFF \
    -DLLAMA_BUILD_APP=OFF -DLLAMA_BUILD_IS_DEV=OFF -DLLAMA_OPENSSL=OFF -DLLAMA_BUILD_UI=OFF \
    -DLLAMA_USE_PREBUILT_UI=OFF -DGGML_CUDA=OFF "${llama_cpu_flags[@]}"
  cmake --build "$src/build" --target llama-server --parallel "$(nproc)"
  install -d -m 0755 "$llama_dir" "$llama_dir/bin"
  install -m 0755 "$src/build/bin/llama-server" "$llama_dir/bin/llama-server.new"
  mv -f -- "$llama_dir/bin/llama-server.new" "$llama_dir/bin/llama-server"
  printf '%s\n' "$llama_build" > "$llama_dir/build-info"
  rm -rf -- "${src:?}"
fi
install -d -m 0750 -o root -g mem0-embedding "$embedding_dir"
model_ok() { printf '%s  %s\n' "$embedding_file_sha256" "$1" | sha256sum -c --quiet - >/dev/null 2>&1; }
if ! model_ok "$embedding_dir/$embedding_file"; then
  note "Downloading $embedding_file (639 MB)."
  curl -fL --retry 3 -o "$embedding_dir/$embedding_file.part" "$embedding_file_url" || die "Could not download $embedding_file_url."
  model_ok "$embedding_dir/$embedding_file.part" ||
    { rm -f -- "${embedding_dir:?}/${embedding_file:?}.part"; die "$embedding_file does not match its pinned SHA-256."; }
  mv -f -- "$embedding_dir/$embedding_file.part" "$embedding_dir/$embedding_file"
fi
chown root:mem0-embedding "$embedding_dir/$embedding_file"
chmod 0640 "$embedding_dir/$embedding_file"

# --- set aside what changes, then change it ----------------------------------
etc_files=(mem0.env gateway.env embedding.env proxy.settings router-api-key backend-keys settings installed
  clients.json db-password jwt-secret admin-api-key openwebui-key)
existing=false dumped=false
[[ ! -L $opt/current ]] || existing=true
previous=$(readlink "$opt/current" || true)
install -d -m 0700 "$backup"
for file in "${etc_files[@]}"; do [[ ! -f $etc/$file ]] || cp -a -- "$etc/$file" "$backup/$file"; done
for unit in "${units[@]}"; do [[ ! -f $unit_dir/$unit.service ]] || cp -a -- "$unit_dir/$unit.service" "$backup/"; done

create_database() {
  as_postgres createdb -O mem0 --encoding=UTF8 --template=template0 mem0 &&
    as_postgres psql -v ON_ERROR_STOP=1 -qc 'REVOKE ALL ON DATABASE mem0 FROM PUBLIC'
}
rollback() {
  local ok=true file unit
  trap - EXIT
  systemctl stop "${units[@]/%/.service}" >/dev/null 2>&1 || true
  if ! $existing; then
    # A first install has nothing to go back to; the next run starts over.
    systemctl disable "${units[@]/%/.service}" >/dev/null 2>&1 || true
    rm -f -- "${opt:?}/current" "${etc:?}/installed"
    rm -rf -- "${state:?}/rollback"
    note 'Mem0 was not installed. Fix the cause above and run the provisioner again with --reconfigure.'
    return
  fi
  note 'Mem0 setup failed; restoring the previous installation.'
  for file in "${etc_files[@]}"; do
    if [[ -f $backup/$file ]]; then cp -a -- "$backup/$file" "$etc/$file" || ok=false; else rm -f -- "${etc:?}/${file:?}"; fi
  done
  for unit in "${units[@]}"; do
    if [[ -f $backup/$unit.service ]]; then cp -a -- "$backup/$unit.service" "$unit_dir/" || ok=false; fi
  done
  ln -sfn -- "$previous" "$opt/current" || ok=false
  if $dumped; then
    { as_postgres dropdb --if-exists --force mem0 && create_database &&
      as_postgres pg_restore --exit-on-error -d mem0 < "$backup/mem0.dump"; } || ok=false
    for file in history.db history.db-wal history.db-shm history.db-journal; do
      if [[ -f $backup/$file ]]; then cp -a -- "$backup/$file" "$home/$file" || ok=false; else rm -f -- "${home:?}/${file:?}"; fi
    done
  fi
  systemctl daemon-reload || ok=false
  systemctl restart "${units[@]/%/.service}" || ok=false
  if $ok && healthy; then
    rm -rf -- "${state:?}/rollback"
    note "The previous Mem0 (${previous##*/}) is running again."
  else
    note "The previous Mem0 did not come back either; what was set aside is kept in $backup.
Inspect journalctl -u 'mem0-*'."
  fi
}
on_exit() {
  local rc=$?
  trap '' INT TERM HUP  # the rollback below must finish
  if (( rc != 0 )); then rollback; fi
  exit "$rc"
}
trap on_exit EXIT
# A signal must reach the EXIT trap as a failure: after one, bash runs it with
# $? = 0. After a hangup the output goes to a file, so that writes to the
# closed terminal cannot fail the rollback.
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exec >>"${OSR_INTERRUPT_LOG:-/var/log/osr-install-interrupted.log}" 2>&1 || exec >/dev/null 2>&1; exit 129' HUP

put() { # put MODE OWNER:GROUP FILE: stdin becomes FILE in one step
  local tmp=$3.new
  cat > "$tmp"
  chown "$2" "$tmp"
  chmod "$1" "$tmp"
  mv -f -- "$tmp" "$3"
}
if [[ $rotate_keys == true ]]; then
  note "Replacing Mem0's internal keys and Open WebUI's key (agent keys are not affected)."
  rm -f -- "${etc:?}/jwt-secret" "${etc:?}/admin-api-key" "${etc:?}/openwebui-key"
fi
# Hexadecimal: Mem0 puts the password into a database URL as it is.
for name in db-password jwt-secret admin-api-key openwebui-key; do
  [[ -s $etc/$name ]] || openssl rand -hex 32 | put 0600 root:root "$etc/$name"
done

# The embedding server, tested before the running service stops.
printf 'MEM0_EMBEDDING_THREADS=%s\n' "$(nproc)" | put 0644 root:root "$etc/embedding.env"
install -m 0644 "$deploy/mem0-embedding.service" "$unit_dir/mem0-embedding.service"
systemctl daemon-reload
systemctl enable mem0-embedding.service
systemctl restart mem0-embedding.service
for (( _ = 0; _ < health_tries; _++ )); do
  curl -fsS --max-time 2 http://127.0.0.1:8766/health >/dev/null 2>&1 && break
  sleep 2
done
size=$(curl -fsS --max-time 120 -H 'Content-Type: application/json' \
  -d '{"model": "qwen3-embedding-0.6b", "input": ["Mem0 setup check"], "encoding_format": "float"}' \
  http://127.0.0.1:8766/v1/embeddings | python3 -c 'import json, sys; print(len(json.load(sys.stdin)["data"][0]["embedding"]))') || size=no
[[ $size == 1024 ]] || die "The local embedding model returned $size values instead of 1024. Inspect journalctl -u mem0-embedding."

if $existing; then
  note "Changing Mem0 from ${previous##*/} to $release_id; the database is dumped first."
  systemctl stop mem0-gateway.service mem0-api.service mem0-proxy.service
  as_postgres pg_dump -Fc mem0 > "$backup/mem0.dump"
  for file in "$home"/history.db*; do [[ ! -f $file ]] || cp -a -- "$file" "$backup/"; done
  dumped=true
fi

# The role owns its database and nothing else. The password goes in on stdin,
# not on a command line.
if [[ $(as_postgres psql -Atqc "SELECT 1 FROM pg_roles WHERE rolname = 'mem0'") != 1 ]]; then
  as_postgres psql -v ON_ERROR_STOP=1 -qc 'CREATE ROLE mem0 LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE'
fi
printf "ALTER ROLE mem0 PASSWORD '%s';\n" "$(<"$etc/db-password")" | as_postgres psql -v ON_ERROR_STOP=1 -q
if [[ $(as_postgres psql -Atqc "SELECT 1 FROM pg_database WHERE datname = 'mem0'") != 1 ]]; then create_database; fi
as_postgres psql -d mem0 -v ON_ERROR_STOP=1 -qc 'CREATE EXTENSION IF NOT EXISTS vector'

# The chat client outlasts the proxy, which ends a silent request at the
# router's read timeout (an hour for Kindi); the gateway outlasts both.
{
  printf 'POSTGRES_HOST=127.0.0.1\nPOSTGRES_PORT=5432\nPOSTGRES_DB=mem0\nAPP_DB_NAME=mem0\nPOSTGRES_USER=mem0\n'
  printf 'POSTGRES_PASSWORD=%s\nPOSTGRES_COLLECTION_NAME=memories\n' "$(<"$etc/db-password")"
  printf 'JWT_SECRET=%s\nADMIN_API_KEY=%s\n' "$(<"$etc/jwt-secret")" "$(<"$etc/admin-api-key")"
  printf 'OPENAI_API_KEY=local\nMEM0_DEFAULT_LLM_MODEL=%s\nMEM0_DEFAULT_EMBEDDER_MODEL=qwen3-embedding-0.6b\n' "$model"
  printf 'MEM0_CHAT_TIMEOUT=%s\n' "$((kindi_timeout * 2))"
  # Usage reports to Mem0's PostHog account are on by default upstream.
  printf 'MEM0_TELEMETRY=false\nMEM0_TELEMETRY_STATE_PATH=%s/telemetry.json\n' "$home"
  printf 'HOME=%s\nMEM0_DIR=%s\nHISTORY_DB_PATH=%s/history.db\n' "$home" "$home" "$home"
} | put 0600 root:root "$etc/mem0.env"
printf 'MEM0_ADMIN_API_KEY=%s\nMEM0_GATEWAY_UPSTREAM_TIMEOUT=%s\n' "$(<"$etc/admin-api-key")" "$((kindi_timeout * 2 + 120))" |
  put 0600 root:root "$etc/gateway.env"
for file in proxy.settings router-api-key backend-keys; do put 0640 root:mem0-proxy "$etc/$file" < "$deploy/$file"; done
# Migrations run as the service's account, with its settings.
( set -a
  # shellcheck source=/dev/null
  source "$etc/mem0.env"
  cd -- "$release/server"
  exec runuser -u mem0 -- "$release/venv/bin/alembic" upgrade head )
ln -sfn -- "releases/$release_id" "$opt/current"
install -m 0755 /dev/stdin "$sbin_dir/mem0-clients" <<WRAPPER
#!/bin/sh
exec /usr/bin/python3 -I $opt/current/osr/mem0-clients "\$@"
WRAPPER
MEM0_ETC=$etc "$sbin_dir/mem0-clients" import-key openwebui "$etc/openwebui-key" --per-user
for unit in "${units[@]}"; do install -m 0644 "$deploy/$unit.service" "$unit_dir/$unit.service"; done
systemctl daemon-reload
systemctl enable "${units[@]/%/.service}"
systemctl restart mem0-proxy.service mem0-api.service mem0-gateway.service
healthy || die "Mem0 did not become healthy. Inspect journalctl -u 'mem0-*'."
MEM0_ADMIN_API_KEY=$(<"$etc/admin-api-key") "$release/venv/bin/python" "$release/osr/mem0-check.py"
# Mem0 compares one user's memories one by one (mem0-server.py); this finds them.
as_postgres psql -d mem0 -v ON_ERROR_STOP=1 -qc "CREATE INDEX IF NOT EXISTS osr_memories_user ON memories ((payload->>'user_id'))"

printf 'MEM0_MODEL=%s\n' "${MEM0_MODEL:-}" | put 0600 root:root "$etc/settings"
fingerprint | put 0600 root:root "$etc/installed"
trap - EXIT
rm -rf -- "${state:?}/rollback"
forget_staged_keys
# The running release and the one before it stay.
for old in "$opt"/releases/*; do
  [[ ${old##*/} == "$release_id" || $old == "$opt/$previous" ]] || rm -rf -- "${opt:?}/releases/${old##*/}"
done
printf 'Mem0 is healthy (%s, release %s).\n' "$mem0_ref" "$release_id"
