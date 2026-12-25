#!/usr/bin/env bash
# Run as root in the Mattermost CT made by the Proxmox VE community script
# (provision-lxc.sh pushes and runs this). It does the first-run setup the
# browser would, with mmctl in local mode, and prepares the router's alerts:
#
#   * local mode, through a systemd drop-in (MM_SERVICESETTINGS_ENABLELOCALMODE):
#     mmctl then talks to the server over a socket only root and the
#     mattermost account can open
#   * an administrator (password in /etc/mattermost-target/admin-password),
#     a team and the alert channel
#   * incoming webhooks and username/icon overrides enabled (the monitor posts
#     as MATTERMOST_MONITOR_USER), and one incoming webhook for the channel,
#     whose URL is written to /etc/mattermost-target/webhook-url
#
# Reruns keep what exists: accounts, team and channel are never recreated, and
# a webhook that still exists is kept.
#   bash install-target.sh            configure, or check and repair
#   bash install-target.sh --dry-run  print the plan; change nothing
# With MATTERMOST_VERSION set, an older Mattermost is first moved to that
# release from its apt repository. The new server migrates the database, and
# the old package cannot use it afterwards: take a snapshot of the CT first
# (tools/upgrade-all.sh does).
set -Eeuo pipefail
umask 077

# Paths are overridable for tests only; the community script uses these.
MM_HOME=${MM_HOME:-/opt/mattermost}
MMCTL=${MMCTL:-$MM_HOME/bin/mmctl}
MM_SERVICE_USER=${MM_SERVICE_USER:-mattermost}
MM_TARGET_ETC=${MM_TARGET_ETC:-/etc/mattermost-target}
MM_DROPIN_DIR=${MM_DROPIN_DIR:-/etc/systemd/system/mattermost.service.d}
MM_SOCKET=${MM_SOCKET:-/var/tmp/mattermost_local.socket}
HEALTH_TIMEOUT=${HEALTH_TIMEOUT:-180}
MM_PORT=8065

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
note() { printf '%s\n' "$*" >&2; }
usage() {
  cat <<'USAGE'
Usage: bash install-target.sh [--dry-run]

Settings (environment; all optional):
  MATTERMOST_TEAM=osr               team (its URL name)
  MATTERMOST_CHANNEL=osr-monitor    alert channel (its URL name)
  MATTERMOST_ADMIN_USER=mmadmin        administrator account
  MATTERMOST_ADMIN_EMAIL=<admin>@<host>.local
  MATTERMOST_VERSION=<X.Y.Z>           move an older Mattermost to this release
                                       (or the newest one up to it that its apt
                                       repository has); snapshot the CT first
Results (root-only, 0600) in /etc/mattermost-target: url, admin-user,
admin-password, webhook-url.
USAGE
}

# Install helpers (sourced by test-install.sh) -------------------------------

valid_handle() { [[ $1 =~ ^[a-z0-9][a-z0-9_-]{0,63}$ ]]; }
valid_username() { [[ $1 =~ ^[a-z][a-z0-9._-]{2,21}$ ]]; }
valid_email() { [[ $1 =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]]; }

# json_find FIELD VALUE [RESULT]: from mmctl --json output on stdin (an object,
# a list, or one object per line), the RESULT field (default id) of the first
# object whose FIELD equals VALUE. Exit 1 when none matches.
json_find() {
  python3 -c '
import json, sys
field, value = sys.argv[1], sys.argv[2]
result = sys.argv[3] if len(sys.argv) > 3 else "id"
text = sys.stdin.read()
items = []
try:
    data = json.loads(text)
    items = data if isinstance(data, list) else [data]
except ValueError:
    decoder, pos = json.JSONDecoder(), 0
    while pos < len(text):
        while pos < len(text) and text[pos].isspace():
            pos += 1
        if pos >= len(text):
            break
        try:
            obj, pos = decoder.raw_decode(text, pos)
        except ValueError:
            break
        items.extend(obj if isinstance(obj, list) else [obj])
for item in items:
    if isinstance(item, dict) and str(item.get(field, "")).lower() == value.lower():
        print(item.get(result, ""))
        sys.exit(0)
sys.exit(1)
' "$@"
}

# config_value < `mmctl config get` output: the value without JSON quotes.
config_value() {
  python3 -c '
import json, sys
raw = sys.stdin.read().strip()
try:
    value = json.loads(raw)
except ValueError:
    value = raw
print(value if isinstance(value, str) else json.dumps(value))
'
}

# version_newer A B: is release A (X.Y.Z) newer than B?
version_newer() {
  [[ $1 != "$2" && $(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n 1) == "$1" ]]
}

