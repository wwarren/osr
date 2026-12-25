#!/usr/bin/env bash
# install-target.sh: helpers and the dry run, then whole runs as root against a
# fake gitea binary (accounts, tokens and the migrate step kept in a state
# directory), stubbed systemctl/runuser and a fake Gitea API (curl). Nothing is
# installed or started.
set -Eeuo pipefail
exec </dev/null
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
script=$here/install-target.sh
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
passed=0
pass() { passed=$((passed + 1)); printf 'PASS %s\n' "$1"; }
tmp=$(mktemp -d "${TMPDIR:-/tmp}/gitea-target-test.XXXXXX")
cleanup() { [[ $tmp == "${TMPDIR:-/tmp}"/gitea-target-test.* ]] && rm -rf -- "$tmp"; }
trap cleanup EXIT

bash -n "$script" || fail 'shell syntax'

# --- helpers --------------------------------------------------------------------
# shellcheck disable=SC1090
source <(awk '/^# Install helpers/{c=1;next} /^# End install helpers\./{c=0} c' "$script")
for helper in valid_username valid_email app_ini install_locked token_from_output root_url version_newer ini_value user_listed write_secret; do
  declare -F "$helper" >/dev/null || fail "helper extraction failed: $helper"
done
valid_username osr-router && valid_username gitea-admin || fail 'valid names refused'
for bad in admin Admin api -x 'two words' a; do
  if valid_username "$bad"; then fail "accepted user name '$bad'"; fi
done
valid_email 'a.b@192.0.2.75.local' || fail 'a .local address was refused'
if valid_email 'nobody@'; then fail 'accepted a bad email'; fi
# app_ini reads these globals.
# shellcheck disable=SC2034
GITEA_SERVICE_USER=gitea GITEA_WORK_DIR=/var/lib/gitea GITEA_PORT=3000
ini=$(app_ini 192.0.2.75 sk it jw)
for line in 'INSTALL_LOCK = true' 'DISABLE_REGISTRATION = true' 'ROOT_URL = http://192.0.2.75:3000/' \
            'DB_TYPE = sqlite3' 'SECRET_KEY = sk' 'INTERNAL_TOKEN = it' 'JWT_SECRET = jw' 'REQUIRE_SIGNIN_VIEW = true'; do
  grep -qxF "$line" <<< "$ini" || fail "app.ini lacks: $line"
