#!/usr/bin/env bash
# Run as root inside the dedicated Agentic Memora LXC (agentic-box/memora, not
# Microsoft's Memora in targets/memora). provision-lxc.sh pushes this target's
# files and the router key to the deploy directory before calling it.
#
# A rerun with the same files, settings and chat model changes nothing.
# Otherwise the new release is built beside the running one; then the services
# stop, every scope's database is copied and the release link moves. (Memora
# changes a database's tables itself, when it first opens it.) Any failure after
# that restores all of it.
set -Eeuo pipefail
umask 077

# Test hooks: the tests point these into a temporary tree.
deploy=${AGENTIC_MEMORA_DEPLOY_DIR:-/root/agentic-memora-deploy}
opt=${AGENTIC_MEMORA_OPT:-/opt/agentic-memora}
etc=${AGENTIC_MEMORA_ETC:-/etc/agentic-memora-target}
state=${AGENTIC_MEMORA_TARGET_STATE:-/var/lib/agentic-memora-target}
home=${AGENTIC_MEMORA_HOME:-/var/lib/agentic-memora}
unit_dir=${AGENTIC_MEMORA_UNIT_DIR:-/etc/systemd/system}
sbin_dir=${AGENTIC_MEMORA_SBIN_DIR:-/usr/local/sbin}
embedding_dir=${AGENTIC_MEMORA_EMBEDDING_DIR:-/var/lib/agentic-memora-embedding}
llama_dir=$opt/llama
cpuinfo=${AGENTIC_MEMORA_CPUINFO:-/proc/cpuinfo}
health_tries=${AGENTIC_MEMORA_HEALTH_TRIES:-60}