# package_release VERSION: the release in a package version (12.0.1-0 -> 12.0.1).
package_release() { local v=${1#*:}; printf '%s\n' "${v%%-*}"; }

# newest_package HAVE WANT < `apt-cache madison` output: the newest package
# version whose release is newer than HAVE and not newer than WANT, or nothing.
newest_package() {
  local line version release best='' best_release=$1
  while IFS= read -r line; do
    version=$(awk -F'|' '{ gsub(/[[:space:]]/, "", $2); print $2 }' <<< "$line")
    release=$(package_release "$version")
    [[ $release =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || continue
    if version_newer "$release" "$2" || ! version_newer "$release" "$best_release"; then continue; fi
    best=$version best_release=$release
  done
  [[ -z $best ]] || printf '%s\n' "$best"
}

# local_database < config.json: the name of the PostgreSQL database on this
# host the server uses. Exit 1 for any other.
local_database() {
  python3 -c '
import json, sys
from urllib.parse import urlparse
sql = json.load(sys.stdin).get("SqlSettings", {})
url = urlparse(sql.get("DataSource", ""))
name = url.path.lstrip("/")
if sql.get("DriverName") != "postgres" or url.scheme not in ("postgres", "postgresql") or not name:
    sys.exit(1)
if url.hostname not in ("localhost", "127.0.0.1", "::1"):
    sys.exit(1)
print(name)
'
}

# dropin: the systemd drop-in that turns local mode on.
dropin() {
  printf '%s\n' '# Written by the open-smart-router mattermost target: lets mmctl --local' \
    '# manage this server over a socket only root and the mattermost account can open.' \
    '[Service]' 'Environment=MM_SERVICESETTINGS_ENABLELOCALMODE=true'
}

# write_secret FILE VALUE: a root-only file, replaced atomically.
write_secret() {
  printf '%s\n' "$2" > "$1.new"
  chmod 0600 "$1.new"
  mv -f -- "$1.new" "$1"
}
# End install helpers. ----------------------------------------------------------

dry_run=0
while (( $# )); do
  case $1 in
    --dry-run) dry_run=1 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
  shift
done

# Team and channel: as given, else as an earlier run recorded them, else the
# defaults. A target set up before they were recorded (a webhook, no record)
# used the defaults from before the rename, ollama and ollama-monitor.
recorded() { [[ -s $MM_TARGET_ETC/$1 ]] && tr -d '\r\n' < "$MM_TARGET_ETC/$1"; }
default_team=osr default_channel=osr-monitor
if [[ ! -s $MM_TARGET_ETC/team && -s $MM_TARGET_ETC/webhook-url ]]; then
  default_team=ollama default_channel=ollama-monitor
fi
MATTERMOST_TEAM=${MATTERMOST_TEAM:-$(recorded team || echo "$default_team")}
MATTERMOST_CHANNEL=${MATTERMOST_CHANNEL:-$(recorded channel || echo "$default_channel")}
MATTERMOST_ADMIN_USER=${MATTERMOST_ADMIN_USER:-mmadmin}
host=$(hostname 2>/dev/null || echo mattermost)
host=${host//[^A-Za-z0-9.-]/}
MATTERMOST_ADMIN_EMAIL=${MATTERMOST_ADMIN_EMAIL:-$MATTERMOST_ADMIN_USER@${host:-mattermost}.local}

valid_handle "$MATTERMOST_TEAM" || die "MATTERMOST_TEAM '$MATTERMOST_TEAM' must be a URL name (lowercase letters, digits, - and _)."
(( ${#MATTERMOST_TEAM} >= 2 )) || die 'MATTERMOST_TEAM must be at least 2 characters.'
valid_handle "$MATTERMOST_CHANNEL" || die "MATTERMOST_CHANNEL '$MATTERMOST_CHANNEL' must be a URL name (lowercase letters, digits, - and _)."
(( ${#MATTERMOST_CHANNEL} >= 2 )) || die 'MATTERMOST_CHANNEL must be at least 2 characters.'
valid_username "$MATTERMOST_ADMIN_USER" || die "MATTERMOST_ADMIN_USER '$MATTERMOST_ADMIN_USER' must be 3-22 lowercase letters, digits, . _ or -, starting with a letter."
valid_email "$MATTERMOST_ADMIN_EMAIL" || die 'Invalid MATTERMOST_ADMIN_EMAIL.'
[[ $HEALTH_TIMEOUT =~ ^[1-9][0-9]{0,4}$ ]] || die 'Invalid HEALTH_TIMEOUT.'
MATTERMOST_VERSION=${MATTERMOST_VERSION:-}
MATTERMOST_VERSION=${MATTERMOST_VERSION#v}
[[ -z $MATTERMOST_VERSION || $MATTERMOST_VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die 'MATTERMOST_VERSION must be a release such as 12.2.1.'

if (( dry_run )); then
  printf '+ write %s/10-local-mode.conf (MM_SERVICESETTINGS_ENABLELOCALMODE=true); restart mattermost\n' "$MM_DROPIN_DIR"
  [[ -z $MATTERMOST_VERSION ]] ||
    printf '+ if Mattermost is older than %s: download its package, stop mattermost, dump the database, upgrade the package and start it\n' "$MATTERMOST_VERSION"
  printf '+ wait for http://127.0.0.1:%s/api/v4/system/ping and %s\n' "$MM_PORT" "$MM_SOCKET"
  printf '+ create administrator %s (password in %s/admin-password), team %s, channel %s if missing\n' \
    "$MATTERMOST_ADMIN_USER" "$MM_TARGET_ETC" "$MATTERMOST_TEAM" "$MATTERMOST_CHANNEL"
  printf '+ enable incoming webhooks and username/icon overrides\n'
  printf '+ create an incoming webhook for %s:%s; its URL in %s/webhook-url\n' \
    "$MATTERMOST_TEAM" "$MATTERMOST_CHANNEL" "$MM_TARGET_ETC"
  exit 0
fi

[[ $EUID -eq 0 ]] || die 'Run as root inside the Mattermost CT.'
[[ -x $MMCTL ]] || die "No mmctl at $MMCTL. Create the CT with provision-lxc.sh (the community script) first."
id "$MM_SERVICE_USER" >/dev/null 2>&1 || die "The $MM_SERVICE_USER account is missing; this is not a community-script Mattermost CT."
command -v python3 >/dev/null || die 'python3 is required (the community script installs it).'
command -v openssl >/dev/null || die 'openssl is required.'

# runuser keeps the caller's cwd (often /root, which the service account cannot
# enter). Start in MM_HOME, or in / when it does not exist (MMCTL set elsewhere).
mm() {
  local dir=/
  [[ ! -d $MM_HOME ]] || dir=$MM_HOME
  ( cd -- "$dir" && runuser -u "$MM_SERVICE_USER" -- "$MMCTL" --local --suppress-warnings "$@" )
}
mm_json() { mm --json "$@"; }
mm_ready() {
  local deadline=$(( SECONDS + HEALTH_TIMEOUT ))
  while (( SECONDS < deadline )); do
    if curl -fsS --max-time 5 -o /dev/null "http://127.0.0.1:$MM_PORT/api/v4/system/ping" 2>/dev/null &&
       [[ -S $MM_SOCKET ]] && mm system version >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  return 1
}

# --- moving to another release ----------------------------------------------------
# upgrade_stage: 0 nothing changed, 1 mattermost stopped, 2 package being replaced.
upgrade_stage=0 upgrade_backup=''
finish_upgrade() {
  local rc=$?
  trap - EXIT INT TERM HUP
  set +e
  (( upgrade_stage )) || exit "$rc"
  (( rc )) || rc=1
  if (( upgrade_stage == 1 )); then
    systemctl start mattermost.service
    rm -rf -- "$upgrade_backup"
    note 'Mattermost was not upgraded; the installed release was started again.'
  else
    note 'The upgrade failed after the package was changed. The old release cannot use a migrated database: roll the CT back to its snapshot.'
    note "The database dump and config.json from before the upgrade are in $upgrade_backup."
  fi
  exit "$rc"
}

# upgrade_mattermost VERSION: move an older Mattermost package to VERSION, or to
# the newest release up to it that the CT's apt repository has. Everything that
# can fail without touching Mattermost comes first.
upgrade_mattermost() {
  local want=$1 have package db config=$MM_HOME/config/config.json need avail
  local -a apt=(env DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 apt-get -y -o DPkg::Lock::Timeout=300
                -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)
  # shellcheck disable=SC2016  # dpkg-query expands it
  have=$(dpkg-query -W -f='${Version}' mattermost 2>/dev/null) ||
    die 'Mattermost is not installed from its apt package here; upgrade it by hand. Nothing was changed.'
  have=$(package_release "$have")
  [[ $have =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "Cannot tell which release is installed ($have); nothing was changed."
  if [[ $have == "$want" ]]; then note "Mattermost is already $want."; return 0; fi
  if version_newer "$have" "$want"; then note "Keeping Mattermost $have, newer than $want."; return 0; fi
  if systemctl show -p Environment mattermost.service 2>/dev/null | grep -qE 'MM_(CONFIG|SQLSETTINGS_DATASOURCE)='; then
    die 'This Mattermost takes its database from the environment, which this script cannot back up; upgrade it by hand. Nothing was changed.'
  fi
  db=$(local_database < "$config") ||
    die 'This Mattermost does not use a PostgreSQL database in this CT, so it cannot be backed up here; upgrade it by hand. Nothing was changed.'

  "${apt[@]}" update >/dev/null || die "apt-get update failed; Mattermost was not changed."
  package=$(apt-cache madison mattermost | newest_package "$have" "$want")
  if [[ -z $package ]]; then
    note "Mattermost's apt repository has nothing newer than $have yet (upstream released $want)."
    # tools/upgrade-all.sh reads the OSR-RELEASE lines.
    printf 'OSR-RELEASE: unavailable %s; stays at %s\n' "$want" "$have"
    return 0
  fi
  need=$(( $( cd / && runuser -u postgres -- psql -Atqc "SELECT pg_database_size('${db//\'/\'\'}') / 1024" ) * 2 + 2048 * 1024 ))
  avail=$(df -Pk -- "$MM_HOME" | awk 'NR == 2 { print $4 }')
  (( avail >= need )) || die "Not enough disk space: $((need / 1024)) MiB needed, $((avail / 1024)) MiB free. Mattermost was not changed."
  note "Downloading Mattermost $package; $have keeps running."
  "${apt[@]}" install --download-only --only-upgrade "mattermost=$package" >/dev/null ||
    die "Could not download Mattermost $package; Mattermost was not changed."

  trap finish_upgrade EXIT
  trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP
  note 'Stopping Mattermost and dumping its database.'
  # MM_BACKUP_DIR is for the tests.
  upgrade_backup=${MM_BACKUP_DIR:-/var/backups/osr-mattermost-$have-$(date +%Y%m%d%H%M%S)}
  install -d -m 0700 "$upgrade_backup"
  upgrade_stage=1
  systemctl stop mattermost.service
  ( cd / && runuser -u postgres -- pg_dump -Fc -- "$db" ) > "$upgrade_backup/mattermost.dump"
  cp -p -- "$config" "$upgrade_backup/config.json"
  upgrade_stage=2
  note "Installing Mattermost $package (the server migrates its database when it starts)."
  "${apt[@]}" install --only-upgrade "mattermost=$package"
  # The package keeps config.json; put it back should a release ever not.
  [[ -s $config && $(local_database < "$config" || true) == "$db" ]] || cp -p -- "$upgrade_backup/config.json" "$config"
  systemctl daemon-reload
  systemctl restart mattermost.service
  mm_ready || die "Mattermost $package did not come up within ${HEALTH_TIMEOUT}s; see: journalctl -u mattermost"
  upgrade_stage=0
  trap - EXIT INT TERM HUP
  rm -rf -- "$upgrade_backup"
  printf 'OSR-RELEASE: moved %s to %s\n' "$have" "$(package_release "$package")"
}

install -d -m 0700 "$MM_TARGET_ETC"

# --- local mode -----------------------------------------------------------------------
install -d -m 0755 "$MM_DROPIN_DIR"
if [[ "$(cat "$MM_DROPIN_DIR/10-local-mode.conf" 2>/dev/null)" != "$(dropin)" ]]; then
  dropin > "$MM_DROPIN_DIR/10-local-mode.conf"
  chmod 0644 "$MM_DROPIN_DIR/10-local-mode.conf"
  systemctl daemon-reload
  systemctl restart mattermost.service
  note 'Enabled mmctl local mode (systemd drop-in) and restarted Mattermost.'
fi
mm_ready || die "Mattermost or its local socket $MM_SOCKET did not come up within ${HEALTH_TIMEOUT}s; see: journalctl -u mattermost"
[[ -z $MATTERMOST_VERSION ]] || upgrade_mattermost "$MATTERMOST_VERSION"

site_url=$(mm config get ServiceSettings.SiteURL 2>/dev/null | config_value || true)
if [[ -z $site_url ]]; then
  address=$(hostname -I 2>/dev/null | awk '{ print $1 }')
  [[ -n $address ]] || die 'Mattermost has no SiteURL and this CT reports no address.'
  site_url="http://$address:$MM_PORT"
  mm config set ServiceSettings.SiteURL "$site_url" >/dev/null
fi
site_url=${site_url%/}
write_secret "$MM_TARGET_ETC/url" "$site_url"

# --- administrator, team, channel -------------------------------------------------------
if admin_id=$(mm_json user list --all | json_find username "$MATTERMOST_ADMIN_USER"); then
  note "Administrator $MATTERMOST_ADMIN_USER exists."
else
  password="$(openssl rand -base64 24 | tr -d '/+=\n' | head -c 20)Aa1!"
  # Saved before the account exists, so a failure never loses the password.
  write_secret "$MM_TARGET_ETC/admin-password" "$password"
  mm user create --email "$MATTERMOST_ADMIN_EMAIL" --username "$MATTERMOST_ADMIN_USER" \
    --password "$password" --system-admin --email-verified --disable-welcome-email >/dev/null
  unset password
  admin_id=$(mm_json user list --all | json_find username "$MATTERMOST_ADMIN_USER") ||
    die "The administrator $MATTERMOST_ADMIN_USER was not created."
  note "Created administrator $MATTERMOST_ADMIN_USER."
fi
write_secret "$MM_TARGET_ETC/admin-user" "$MATTERMOST_ADMIN_USER"

if mm_json team list | json_find name "$MATTERMOST_TEAM" >/dev/null; then
  note "Team $MATTERMOST_TEAM exists."
else
  mm team create --name "$MATTERMOST_TEAM" --display-name "Open Smart Router" >/dev/null
  note "Created the team $MATTERMOST_TEAM."
fi
# Already a member is fine; anything else only costs the admin the UI view.
mm team users add "$MATTERMOST_TEAM" "$MATTERMOST_ADMIN_USER" >/dev/null 2>&1 ||
  note "Note: could not add $MATTERMOST_ADMIN_USER to $MATTERMOST_TEAM (already a member?)."

if channel_id=$(mm_json channel list "$MATTERMOST_TEAM" | json_find name "$MATTERMOST_CHANNEL"); then
  note "Channel $MATTERMOST_CHANNEL exists."
else
  mm channel create --team "$MATTERMOST_TEAM" --name "$MATTERMOST_CHANNEL" --display-name "OSR monitor" >/dev/null
  channel_id=$(mm_json channel list "$MATTERMOST_TEAM" | json_find name "$MATTERMOST_CHANNEL") ||
    die "The channel $MATTERMOST_CHANNEL was not created."
  note "Created the channel $MATTERMOST_CHANNEL."
fi
mm channel users add "$MATTERMOST_TEAM:$MATTERMOST_CHANNEL" "$MATTERMOST_ADMIN_USER" >/dev/null 2>&1 || true

# --- webhooks ------------------------------------------------------------------------------
for setting in ServiceSettings.EnableIncomingWebhooks ServiceSettings.EnablePostUsernameOverride \
               ServiceSettings.EnablePostIconOverride; do
  mm config set "$setting" true >/dev/null
done

hook_id=''
if [[ -s $MM_TARGET_ETC/webhook-url ]]; then
  saved=$(tr -d '\r\n' < "$MM_TARGET_ETC/webhook-url")
  saved_id=${saved##*/hooks/}
  if [[ $saved == "$site_url/hooks/$saved_id" && -n $saved_id ]] &&
     mm_json webhook show "$saved_id" 2>/dev/null | json_find id "$saved_id" channel_id | grep -qx "$channel_id"; then
    hook_id=$saved_id
    note "The webhook in $MM_TARGET_ETC/webhook-url still exists; kept."
  fi
fi
if [[ -z $hook_id ]]; then
  hook_id=$(mm_json webhook create-incoming --channel "$channel_id" --user "$admin_id" \
    --display-name "Open Smart Router monitor" --description "Health alerts from osr-monitor" |
    json_find channel_id "$channel_id" id) || die 'Mattermost did not return the new webhook.'
  [[ $hook_id =~ ^[a-z0-9]{26}$ ]] || die "Unexpected webhook id: $hook_id"
  write_secret "$MM_TARGET_ETC/webhook-url" "$site_url/hooks/$hook_id"
  note "Created the incoming webhook for $MATTERMOST_TEAM:$MATTERMOST_CHANNEL."
fi

# Recorded for the next run (and --reconfigure), so a changed default never
# moves an existing target's alerts to a new team or channel.
printf '%s\n' "$MATTERMOST_TEAM" > "$MM_TARGET_ETC/team"
printf '%s\n' "$MATTERMOST_CHANNEL" > "$MM_TARGET_ETC/channel"
note "Mattermost is ready at $site_url. Alerts go to $MATTERMOST_TEAM:$MATTERMOST_CHANNEL."