done
printf '%s\n' "$ini" > "$tmp/app.ini"
install_locked "$tmp/app.ini" || fail 'a locked app.ini was not recognised'
[[ $(ini_value "$tmp/app.ini" database DB_TYPE) == sqlite3 && $(ini_value "$tmp/app.ini" database PATH) == /var/lib/gitea/data/gitea.db ]] || fail 'ini_value'
[[ -z $(ini_value "$tmp/app.ini" server DB_TYPE) ]] || fail 'ini_value read another section'
version_newer 28.10.0 28.9.0 && version_newer 28.0.0 1.27.3 || fail 'version_newer'
if version_newer 28.2.0 28.2.0 || version_newer 28.2.0 28.5.0; then fail 'version_newer: same or older'; fi
[[ $(root_url "$tmp/app.ini") == http://192.0.2.75:3000 ]] || fail "root_url: $(root_url "$tmp/app.ini")"
printf '[security]\nINSTALL_LOCK = false\n' > "$tmp/app.ini"
if install_locked "$tmp/app.ini"; then fail 'an unlocked app.ini counted as locked'; fi
tok=0123456789abcdef0123456789abcdef01234567
[[ $(printf '%s\n' "$tok" | token_from_output) == "$tok" ]] || fail 'raw token'
[[ $(printf 'Access token was successfully created: %s\n' "$tok" | token_from_output) == "$tok" ]] || fail 'token message'
if printf 'error\n' | token_from_output >/dev/null; then fail 'no token was accepted'; fi
users=$'ID   Username       Email   IsActive IsAdmin 2FA\n1    gitea-admin    a@b.c   true     true    false'
user_listed gitea-admin <<< "$users" || fail 'user_listed missed a user'
if user_listed osr-router <<< "$users"; then fail 'user_listed invented a user'; fi
if user_listed Username <<< "$users"; then fail 'the header counted as a user'; fi
pass 'helpers: names, app.ini, the lock, ROOT_URL, token output and the user list'

out=$(bash "$script" --dry-run) || fail 'dry run'
[[ $out == *'INSTALL_LOCK, registration off'* && $out == *'write:repository,write:user token'* ]] || fail "dry run: $out"
for bad in GITEA_ROUTER_USER=admin GITEA_SITE_ADMIN=osr-router GITEA_SITE_ADMIN_EMAIL=nope GITEA_VERSION=latest; do
  if env "$bad" bash "$script" --dry-run >/dev/null 2>&1; then fail "accepted $bad"; fi
done
pass 'the dry run plans the setup; reserved or clashing names and bad emails are refused'

if (( EUID != 0 )); then
  printf 'SKIP end-to-end cases (install-target.sh needs root; helpers above were tested)\n'
  printf '%s Gitea target install cases passed. Nothing was installed.\n' "$passed"
  exit 0
fi

# --- whole runs -------------------------------------------------------------------
bin=$tmp/bin; state=$tmp/state; log=$tmp/calls.log
mkdir -p "$bin" "$state"
export FAKE_STATE=$state FAKE_LOG=$log
stub() { printf '#!/usr/bin/env bash\necho "%s $*" >> "%s"\n%s\n' "$1" "$log" "$2" > "$bin/$1"; chmod +x "$bin/$1"; }
stub runuser 'while [[ $1 != -- ]]; do shift; done; shift; exec "$@"'
stub id '[[ $1 == gitea ]]'
stub chown 'exit 0'
stub sleep 'exit 0'
stub hostname '[[ $1 == -I ]] && echo "192.0.2.75 fd00::75"'
stub install 'a=(); while (( $# )); do case $1 in -o|-g) shift 2;; *) a+=("$1"); shift;; esac; done; exec /usr/bin/install "${a[@]}"'
stub systemctl 'case $1 in stop) rm -f "$FAKE_STATE/running" ;; start|restart) [[ -n ${FAKE_NO_START:-} ]] || touch "$FAKE_STATE/running" ;; esac; exit 0'
# gitea: generate secret, migrate, admin user list/create/generate-access-token.
cat > "$bin/gitea" <<'EOF'
#!/usr/bin/env bash
version=28.2.0
if [[ $1 == --version ]]; then echo "gitea version $version built with GNU Make"; exit 0; fi
echo "gitea $*" >> "$FAKE_LOG"
args=()
while (( $# )); do case $1 in --config|--work-path) shift 2 ;; *) args+=("$1"); shift ;; esac; done
set -- "${args[@]}"
users=$FAKE_STATE/users
case "$1 $2 $3" in
  "generate secret "*) printf 'secret-%s-%s\n' "$3" "$RANDOM" ;;
  migrate*) touch "$FAKE_STATE/migrated"
    [[ -z ${FAKE_DB:-} ]] || echo "schema of $version" > "$FAKE_DB"
    [[ $version != "${FAKE_MIGRATE_FAIL:-}" ]] || exit 1 ;;
  "admin user list")
    printf 'ID   Username   Email   IsActive IsAdmin 2FA\n'
    if [[ -f $users ]]; then cat "$users"; fi ;;
  "admin user create")
    shift 3; name='' admin=false
    while (( $# )); do case $1 in --username) name=$2; shift ;; --admin) admin=true ;; esac; shift; done
    grep -q " $name " "$users" 2>/dev/null && { echo "user already exists [name: $name]" >&2; exit 1; }
    printf '%s %s x@y.z true %s false\n' "$(( $(wc -l < "$users" 2>/dev/null || echo 0) + 1 ))" "$name" "$admin" >> "$users" ;;
  "admin user generate-access-token")
    token=$(printf '%040x' "$(( $(date +%s%N) % 99999999 ))" | tail -c 40)
    echo "$token" >> "$FAKE_STATE/tokens"
    if [[ " $* " == *" --raw "* ]]; then echo "$token"; else echo "Access token was successfully created: $token"; fi ;;
  *) echo "fake gitea: unexpected $*" >&2; exit 2 ;;
