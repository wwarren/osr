#!/usr/bin/env bash
# Run as root inside the dedicated RAG LXC. provision-lxc.sh pushes the
# application, units and settings to the deploy directory before calling it.
#
# A rerun with the same files and settings changes nothing. Otherwise the new
# release is built beside the running one; then the services stop, the database
# is dumped, migrations run and the release link moves. Any failure after that
# restores the link, database, configuration and units, and starts them again.
set -Eeuo pipefail
umask 077

# Test hooks: the tests point these into a temporary tree.
deploy=${RAG_DEPLOY_DIR:-/root/rag-mcp-deploy}
opt=${RAG_OPT:-/opt/osr-rag}
etc=${RAG_ETC:-/etc/osr-rag}
state=${RAG_TARGET_STATE:-/var/lib/osr-rag-target}
import_dir=${RAG_IMPORT_DIR:-/srv/osr-rag/import}
unit_dir=${RAG_UNIT_DIR:-/etc/systemd/system}
sbin_dir=${RAG_SBIN_DIR:-/usr/local/sbin}
embedding_dir=${RAG_EMBEDDING_DIR:-/var/lib/osr-rag-embedding}
llama_dir=$opt/llama
cpuinfo=${RAG_CPUINFO:-/proc/cpuinfo}
health_tries=${RAG_HEALTH_TRIES:-60}

