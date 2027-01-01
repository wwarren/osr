#!/usr/bin/env bash
# Run as root inside the dedicated Honcho LXC. The provisioner pushes the
# router key in a root-only file before calling this script.
#
# A rerun on an installed CT sets the configuration, keys and units aside,
# stops the services and dumps the database before migrations. Any failure
# after that point restores the previous commit, database, configuration and
# units, and starts them again.
set -Eeuo pipefail
umask 077

deploy=${HONCHO_DEPLOY_DIR:-/root/honcho-deploy}
opt=${HONCHO_OPT:-/opt/honcho}
etc=${HONCHO_ETC:-/etc/honcho-target}
# Test hooks: the tests point these into a temporary tree.
state=${HONCHO_STATE_DIR:-/var/lib/honcho-target}
home=${HONCHO_HOME:-/var/lib/honcho}
uv=${HONCHO_UV_DIR:-/opt/honcho-uv}/bin/uv
uv_dir=${HONCHO_UV_DIR:-/opt/honcho-uv}
bun_dir=${HONCHO_BUN_DIR:-/opt/honcho-bun}
unit_dir=${HONCHO_UNIT_DIR:-/etc/systemd/system}
# A directory of its own: Python puts a script's directory first on its import
# path, so nothing else may live beside the proxy.
proxy_lib_dir=${HONCHO_PROXY_LIB_DIR:-/usr/local/lib/honcho-proxy}
proxy_url=http://127.0.0.1:8765
# The client gateway (per-client keys, a workspace per Open WebUI user) owns
# the public ports 8000 and 3000; Honcho's API and MCP server listen on
# loopback behind it (8010 and 3010).
gateway_lib_dir=${HONCHO_GATEWAY_LIB_DIR:-/usr/local/lib/honcho-gateway}
sbin_dir=${HONCHO_SBIN_DIR:-/usr/local/sbin}
llama_dir=${HONCHO_LLAMA_DIR:-/opt/honcho-llama}
embedding_dir=${HONCHO_EMBEDDING_DIR:-/var/lib/honcho-embedding}
cpuinfo=${HONCHO_CPUINFO:-/proc/cpuinfo}
health_tries=${HONCHO_HEALTH_TRIES:-60}

# Settings a reconfigure keeps, from settings.env: unset here, the last run's
# value is used; set and empty, the default. Only these names are read back.
kept_names=(HONCHO_REF HONCHO_MODEL HONCHO_STRUCTURED_OUTPUT_MODE
  HONCHO_BUN_VERSION HONCHO_BUN_SHA256 HONCHO_BUN_BASELINE_SHA256)
kept_from_last_run=()
if [[ -f $etc/settings.env ]]; then
  while IFS='=' read -r key value; do
    [[ " ${kept_names[*]} " == *" $key "* ]] || continue
    [[ -z ${!key+set} ]] || continue
    printf -v "$key" '%s' "$value"
    kept_from_last_run+=("$key=$value")
  done < "$etc/settings.env"
fi