esac
EOF
chmod +x "$bin/gitea"
# curl: Gitea answers while "running". REQUIRE_SIGNIN_VIEW is on, so anonymous
# /api/v1 calls (version included) fail and only /api/healthz is open;
# /api/v1/user checks the token.
cat > "$bin/curl" <<'EOF'
#!/usr/bin/env bash
echo "curl $*" >> "$FAKE_LOG"
out=/dev/stdout prev=''
for a; do [[ $prev != -o ]] || out=$a; prev=$a; done
case ${*: -1} in
  https://github.com/go-gitea/gitea/releases/download/v28.5.0/*.sha256)
    [[ -e $FAKE_STATE/running ]] || echo 'downloaded while stopped' >> "$FAKE_LOG"
    echo "${FAKE_SUM:-$(sha256sum < "$FAKE_NEW" | cut -d' ' -f1)}  gitea-28.5.0"; exit ;;
  https://github.com/go-gitea/gitea/releases/download/v28.5.0/*) cp "$FAKE_NEW" "$out"; exit ;;
  https://*) exit 22 ;;
esac
[[ -e $FAKE_STATE/running ]] || exit 7
if [[ -n ${FAKE_SICK:-} && $("$GITEA_BIN" --version) == *" $FAKE_SICK "* ]]; then exit 22; fi
hdr=''
while (( $# )); do
  [[ $1 == -H && $2 == @* ]] && hdr=$(cat "${2#@}")
  url=$1; shift
done
case $url in
  */api/healthz) exit 0 ;;
  */api/v1/user) token=${hdr#Authorization: token }; grep -qx "$token" "$FAKE_STATE/tokens" 2>/dev/null || exit 22 ;;
  *) exit 22 ;;
esac
EOF
chmod +x "$bin/curl"

