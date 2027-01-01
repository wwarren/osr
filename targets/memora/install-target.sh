#!/usr/bin/env bash
# Run as root inside the dedicated Memora LXC. provision-lxc.sh pushes the
# application, units and settings to the deploy directory before calling it.
#
# A rerun with the same files and settings changes nothing. Otherwise the new
# release is built beside the running one; then the service stops, its data is
# copied and the release link moves. Any failure after that restores the link,
# data, configuration and units, and starts them again.
set -Eeuo pipefail
umask 077

# Test hooks: the tests point these into a temporary tree.
deploy=${MEMORA_DEPLOY_DIR:-/root/memora-deploy}
opt=${MEMORA_OPT:-/opt/osr-memora}
etc=${MEMORA_ETC:-/etc/osr-memora}
state=${MEMORA_TARGET_STATE:-/var/lib/osr-memora-target}
data=${MEMORA_DATA:-/var/lib/osr-memora}
unit_dir=${MEMORA_UNIT_DIR:-/etc/systemd/system}
sbin_dir=${MEMORA_SBIN_DIR:-/usr/local/sbin}
embedding_dir=${MEMORA_EMBEDDING_DIR:-/var/lib/osr-memora-embedding}
llama_dir=$opt/llama
cpuinfo=${MEMORA_CPUINFO:-/proc/cpuinfo}
health_tries=${MEMORA_HEALTH_TRIES:-60}

# Microsoft Memora, used as a library. It has no releases or package: this is
# the commit services/memora/osr_memora/engine.py is tested against.
memora_url=https://github.com/microsoft/Memora.git
memora_commit=dec3f8f2444eace7004fc084abe1be9f3d88270e