ref=${HONCHO_REF:-v3.9.0}
# "fast" is what the small tier was called before.
[[ ${HONCHO_MODEL:-} != fast ]] || HONCHO_MODEL=small
model=${HONCHO_MODEL:-small}
router_url=${ROUTER_URL:-}
# Honcho's embeddings come from this CT: llama.cpp's llama-server on the CPU
# with Qwen3-Embedding-0.6B (Q8_0, 1024 dimensions), on loopback only.
# llama.cpp release reviewed for CPU embeddings (the llama.cpp target's pin).
# https://github.com/ggml-org/llama.cpp/releases/tag/v1.2.0
llama_ref=v1.2.0
llama_commit=7b923e60af99239b876f33c192b736623ab573cf
# The model file, fixed to one revision of Qwen's repository and its SHA-256.
# (The tests point the URL and checksum at a local file.)
embedding_file=Qwen3-Embedding-0.6B-Q8_0.gguf
embedding_file_url=${HONCHO_EMBEDDING_FILE_URL:-https://huggingface.co/Qwen/Qwen3-Embedding-0.6B-GGUF/resolve/370f27d7550e0def9b39c1f16d3fbaa13aa67728/Qwen3-Embedding-0.6B-Q8_0.gguf}
embedding_file_sha256=${HONCHO_EMBEDDING_FILE_SHA256:-06507c7b42688469c4e7298b0a1e16deff06caf291cf0a5b278c308249c3e439}
embedding_model=qwen3-embedding-0.6b
embedding_dimensions=1024
embedding_url=http://127.0.0.1:8766
# Empty keeps upstream's default (JSON-schema output); json_object is for
# backends that only do JSON mode.
structured_output_mode=${HONCHO_STRUCTURED_OUTPUT_MODE:-}
skip_probe=${HONCHO_SKIP_CHAT_PROBE:-false}
KINDI_READ_TIMEOUT_SECONDS=${KINDI_READ_TIMEOUT_SECONDS:-3600}
rotate_keys=${HONCHO_ROTATE_KEYS:-false}
# Bun runs the MCP server, from its release zip checked against a pinned
# SHA-256. The baseline build runs on every node; bun-linux-x64 needs AVX2 and
# is used only for another version pinned with that zip's checksum alone.
default_bun_version=1.4.4
bun_version=${HONCHO_BUN_VERSION:-$default_bun_version}
bun_sha256_x64=${HONCHO_BUN_SHA256:-}
bun_sha256_baseline=${HONCHO_BUN_BASELINE_SHA256:-}
if [[ $bun_version == "$default_bun_version" ]]; then
  bun_sha256_x64=${bun_sha256_x64:-bf8ccbfb2b0b80159e0f9a6d15c55317add8077534dbc6130a3edb52fccb395c}
  bun_sha256_baseline=${bun_sha256_baseline:-e0446eb55995772eb9894bebae9a6be368d985a8b9271ee124486f9946eedd76}
fi
bun=$bun_dir/bun
units=(honcho-embedding honcho-proxy honcho-api honcho-deriver honcho-mcp honcho-gateway)
die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
note() { printf '%s\n' "$*" >&2; }
[[ $KINDI_READ_TIMEOUT_SECONDS =~ ^[1-9][0-9]{0,5}$ ]] || die 'Invalid KINDI_READ_TIMEOUT_SECONDS.'
(( ${#kept_from_last_run[@]} == 0 )) || note "Kept from the last run: ${kept_from_last_run[*]}"

if [[ ${1:-} == --help ]]; then
  cat <<'USAGE'
Usage: bash install-target.sh

Run as root inside an existing Honcho CT after the Proxmox provisioner has
staged router-api-key. An interactive run asks for ROUTER_URL when unset; for
unattended runs set it. Embeddings need no settings: this CT builds llama.cpp
(llama-server, CPU) and runs Qwen3-Embedding-0.6B (Q8_0, 1024 dimensions) as
honcho-embedding.service on 127.0.0.1:8766. Clients reach the API (8000) and
MCP (3000) through honcho-gateway.service with their own keys
(honcho-clients); every Open WebUI user gets a workspace of their own.
CT ID and CT IP are chosen by provision-lxc.sh on the Proxmox host.
USAGE
  exit 0
fi

[[ $(id -u) == 0 ]] || die 'Run as root in the Honcho CT.'
if [[ ${NONINTERACTIVE:-false} != true && -t 0 ]]; then
  if [[ -z $router_url ]]; then
    IFS= read -r -p 'Router base URL (http(s)://router-address:port): ' router_url ||
      die 'No router URL was entered.'
  fi
fi
for name in HONCHO_EMBEDDING_MODEL HONCHO_EMBEDDING_DIMENSIONS HONCHO_EMBEDDING_BASE_URL HONCHO_EMBEDDING_DIMENSIONS_MODE; do
  [[ -z ${!name+set} ]] || note "$name is no longer used: Honcho embeds with its own $embedding_model."
done
[[ $router_url =~ ^https?://[A-Za-z0-9][A-Za-z0-9._-]*:[0-9]{1,5}$ ]] || die 'Set ROUTER_URL to the OSR base URL.'
[[ $model =~ ^[A-Za-z0-9][A-Za-z0-9._:/+-]*$ ]] || die 'Invalid HONCHO_MODEL.'
[[ -z $structured_output_mode || $structured_output_mode =~ ^(json_schema|json_object)$ ]] || die 'HONCHO_STRUCTURED_OUTPUT_MODE must be json_schema or json_object.'
[[ $skip_probe =~ ^(true|false)$ && $rotate_keys =~ ^(true|false)$ ]] || die 'HONCHO_SKIP_CHAT_PROBE and HONCHO_ROTATE_KEYS are true or false.'
[[ $ref =~ ^(main|v[0-9][A-Za-z0-9._-]*|[0-9a-f]{40})$ ]] || die 'HONCHO_REF must be main, a release tag or a full commit SHA.'
[[ -s $deploy/router-api-key ]] || die "Missing $deploy/router-api-key."
[[ -s $deploy/budgets.py ]] || die "Missing $deploy/budgets.py."
for file in honcho-proxy.py direct_dispatch.py honcho-proxy.service honcho-embedding.service \
            honcho-gateway.py honcho-clients honcho-gateway.service; do
  [[ -s $deploy/$file ]] || die "Missing $deploy/$file."
done
[[ -f $deploy/backend-keys ]] || : > "$deploy/backend-keys"
[[ $bun_version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die 'HONCHO_BUN_VERSION must be a release such as 1.4.4.'
for sha in "$bun_sha256_x64" "$bun_sha256_baseline"; do
  [[ -z $sha || $sha =~ ^[0-9a-f]{64}$ ]] || die 'HONCHO_BUN_SHA256 and HONCHO_BUN_BASELINE_SHA256 are SHA-256 hex digests.'
done

apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
  ca-certificates curl git openssl python3 python3-venv postgresql postgresql-client \
  build-essential cmake ninja-build
# Token budgets for the model's context window (HONCHO_CONTEXT_TOKENS and the
# HONCHO_<SETTING> overrides; see the README), checked before anything changes.
# Unset variables keep the last run's values from $etc/budgets.env. A first
# install with no HONCHO_CONTEXT_TOKENS uses auto: the budgets follow the window
# the selected model is served with, read again on every run (set it empty for
# Honcho's own, 128k budgets). Until the proxy has found it, auto counts 65536.
if [[ ! -d $opt/.git && ! -e $etc/budgets.env && -z ${HONCHO_CONTEXT_TOKENS+set} ]]; then
  export HONCHO_CONTEXT_TOKENS=auto
fi
python3 "$deploy/budgets.py" "$etc/budgets.env" "$deploy/budgets.record" "$deploy/budgets.settings" ||
  die 'Invalid Honcho budget settings; nothing was changed.'
# The proxy alone contacts the router inventory and model hosts. It resolves
# one tool-capable model with enough context and probes tools and structured
# output before Honcho's data is touched.
context_tokens=$(sed -n 's/^HONCHO_CONTEXT_TOKENS=//p' "$deploy/budgets.record" | head -n1)
context_tokens=${context_tokens:-131072}
{
  printf 'ROUTER_URL=%s\nHONCHO_MODEL=%s\nHONCHO_CONTEXT_TOKENS=%s\n' "$router_url" "$model" "$context_tokens"
  printf 'HONCHO_STRUCTURED_OUTPUT_MODE=%s\nHONCHO_SKIP_CHAT_PROBE=%s\n' \
    "$structured_output_mode" "$skip_probe"
  printf 'KINDI_READ_TIMEOUT_SECONDS=%s\n' "$KINDI_READ_TIMEOUT_SECONDS"
} > "$deploy/proxy.settings"
probe_out=$(python3 "$deploy/honcho-proxy.py" --probe "$deploy") ||
  die 'Honcho proxy could not validate a direct chat target.'
selected_model=$(sed -n 1p <<< "$probe_out")
served_context=$(sed -n 2p <<< "$probe_out")
[[ $selected_model =~ ^[A-Za-z0-9][A-Za-z0-9._:/+-]*$ ]] || die 'Honcho proxy selected an invalid model name.'
printf 'RESOLVED_MODEL=%s\n' "$selected_model" >> "$deploy/proxy.settings"
note "Honcho proxy selected $selected_model from router inventory for $model."
# auto: size the budgets for the window the selected model is served with.
# Nothing has changed yet, so a window the budgets cannot fit stops here.
if [[ $context_tokens == auto ]]; then
  [[ $served_context =~ ^[1-9][0-9]*$ ]] || die "Honcho proxy found no context window for $selected_model."
  HONCHO_SERVED_CONTEXT=$served_context \
    python3 "$deploy/budgets.py" "$etc/budgets.env" "$deploy/budgets.record" "$deploy/budgets.settings" ||
    die 'Honcho budgets do not fit the selected model'"'"'s context window; nothing was changed.'
  printf 'RESOLVED_CONTEXT=%s\n' "$served_context" >> "$deploy/proxy.settings"
fi
systemctl enable --now postgresql
# runuser keeps the caller's cwd (often /root): psql and pg_dump warn that they
# cannot change back to it. postgres starts in /, which every account can enter.
as_postgres() { ( cd / && runuser -u postgres -- "$@" ); }
db_encoding=$(as_postgres psql -Atqc \
  "SELECT pg_encoding_to_char(encoding) FROM pg_database WHERE datname='honcho'") ||
  die 'Cannot read the Honcho database encoding.'
if [[ -n $db_encoding && $db_encoding != UTF8 ]]; then
  die "Honcho database uses $db_encoding, but Honcho needs UTF8. No database was changed. If this is a failed first install with no data, drop only the empty honcho database as described in targets/honcho/README.md, then rerun the provisioner with --reconfigure. Do not drop a database that contains Honcho data."
fi
pg_major=$(as_postgres psql -Atqc 'SHOW server_version_num' 2>/dev/null | cut -c1-2)
[[ $pg_major =~ ^[0-9]{2}$ ]] || die 'PostgreSQL did not start.'
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "postgresql-${pg_major}-pgvector" ||
  die "The template has no postgresql-${pg_major}-pgvector package. Choose a Debian template with matching pgvector."
systemctl enable --now postgresql

if ! id honcho >/dev/null 2>&1; then
  useradd --system --home-dir "$home" --create-home --shell /usr/sbin/nologin honcho
fi
for account in honcho-proxy honcho-embedding honcho-gateway; do
  if ! id "$account" >/dev/null 2>&1; then
    useradd --system --no-create-home --shell /usr/sbin/nologin "$account"
  fi
done
install -d -m 0750 -o honcho -g honcho "$opt"
install -d -m 0700 "$state"
install -d -m 0755 "$proxy_lib_dir" "$gateway_lib_dir"

as_honcho() { runuser -u honcho -- env HOME="$home" "$@"; }
# opt_git: git in the checkout, as root. The checkout belongs to honcho after the
# first run, and git (2.35.2+) refuses a repository owned by another user
# ("detected dubious ownership") unless it is named safe; command-line scope
# counts, so nothing is written to root's git config.
opt_git() { git -c safe.directory="$opt" -C "$opt" "$@"; }
honcho_run() {
  ( cd -- "$opt" && as_honcho "$uv" --directory "$opt" run --frozen --no-dev --env-file "$etc/honcho.env" "$@" )
}
proxy_expected=true embedding_expected=true
healthy() {
  local _
  for (( _ = 0; _ < health_tries; _++ )); do
    if { [[ $proxy_expected != true ]] || curl -fsS --max-time 2 "$proxy_url/healthz" >/dev/null; } &&
       { [[ $embedding_expected != true ]] || curl -fsS --max-time 2 "$embedding_url/health" >/dev/null; } &&
       curl -fsS --max-time 2 http://127.0.0.1:8000/health >/dev/null &&
       curl -fsS --max-time 2 http://127.0.0.1:3000/health >/dev/null; then
      return 0
    fi
    sleep 2
  done
  return 1
}

# --- an installed CT: set aside what this run changes ---------------------------
existing=false prev_commit='' dump_taken=false had_proxy=false had_embedding=false
previous_etc_mode='' previous_etc_owner=''
backup=$state/rollback
if [[ -f $unit_dir/honcho-api.service && -d $opt/.git ]]; then
  existing=true
  [[ ! -f $unit_dir/honcho-proxy.service ]] || had_proxy=true
  [[ ! -f $unit_dir/honcho-embedding.service ]] || had_embedding=true
  previous_etc_mode=$(stat -c %a "$etc")
  previous_etc_owner=$(stat -c %u:%g "$etc")
  prev_commit=$(opt_git rev-parse HEAD)
  if [[ -e $backup ]]; then
    die "Previous rollback data remains in $backup: an earlier run's rollback did not complete.
It holds what that run set aside: honcho.env, the budget and settings records, the keys and client list, the units, Bun, llama-server,
the gateway and, as honcho.dump, the database from before that run. Check Honcho (systemctl status honcho-embedding honcho-proxy
honcho-api honcho-deriver honcho-mcp honcho-gateway).
If it is healthy, or after restoring from those copies (see 'When a rollback does not complete' in
targets/honcho/README.md), remove the directory with: rm -r -- $backup
Then run the reconfigure again. Nothing was changed by this run."
  fi
  previous_embedding=$(sed -n 's/^EMBEDDING_MODEL_CONFIG__MODEL=//p' "$etc/honcho.env" 2>/dev/null | head -n1 || true)
  if [[ $previous_embedding != "$embedding_model" ]]; then
    die "Cannot change Honcho embeddings from ${previous_embedding:-the previous model} to $embedding_model during reconfigure. Honcho has no verified in-place migration for stored vectors. The existing database and services were not changed; see 'Changing an existing embedding model' in targets/honcho/README.md."
  fi
  install -d -m 0700 "$backup"
  for file in "$etc/honcho.env" "$etc/budgets.env" "$etc/settings.env" "$etc/proxy.settings" \
              "$etc/router-api-key" "$etc/backend-keys" "$etc/jwt-secret" "$etc/api-key" \
              "$etc/openwebui-key" "$etc/clients.json" "$etc/gateway.env" \
              "$etc/embedding.env" "$proxy_lib_dir/honcho-proxy.py" "$proxy_lib_dir/direct_dispatch.py" "$bun" \
              "$gateway_lib_dir/honcho-gateway.py" "$sbin_dir/honcho-clients" \
              "$llama_dir/bin/llama-server" "$llama_dir/build-info" \
              "$unit_dir/honcho-embedding.service" "$unit_dir/honcho-proxy.service" "$unit_dir/honcho-api.service" \
              "$unit_dir/honcho-deriver.service" "$unit_dir/honcho-mcp.service" "$unit_dir/honcho-gateway.service"; do
    if [[ -f $file ]]; then cp -a -- "$file" "$backup/$(basename "$file")"; fi
  done
fi

# rollback: the previous commit, database, configuration and units, started
# again. The set-aside copies stay when they cannot all be put back.
rollback() {
  local ok=true name
  trap - EXIT
  note 'Honcho setup failed; restoring the previous installation.'
  systemctl stop "${units[@]/%/.service}" >/dev/null 2>&1 || true
  for name in honcho.env budgets.env settings.env proxy.settings router-api-key backend-keys jwt-secret api-key \
              openwebui-key clients.json gateway.env embedding.env; do
    if [[ -f $backup/$name ]]; then cp -a -- "$backup/$name" "$etc/$name"
    else rm -f -- "$etc/$name"; fi
  done
  for name in "${units[@]}"; do
    if [[ -f $backup/$name.service ]]; then cp -a -- "$backup/$name.service" "$unit_dir/$name.service"
    else rm -f -- "$unit_dir/$name.service"; fi
  done
  for name in honcho-proxy.py direct_dispatch.py; do
    if [[ -f $backup/$name ]]; then cp -a -- "$backup/$name" "$proxy_lib_dir/$name"
    else rm -f -- "$proxy_lib_dir/$name"; fi
  done
  if [[ -f $backup/honcho-gateway.py ]]; then cp -a -- "$backup/honcho-gateway.py" "$gateway_lib_dir/honcho-gateway.py"
  else rm -f -- "$gateway_lib_dir/honcho-gateway.py"; fi
  if [[ -f $backup/honcho-clients ]]; then cp -a -- "$backup/honcho-clients" "$sbin_dir/honcho-clients"
  else rm -f -- "$sbin_dir/honcho-clients"; fi
  install -d -m "$previous_etc_mode" -o "${previous_etc_owner%%:*}" \
    -g "${previous_etc_owner#*:}" "$etc" || ok=false
  if [[ -f $backup/bun ]]; then cp -a -- "$backup/bun" "$bun"; fi
  if [[ -f $backup/llama-server ]]; then cp -a -- "$backup/llama-server" "$llama_dir/bin/llama-server"; fi
  if [[ -f $backup/build-info ]]; then cp -a -- "$backup/build-info" "$llama_dir/build-info"; fi
  if [[ $(opt_git rev-parse HEAD 2>/dev/null) != "$prev_commit" ]]; then
    { opt_git checkout --detach "$prev_commit" && chown -R honcho:honcho "$opt" &&
      (cd -- "$opt" && as_honcho "$uv" --directory "$opt" sync --frozen --no-dev --python 3.13) &&
      (cd "$opt/mcp" && as_honcho "$bun" install --frozen-lockfile); } || ok=false
  fi
  if $dump_taken; then
    { as_postgres dropdb --if-exists honcho &&
      as_postgres createdb -O honcho --encoding=UTF8 --template=template0 honcho &&
      as_postgres pg_restore --exit-on-error -d honcho < "$backup/honcho.dump"; } || ok=false
  fi
  systemctl daemon-reload || ok=false
  # The units the previous installation had (an older one had no proxy,
  # local embedding model or gateway).
  local -a restart=()
  for name in "${units[@]}"; do
    [[ ! -f $unit_dir/$name.service ]] || restart+=("$name.service")
  done
  systemctl restart "${restart[@]}" || ok=false
  proxy_expected=$had_proxy embedding_expected=$had_embedding
  if $ok && healthy; then
    rm -rf -- "$backup"
    note "The previous Honcho (${prev_commit:0:12}) is running again."
  else
    note "Honcho did not come back cleanly; the set-aside copies are in $backup. Inspect journalctl -u honcho-embedding -u honcho-proxy -u honcho-api -u honcho-deriver -u honcho-mcp -u honcho-gateway."
  fi
}
on_exit() {
  local rc=$?
  trap '' INT TERM HUP  # the rollback below must finish
  if (( rc != 0 )) && $existing; then rollback; fi
  exit "$rc"
}
trap on_exit EXIT
# A signal (Ctrl-C, a closed SSH session, kill) must reach the EXIT trap as a
# failure so it rolls back: after a signal bash runs it with $? = 0. After a
# hangup the output goes to OSR_INTERRUPT_LOG, so writes to the closed
# terminal cannot fail the rollback.
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exec >>"${OSR_INTERRUPT_LOG:-/var/log/osr-install-interrupted.log}" 2>&1 || exec >/dev/null 2>&1; exit 129' HUP

# --- the local embedding model: llama.cpp on the CPU ----------------------------
# Set up and checked before Honcho is stopped or its data touched.
# cpu_flags: the CMake switches for the x86 instruction sets. A fixed list
# instead of a native build, which can use instructions an older CPU lacks
# (llama.cpp's native build died with SIGILL on an AVX-only Xeon). FMA, AVX2
# and BMI2 are never used, so the CT also runs after a move to an older node;
# AVX and F16C are used where this CPU has them.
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
  llama_src=$(mktemp -d "${TMPDIR:-/tmp}/honcho-llama.XXXXXX")
  git init -q "$llama_src"
  git -C "$llama_src" remote add origin https://github.com/ggml-org/llama.cpp.git
  # The tag explicitly, so a branch of that name cannot stand in; then the
  # commit it must be.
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
"$llama_dir/bin/llama-server" --version >/dev/null 2>&1 || die "$llama_dir/bin/llama-server does not run."
# The model file: downloaded once, and checked against its SHA-256 every run.
install -d -m 0750 -o root -g honcho-embedding "$embedding_dir"
embedding_path=$embedding_dir/$embedding_file
model_ok() { printf '%s  %s\n' "$embedding_file_sha256" "$1" | sha256sum -c --quiet - >/dev/null 2>&1; }
if ! model_ok "$embedding_path"; then
  note "Downloading $embedding_file (639 MB)."
  rm -f -- "$embedding_path.part"
  curl -fL --retry 3 -o "$embedding_path.part" "$embedding_file_url" ||
    die "Could not download $embedding_file_url."
  model_ok "$embedding_path.part" || { rm -f -- "$embedding_path.part"; die "$embedding_file does not match its pinned SHA-256."; }
  mv -f -- "$embedding_path.part" "$embedding_path"
fi
chown root:honcho-embedding "$embedding_path"
chmod 0640 "$embedding_path"
install -d -m 0711 -o root -g root "$etc"
printf 'HONCHO_EMBEDDING_THREADS=%s\n' "$(nproc)" > "$deploy/embedding.env"
install -m 0644 "$deploy/embedding.env" "$etc/embedding.env"
install -m 0644 "$deploy/honcho-embedding.service" "$unit_dir/honcho-embedding.service"
systemctl daemon-reload
systemctl enable honcho-embedding.service
systemctl restart honcho-embedding.service
# embedding_size: the length of the vector the local model returns, or nothing.
embedding_size() {
  curl -fsS --max-time 120 -H 'Content-Type: application/json' \
    -d "{\"model\": \"$embedding_model\", \"input\": [\"Honcho setup check\"], \"encoding_format\": \"float\"}" \
    "$embedding_url/v1/embeddings" 2>/dev/null |
    python3 -c 'import json, sys; print(len(json.load(sys.stdin)["data"][0]["embedding"]))' 2>/dev/null
}
for (( _ = 0; _ < health_tries; _++ )); do
  curl -fsS --max-time 2 "$embedding_url/health" >/dev/null 2>&1 && break
  sleep 2
done
size=$(embedding_size) || size=''
[[ $size == "$embedding_dimensions" ]] ||
  die "The local embedding model returned ${size:-no} vector instead of $embedding_dimensions values. Inspect journalctl -u honcho-embedding."
note "Local embedding model ready: $embedding_model ($embedding_dimensions dimensions) on $embedding_url."

if [[ ! -d $opt/.git ]]; then
  git clone https://github.com/plastic-labs/honcho.git "$opt"
fi
opt_git fetch --tags origin
target=$ref
if [[ $ref == main ]]; then target=origin/main; fi
new_commit=$(opt_git rev-parse --verify "${target}^{commit}")
if $existing; then
  # Even the same commit can change vector dimensions during reconfigure.
  note "Reconfiguring Honcho from ${prev_commit:0:12} to ${new_commit:0:12}; the database is dumped first."
  systemctl stop "${units[@]/%/.service}"
  as_postgres pg_dump -Fc honcho > "$backup/honcho.dump"
  dump_taken=true
fi
install -d -m 0711 -o root -g root "$etc"
install -m 0644 "$deploy/honcho-proxy.py" "$proxy_lib_dir/honcho-proxy.py"
install -m 0644 "$deploy/direct_dispatch.py" "$proxy_lib_dir/direct_dispatch.py"
install -m 0644 "$deploy/honcho-gateway.py" "$gateway_lib_dir/honcho-gateway.py"
install -d -m 0755 "$sbin_dir"
install -m 0755 "$deploy/honcho-clients" "$sbin_dir/honcho-clients"
install -m 0640 -o root -g honcho-proxy "$deploy/proxy.settings" "$etc/proxy.settings"
install -m 0640 -o root -g honcho-proxy "$deploy/router-api-key" "$etc/router-api-key"
install -m 0640 -o root -g honcho-proxy "$deploy/backend-keys" "$etc/backend-keys"
opt_git checkout --detach "$new_commit"
chown -R honcho:honcho "$opt"

# The services and as_honcho run uv as honcho, so its venv must be readable by
# others. Under this script's umask 077 it would be root-only ("env:
# '/opt/honcho-uv/bin/uv': Permission denied"), and root could still run it, so
# a venv left that way by an earlier run is repaired here too.
if [[ ! -x $uv ]]; then
  (umask 022; python3 -m venv "$uv_dir" && "$uv_dir/bin/pip" install --no-cache-dir uv)
fi
chmod -R go+rX,go-w -- "$uv_dir"
(cd -- "$opt" && as_honcho "$uv" --directory "$opt" sync --frozen --no-dev --python 3.13)

if [[ ! -s $etc/db-password ]]; then openssl rand -hex 32 > "$etc/db-password"; fi
db_password=$(<"$etc/db-password")
if ! as_postgres psql -Atqc "SELECT 1 FROM pg_roles WHERE rolname='honcho'" | grep -qx 1; then
  as_postgres psql -v ON_ERROR_STOP=1 -c "CREATE ROLE honcho LOGIN PASSWORD '$db_password'"
else
  as_postgres psql -v ON_ERROR_STOP=1 -c "ALTER ROLE honcho PASSWORD '$db_password'"
fi
if ! as_postgres psql -Atqc "SELECT 1 FROM pg_database WHERE datname='honcho'" | grep -qx 1; then
  as_postgres createdb -O honcho --encoding=UTF8 --template=template0 honcho
fi
for extension in vector pg_trgm btree_gin; do
  as_postgres psql -d honcho -v ON_ERROR_STOP=1 -c "CREATE EXTENSION IF NOT EXISTS $extension"
done

# --rotate-keys: a new JWT secret invalidates every Honcho key made with the
# old one (the admin key; the gateway makes its workspace keys again), and
# Open WebUI gets a new gateway key. Agent keys are gateway keys, not Honcho
# JWTs, so they keep working; honcho-clients revokes one of them on its own.
if [[ $rotate_keys == true ]]; then
  note "Rotating the JWT secret, the admin key and Open WebUI's gateway key (agent keys are not affected)."
  rm -f -- "$etc/jwt-secret" "$etc/api-key" "$etc/openwebui-key"
fi
if [[ ! -s $etc/jwt-secret ]]; then openssl rand -hex 48 > "$etc/jwt-secret"; fi
# The gateway signs each workspace's key with it.
chown root:honcho-gateway "$etc/jwt-secret"
chmod 0640 "$etc/jwt-secret"
# The gateway waits a little longer than Honcho's own model calls (llm_timeout).
printf 'HONCHO_GATEWAY_UPSTREAM_TIMEOUT=%s\n' "$((KINDI_READ_TIMEOUT_SECONDS * 2 + 120))" > "$deploy/gateway.env"
install -m 0644 "$deploy/gateway.env" "$etc/gateway.env"
llm_timeout=$((KINDI_READ_TIMEOUT_SECONDS * 2))
{
  printf 'DB_CONNECTION_URI=postgresql+psycopg://honcho:%s@127.0.0.1:5432/honcho?client_encoding=utf8\n' "$db_password"
  printf 'AUTH_USE_AUTH=true\nAUTH_JWT_SECRET=%s\n' "$(<"$etc/jwt-secret")"
  printf 'LLM_OPENAI_API_KEY=honcho-local-proxy\n'
  # Honcho's OpenAI client gives up after 600 s without a byte and then retries.
  # The proxy already ends a silent request at its own per-server read timeout
  # (5 minutes; an hour for Kindi, which reads a long prompt slowly and serves
  # one request at a time), so Honcho waits for the proxy instead of sending a
  # retry that would queue behind the request Kindi is still reading.
  # provider_params.timeout is Honcho's per-request client timeout (v3.9.0).
  for prefix in DERIVER SUMMARY DREAM_DEDUCTION DREAM_INDUCTION; do
    printf '%s_MODEL_CONFIG__MODEL=%s\n' "$prefix" "$model"
    printf '%s_MODEL_CONFIG__OVERRIDES__BASE_URL=%s/v1\n' "$prefix" "$proxy_url"
    printf '%s_MODEL_CONFIG__OVERRIDES__PROVIDER_PARAMS__TIMEOUT=%s\n' "$prefix" "$llm_timeout"
    [[ -z $structured_output_mode ]] ||
      printf '%s_MODEL_CONFIG__STRUCTURED_OUTPUT_MODE=%s\n' "$prefix" "$structured_output_mode"
  done
  for level in minimal low medium high max; do
    printf 'DIALECTIC_LEVELS__%s__MODEL_CONFIG__MODEL=%s\n' "$level" "$model"
    printf 'DIALECTIC_LEVELS__%s__MODEL_CONFIG__OVERRIDES__BASE_URL=%s/v1\n' "$level" "$proxy_url"
    printf 'DIALECTIC_LEVELS__%s__MODEL_CONFIG__OVERRIDES__PROVIDER_PARAMS__TIMEOUT=%s\n' "$level" "$llm_timeout"
    [[ -z $structured_output_mode ]] ||
      printf 'DIALECTIC_LEVELS__%s__MODEL_CONFIG__STRUCTURED_OUTPUT_MODE=%s\n' "$level" "$structured_output_mode"
  done
  # The local embedding model, straight from Honcho (no proxy, no key). Its
  # vectors are always 1024 values, so Honcho never sends dimensions=; floats,
  # not base64. Inputs are at most 1536 tokens (the server's batch is 2048;
  # see honcho-embedding.service). On a CPU a request stays small (4096
  # tokens, about a minute at most) and two run at a time, so none waits long.
  printf 'EMBEDDING_VECTOR_DIMENSIONS=%s\n' "$embedding_dimensions"
  printf 'EMBEDDING_MODEL_CONFIG__MODEL=%s\n' "$embedding_model"
  printf 'EMBEDDING_MODEL_CONFIG__OVERRIDES__BASE_URL=%s/v1\n' "$embedding_url"
  printf 'EMBEDDING_MODEL_CONFIG__OVERRIDES__API_KEY=honcho-local-embedding\n'
  printf 'EMBEDDING_MODEL_CONFIG__DIMENSIONS_MODE=never\n'
  printf 'EMBEDDING_MODEL_CONFIG__ENCODING_FORMAT_MODE=float\n'
  printf 'EMBEDDING_MODEL_CONFIG__TIMEOUT=600\n'
  printf 'EMBEDDING_MAX_INPUT_TOKENS=1536\nEMBEDDING_MAX_TOKENS_PER_REQUEST=4096\n'
  printf 'EMBEDDING_MAX_CONCURRENT_EMBEDDINGS=2\n'
  cat "$deploy/budgets.settings"
} > "$etc/honcho.env"
chown root:honcho "$etc/honcho.env"
chmod 0640 "$etc/honcho.env"
install -m 0600 "$deploy/budgets.record" "$etc/budgets.env"
for key in "${kept_names[@]}"; do
  [[ -z ${!key:-} ]] || printf '%s=%s\n' "$key" "${!key}"
done > "$deploy/settings.record"
install -m 0600 "$deploy/settings.record" "$etc/settings.env"

# Upstream's bootstrap: the first migration creates vector(1536) columns, then
# configure_embeddings.py sets them to the model's size. Later runs migrate
# with the real size, so a migration that touches those columns keeps it.
# An existing deployment with another model is rejected before the backup:
# Honcho does not provide a verified in-place rebuild of all stored vectors.
if [[ $(as_postgres psql -d honcho -Atqc "SELECT to_regclass('public.alembic_version') IS NOT NULL") == t ]]; then
  honcho_run alembic upgrade head
else
  ( cd -- "$opt" && as_honcho EMBEDDING_VECTOR_DIMENSIONS=1536 \
      "$uv" --directory "$opt" run --frozen --no-dev --env-file "$etc/honcho.env" alembic upgrade head )
fi
honcho_run python scripts/configure_embeddings.py --yes

# api-key is the admin key and stays in this CT. Clients never get a Honcho
# key: each has a gateway key (clients.json holds their hashes), and the
# gateway forwards their requests with a key for their own workspace only.
# openwebui-key is Open WebUI's: a workspace per user. Agents get theirs from
# their provisioners (honcho-clients issue <agent>-<CT>), pinned to osr.
generate_key() { honcho_run python scripts/generate_jwt.py "$@" --print-only; }
if [[ ! -s $etc/api-key ]]; then
  generate_key --admin > "$etc/api-key.new"
  chmod 0600 "$etc/api-key.new"
  mv -f "$etc/api-key.new" "$etc/api-key"
fi
if [[ ! -s $etc/openwebui-key ]]; then
  python3 -c 'import secrets; print(secrets.token_urlsafe(32))' > "$etc/openwebui-key.new"
  chmod 0600 "$etc/openwebui-key.new"
  mv -f "$etc/openwebui-key.new" "$etc/openwebui-key"
fi
HONCHO_ETC=$etc python3 "$sbin_dir/honcho-clients" import-key openwebui "$etc/openwebui-key" --per-user ||
  die 'Could not register the Open WebUI client with the gateway.'

# Bun runs the upstream HTTP MCP package on loopback. It forwards the bearer
# key of each request (the gateway's key for the caller's workspace) to the
# API; the key is never stored in this unit.
bun_asset=bun-linux-x64-baseline bun_sha256=$bun_sha256_baseline sha_var=HONCHO_BUN_BASELINE_SHA256
if [[ -z $bun_sha256_baseline && -n $bun_sha256_x64 ]] && grep -qw avx2 "$cpuinfo"; then
  bun_asset=bun-linux-x64 bun_sha256=$bun_sha256_x64 sha_var=HONCHO_BUN_SHA256
fi
# build-info names the zip and the binary it gave, so a Bun put back by a
# rollback, or installed before this record existed, is not taken for it.
bun_build() { printf '%s %s\n' "$bun_asset" "$(sha256sum < "$bun" | cut -d' ' -f1)"; }
if [[ ! -x $bun || $(cat "$bun_dir/build-info" 2>/dev/null) != "$(bun_build)" ||
      $("$bun" --version 2>/dev/null) != "$bun_version" ]]; then
  [[ -n $bun_sha256 ]] || die "Set $sha_var to the SHA-256 of ${bun_asset}.zip for Bun $bun_version (it runs on CPUs without AVX2)."
  bun_tmp=$(mktemp -d)
  curl -fsSL -o "$bun_tmp/bun.zip" \
    "https://github.com/oven-sh/bun/releases/download/bun-v${bun_version}/${bun_asset}.zip"
  printf '%s  %s\n' "$bun_sha256" "$bun_tmp/bun.zip" | sha256sum -c --quiet - ||
    die "Bun ${bun_version} (${bun_asset}.zip) does not match its pinned SHA-256."
  python3 -m zipfile -e "$bun_tmp/bun.zip" "$bun_tmp"
  install -d -m 0755 "$bun_dir"
  install -m 0755 "$bun_tmp/$bun_asset/bun" "$bun"
  bun_build > "$bun_dir/build-info"
  rm -rf -- "$bun_tmp"
fi
(cd "$opt/mcp" && as_honcho "$bun" install --frozen-lockfile)
for name in "${units[@]}"; do
  install -m 0644 "$deploy/$name.service" "$unit_dir/$name.service"
done
systemctl daemon-reload
systemctl enable "${units[@]/%/.service}"
systemctl restart "${units[@]/%/.service}"
healthy || die 'Honcho did not become healthy. Inspect journalctl -u honcho-proxy -u honcho-api -u honcho-deriver -u honcho-mcp -u honcho-gateway.'
trap - EXIT
rm -rf -- "$backup"
printf 'Honcho API and MCP are healthy.\n'