etc=$tmp/etc/gitea; target=$tmp/etc/gitea-target; work=$tmp/var/lib/gitea
guest() {
  env PATH="$bin:$PATH" GITEA_BIN="$bin/gitea" GITEA_CONF_DIR="$etc" GITEA_WORK_DIR="$work" \
    GITEA_TARGET_ETC="$target" HEALTH_TIMEOUT=2 "$@" bash "$script" 2>&1
}
reset() { rm -rf -- "${tmp:?}/etc" "${tmp:?}/var" "${state:?}"/*; : > "$log"; mkdir -p "$etc"; }

reset
out=$(guest) || fail "fresh setup: $out"
grep -qx 'INSTALL_LOCK = true' "$etc/app.ini" && grep -qx 'DISABLE_REGISTRATION = true' "$etc/app.ini" || fail 'app.ini not locked'
grep -qx 'ROOT_URL = http://192.0.2.75:3000/' "$etc/app.ini" || fail 'ROOT_URL is not the CT address'
grep -q '^SECRET_KEY = secret-SECRET_KEY-' "$etc/app.ini" || fail 'secrets were not generated'
[[ $(stat -c %a "$etc/app.ini") == 640 ]] || fail 'app.ini mode'
migrate_line=$(grep -n 'gitea .*migrate' "$log" | cut -d: -f1 | head -n1)
restart_line=$(grep -n 'systemctl restart gitea.service' "$log" | cut -d: -f1 | head -n1)
(( migrate_line < restart_line )) || fail 'the database was not migrated before the start'
grep -q 'admin user create --admin --username gitea-admin .*--must-change-password=true' "$log" || fail 'administrator'
grep -q 'admin user create --username osr-router .*--random-password --must-change-password=false' "$log" || fail 'router account'
grep -q 'generate-access-token --username osr-router .*--scopes write:repository,write:user --raw' "$log" || fail 'token scopes'
[[ $(< "$target/router-token") =~ ^[0-9a-f]{40}$ ]] || fail 'token file'
[[ $(< "$target/url") == http://192.0.2.75:3000 && $(< "$target/router-user") == osr-router ]] || fail 'url/router-user'
[[ $(< "$target/admin-user") == gitea-admin && -s $target/admin-password ]] || fail 'admin files'
for f in url admin-user admin-password router-user router-token; do
  [[ $(stat -c %a "$target/$f") == 600 ]] || fail "$f is not 0600"
done
[[ ! -e $target/.auth ]] || fail 'the token header file was left behind'
grep '^curl ' "$log" | grep -q "$(< "$target/router-token")" && fail 'the token was passed to curl in argv'
pass 'fresh setup: locked app.ini, migrated before start, admin, non-admin router account and a 0600 token'

: > "$log"
token=$(< "$target/router-token"); config=$(< "$etc/app.ini")
out=$(guest) || fail "rerun: $out"
grep -q 'admin user create\|generate-access-token\|systemctl stop' "$log" && fail 'a rerun recreated something'
[[ $(< "$target/router-token") == "$token" && $(< "$etc/app.ini") == "$config" ]] || fail 'a rerun changed the token or app.ini'
[[ $out == *'still works; kept'* ]] || fail "rerun message: $out"
pass 'a rerun keeps the configuration, the accounts and a working token'

: > "$state/tokens"
out=$(guest) || fail "token repair: $out"
[[ $(< "$target/router-token") != "$token" ]] || fail 'a revoked token was kept'
pass 'a token Gitea no longer accepts is replaced'

# A target set up before the rename recorded ollama-router: a rerun without
# GITEA_ROUTER_USER keeps that account and does not create osr-router.
printf 'ollama-router\n' > "$target/router-user"; : > "$state/tokens"; : > "$log"
out=$(guest) || fail "rerun of a pre-rename target: $out"
grep -q 'username osr-router' "$log" && fail 'a pre-rename target got a second router account'
grep -q 'generate-access-token --username ollama-router ' "$log" || fail "the recorded account was not used: $(grep -c . "$log")"
[[ $(< "$target/router-user") == ollama-router ]] || fail 'the recorded account was replaced'
pass 'a rerun keeps the router account the target recorded (ollama-router from before the rename)'

reset
printf '[server]\nROOT_URL = https://git.example.net/\n[security]\nINSTALL_LOCK = true\n' > "$etc/app.ini"
out=$(guest) || fail "adopt: $out"
grep -q 'ROOT_URL = https://git.example.net/' "$etc/app.ini" || fail 'an existing locked app.ini was rewritten'
[[ $(< "$target/url") == https://git.example.net ]] || fail "the existing ROOT_URL was not reported: $(< "$target/url")"
grep -q 'migrate' "$log" && fail 'an adopted installation was migrated by this script'
[[ -s $target/router-token ]] || fail 'no token for an adopted installation'
pass 'an installation finished in the browser is adopted: its app.ini and URL are kept'

reset
if out=$(guest FAKE_NO_START=1); then fail 'a Gitea that never answered was accepted'; fi
[[ $out == *'did not answer'* && $out == *'journalctl -u gitea'* ]] || fail "not-ready message: $out"
pass 'a Gitea that does not come up is reported, with where to look'

reset
if out=$(guest GITEA_BIN="$tmp/none"); then fail 'a CT without Gitea was accepted'; fi
[[ $out == *'No Gitea at'* ]] || fail "missing binary message: $out"
pass 'a CT without the community-script Gitea is refused'

# --- moving to another release ------------------------------------------------------
cp "$bin/gitea" "$tmp/gitea-28.2.0"
sed 's/^version=28.2.0$/version=28.5.0/' "$bin/gitea" > "$tmp/gitea-28.5.0"; chmod +x "$tmp/gitea-28.5.0"
db=$work/data/gitea.db
ready_for_upgrade() {
  reset
  cp -p "$tmp/gitea-28.2.0" "$bin/gitea"
  guest >/dev/null || fail 'setup before an upgrade'
  echo 'schema of 28.2.0' > "$db"; echo 'wal of 28.2.0' > "$db-wal"
  config=$(< "$etc/app.ini"); token=$(< "$target/router-token"); : > "$log"
}
move() { guest GITEA_VERSION="${want:-28.5.0}" FAKE_NEW="$tmp/gitea-28.5.0" FAKE_DB="$db" "$@"; }
untouched() {  # the old Gitea, its data and settings are in place and it runs
  [[ $("$bin/gitea" --version) == *' 28.2.0 '* ]] || fail "$1: the program was replaced"
  [[ $(< "$db") == 'schema of 28.2.0' && $(< "$db-wal") == 'wal of 28.2.0' ]] || fail "$1: the database is not the old one"
  [[ $(< "$etc/app.ini") == "$config" && -e $state/running ]] || fail "$1: app.ini changed or Gitea is stopped"
  [[ ! -e $bin/gitea.new ]] && ! compgen -G "$work/osr-upgrade-*" >/dev/null || fail "$1: files left behind"
}

ready_for_upgrade
out=$(move) || fail "upgrade: $out"
[[ $out == *'OSR-RELEASE: moved 28.2.0 to 28.5.0'* && $("$bin/gitea" --version) == *' 28.5.0 '* ]] || fail "not upgraded: $out"
[[ $(< "$db") == 'schema of 28.5.0' && $(< "$target/router-token") == "$token" ]] || fail 'not migrated, or the token was replaced'
grep -q 'downloaded while stopped' "$log" && fail 'Gitea was stopped before the download'
if compgen -G "$work/osr-upgrade-*" >/dev/null || [[ -e $bin/gitea.new ]]; then fail 'the backup was left behind'; fi
: > "$log"; out=$(move) || fail "rerun at the release: $out"
[[ $out == *'already 28.5.0'* && $out != *OSR-RELEASE* ]] && ! grep -q 'systemctl stop' "$log" || fail "rerun: $out"
out=$(want=28.4.0 move) || fail "older release: $out"
[[ $out == *'Keeping Gitea 28.5.0, newer than 28.4.0'* ]] || fail "downgraded: $out"
pass 'GITEA_VERSION moves an older Gitea: checked download, migrated database, token kept; never a downgrade'

ready_for_upgrade
if out=$(move FAKE_SUM="$(printf '%064d' 0)"); then fail 'a wrong checksum was accepted'; fi
[[ $out == *'does not match its checksum'* ]] || fail "checksum message: $out"
grep -q 'systemctl stop' "$log" && fail 'Gitea was stopped for a bad download'
untouched 'bad checksum'
if out=$(want=28.9.9 move); then fail 'a missing release was accepted'; fi
untouched 'missing release'
pass 'a bad or missing download changes nothing and never stops Gitea'

ready_for_upgrade
if out=$(move FAKE_MIGRATE_FAIL=28.5.0); then fail 'a failed migration passed'; fi
[[ $out == *'The previous Gitea is running again.'* ]] || fail "restore message: $out"
untouched 'failed migration'
ready_for_upgrade
if out=$(move FAKE_SICK=28.5.0); then fail 'a release that never answers passed'; fi
[[ $out == *'did not answer'* && $out == *'The previous Gitea is running again.'* ]] || fail "sick message: $out"
untouched 'a release that never answers'
pass 'a failed migration or start puts the program, the database and app.ini back'

ready_for_upgrade
sed -i 's/^DB_TYPE = sqlite3$/DB_TYPE = postgres/' "$etc/app.ini"; config=$(< "$etc/app.ini")
if out=$(move); then fail 'an external database was accepted'; fi
[[ $out == *'external database'* ]] || fail "external database message: $out"
untouched 'external database'
pass 'a Gitea with an external database is not moved'

printf '%s Gitea target install cases passed. Nothing was installed.\n' "$passed"