# The agentic-box/memora release: its Python package comes from the repository at
# this commit, what it needs from requirements.lock.
memora_ref=v0.5.7.21
memora_commit=8689cc36d56157a35852a00dadc9f83230fb1e29
# The local embedding model and its server: the pins of targets/honcho
# (tests/test-repo.sh keeps them equal).
llama_ref=v1.2.0
llama_commit=7b923e60af99239b876f33c192b736623ab573cf
embedding_file=Qwen3-Embedding-0.6B-Q8_0.gguf
embedding_file_url=${AGENTIC_MEMORA_EMBEDDING_FILE_URL:-https://huggingface.co/Qwen/Qwen3-Embedding-0.6B-GGUF/resolve/370f27d7550e0def9b39c1f16d3fbaa13aa67728/Qwen3-Embedding-0.6B-Q8_0.gguf}
embedding_file_sha256=${AGENTIC_MEMORA_EMBEDDING_FILE_SHA256:-06507c7b42688469c4e7298b0a1e16deff06caf291cf0a5b278c308249c3e439}

units=(agentic-memora-embedding agentic-memora-proxy agentic-memora-server agentic-memora-gateway)
programs=(agentic-memora-server.py agentic-memora-check.py agentic-memora-proxy.py direct_dispatch.py
  agentic-memora-gateway.py agentic-memora-clients)
die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
note() { printf '%s\n' "$*" >&2; }

if [[ ${1:-} == --help ]]; then
  cat <<'USAGE'
Usage: bash install-target.sh

Run as root inside an existing Agentic Memora CT after targets/agentic-memora/provision-lxc.sh
staged its files. Settings:
  ROUTER_URL                      the router's base URL, http://address:port
                                  (required)
  AGENTIC_MEMORA_MODEL            the chat model that compares new facts with known
                                  ones: a tier (small, the default) or a model
                                  name. Kept between runs when unset; set and
                                  empty returns to the default
  AGENTIC_MEMORA_SKIP_CHAT_PROBE  true: do not test the model's JSON output
AGENTIC_MEMORA_ROTATE_KEYS=true replaces the server's internal key and Open WebUI's key.
USAGE
  exit 0
fi
[[ $(id -u) == 0 ]] || die 'Run as root in the Agentic Memora CT.'

# --- settings ---------------------------------------------------------------
if [[ -f $etc/settings && -z ${AGENTIC_MEMORA_MODEL+set} ]]; then
  AGENTIC_MEMORA_MODEL=$(sed -n 's/^AGENTIC_MEMORA_MODEL=//p' "$etc/settings" | head -n1)
fi
# "fast" is what the small tier was called before.
[[ ${AGENTIC_MEMORA_MODEL:-} != fast ]] || AGENTIC_MEMORA_MODEL=small
model=${AGENTIC_MEMORA_MODEL:-small}
router_url=${ROUTER_URL:-}
skip_probe=${AGENTIC_MEMORA_SKIP_CHAT_PROBE:-false}
rotate_keys=${AGENTIC_MEMORA_ROTATE_KEYS:-false}
kindi_timeout=${KINDI_READ_TIMEOUT_SECONDS:-3600}
[[ $router_url =~ ^https?://[A-Za-z0-9][A-Za-z0-9._-]*:[0-9]{1,5}$ ]] || die 'Set ROUTER_URL to the OSR base URL, http://address:port.'
[[ $model =~ ^[A-Za-z0-9][A-Za-z0-9._:/+-]*$ ]] || die 'Invalid AGENTIC_MEMORA_MODEL.'
[[ $skip_probe =~ ^(true|false)$ && $rotate_keys =~ ^(true|false)$ ]] || die 'AGENTIC_MEMORA_SKIP_CHAT_PROBE and AGENTIC_MEMORA_ROTATE_KEYS are true or false.'
[[ $kindi_timeout =~ ^[1-9][0-9]{0,5}$ ]] || die 'Invalid KINDI_READ_TIMEOUT_SECONDS.'
for file in requirements.lock router-api-key "${programs[@]}" "${units[@]/%/.service}"; do
  [[ -s $deploy/$file ]] || die "Missing $deploy/$file."
done
[[ -f $deploy/backend-keys ]] || : > "$deploy/backend-keys"

exec {lock_fd}>"${AGENTIC_MEMORA_LOCK:-/run/lock/agentic-memora-target.lock}"
flock -n "$lock_fd" || die 'Another run of this installer is in progress.'
backup=$state/rollback
if [[ -e $backup ]]; then
  die "Rollback data of an earlier run remains in $backup: that rollback did not complete.
It holds the configuration, keys and units from before that run, and the databases in stores/. See 'When a
rollback does not complete' in targets/agentic-memora/README.md. Remove the directory when the service is healthy, then run
this again. Nothing was changed by this run."
fi

# --- the chat model -----------------------------------------------------------
# Chosen and tested before anything changes. A tier picks again on every run.
if ! command -v python3 >/dev/null; then
  apt-get update
  DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends python3 ca-certificates
fi
printf 'ROUTER_URL=%s\nAGENTIC_MEMORA_MODEL=%s\nAGENTIC_MEMORA_SKIP_CHAT_PROBE=%s\n' "$router_url" "$model" "$skip_probe" > "$deploy/proxy.settings"
resolved=$(python3 "$deploy/agentic-memora-proxy.py" --probe "$deploy") || die 'No chat model could be used for Agentic Memora (above). Nothing was changed.'
[[ $resolved =~ ^[A-Za-z0-9][A-Za-z0-9._:/+-]*$ ]] || die 'The Agentic Memora proxy chose an invalid model name.'
printf 'RESOLVED_MODEL=%s\n' "$resolved" >> "$deploy/proxy.settings"
note "Agentic Memora uses the chat model $resolved ($model)."

release_id=$( { printf '%s\n' "$memora_commit"; cd -- "$deploy" && cat requirements.lock "${programs[@]}"; } | sha256sum | cut -c1-16)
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
       curl -fsS --max-time 15 http://127.0.0.1:8096/health >/dev/null 2>&1; then return 0; fi
    sleep 2
  done
  return 1
}
forget_staged_keys() { rm -f -- "${deploy:?}/router-api-key" "${deploy:?}/backend-keys"; }
if [[ $rotate_keys == false && -f $etc/installed && $(fingerprint) == "$(cat "$etc/installed")" ]] &&
   health_tries=1 healthy; then
  forget_staged_keys
  echo 'Agentic Memora is current and healthy; nothing to do.'
  exit 0
fi

# --- packages and accounts --------------------------------------------------
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
  ca-certificates curl git openssl python3 python3-venv build-essential cmake ninja-build
for account in agentic-memora agentic-memora-proxy agentic-memora-gateway agentic-memora-embedding; do
  id "$account" >/dev/null 2>&1 || useradd --system --user-group --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin "$account"
done
install -d -m 0755 "$opt" "$opt/releases" "$sbin_dir"
install -d -m 0700 "$state"
install -d -m 0711 "$etc"
install -d -m 0700 -o agentic-memora -g agentic-memora "$home"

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
  src=$(mktemp -d "${TMPDIR:-/tmp}/agentic-memora-src.XXXXXX")
  checkout "$src" https://github.com/agentic-box/memora.git "$memora_ref" "$memora_commit"
  # Services read it as other accounts. pyproject.toml has the version.
  ( umask 022
    mkdir -p "$release/osr" "$release/server"
    cp -R -- "$src/memora" "$src/pyproject.toml" "$src/LICENSE" "$release/server/"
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
  src=$(mktemp -d "${TMPDIR:-/tmp}/agentic-memora-llama.XXXXXX")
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
install -d -m 0750 -o root -g agentic-memora-embedding "$embedding_dir"
model_ok() { printf '%s  %s\n' "$embedding_file_sha256" "$1" | sha256sum -c --quiet - >/dev/null 2>&1; }
if ! model_ok "$embedding_dir/$embedding_file"; then
  note "Downloading $embedding_file (639 MB)."
  curl -fL --retry 3 -o "$embedding_dir/$embedding_file.part" "$embedding_file_url" || die "Could not download $embedding_file_url."
  model_ok "$embedding_dir/$embedding_file.part" ||
    { rm -f -- "${embedding_dir:?}/${embedding_file:?}.part"; die "$embedding_file does not match its pinned SHA-256."; }
  mv -f -- "$embedding_dir/$embedding_file.part" "$embedding_dir/$embedding_file"
fi
chown root:agentic-memora-embedding "$embedding_dir/$embedding_file"
chmod 0640 "$embedding_dir/$embedding_file"

# --- set aside what changes, then change it ----------------------------------
etc_files=(server.env gateway.env embedding.env proxy.settings router-api-key backend-keys settings installed
  clients.json server-key openwebui-key)
existing=false copied=false
[[ ! -L $opt/current ]] || existing=true
previous=$(readlink "$opt/current" || true)
install -d -m 0700 "$backup"
for file in "${etc_files[@]}"; do [[ ! -f $etc/$file ]] || cp -a -- "$etc/$file" "$backup/$file"; done
for unit in "${units[@]}"; do [[ ! -f $unit_dir/$unit.service ]] || cp -a -- "$unit_dir/$unit.service" "$backup/"; done

rollback() {
  local ok=true file unit
  trap - EXIT
  systemctl stop "${units[@]/%/.service}" >/dev/null 2>&1 || true
  if ! $existing; then
    # A first install has nothing to go back to; the next run starts over.
    systemctl disable "${units[@]/%/.service}" >/dev/null 2>&1 || true
    rm -f -- "${opt:?}/current" "${etc:?}/installed"
    rm -rf -- "${state:?}/rollback"
    note 'Agentic Memora was not installed. Fix the cause above and run the provisioner again with --reconfigure.'
    return
  fi
  note 'Agentic Memora setup failed; restoring the previous installation.'
  for file in "${etc_files[@]}"; do
    if [[ -f $backup/$file ]]; then cp -a -- "$backup/$file" "$etc/$file" || ok=false; else rm -f -- "${etc:?}/${file:?}"; fi
  done
  for unit in "${units[@]}"; do
    if [[ -f $backup/$unit.service ]]; then cp -a -- "$backup/$unit.service" "$unit_dir/" || ok=false; fi
  done
  ln -sfn -- "$previous" "$opt/current" || ok=false
  if $copied; then
    { rm -rf -- "${home:?}/stores" && { [[ ! -d $backup/stores ]] || cp -a -- "$backup/stores" "$home/stores"; }; } || ok=false
  fi
  systemctl daemon-reload || ok=false
  systemctl restart "${units[@]/%/.service}" || ok=false
  if $ok && healthy; then
    rm -rf -- "${state:?}/rollback"
    note "The previous Agentic Memora (${previous##*/}) is running again."
  else
    note "The previous Agentic Memora did not come back either; what was set aside is kept in $backup.
Inspect journalctl -u 'agentic-memora-*'."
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
  note "Replacing the server's internal key and Open WebUI's key (agent keys are not affected)."
  rm -f -- "${etc:?}/server-key" "${etc:?}/openwebui-key"
fi
for name in server-key openwebui-key; do
  [[ -s $etc/$name ]] || openssl rand -hex 32 | put 0600 root:root "$etc/$name"
done

# The embedding server, tested before the running service stops.
printf 'AGENTIC_MEMORA_EMBEDDING_THREADS=%s\n' "$(nproc)" | put 0644 root:root "$etc/embedding.env"
install -m 0644 "$deploy/agentic-memora-embedding.service" "$unit_dir/agentic-memora-embedding.service"
systemctl daemon-reload
systemctl enable agentic-memora-embedding.service
systemctl restart agentic-memora-embedding.service
for (( _ = 0; _ < health_tries; _++ )); do
  curl -fsS --max-time 2 http://127.0.0.1:8766/health >/dev/null 2>&1 && break
  sleep 2
done
size=$(curl -fsS --max-time 120 -H 'Content-Type: application/json' \
  -d '{"model": "qwen3-embedding-0.6b", "input": ["Agentic Memora setup check"], "encoding_format": "float"}' \
  http://127.0.0.1:8766/v1/embeddings | python3 -c 'import json, sys; print(len(json.load(sys.stdin)["data"][0]["embedding"]))') || size=no
[[ $size == 1024 ]] || die "The local embedding model returned $size values instead of 1024. Inspect journalctl -u agentic-memora-embedding."

if $existing; then
  note "Changing Agentic Memora from ${previous##*/} to $release_id; the databases are copied first."
  systemctl stop agentic-memora-gateway.service agentic-memora-server.service agentic-memora-proxy.service
  [[ ! -d $home/stores ]] || cp -a -- "$home/stores" "$backup/stores"
  copied=true
fi

# The chat client outlasts the proxy, which ends a silent request at the
# router's read timeout (an hour for Kindi); the gateway outlasts both.
{
  printf 'HOME=%s\nAGENTIC_MEMORA_STORES=%s/stores\n' "$home" "$home"
  printf 'AGENTIC_MEMORA_SERVER_KEY=%s\n' "$(<"$etc/server-key")"
  printf 'AGENTIC_MEMORA_CHAT_MODEL=%s\nAGENTIC_MEMORA_CHAT_TIMEOUT=%s\n' "$model" "$((kindi_timeout * 2))"
} | put 0600 root:root "$etc/server.env"
printf 'AGENTIC_MEMORA_SERVER_KEY=%s\nAGENTIC_MEMORA_GATEWAY_UPSTREAM_TIMEOUT=%s\n' "$(<"$etc/server-key")" "$((kindi_timeout * 2 + 120))" |
  put 0600 root:root "$etc/gateway.env"
for file in proxy.settings router-api-key backend-keys; do put 0640 root:agentic-memora-proxy "$etc/$file" < "$deploy/$file"; done
ln -sfn -- "releases/$release_id" "$opt/current"
install -m 0755 /dev/stdin "$sbin_dir/agentic-memora-clients" <<WRAPPER
#!/bin/sh
exec /usr/bin/python3 -I $opt/current/osr/agentic-memora-clients "\$@"
WRAPPER
AGENTIC_MEMORA_ETC=$etc "$sbin_dir/agentic-memora-clients" import-key openwebui "$etc/openwebui-key" --per-user
for unit in "${units[@]}"; do install -m 0644 "$deploy/$unit.service" "$unit_dir/$unit.service"; done
systemctl daemon-reload
systemctl enable "${units[@]/%/.service}"
systemctl restart agentic-memora-proxy.service agentic-memora-server.service agentic-memora-gateway.service
healthy || die "Agentic Memora did not become healthy. Inspect journalctl -u 'agentic-memora-*'."
AGENTIC_MEMORA_SERVER_KEY=$(<"$etc/server-key") "$release/venv/bin/python" "$release/osr/agentic-memora-check.py"
printf 'AGENTIC_MEMORA_MODEL=%s\n' "${AGENTIC_MEMORA_MODEL:-}" | put 0600 root:root "$etc/settings"
fingerprint | put 0600 root:root "$etc/installed"
trap - EXIT
rm -rf -- "${state:?}/rollback"
forget_staged_keys
# The running release and the one before it stay.
for old in "$opt"/releases/*; do
  [[ ${old##*/} == "$release_id" || $old == "$opt/$previous" ]] || rm -rf -- "${opt:?}/releases/${old##*/}"
done
printf 'Agentic Memora is healthy (%s, release %s).\n' "$memora_ref" "$release_id"