# The local embedding model and its server: the pins of targets/honcho
# (tests/test-repo.sh keeps them equal).
llama_ref=v1.2.0
llama_commit=7b923e60af99239b876f33c192b736623ab573cf
embedding_file=Qwen3-Embedding-0.6B-Q8_0.gguf
embedding_file_url=${MEMORA_EMBEDDING_FILE_URL:-https://huggingface.co/Qwen/Qwen3-Embedding-0.6B-GGUF/resolve/370f27d7550e0def9b39c1f16d3fbaa13aa67728/Qwen3-Embedding-0.6B-Q8_0.gguf}
embedding_file_sha256=${MEMORA_EMBEDDING_FILE_SHA256:-06507c7b42688469c4e7298b0a1e16deff06caf291cf0a5b278c308249c3e439}

services=(osr-memora-proxy osr-memora)
all_units=(osr-memora-embedding "${services[@]}")
die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
note() { printf '%s\n' "$*" >&2; }

if [[ ${1:-} == --help ]]; then
  cat <<'USAGE'
Usage: bash install-target.sh

Run as root inside an existing Memora CT after targets/memora/provision-lxc.sh
staged its files. ROUTER_URL is required. Settings, kept between runs when
unset (set and empty: the default):
  MEMORA_MODEL                   OSR tier or chat model (default small)
  MEMORA_STRUCTURED_OUTPUT_MODE  json_schema (default) or json_object
  MEMORA_SKIP_CHAT_PROBE         true skips the check that the model answers in JSON
  MEMORA_QUERY_THRESHOLD         similarity a memory needs to be found (0.4)
  MEMORA_UPDATE_THRESHOLD        and to be considered for an update (0.8)
MEMORA_ROTATE_KEYS=true replaces Open WebUI's key.
USAGE
  exit 0
fi
[[ $(id -u) == 0 ]] || die 'Run as root in the Memora CT.'

# --- settings ---------------------------------------------------------------
# Parsed, never sourced; only these names are read back.
kept_names=(MEMORA_MODEL MEMORA_STRUCTURED_OUTPUT_MODE MEMORA_SKIP_CHAT_PROBE MEMORA_QUERY_THRESHOLD MEMORA_UPDATE_THRESHOLD)
if [[ -f $etc/settings ]]; then
  while IFS='=' read -r key value; do
    [[ " ${kept_names[*]} " == *" $key "* && -z ${!key+set} ]] || continue
    printf -v "$key" '%s' "$value"
  done < "$etc/settings"
fi
router_url=${ROUTER_URL:-}
kindi_timeout=${KINDI_READ_TIMEOUT_SECONDS:-3600}
# "fast" is what the small tier was called before.
[[ ${MEMORA_MODEL:-} != fast ]] || MEMORA_MODEL=small
model=${MEMORA_MODEL:-small}
output_mode=${MEMORA_STRUCTURED_OUTPUT_MODE:-json_schema}
skip_probe=${MEMORA_SKIP_CHAT_PROBE:-false}
rotate_keys=${MEMORA_ROTATE_KEYS:-false}
[[ $router_url =~ ^https?://[A-Za-z0-9][A-Za-z0-9.-]*(:[0-9]{1,5})?$ ]] || die 'ROUTER_URL must look like http://host:port.'
[[ $kindi_timeout =~ ^[1-9][0-9]{0,4}$ ]] || die 'Invalid KINDI_READ_TIMEOUT_SECONDS.'
[[ $model =~ ^[A-Za-z0-9][A-Za-z0-9._:/+-]*$ ]] || die 'Invalid MEMORA_MODEL.'
[[ $output_mode =~ ^json_(schema|object)$ ]] || die 'MEMORA_STRUCTURED_OUTPUT_MODE is json_schema or json_object.'
[[ $skip_probe =~ ^(true|false)$ ]] || die 'MEMORA_SKIP_CHAT_PROBE is true or false.'
for name in MEMORA_QUERY_THRESHOLD MEMORA_UPDATE_THRESHOLD; do
  [[ ${!name:-} =~ ^(0(\.[0-9]{1,4})?|1(\.0{1,4})?)?$ ]] || die "$name is a number from 0 to 1."
done
[[ $rotate_keys =~ ^(true|false)$ ]] || die 'MEMORA_ROTATE_KEYS is true or false.'
sources=(app.tar requirements.lock memora-proxy.py direct_dispatch.py)
for file in "${sources[@]}" memora.env router-api-key "${all_units[@]/%/.service}"; do
  [[ -s $deploy/$file ]] || die "Missing $deploy/$file."
done
[[ -f $deploy/backend-keys ]] || die "Missing $deploy/backend-keys."

exec {lock_fd}>"${MEMORA_LOCK:-/run/lock/osr-memora-target.lock}"
flock -n "$lock_fd" || die 'Another run of this installer is in progress.'
backup=$state/rollback
if [[ -e $backup ]]; then
  die "Rollback data of an earlier run remains in $backup: that rollback did not complete.
It holds the configuration, keys and units from before that run and, in data, the memories. See 'When a rollback
does not complete' in targets/memora/README.md. Remove the directory when the service is healthy, then run this
again. Nothing was changed by this run."
fi

release_id=$({ printf '%s\n' "$memora_commit"; cd "$deploy" && cat "${sources[@]}"; } | sha256sum | cut -c1-16)
release=$opt/releases/$release_id
fingerprint() {
  local file name
  printf 'release=%s\nrouter=%s|%s\nllama=%s\nembedding=%s\n' "$release_id" "$router_url" "$kindi_timeout" \
    "$llama_commit" "$embedding_file_sha256"
  for name in "${kept_names[@]}"; do printf '%s=%s\n' "$name" "${!name:-}"; done
  for file in memora.env install-target.sh router-api-key backend-keys "${all_units[@]/%/.service}"; do
    sha256sum < "$deploy/$file"
  done
}
healthy() {
  local _
  for (( _ = 0; _ < health_tries; _++ )); do
    if curl -fsS --max-time 5 http://127.0.0.1:8095/health >/dev/null 2>&1 &&
       curl -fsS --max-time 5 http://127.0.0.1:8765/healthz >/dev/null 2>&1 &&
       curl -fsS --max-time 5 http://127.0.0.1:8766/health >/dev/null 2>&1; then return 0; fi
    sleep 2
  done
  return 1
}
# Both model servers, asked as the service asks them.
check_models() {
  MEMORA_MODEL=$model MEMORA_STRUCTURED_OUTPUT_MODE=$output_mode MEMORA_CHAT_TIMEOUT=$(( kindi_timeout + 300 )) \
    "$1/venv/bin/python" -m osr_memora.check models
}
if [[ $rotate_keys == false && -f $etc/installed && $(fingerprint) == "$(cat "$etc/installed")" ]] &&
   health_tries=1 healthy && { [[ $skip_probe == true ]] || check_models "$opt/current" >/dev/null 2>&1; }; then
  rm -f -- "$deploy/router-api-key" "$deploy/backend-keys"
  echo 'The Memora service is current and healthy; nothing to do.'
  exit 0
fi

# --- packages and accounts --------------------------------------------------
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
  ca-certificates curl git openssl python3 python3-venv build-essential cmake ninja-build
for account in osr-memora osr-memora-proxy osr-memora-embedding; do
  id "$account" >/dev/null 2>&1 || useradd --system --user-group --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin "$account"
done
install -d -m 0755 "$opt" "$opt/releases" "$sbin_dir"
install -d -m 0700 "$state"
install -d -m 0751 "$etc"

# --- the chat model, before anything is built ---------------------------------
# The proxy alone reads the router's inventory and contacts the model servers.
# The model it finds is kept until the next upgrade or reconfigure.
{
  printf 'ROUTER_URL=%s\nMEMORA_MODEL=%s\nMEMORA_STRUCTURED_OUTPUT_MODE=%s\n' "$router_url" "$model" "$output_mode"
  printf 'MEMORA_SKIP_CHAT_PROBE=%s\nKINDI_READ_TIMEOUT_SECONDS=%s\n' "$skip_probe" "$kindi_timeout"
} > "$deploy/proxy.settings"
resolved=$(KINDI_READ_TIMEOUT_SECONDS=$kindi_timeout python3 "$deploy/memora-proxy.py" --probe "$deploy") ||
  die 'No chat model for Memora (reason above). Nothing was changed.'
[[ $resolved =~ ^[A-Za-z0-9][A-Za-z0-9._:/+-]*$ ]] || die 'The proxy selected an invalid model name.'
printf 'RESOLVED_MODEL=%s\n' "$resolved" >> "$deploy/proxy.settings"
note "Memora uses the chat model $resolved, for $model."

# --- the new release, beside the running one ---------------------------------
if [[ ! -f $release/.complete ]]; then
  rm -rf -- "$release"
  # Services read it as other accounts.
  ( umask 022
    mkdir -p "$release/app" "$release/proxy"
    tar -xf "$deploy/app.tar" -C "$release/app" --no-same-owner
    install -m 0644 "$deploy/memora-proxy.py" "$deploy/direct_dispatch.py" "$release/proxy/"
    git init -q "$release/memora"
    git -C "$release/memora" fetch -q --depth 1 "$memora_url" "$memora_commit"
    git -C "$release/memora" checkout -q --detach FETCH_HEAD
    [[ $(git -C "$release/memora" rev-parse HEAD) == "$memora_commit" ]] ||
      die "Memora's repository did not return commit $memora_commit; refusing to use it."
    [[ -f $release/memora/src/memora/core/memory.py ]] || die 'The Memora checkout is incomplete.'
    python3 -m venv "$release/venv"
    "$release/venv/bin/python" -m pip install --quiet --no-cache-dir --disable-pip-version-check --require-hashes --no-deps \
      -r "$deploy/requirements.lock"
    site=$("$release/venv/bin/python" -c 'import sysconfig; print(sysconfig.get_path("purelib"))')
    printf '%s\n' "$release/app" "$release/memora/src" > "$site/osr-memora.pth"
    "$release/venv/bin/python" -m compileall -q "$release/app" "$release/memora/src"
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
mapfile -t llama_cpu_flags < <(cpu_flags)
llama_build="$llama_commit ${llama_cpu_flags[*]}"
if [[ ! -x $llama_dir/bin/llama-server || $(cat "$llama_dir/build-info" 2>/dev/null) != "$llama_build" ]]; then
  note "Building llama.cpp $llama_ref (llama-server for the CPU) for the local embedding model; this takes a few minutes."
  llama_src=$(mktemp -d "${TMPDIR:-/tmp}/osr-memora-llama.XXXXXX")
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
install -d -m 0750 -o root -g osr-memora-embedding "$embedding_dir"
model_ok() { printf '%s  %s\n' "$embedding_file_sha256" "$1" | sha256sum -c --quiet - >/dev/null 2>&1; }
if ! model_ok "$embedding_dir/$embedding_file"; then
  note "Downloading $embedding_file (639 MB)."
  curl -fL --retry 3 -o "$embedding_dir/$embedding_file.part" "$embedding_file_url" || die "Could not download $embedding_file_url."
  model_ok "$embedding_dir/$embedding_file.part" ||
    { rm -f -- "$embedding_dir/$embedding_file.part"; die "$embedding_file does not match its pinned SHA-256."; }
  mv -f -- "$embedding_dir/$embedding_file.part" "$embedding_dir/$embedding_file"
fi
chown root:osr-memora-embedding "$embedding_dir/$embedding_file"
chmod 0640 "$embedding_dir/$embedding_file"
chmod 0755 "$llama_dir" "$llama_dir/bin"

# --- set aside what changes, then change it ----------------------------------
etc_files=(memora.env site.env proxy.settings router-api-key backend-keys embedding.env settings installed clients.json openwebui-key)
existing=false copied=false
[[ ! -L $opt/current ]] || existing=true
previous=$(readlink "$opt/current" || true)
install -d -m 0700 "$backup"
for file in "${etc_files[@]}"; do [[ ! -f $etc/$file ]] || cp -a -- "$etc/$file" "$backup/$file"; done
for unit in "${all_units[@]}"; do [[ ! -f $unit_dir/$unit.service ]] || cp -a -- "$unit_dir/$unit.service" "$backup/"; done

rollback() {
  local ok=true file unit
  trap - EXIT
  systemctl stop "${services[@]/%/.service}" osr-memora-embedding.service >/dev/null 2>&1 || true
  if ! $existing; then
    # A first install has nothing to go back to; the next run starts over.
    systemctl disable "${all_units[@]/%/.service}" >/dev/null 2>&1 || true
    rm -f -- "$opt/current" "$etc/installed"
    rm -rf -- "$backup"
    note 'The Memora service was not installed. Fix the cause above and run the provisioner again with --reconfigure.'
    return
  fi
  note 'Memora setup failed; restoring the previous installation.'
  for file in "${etc_files[@]}"; do
    if [[ -f $backup/$file ]]; then cp -a -- "$backup/$file" "$etc/$file" || ok=false; else rm -f -- "${etc:?}/$file"; fi
  done
  for unit in "${all_units[@]}"; do cp -a -- "$backup/$unit.service" "$unit_dir/" || ok=false; done
  ln -sfn -- "$previous" "$opt/current" || ok=false
  if $copied; then
    { rm -rf -- "${data:?}" && cp -a -- "$backup/data" "$data"; } || ok=false
  fi
  systemctl daemon-reload || ok=false
  systemctl restart "${all_units[@]/%/.service}" || ok=false
  if $ok && healthy; then
    rm -rf -- "$backup"
    note "The previous Memora service (${previous##*/}) is running again."
  else
    note "The previous Memora service did not come back either; what was set aside is kept in $backup.
Inspect journalctl -u 'osr-memora*'."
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
put 0644 root:root "$etc/memora.env" < "$deploy/memora.env"
{
  printf 'MEMORA_MODEL=%s\nMEMORA_STRUCTURED_OUTPUT_MODE=%s\n' "$model" "$output_mode"
  # The proxy ends a request that gets no answer; the service waits for it.
  printf 'MEMORA_CHAT_TIMEOUT=%s\n' "$(( kindi_timeout + 300 ))"
  for name in MEMORA_QUERY_THRESHOLD MEMORA_UPDATE_THRESHOLD; do
    [[ -z ${!name:-} ]] || printf '%s=%s\n' "$name" "${!name}"
  done
} | put 0644 root:root "$etc/site.env"
for name in proxy.settings router-api-key backend-keys; do
  put 0640 root:osr-memora-proxy "$etc/$name" < "$deploy/$name"
done
if [[ $rotate_keys == true ]]; then
  note "Replacing Open WebUI's key (agent keys are not affected)."
  rm -f -- "$etc/openwebui-key"
fi
[[ -s $etc/openwebui-key ]] || openssl rand -hex 32 | put 0600 root:root "$etc/openwebui-key"
install -m 0755 /dev/stdin "$sbin_dir/memora-clients" <<WRAPPER
#!/bin/sh
exec $opt/current/venv/bin/python -m osr_memora.clients "\$@"
WRAPPER
printf 'MEMORA_EMBEDDING_THREADS=%s\n' "$(nproc)" | put 0644 root:root "$etc/embedding.env"

if $existing; then
  note "Upgrading the Memora service from ${previous##*/} to $release_id; its data is copied first."
  systemctl stop osr-memora.service
  if [[ -d $data ]]; then
    cp -a -- "$data" "$backup/data.part"
    mv -- "$backup/data.part" "$backup/data"
    copied=true
  fi
fi
ln -sfn -- "releases/$release_id" "$opt/current"
"$sbin_dir/memora-clients" import-key openwebui "$etc/openwebui-key"
for unit in "${all_units[@]}"; do install -m 0644 "$deploy/$unit.service" "$unit_dir/$unit.service"; done
systemctl daemon-reload
systemctl enable "${all_units[@]/%/.service}"
systemctl restart "${all_units[@]/%/.service}"
healthy || die "The Memora service did not become healthy. Inspect journalctl -u 'osr-memora*'."
[[ $skip_probe == true ]] || check_models "$release"
"$release/venv/bin/python" -m osr_memora.check service < "$etc/openwebui-key"

for name in "${kept_names[@]}"; do printf '%s=%s\n' "$name" "${!name:-}"; done | put 0600 root:root "$etc/settings"
fingerprint | put 0600 root:root "$etc/installed"
trap - EXIT
rm -rf -- "$backup"
rm -f -- "$deploy/router-api-key" "$deploy/backend-keys"
# The running release and the one before it stay.
for old in "$opt"/releases/*; do
  [[ ${old##*/} == "$release_id" || $old == "$opt/$previous" ]] || rm -rf -- "$old"
done
printf 'The Memora service is healthy (release %s).\n' "$release_id"