# The local embedding model and its server: the pins of targets/honcho
# (tests/test-repo.sh keeps the two equal).
llama_ref=v1.2.0
llama_commit=7b923e60af99239b876f33c192b736623ab573cf
embedding_file=Qwen3-Embedding-0.6B-Q8_0.gguf
embedding_file_url=${RAG_EMBEDDING_FILE_URL:-https://huggingface.co/Qwen/Qwen3-Embedding-0.6B-GGUF/resolve/370f27d7550e0def9b39c1f16d3fbaa13aa67728/Qwen3-Embedding-0.6B-Q8_0.gguf}
embedding_file_sha256=${RAG_EMBEDDING_FILE_SHA256:-06507c7b42688469c4e7298b0a1e16deff06caf291cf0a5b278c308249c3e439}
local_url=http://127.0.0.1:8766/v1

services=(osr-rag-mcp osr-rag-gateway osr-rag-worker osr-rag-api)
all_units=(osr-rag-embedding "${services[@]}")
die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
note() { printf '%s\n' "$*" >&2; }

if [[ ${1:-} == --help ]]; then
  cat <<'USAGE'
Usage: bash install-target.sh

Run as root inside an existing RAG CT after targets/rag-mcp/provision-lxc.sh
staged its files. Settings, kept between runs when unset (set and empty: the
default):
  RAG_EMBEDDING_URL      another /v1 embedding endpoint (default: this CT's own)
  RAG_EMBEDDING_MODEL    its model name (default qwen3-embedding-0.6b)
  RAG_COLLECTION         the first collection (default shared)
  RAG_URL_ALLOWLIST      hosts the url connector may read
RAG_ROTATE_KEYS=true replaces the administrator, Open WebUI and internal keys.
USAGE
  exit 0
fi
[[ $(id -u) == 0 ]] || die 'Run as root in the RAG CT.'

# --- settings ---------------------------------------------------------------
# Parsed, never sourced; only these names are read back.
kept_names=(RAG_EMBEDDING_URL RAG_EMBEDDING_MODEL RAG_COLLECTION RAG_URL_ALLOWLIST)
if [[ -f $etc/settings ]]; then
  while IFS='=' read -r key value; do
    [[ " ${kept_names[*]} " == *" $key "* && -z ${!key+set} ]] || continue
    printf -v "$key" '%s' "$value"
  done < "$etc/settings"
fi
embedding_url=${RAG_EMBEDDING_URL:-}
embedding_model=${RAG_EMBEDDING_MODEL:-qwen3-embedding-0.6b}
collection=${RAG_COLLECTION:-shared}
url_allowlist=${RAG_URL_ALLOWLIST:-}
rotate_keys=${RAG_ROTATE_KEYS:-false}
[[ -z $embedding_url || $embedding_url =~ ^https?://[A-Za-z0-9][A-Za-z0-9.-]*(:[0-9]{1,5})?/v1$ ]] ||
  die 'RAG_EMBEDDING_URL must look like http://host:port/v1.'
[[ $embedding_model =~ ^[A-Za-z0-9][A-Za-z0-9._:/+-]*$ ]] || die 'Invalid RAG_EMBEDDING_MODEL.'
[[ $collection =~ ^[a-z0-9][a-z0-9._-]{0,62}$ ]] || die 'RAG_COLLECTION is 1-63 characters: a-z, 0-9, dot, _ or -.'
[[ $url_allowlist =~ ^[A-Za-z0-9.\ -]*$ ]] || die 'RAG_URL_ALLOWLIST takes host names separated by spaces.'
[[ $rotate_keys =~ ^(true|false)$ ]] || die 'RAG_ROTATE_KEYS is true or false.'
local_embedding=true
if [[ -n $embedding_url ]]; then local_embedding=false
elif [[ $embedding_model != qwen3-embedding-0.6b ]]; then
  die "This CT's own embedding model is qwen3-embedding-0.6b; set RAG_EMBEDDING_URL to use $embedding_model."
fi
for file in app.tar requirements.lock rag.env "${all_units[@]/%/.service}"; do
  [[ -s $deploy/$file ]] || die "Missing $deploy/$file."
done

exec {lock_fd}>"${RAG_LOCK:-/run/lock/osr-rag-target.lock}"
flock -n "$lock_fd" || die 'Another run of this installer is in progress.'
backup=$state/rollback
if [[ -e $backup ]]; then
  die "Rollback data of an earlier run remains in $backup: that rollback did not complete.
It holds the configuration, keys and units from before that run and, as osr_rag.dump, the database. See 'When a
rollback does not complete' in targets/rag-mcp/README.md. Remove the directory when the service is healthy, then
run this again. Nothing was changed by this run."
fi

# The embedding key: a new one from the provisioner, else the CT's.
embedding_key=''
if [[ $local_embedding == false ]]; then
  if [[ -s $deploy/embedding-key ]]; then embedding_key=$(tr -d '\r\n' < "$deploy/embedding-key")
  elif [[ -f $etc/embedding.secrets.env ]]; then embedding_key=$(sed -n 's/^RAG_EMBEDDING_API_KEY=//p' "$etc/embedding.secrets.env"); fi
  [[ $embedding_key =~ ^[A-Za-z0-9._~+/=:-]*$ ]] || die 'The embedding API key has characters no bearer key has.'
fi
rm -f -- "$deploy/embedding-key"

release_id=$(cat "$deploy/app.tar" "$deploy/requirements.lock" | sha256sum | cut -c1-16)
release=$opt/releases/$release_id
fingerprint() {
  local file
  printf 'release=%s\nembedding=%s|%s\ncollection=%s\nallow=%s\nllama=%s\nmodel=%s\n' "$release_id" "$embedding_url" \
    "$embedding_model" "$collection" "$url_allowlist" "$llama_commit" "$embedding_file_sha256"
  printf 'key=%s\n' "$(printf '%s' "$embedding_key" | sha256sum | cut -c1-16)"
  for file in "$deploy/rag.env" "$deploy/install-target.sh" "${all_units[@]/#/$deploy/}"; do
    [[ -f $file ]] || file+=.service
    [[ ! -f $file ]] || sha256sum < "$file"
  done
}
healthy() {
  local _
  for (( _ = 0; _ < health_tries; _++ )); do
    if curl -fsS --max-time 15 http://127.0.0.1:8090/readyz >/dev/null 2>&1 &&
       curl -fsS --max-time 5 http://127.0.0.1:8091/health >/dev/null 2>&1 &&
       systemctl is-active --quiet osr-rag-worker.service; then return 0; fi
    sleep 2
  done
  return 1
}
if [[ $rotate_keys == false && -f $etc/installed && $(fingerprint) == "$(cat "$etc/installed")" ]] &&
   health_tries=1 healthy; then
  echo 'The RAG service is current and healthy; nothing to do.'
  exit 0
fi

# --- packages and accounts --------------------------------------------------
packages=(ca-certificates curl git openssl python3 python3-venv postgresql postgresql-client)
[[ $local_embedding == false ]] || packages+=(build-essential cmake ninja-build)
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${packages[@]}"
systemctl enable --now postgresql
# postgres starts in /, which every account can enter.
as_postgres() { ( cd / && runuser -u postgres -- "$@" ); }
pg_major=$(as_postgres psql -Atqc 'SHOW server_version_num' | cut -c1-2)
[[ $pg_major =~ ^[0-9]{2}$ ]] || die 'PostgreSQL did not start.'
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "postgresql-${pg_major}-pgvector" ||
  die "There is no postgresql-${pg_major}-pgvector package. Use a Debian 13 template."
vector_version=$(as_postgres psql -Atqc "SELECT default_version FROM pg_available_extensions WHERE name = 'vector'")
[[ $vector_version =~ ^([0-9]+)\.([0-9]+) ]] && (( BASH_REMATCH[1] > 0 || BASH_REMATCH[2] >= 8 )) ||
  die "pgvector ${vector_version:-(none)} is too old: filtered search needs 0.8."
listen=$(as_postgres psql -Atqc 'SHOW listen_addresses')
[[ $listen =~ ^(localhost|127\.0\.0\.1|)$ ]] || die "PostgreSQL listens on $listen; it must stay on loopback."
getent group osr-rag-keys >/dev/null || groupadd --system osr-rag-keys
for account in osr-rag osr-rag-gateway osr-rag-embedding; do
  id "$account" >/dev/null 2>&1 || useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin "$account"
done
for account in osr-rag osr-rag-gateway; do usermod -a -G osr-rag-keys "$account"; done
install -d -m 0755 "$opt" "$opt/releases" "$sbin_dir"
install -d -m 0700 "$state"
install -d -m 0751 "$etc"
install -d -m 0750 -o root -g osr-rag "$etc/credentials"
install -d -m 0755 "$(dirname -- "$import_dir")"
[[ -d $import_dir ]] || install -d -m 0750 -o root -g osr-rag "$import_dir"

# --- the new release, beside the running one ---------------------------------
if [[ ! -f $release/.complete ]]; then
  rm -rf -- "$release"
  # Services read it as other accounts.
  ( umask 022
    mkdir -p "$release/app"
    tar -xf "$deploy/app.tar" -C "$release/app" --no-same-owner
    python3 -m venv "$release/venv"
    "$release/venv/bin/python" -m pip install --quiet --no-cache-dir --disable-pip-version-check --require-hashes --no-deps \
      -r "$deploy/requirements.lock"
    site=$("$release/venv/bin/python" -c 'import sysconfig; print(sysconfig.get_path("purelib"))')
    printf '%s\n' "$release/app" > "$site/osr-rag.pth"
    "$release/venv/bin/python" -m compileall -q "$release/app"
  )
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
if [[ $local_embedding == true ]]; then
  mapfile -t llama_cpu_flags < <(cpu_flags)
  llama_build="$llama_commit ${llama_cpu_flags[*]}"
  if [[ ! -x $llama_dir/bin/llama-server || $(cat "$llama_dir/build-info" 2>/dev/null) != "$llama_build" ]]; then
    note "Building llama.cpp $llama_ref (llama-server for the CPU) for the local embedding model; this takes a few minutes."
    llama_src=$(mktemp -d "${TMPDIR:-/tmp}/osr-rag-llama.XXXXXX")
    git init -q "$llama_src"
    git -C "$llama_src" remote add origin https://github.com/ggml-org/llama.cpp.git
    git -C "$llama_src" fetch -q --depth 1 origin "refs/tags/$llama_ref"
    git -C "$llama_src" checkout -q --detach FETCH_HEAD
    [[ $(git -C "$llama_src" rev-parse HEAD) == "$llama_commit" ]] ||
      die "llama.cpp $llama_ref is not commit $llama_commit; refusing to build it."
    cmake -S "$llama_src" -B "$llama_src/build" -G Ninja -DCMAKE_BUILD_TYPE=Release \
      -DBUILD_SHARED_LIBS=OFF -DLLAMA_BUILD_SERVER=ON -DLLAMA_BUILD_TESTS=OFF -DLLAMA_BUILD_EXAMPLES=OFF \
      -DLLAMA_BUILD_APP=OFF -DLLAMA_BUILD_IS_DEV=OFF -DLLAMA_OPENSSL=OFF -DLLAMA_BUILD_UI=OFF \
      -DLLAMA_USE_PREBUILT_UI=OFF -DGGML_CUDA=OFF "${llama_cpu_flags[@]}"
    cmake --build "$llama_src/build" --target llama-server --parallel "$(nproc)"
    install -d -m 0755 "$llama_dir" "$llama_dir/bin"
    install -m 0755 "$llama_src/build/bin/llama-server" "$llama_dir/bin/llama-server.new"
    mv -f -- "$llama_dir/bin/llama-server.new" "$llama_dir/bin/llama-server"
    printf '%s\n' "$llama_build" > "$llama_dir/build-info"
    rm -rf -- "$llama_src"
  fi
  install -d -m 0750 -o root -g osr-rag-embedding "$embedding_dir"
  model_ok() { printf '%s  %s\n' "$embedding_file_sha256" "$1" | sha256sum -c --quiet - >/dev/null 2>&1; }
  if ! model_ok "$embedding_dir/$embedding_file"; then
    note "Downloading $embedding_file (639 MB)."
    curl -fL --retry 3 -o "$embedding_dir/$embedding_file.part" "$embedding_file_url" || die "Could not download $embedding_file_url."
    model_ok "$embedding_dir/$embedding_file.part" ||
      { rm -f -- "$embedding_dir/$embedding_file.part"; die "$embedding_file does not match its pinned SHA-256."; }
    mv -f -- "$embedding_dir/$embedding_file.part" "$embedding_dir/$embedding_file"
  fi
  chown root:osr-rag-embedding "$embedding_dir/$embedding_file"
  chmod 0640 "$embedding_dir/$embedding_file"
  chmod 0755 "$llama_dir" "$llama_dir/bin"
fi

# Vectors of two models are never compared, so a collection cannot follow a
# change of model: refuse it while everything still runs.
if [[ $(as_postgres psql -Atqc "SELECT 1 FROM pg_database WHERE datname = 'osr_rag'") == 1 &&
      $(as_postgres psql -d osr_rag -Atqc "SELECT to_regclass('public.collections') IS NOT NULL") == t ]]; then
  other=$(as_postgres psql -d osr_rag -Atqc \
    "SELECT string_agg(DISTINCT embedding_model, ', ') FROM collections WHERE embedding_model <> '$embedding_model'")
  [[ -z $other ]] || die "Collections here are indexed with $other, not $embedding_model. Nothing was changed. See 'Changing the
embedding model' in targets/rag-mcp/README.md."
fi

# --- set aside what changes, then change it ----------------------------------
etc_files=(rag.env site.env secrets.env embedding.secrets.env embedding.env settings installed
  clients.json admin-api-key openwebui-key)
existing=false dumped=false
[[ ! -L $opt/current ]] || existing=true
previous=$(readlink "$opt/current" || true)
install -d -m 0700 "$backup"
for file in "${etc_files[@]}"; do [[ ! -f $etc/$file ]] || cp -a -- "$etc/$file" "$backup/$file"; done
for unit in "${all_units[@]}"; do [[ ! -f $unit_dir/$unit.service ]] || cp -a -- "$unit_dir/$unit.service" "$backup/"; done

database_access() {
  as_postgres psql -v ON_ERROR_STOP=1 -qc 'REVOKE ALL ON DATABASE osr_rag FROM PUBLIC' -c 'GRANT CONNECT ON DATABASE osr_rag TO "osr-rag"'
}
rollback() {
  local ok=true file unit
  local -a restart=()
  trap - EXIT
  systemctl stop "${services[@]/%/.service}" osr-rag-embedding.service >/dev/null 2>&1 || true
  if ! $existing; then
    # A first install has nothing to go back to; the next run starts over.
    systemctl disable "${all_units[@]/%/.service}" >/dev/null 2>&1 || true
    rm -f -- "$opt/current" "$etc/installed"
    rm -rf -- "$backup"
    note 'The RAG service was not installed. Fix the cause above and run the provisioner again with --reconfigure.'
    return
  fi
  note 'RAG setup failed; restoring the previous installation.'
  for file in "${etc_files[@]}"; do
    if [[ -f $backup/$file ]]; then cp -a -- "$backup/$file" "$etc/$file" || ok=false; else rm -f -- "${etc:?}/$file"; fi
  done
  for unit in "${all_units[@]}"; do
    if [[ -f $backup/$unit.service ]]; then cp -a -- "$backup/$unit.service" "$unit_dir/" || ok=false; restart+=("$unit.service")
    else systemctl disable "$unit.service" >/dev/null 2>&1 || true; rm -f -- "$unit_dir/$unit.service"; fi
  done
  ln -sfn -- "$previous" "$opt/current" || ok=false
  if $dumped; then
    { as_postgres dropdb --if-exists --force osr_rag && as_postgres createdb --encoding=UTF8 --template=template0 osr_rag &&
      as_postgres pg_restore --exit-on-error -d osr_rag < "$backup/osr_rag.dump" && database_access; } || ok=false
  fi
  systemctl daemon-reload || ok=false
  systemctl restart "${restart[@]}" || ok=false
  if $ok && healthy; then
    rm -rf -- "$backup"
    note "The previous RAG service (${previous##*/}) is running again."
  else
    note "The previous RAG service did not come back either; what was set aside is kept in $backup.
Inspect journalctl -u 'osr-rag-*'."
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
python=$release/venv/bin/python
put 0644 root:root "$etc/rag.env" < "$deploy/rag.env"
{
  printf 'RAG_EMBEDDING_URL=%s\nRAG_EMBEDDING_MODEL=%s\nRAG_URL_ALLOWLIST=%s\n' "${embedding_url:-$local_url}" "$embedding_model" "$url_allowlist"
  # Small batches on the CPU, so that a search waits seconds behind them, not a minute.
  [[ $local_embedding == false ]] || printf 'RAG_EMBEDDING_BATCH=4\n'
} | put 0644 root:root "$etc/site.env"
printf 'RAG_EMBEDDING_API_KEY=%s\n' "$embedding_key" | put 0600 root:root "$etc/embedding.secrets.env"
if [[ $rotate_keys == true ]]; then
  note 'Replacing the administrator, Open WebUI and internal keys (agent keys are not affected).'
  rm -f -- "$etc/secrets.env" "$etc/admin-api-key" "$etc/openwebui-key"
fi
[[ -s $etc/secrets.env ]] || printf 'RAG_INTERNAL_KEY=%s\n' "$(openssl rand -hex 32)" | put 0600 root:root "$etc/secrets.env"
for name in admin-api-key openwebui-key; do
  [[ -s $etc/$name ]] || openssl rand -hex 32 | put 0600 root:root "$etc/$name"
done
install -m 0755 /dev/stdin "$sbin_dir/rag-clients" <<WRAPPER
#!/bin/sh
exec $opt/current/venv/bin/python -m osr_rag.clients "\$@"
WRAPPER

# The endpoint, before the running service stops.
if [[ $local_embedding == true ]]; then
  printf 'RAG_EMBEDDING_THREADS=%s\n' "$(nproc)" | put 0644 root:root "$etc/embedding.env"
  install -m 0644 "$deploy/osr-rag-embedding.service" "$unit_dir/osr-rag-embedding.service"
  systemctl daemon-reload
  systemctl enable osr-rag-embedding.service
  systemctl restart osr-rag-embedding.service
  for (( _ = 0; _ < health_tries; _++ )); do
    curl -fsS --max-time 2 http://127.0.0.1:8766/health >/dev/null 2>&1 && break
    sleep 2
  done
fi
# (Exported in a subshell: the arguments of env would show the key to ps.)
( export RAG_EMBEDDING_URL=${embedding_url:-$local_url} RAG_EMBEDDING_MODEL=$embedding_model RAG_EMBEDDING_API_KEY=$embedding_key
  exec "$python" -m osr_rag.check embedding ) ||
  die "The embedding endpoint cannot serve this index (1024 dimensions).$([[ $local_embedding == false ]] || printf ' Inspect journalctl -u osr-rag-embedding.')"

if $existing; then
  note "Upgrading the RAG service from ${previous##*/} to $release_id; the database is dumped first."
  systemctl stop "${services[@]/%/.service}"
  as_postgres pg_dump -Fc osr_rag > "$backup/osr_rag.dump"
  dumped=true
fi
# The services log in to PostgreSQL over its socket as their own account (peer
# authentication): there is no database password. The role owns nothing.
if [[ $(as_postgres psql -Atqc "SELECT 1 FROM pg_roles WHERE rolname = 'osr-rag'") != 1 ]]; then
  as_postgres psql -v ON_ERROR_STOP=1 -qc 'CREATE ROLE "osr-rag" LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE'
fi
if [[ $(as_postgres psql -Atqc "SELECT 1 FROM pg_database WHERE datname = 'osr_rag'") != 1 ]]; then
  as_postgres createdb --encoding=UTF8 --template=template0 osr_rag
fi
database_access
as_postgres "$python" -m osr_rag.migrate --database 'host=/var/run/postgresql dbname=osr_rag' --role osr-rag
ln -sfn -- "releases/$release_id" "$opt/current"
"$sbin_dir/rag-clients" import-key admin "$etc/admin-api-key" --surface api --admin
"$sbin_dir/rag-clients" import-key openwebui "$etc/openwebui-key" --per-user --shared-collection "$collection"
for unit in "${services[@]}"; do install -m 0644 "$deploy/$unit.service" "$unit_dir/$unit.service"; done
if [[ $local_embedding == false && -f $unit_dir/osr-rag-embedding.service ]]; then
  systemctl disable --now osr-rag-embedding.service
  rm -f -- "$unit_dir/osr-rag-embedding.service"
fi
systemctl daemon-reload
systemctl enable "${services[@]/%/.service}"
systemctl restart "${services[@]/%/.service}"
healthy || die "The RAG service did not become healthy. Inspect journalctl -u 'osr-rag-*'."
printf 'Collection %s: %s\n' "$collection" "$("$python" -m osr_rag.check collection "$collection")"
"$python" -m osr_rag.check service

for name in "${kept_names[@]}"; do printf '%s=%s\n' "$name" "${!name:-}"; done | put 0600 root:root "$etc/settings"
fingerprint | put 0600 root:root "$etc/installed"
trap - EXIT
rm -rf -- "$backup"
# The running release and the one before it stay.
for old in "$opt"/releases/*; do
  [[ ${old##*/} == "$release_id" || $old == "$opt/$previous" ]] || rm -rf -- "$old"
done
printf 'The RAG service is healthy (release %s).\n' "$release_id"
