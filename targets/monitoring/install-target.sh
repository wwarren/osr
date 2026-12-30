#!/usr/bin/env bash
# Prometheus, Grafana and ntfy for Open Smart Router. Run inside a Debian 13
# amd64 CT, as root, by provision-lxc.sh (which pushes this directory, the
# discovered probes and the scrape secrets into /root/osr-monitoring-setup).
#
#   bash install-target.sh [--dry-run]    install or reconfigure
#   bash install-target.sh --refresh-probes   replace only the probe list
#   bash install-target.sh login          print the addresses and logins
#   bash install-target.sh --host-credential  print the bcrypt hash hosts accept
#   HOST_NAME=gpu1 HOST_TARGET=192.0.2.50:9100 [HOST_LABELS=role=gpu] \
#     bash install-target.sh --add-host     scrape a host's node_exporter (add-host.sh)
#   HOST_NAME=gpu1 bash install-target.sh --remove-host
#   bash install-target.sh --list-hosts
#
# Prometheus, the blackbox exporter and ntfy are the pinned upstream release
# tarballs below, checked against their SHA-256 before use; the Proxmox VE
# exporter is a hash-locked pip install (requirements.lock); Grafana OSS comes
# from Grafana's signed apt repository (GRAFANA_VERSION pins it). Prometheus
# listens on loopback only; Grafana (3000) and ntfy (NTFY_PORT) are reachable
# from MONITORING_ACCESS_CIDR through the CT firewall set by the provisioner.
set -Eeuo pipefail
umask 077
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
note() { printf '%s\n' "$*" >&2; }

readonly PROMETHEUS_DEFAULT_VERSION=3.17.0
readonly PROMETHEUS_DEFAULT_SHA256=9a73a05033c76ccec9dba2285eabdd897d347186908fa79417356f915fdb9427
readonly BLACKBOX_DEFAULT_VERSION=0.30.0
readonly BLACKBOX_DEFAULT_SHA256=91a606bba48670aa51ec451180758c9ceaf64beacfc4fc7b717b74a25338845c
readonly NTFY_DEFAULT_VERSION=2.38.4
readonly NTFY_DEFAULT_SHA256=067d17fda524519d44ed7b416739ee0e91ee6e6f35f1f403d66d0f9b42947ebe
# A different release needs its checksum too: PROMETHEUS_VERSION with
# PROMETHEUS_SHA256, and so on (linux-amd64 tarballs).
PROMETHEUS_VERSION=${PROMETHEUS_VERSION:-$PROMETHEUS_DEFAULT_VERSION}
BLACKBOX_VERSION=${BLACKBOX_VERSION:-$BLACKBOX_DEFAULT_VERSION}
NTFY_VERSION=${NTFY_VERSION:-$NTFY_DEFAULT_VERSION}
[[ -n ${PROMETHEUS_SHA256:-} || $PROMETHEUS_VERSION != "$PROMETHEUS_DEFAULT_VERSION" ]] || PROMETHEUS_SHA256=$PROMETHEUS_DEFAULT_SHA256
[[ -n ${BLACKBOX_SHA256:-} || $BLACKBOX_VERSION != "$BLACKBOX_DEFAULT_VERSION" ]] || BLACKBOX_SHA256=$BLACKBOX_DEFAULT_SHA256
[[ -n ${NTFY_SHA256:-} || $NTFY_VERSION != "$NTFY_DEFAULT_VERSION" ]] || NTFY_SHA256=$NTFY_DEFAULT_SHA256
PROMETHEUS_SHA256=${PROMETHEUS_SHA256:-} BLACKBOX_SHA256=${BLACKBOX_SHA256:-} NTFY_SHA256=${NTFY_SHA256:-}

ETC=/etc/monitoring-target
OPT=/opt/monitoring-target
VAR=/var/lib/monitoring-target
GRAFANA_ETC=/etc/grafana
UNIT_DIR=/etc/systemd/system
LOGIN_SCRIPT=/usr/local/sbin/osr-monitoring-login
# Tests only: a directory that stands in for / when files are read and
# written. What the written files say (paths in units and configuration) is
# never prefixed.
R=${MONITORING_TEST_ROOT:-}

mode=install dry_run=0 render_dir=''
while (( $# )); do
  case $1 in
    --dry-run) dry_run=1 ;;
    --refresh-probes) mode=refresh ;;
    login) mode=login ;;
    --host-credential) mode='host-credential' ;;
    --add-host) mode=add-host ;;
    --remove-host) mode=remove-host ;;
    --list-hosts) mode=list-hosts ;;
    # Tests only: write the configuration files into DIR and stop.
    --render) mode=render; render_dir=${2:-}; shift ;;
    -h|--help) sed -n '2,20p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "Unknown argument: $1" ;;
  esac
  shift
done

# --- Settings -------------------------------------------------------------------------
MONITORING_IP=${MONITORING_IP:-}
MONITORING_HOST=${MONITORING_HOST:-$MONITORING_IP}
NTFY_PORT=${NTFY_PORT:-80}
NTFY_TOPIC=${NTFY_TOPIC:-osr-alerts}
NTFY_UPSTREAM_BASE_URL=${NTFY_UPSTREAM_BASE_URL:-}
PROMETHEUS_RETENTION=${PROMETHEUS_RETENTION:-30d}
PROMETHEUS_RETENTION_SIZE=${PROMETHEUS_RETENTION_SIZE:-8GB}
SCRAPE_INTERVAL=${SCRAPE_INTERVAL:-30s}
GRAFANA_VERSION=${GRAFANA_VERSION:-}
GRAFANA_KEY_FINGERPRINT=${GRAFANA_KEY_FINGERPRINT:-}
ROUTER_TARGET=${ROUTER_TARGET:-}            # router address:port; key in secrets/router-key
ROUTER_CT=${ROUTER_CT:-}
TEMPERATURE_TARGET=${TEMPERATURE_TARGET:-}  # host address:9408; token in secrets/temperature-token
TEMPERATURE_NODE=${TEMPERATURE_NODE:-}
# TrashCanAI CTs, space-separated ct@node=address:port, each with its API key in
# secrets/trashcanai-<ct>-key, and the preset ids to ask them for.
TRASHCANAI_TARGETS=${TRASHCANAI_TARGETS:-}
TRASHCANAI_PRESETS=${TRASHCANAI_PRESETS:-}
PVE_API_HOST=${PVE_API_HOST:-}              # a node's address; token in secrets/pve-token
PVE_NODE_HOSTS=${PVE_NODE_HOSTS:-}          # node=address,node=address (per-node metrics)
PVE_TOKEN_USER=${PVE_TOKEN_USER:-osr-monitoring@pve}
PVE_TOKEN_NAME=${PVE_TOKEN_NAME:-prometheus}
SECRETS_IN=${MONITORING_SECRETS_IN:-$here/secrets}
PROBES_IN=${MONITORING_PROBES_IN:-$here/probes.json}

valid_ipv4() { python3 -c 'import ipaddress,sys; ipaddress.IPv4Address(sys.argv[1])' "$1" 2>/dev/null; }
valid_hostport() {
  [[ $1 =~ ^([0-9.]+):([0-9]{1,5})$ ]] && valid_ipv4 "${BASH_REMATCH[1]}" &&
    (( 10#${BASH_REMATCH[2]} >= 1 && 10#${BASH_REMATCH[2]} <= 65535 ))
}
valid_duration() { [[ $1 =~ ^[1-9][0-9]*(s|m|h|d|w|y)$ ]]; }
validate() {
  [[ -n $MONITORING_IP ]] || die 'Set MONITORING_IP to this CT'"'"'s IPv4 address.'
  valid_ipv4 "$MONITORING_IP" || die "Invalid MONITORING_IP: $MONITORING_IP"
  [[ $MONITORING_HOST =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ ]] || die "Invalid MONITORING_HOST: $MONITORING_HOST"
  [[ $NTFY_PORT =~ ^[1-9][0-9]{0,4}$ ]] && (( NTFY_PORT <= 65535 )) || die "Invalid NTFY_PORT: $NTFY_PORT"
  case $NTFY_PORT in 3000|9090|9095|9115|9221) die "NTFY_PORT $NTFY_PORT is taken by another service here." ;; esac
  [[ $NTFY_TOPIC =~ ^[A-Za-z0-9_-]{1,64}$ ]] || die "Invalid NTFY_TOPIC (letters, digits, - and _): $NTFY_TOPIC"
  [[ -z $NTFY_UPSTREAM_BASE_URL || $NTFY_UPSTREAM_BASE_URL =~ ^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?/?$ ]] ||
    die "NTFY_UPSTREAM_BASE_URL must be an https:// server such as https://ntfy.sh"
  valid_duration "$PROMETHEUS_RETENTION" || die "Invalid PROMETHEUS_RETENTION (e.g. 30d): $PROMETHEUS_RETENTION"
  [[ $PROMETHEUS_RETENTION_SIZE =~ ^[1-9][0-9]*(MB|GB|TB)$ ]] || die "Invalid PROMETHEUS_RETENTION_SIZE (e.g. 8GB): $PROMETHEUS_RETENTION_SIZE"
  # The scrape timeout is 10 seconds, and Prometheus wants it within the interval.
  [[ $SCRAPE_INTERVAL =~ ^([1-9][0-9]*)(s|m)$ ]] && { [[ ${BASH_REMATCH[2]} == m ]] || (( BASH_REMATCH[1] >= 10 )); } ||
    die "Invalid SCRAPE_INTERVAL (10s or more, e.g. 30s or 1m): $SCRAPE_INTERVAL"
  [[ -z $GRAFANA_VERSION || $GRAFANA_VERSION =~ ^[0-9][0-9A-Za-z.+~:-]*$ ]] || die 'Invalid GRAFANA_VERSION.'
  if [[ -n $GRAFANA_KEY_FINGERPRINT ]]; then
    GRAFANA_KEY_FINGERPRINT=${GRAFANA_KEY_FINGERPRINT// /}
    [[ ${GRAFANA_KEY_FINGERPRINT^^} =~ ^[0-9A-F]{40}$ ]] || die 'GRAFANA_KEY_FINGERPRINT must be 40 hex digits.'
  fi
  local name version sum
  for name in PROMETHEUS BLACKBOX NTFY; do
    version=${name}_VERSION sum=${name}_SHA256
    [[ ${!version} =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "Invalid $version: ${!version}"
    [[ ${!sum} =~ ^[0-9a-f]{64}$ ]] || die "$version=${!version} is not the pinned release: set $sum to its linux-amd64 tarball's SHA-256."
  done
  [[ -z $ROUTER_TARGET ]] || valid_hostport "$ROUTER_TARGET" || die "Invalid ROUTER_TARGET (address:port): $ROUTER_TARGET"
  [[ -z $ROUTER_CT || $ROUTER_CT =~ ^[1-9][0-9]{2,8}$ ]] || die "Invalid ROUTER_CT: $ROUTER_CT"
  [[ -z $TEMPERATURE_TARGET ]] || valid_hostport "$TEMPERATURE_TARGET" || die "Invalid TEMPERATURE_TARGET: $TEMPERATURE_TARGET"
  [[ -z $TEMPERATURE_NODE || $TEMPERATURE_NODE =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ ]] || die "Invalid TEMPERATURE_NODE: $TEMPERATURE_NODE"
  [[ -z $PVE_API_HOST ]] || valid_ipv4 "$PVE_API_HOST" || die "Invalid PVE_API_HOST (an IPv4 address): $PVE_API_HOST"
  local pair
  for pair in $TRASHCANAI_TARGETS; do
    [[ $pair =~ ^[1-9][0-9]{2,8}@[A-Za-z0-9][A-Za-z0-9.-]*=([0-9.]+:[0-9]+)$ ]] && valid_hostport "${BASH_REMATCH[1]}" ||
      die "Invalid TRASHCANAI_TARGETS entry (ct@node=address:port): $pair"
  done
  for pair in $TRASHCANAI_PRESETS; do
    [[ $pair =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "Invalid TRASHCANAI_PRESETS entry: $pair"
  done
  for pair in ${PVE_NODE_HOSTS//,/ }; do
    [[ $pair =~ ^[A-Za-z0-9][A-Za-z0-9.-]*=([0-9.]+)$ ]] && valid_ipv4 "${BASH_REMATCH[1]}" ||
      die "Invalid PVE_NODE_HOSTS entry (node=address): $pair"
  done
  [[ $PVE_TOKEN_USER =~ ^[A-Za-z0-9._-]+@[A-Za-z0-9._-]+$ && $PVE_TOKEN_NAME =~ ^[A-Za-z][A-Za-z0-9._-]*$ ]] ||
    die 'Invalid PVE_TOKEN_USER or PVE_TOKEN_NAME.'
}

# secret NAME: a value handed over by the provisioner (secrets/NAME), one line.
secret() {
  local file=$SECRETS_IN/$1 value
  [[ -s $file ]] || return 0
  value=$(head -n 1 -- "$file" | tr -d '\r\n')
  [[ $value =~ ^[A-Za-z0-9._~+/=:-]+$ ]] || die "secrets/$1 holds characters a token cannot have."
  printf '%s' "$value"
}

# --- Configuration files (rendered into a staging directory) --------------------------

# render_trashcanai: one scrape job per TrashCanAI CT, with its key. llama.cpp
# gives metrics for one model at a time, and with autoload=false only for the
# loaded one: every preset is asked for, and up is 1 for the one in memory.
render_trashcanai() {
  local entry ct node addr preset key
  printf '# Written by install-target.sh; rerun provision-lxc.sh --reconfigure to change it.\n'
  [[ -n $TRASHCANAI_TARGETS && -n $TRASHCANAI_PRESETS ]] || { printf 'scrape_configs: []\n'; return 0; }
  printf 'scrape_configs:\n'
  for entry in $TRASHCANAI_TARGETS; do
    ct=${entry%%@*} node=${entry#*@} addr=${entry#*=}
    node=${node%%=*}
    key=$(secret "trashcanai-$ct-key")
    [[ -n $key ]] || die "secrets/trashcanai-$ct-key is missing."
    cat <<EOF
  - job_name: trashcanai-$ct
    metrics_path: /metrics
    # A long prompt on the CPU can keep the server from answering for a while.
    scrape_timeout: ${SCRAPE_INTERVAL}
    params:
      autoload: ['false']
    authorization:
      credentials: '$key'
    relabel_configs:
      - source_labels: [__param_model]
        target_label: preset
      - target_label: job
        replacement: trashcanai
    static_configs:
EOF
    for preset in $TRASHCANAI_PRESETS; do
      printf "      - targets: ['%s']\n        labels: {__param_model: '%s', ct: '%s', node: '%s'}\n" "$addr" "$preset" "$ct" "$node"
    done
  done
}

# Every file below is written into $1 and installed by install_files; the
# tests render them with --render. Secrets come from $ETC/secrets (generated
# once and kept) and from the provisioner's secrets/ directory.
render_prometheus() {
  local out=$1 pair node addr
  install -d -m 0755 "$out/prometheus"
  {
    cat <<EOF
# Written by install-target.sh; rerun provision-lxc.sh --reconfigure to change it.
global:
  scrape_interval: ${SCRAPE_INTERVAL}
  scrape_timeout: 10s
  evaluation_interval: ${SCRAPE_INTERVAL}
  external_labels:
    monitor: osr
scrape_config_files: ['${ETC}/prometheus/trashcanai.yml']
scrape_configs:
  - job_name: prometheus
    static_configs:
      - targets: ['127.0.0.1:9090']
  - job_name: grafana
    static_configs:
      - targets: ['127.0.0.1:3000']
  - job_name: ntfy
    static_configs:
      - targets: ['127.0.0.1:9095']
  - job_name: blackbox
    static_configs:
      - targets: ['127.0.0.1:9115']
  # Every service endpoint of the router and the OSR targets (discover.py on
  # the Proxmox host; provision-lxc.sh --refresh-targets rewrites the file and
  # Prometheus rereads it within a minute).
  - job_name: osr-probe
    metrics_path: /probe
    file_sd_configs:
      - files: ['${ETC}/prometheus/probes.json']
        refresh_interval: 1m
    relabel_configs:
      - source_labels: [__address__]
        target_label: __param_target
      - source_labels: [__param_target]
        target_label: instance
      - target_label: __address__
        replacement: 127.0.0.1:9115
  # Hosts with node_exporter (host-agent.sh), listed by add-host.sh; one
  # scrape password for all of them, the hosts keep only its bcrypt hash.
  - job_name: node
    basic_auth:
      username: prometheus
      password_file: ${ETC}/prometheus/node-password
    file_sd_configs:
      - files: ['${ETC}/prometheus/hosts.json']
        refresh_interval: 1m
EOF
    if [[ -n $ROUTER_TARGET ]]; then
      cat <<EOF
  - job_name: osr-router
    metrics_path: /metrics
    authorization:
      credentials_file: ${ETC}/prometheus/router-key
    static_configs:
      - targets: ['${ROUTER_TARGET}']
        labels:
          ct: '${ROUTER_CT}'
EOF
    fi
    if [[ -n $TEMPERATURE_TARGET ]]; then
      cat <<EOF
  - job_name: osr-temperature
    metrics_path: /metrics
    authorization:
      credentials_file: ${ETC}/prometheus/temperature-token
    static_configs:
      - targets: ['${TEMPERATURE_TARGET}']
        labels:
          node: '${TEMPERATURE_NODE}'
EOF
    fi
    if [[ -n $PVE_API_HOST ]]; then
      # The cluster view (every guest, storage and node) once, from one node;
      # the per-node view (onboot flags, guest configuration) from each node.
      cat <<EOF
  - job_name: pve
    metrics_path: /pve
    scrape_interval: 60s
    scrape_timeout: 30s
    params:
      module: [default]
      cluster: ['1']
      node: ['0']
    static_configs:
      - targets: ['${PVE_API_HOST}']
    relabel_configs:
      - source_labels: [__address__]
        target_label: __param_target
      - source_labels: [__param_target]
        target_label: instance
      - target_label: __address__
        replacement: 127.0.0.1:9221
  - job_name: pve-node
    metrics_path: /pve
    scrape_interval: 60s
    scrape_timeout: 30s
    params:
      module: [default]
      cluster: ['0']
      node: ['1']
    static_configs:
EOF
      if [[ -z $PVE_NODE_HOSTS ]]; then
        printf "      - targets: ['%s']\n" "$PVE_API_HOST"
      else
        for pair in ${PVE_NODE_HOSTS//,/ }; do
          node=${pair%%=*} addr=${pair#*=}
          printf "      - targets: ['%s']\n        labels:\n          pve_node: '%s'\n" "$addr" "$node"
        done
      fi
      cat <<EOF
    relabel_configs:
      - source_labels: [__address__]
        target_label: __param_target
      - source_labels: [__param_target]
        target_label: instance
      - target_label: __address__
        replacement: 127.0.0.1:9221
EOF
    fi
  } > "$out/prometheus/prometheus.yml"
  if [[ -s $PROBES_IN ]]; then
    python3 - "$PROBES_IN" "$out/prometheus/probes.json" <<'PY'
import json, sys
probes = json.load(open(sys.argv[1]))
assert isinstance(probes, list) and all(isinstance(p.get("targets"), list) for p in probes), "probes.json is not a file_sd list"
json.dump(probes, open(sys.argv[2], "w"), indent=2)
PY
  else
    printf '[]\n' > "$out/prometheus/probes.json"
  fi
  render_trashcanai > "$out/prometheus/trashcanai.yml"
  # Only the secrets of the sources scraped; an empty file otherwise.
  if [[ -n $ROUTER_TARGET ]]; then secret router-key; fi > "$out/prometheus/router-key"
  if [[ -n $TEMPERATURE_TARGET ]]; then secret temperature-token; fi > "$out/prometheus/temperature-token"
  printf 'PROMETHEUS_RETENTION=%s\nPROMETHEUS_RETENTION_SIZE=%s\n' "$PROMETHEUS_RETENTION" "$PROMETHEUS_RETENTION_SIZE" > "$out/prometheus.env"
  cp -- "$here/blackbox.yml" "$out/blackbox.yml"
}

render_pve() {
  local out=$1 token
  token=''
  [[ -z $PVE_API_HOST ]] || token=$(secret pve-token)
  {
    printf 'default:\n  user: "%s"\n  token_name: "%s"\n  token_value: "%s"\n  verify_ssl: false\n' \
      "$PVE_TOKEN_USER" "$PVE_TOKEN_NAME" "$token"
  } > "$out/pve.yml"
}

ntfy_base_url() {
  if [[ $NTFY_PORT == 80 ]]; then printf 'http://%s' "$MONITORING_HOST"
  else printf 'http://%s:%s' "$MONITORING_HOST" "$NTFY_PORT"; fi
}

render_ntfy() {
  local out=$1 s=$2
  install -d -m 0755 "$out/ntfy" "$out/ntfy/templates"
  {
    cat <<EOF
# Written by install-target.sh. Users and tokens are declared here (bcrypt
# hashes only); their passwords are in ${ETC}/secrets, shown by
# osr-monitoring-login. Anonymous clients can do nothing.
base-url: "$(ntfy_base_url)"
listen-http: ":${NTFY_PORT}"
cache-file: "${VAR}/ntfy/cache.db"
cache-duration: "72h"
auth-file: "${VAR}/ntfy/user.db"
auth-default-access: "deny-all"
auth-users:
  - "admin:$(<"$s/ntfy-admin.hash"):admin"
  - "alerts:$(<"$s/ntfy-alerts.hash"):user"
  - "grafana:$(<"$s/ntfy-grafana.hash"):user"
auth-access:
  - "alerts:${NTFY_TOPIC}:read-only"
  - "grafana:${NTFY_TOPIC}:write-only"
auth-tokens:
  - "grafana:$(<"$s/ntfy-grafana-token"):grafana alerts"
template-dir: "${ETC}/ntfy/templates"
enable-login: true
require-login: true
enable-signup: false
enable-metrics: true
metrics-listen-http: "127.0.0.1:9095"
EOF
    [[ -z $NTFY_UPSTREAM_BASE_URL ]] || printf 'upstream-base-url: "%s"\n' "${NTFY_UPSTREAM_BASE_URL%/}"
  } > "$out/ntfy/server.yml"
  cp -- "$here/ntfy-osr-grafana.yml" "$out/ntfy/templates/osr-grafana.yml"
}

# grafana_dropin: the grafana-server drop-in (admin password, no sign-up, no
# anonymous access, no phoning home). Also written before the package is
# installed, in case its post-install step starts Grafana.
grafana_dropin() {
  cat <<EOF
[Service]
EnvironmentFile=${GRAFANA_ETC}/osr.env
Environment=GF_SERVER_HTTP_ADDR=0.0.0.0 GF_SERVER_HTTP_PORT=3000 GF_SERVER_ROOT_URL=http://${MONITORING_HOST}:3000/
Environment=GF_AUTH_ANONYMOUS_ENABLED=false GF_USERS_ALLOW_SIGN_UP=false GF_ANALYTICS_REPORTING_ENABLED=false GF_ANALYTICS_CHECK_FOR_UPDATES=false GF_NEWS_NEWS_FEED_ENABLED=false
EOF
}

render_grafana() {
  local out=$1 s=$2
  install -d -m 0755 "$out/grafana" "$out/grafana/dashboards"
  grafana_dropin > "$out/grafana/osr.conf"
  cat > "$out/grafana/datasource.yml" <<'EOF'
apiVersion: 1
datasources:
  - name: OSR Prometheus
    uid: osr-prometheus
    type: prometheus
    access: proxy
    url: http://127.0.0.1:9090
    isDefault: true
    editable: false
    jsonData:
      timeInterval: 30s
EOF
  cat > "$out/grafana/dashboards.yml" <<EOF
apiVersion: 1
providers:
  - name: Open Smart Router
    orgId: 1
    folder: Open Smart Router
    type: file
    disableDeletion: true
    editable: false
    options:
      path: ${GRAFANA_ETC}/osr-dashboards
EOF
  cp -- "$here/alert-rules.yml" "$out/grafana/alert-rules.yml"
  # The webhook carries ntfy's write-only token for the alert topic.
  cat > "$out/grafana/contact-points.yml" <<EOF
# Written by install-target.sh: every Grafana alert goes to ntfy topic
# ${NTFY_TOPIC}, formatted by its osr-grafana template.
apiVersion: 1
contactPoints:
  - orgId: 1
    name: osr-ntfy
    receivers:
      - uid: osr-ntfy
        type: webhook
        disableResolveMessage: false
        settings:
          url: http://127.0.0.1:${NTFY_PORT}/${NTFY_TOPIC}?template=osr-grafana
          httpMethod: POST
          authorization_scheme: Bearer
          authorization_credentials: $(<"$s/ntfy-grafana-token")
policies:
  - orgId: 1
    receiver: osr-ntfy
    group_by: [grafana_folder, alertname]
    group_wait: 30s
    group_interval: 5m
    repeat_interval: 4h
EOF
  cp -- "$here"/dashboard-*.json "$out/grafana/dashboards/"
}

render_all() {
  local out=$1 s=$2
  render_prometheus "$out"
  cp -- "$s/node-exporter-password" "$out/prometheus/node-password"
  render_pve "$out"
  render_ntfy "$out" "$s"
  render_grafana "$out" "$s"
}

# The files install_files writes: staged path, destination, mode, owner:group.
file_map() {
  local d
  cat <<EOF
prometheus/prometheus.yml $ETC/prometheus/prometheus.yml 0644 root:root
prometheus/probes.json $ETC/prometheus/probes.json 0644 root:root
prometheus/router-key $ETC/prometheus/router-key 0640 root:prometheus
prometheus/temperature-token $ETC/prometheus/temperature-token 0640 root:prometheus
prometheus/trashcanai.yml $ETC/prometheus/trashcanai.yml 0640 root:prometheus
prometheus/node-password $ETC/prometheus/node-password 0640 root:prometheus
prometheus.env $ETC/prometheus.env 0644 root:root
blackbox.yml $ETC/blackbox.yml 0644 root:root
pve.yml $ETC/pve.yml 0600 root:root
ntfy/server.yml $ETC/ntfy/server.yml 0640 root:ntfy
ntfy/templates/osr-grafana.yml $ETC/ntfy/templates/osr-grafana.yml 0644 root:root
grafana/osr.conf $UNIT_DIR/grafana-server.service.d/osr.conf 0644 root:root
grafana/datasource.yml $GRAFANA_ETC/provisioning/datasources/osr.yml 0644 root:root
grafana/dashboards.yml $GRAFANA_ETC/provisioning/dashboards/osr.yml 0644 root:root
grafana/alert-rules.yml $GRAFANA_ETC/provisioning/alerting/osr-rules.yml 0644 root:root
grafana/contact-points.yml $GRAFANA_ETC/provisioning/alerting/osr-ntfy.yml 0640 root:grafana
EOF
  for d in "$here"/dashboard-*.json; do
    printf 'grafana/dashboards/%s %s/osr-dashboards/%s 0644 root:root\n' "${d##*/}" "$GRAFANA_ETC" "${d##*/}"
  done
  for d in "$here"/monitoring-*.service; do
    printf '%s %s/%s 0644 root:root\n' "${d##*/}" "$UNIT_DIR" "${d##*/}"
  done
}

# --- Secrets kept across runs ---------------------------------------------------------

random_token() { python3 -c 'import secrets; print(secrets.token_urlsafe(24))'; }

# ntfy_hash PASSWORD-FILE: its bcrypt hash, made by ntfy itself.
ntfy_hash() {
  local password
  password=$(<"$1")
  printf '%s\n%s\n' "$password" "$password" | "$R$OPT/ntfy/ntfy" user hash 2>/dev/null |
    grep -oE '\$2[aby]\$[0-9]{2}\$[./A-Za-z0-9]{53}' | tail -n 1
}

ensure_secrets() {
  local s=$R$ETC/secrets name hash
  install -d -m 0700 "$s"
  # node-exporter: the hosts' scrape password (hosts get its hash only).
  for name in ntfy-admin ntfy-alerts ntfy-grafana node-exporter; do
    [[ -s $s/$name-password ]] || random_token > "$s/$name-password"
    if [[ ! -s $s/$name.hash || $s/$name-password -nt $s/$name.hash ]]; then
      hash=$(ntfy_hash "$s/$name-password")
      [[ -n $hash ]] || die "ntfy did not hash the $name password."
      printf '%s\n' "$hash" > "$s/$name.hash"
    fi
  done
  if [[ ! -s $s/ntfy-grafana-token ]]; then
    "$R$OPT/ntfy/ntfy" token generate > "$s/ntfy-grafana-token"
  fi
  grep -qE '^tk_[a-z0-9]{29}$' "$s/ntfy-grafana-token" || die "$s/ntfy-grafana-token is not an ntfy token."
  chmod 0600 "$s"/*
}

# --- Login ----------------------------------------------------------------------------

show_login() {
  local s=$R$ETC/secrets settings=$R$ETC/settings host port topic grafana_pw=''
  [[ -r $settings ]] || die 'Monitoring is not installed in this CT.'
  host=$(sed -n 's/^MONITORING_HOST=//p' "$settings" | tail -n 1)
  port=$(sed -n 's/^NTFY_PORT=//p' "$settings" | tail -n 1)
  topic=$(sed -n 's/^NTFY_TOPIC=//p' "$settings" | tail -n 1)
  grafana_pw=$(sed -n 's/^GF_SECURITY_ADMIN_PASSWORD=//p' "$R$GRAFANA_ETC/osr.env" 2>/dev/null | tail -n 1)
  printf 'Grafana:   http://%s:3000   (dashboards in folder "Open Smart Router")\n' "$host"
  if [[ -n $grafana_pw ]]; then printf '  user admin, password %s (the first login; change it in Grafana)\n' "$grafana_pw"
  else
    printf '  No admin password is on record: Grafana kept the login it already had. To set a new one:\n'
    # The cd matters: pct exec starts in /root, which the grafana user cannot
    # read, and Grafana stats its working directory before anything else.
    printf "    pct exec <this CT> -- sh -c 'cd /usr/share/grafana && runuser -u grafana -- /usr/share/grafana/bin/grafana cli --homepath /usr/share/grafana --config /etc/grafana/grafana.ini --configOverrides cfg:default.paths.data=/var/lib/grafana admin reset-admin-password NEW_PASSWORD'\\n"
  fi
  [[ $port == 80 ]] && port='' || port=":$port"
  printf 'ntfy:      http://%s%s   topic %s\n' "$host" "$port" "$topic"
  printf '  subscribe (phone app or web): user alerts, password %s\n' "$(<"$s/ntfy-alerts-password")"
  printf '  administrator:               user admin,  password %s\n' "$(<"$s/ntfy-admin-password")"
  printf '  In the ntfy app: add server http://%s%s, sign in as alerts, subscribe to %s.\n' "$host" "$port" "$topic"
}

if [[ $mode == login ]]; then
  show_login
  exit 0
fi

# --- Hosts (add-host.sh) ---------------------------------------------------------------
HOSTS_FILE=$R$ETC/prometheus/hosts.json
host_mode_ready() {
  [[ $EUID == 0 || -n $R ]] || die 'Run as root inside the monitoring CT.'
  grep -q 'job_name: node' "$R$ETC/prometheus/prometheus.yml" 2>/dev/null && [[ -s $R$ETC/secrets/node-exporter.hash ]] ||
    die 'This monitoring install predates host monitoring: run provision-lxc.sh --reconfigure on the Proxmox host first.'
  [[ -e $HOSTS_FILE ]] || { printf '[]\n' > "$HOSTS_FILE"; chmod 0644 "$HOSTS_FILE"; }
}
# prom_query PROMQL: the instant query's result list, as JSON.
prom_query() {
  curl -fsS --max-time 5 http://127.0.0.1:9090/api/v1/query --data-urlencode "query=$1" 2>/dev/null |
    python3 -c 'import json, sys; print(json.dumps(json.load(sys.stdin)["data"]["result"]))' 2>/dev/null || echo '[]'
}
# hosts_edit add|remove NAME [TARGET LABELS]: rewrite hosts.json (one entry
# per name); prints "changed" or "unchanged".
hosts_edit() {
  python3 - "$HOSTS_FILE" "$@" <<'PY'
import json, os, sys
path, action, name = sys.argv[1:4]
hosts = json.load(open(path))
assert isinstance(hosts, list), "hosts.json is not a file_sd list"
kept = [h for h in hosts if h.get("labels", {}).get("host") != name]
if action == "add":
    target, labels = sys.argv[4], sys.argv[5]
    entry = {"targets": [target], "labels": {"host": name}}
    for pair in filter(None, labels.split(",")):
        key, _, value = pair.partition("=")
        entry["labels"][key] = value
    kept.append(entry)
    kept.sort(key=lambda h: h["labels"]["host"])
if kept == hosts:
    print("unchanged")
    sys.exit(0)
tmp = path + ".new"
with open(tmp, "w") as f:
    json.dump(kept, f, indent=2)
    f.write("\n")
os.chmod(tmp, 0o644)
os.replace(tmp, path)
print("changed")
PY
}

case $mode in
  host-credential)
    host_mode_ready
    cat "$R$ETC/secrets/node-exporter.hash"
    exit 0 ;;
  list-hosts)
    host_mode_ready
    python3 - "$HOSTS_FILE" "$(prom_query 'up{job="node"}')" <<'PY'
import json, sys
hosts, up = json.load(open(sys.argv[1])), json.loads(sys.argv[2])
state = {r["metric"].get("host"): r["value"][1] for r in up}
if not hosts:
    print("No hosts are registered (add-host.sh adds them).")
for h in hosts:
    labels = h["labels"]
    extra = ",".join(f"{k}={v}" for k, v in labels.items() if k != "host")
    s = {"1": "up", "0": "DOWN"}.get(state.get(labels["host"]), "not scraped yet")
    print(f'{labels["host"]:<24} {h["targets"][0]:<22} {s:<16} {extra}')
PY
    exit 0 ;;
  remove-host)
    host_mode_ready
    [[ ${HOST_NAME:-} =~ ^[A-Za-z0-9][A-Za-z0-9.-]{0,62}$ ]] || die 'Set HOST_NAME to the registered host name.'
    if [[ $(hosts_edit remove "$HOST_NAME") == unchanged ]]; then
      echo "Host $HOST_NAME is not registered: nothing to do."
    else
      echo "Host $HOST_NAME removed; Prometheus stops scraping it within a minute."
    fi
    exit 0 ;;
  add-host)
    host_mode_ready
    HOST_NAME=${HOST_NAME:-} HOST_TARGET=${HOST_TARGET:-} HOST_LABELS=${HOST_LABELS:-}
    [[ $HOST_NAME =~ ^[A-Za-z0-9][A-Za-z0-9.-]{0,62}$ ]] || die "Invalid HOST_NAME (letters, digits, . and -): '$HOST_NAME'"
    [[ $HOST_TARGET =~ ^[A-Za-z0-9][A-Za-z0-9.-]*:([0-9]{1,5})$ ]] && (( 10#${BASH_REMATCH[1]} >= 1 && 10#${BASH_REMATCH[1]} <= 65535 )) ||
      die "Invalid HOST_TARGET (address:port): '$HOST_TARGET'"
    for pair in ${HOST_LABELS//,/ }; do
      [[ $pair =~ ^([a-z_][a-z0-9_]{0,31})=([A-Za-z0-9._-]{0,64})$ ]] || die "Invalid HOST_LABELS entry (key=value): '$pair'"
      case ${BASH_REMATCH[1]} in host|job|instance|__*) die "HOST_LABELS cannot set '${BASH_REMATCH[1]}'." ;; esac
    done
    result=$(hosts_edit add "$HOST_NAME" "$HOST_TARGET" "$HOST_LABELS")
    if [[ $result == changed ]]; then echo "Host $HOST_NAME registered at $HOST_TARGET."
    else echo "Host $HOST_NAME is already registered at $HOST_TARGET."; fi
    # Prometheus rereads the list within a minute and scrapes on its interval.
    waited=0 limit=${HOST_WAIT:-120}
    while (( waited < limit )); do
      value=$(prom_query "up{job=\"node\",host=\"$HOST_NAME\"}" |
              python3 -c 'import json, sys; r = json.load(sys.stdin); print(r[0]["value"][1] if r else "")')
      if [[ $value == 1 ]]; then
        echo "Prometheus scrapes $HOST_NAME: it is on the OSR Hosts dashboard."
        exit 0
      fi
      sleep 5
      waited=$((waited + 5))
    done
    error=$(curl -fsS --max-time 5 'http://127.0.0.1:9090/api/v1/targets?state=active' 2>/dev/null | python3 -c '
import json, sys
for t in json.load(sys.stdin)["data"]["activeTargets"]:
    if t["labels"].get("job") == "node" and t["labels"].get("host") == sys.argv[1]:
        print(t.get("lastError") or t.get("health"))' "$HOST_NAME" 2>/dev/null) || error=''
    die "Host $HOST_NAME is registered, but Prometheus cannot scrape it after ${limit}s: ${error:-no answer yet}. The 'Host down' alert fires until it answers." ;;
esac

if [[ $mode == render ]]; then
  [[ -n $render_dir ]] || die '--render needs a directory.'
  validate
  install -d -m 0700 "$render_dir"
  render_all "$render_dir" "${MONITORING_RENDER_SECRETS:?set MONITORING_RENDER_SECRETS}"
  file_map > "$render_dir/file-map"
  exit 0
fi

if [[ $mode == refresh ]]; then
  [[ -s $PROBES_IN ]] || die "Missing $PROBES_IN."
  if (( dry_run )); then printf '+ replace %s/prometheus/probes.json (Prometheus rereads it)\n' "$ETC"; exit 0; fi
  [[ $EUID == 0 ]] || die 'Run as root inside the monitoring CT.'
  [[ -d $R$ETC/prometheus ]] || die 'Monitoring is not installed in this CT; run a full install first.'
  stage=$(mktemp -d)
  trap 'rm -rf -- "$stage"' EXIT
  python3 - "$PROBES_IN" "$stage/probes.json" <<'PY'
import json, sys
probes = json.load(open(sys.argv[1]))
assert isinstance(probes, list), "probes.json is not a file_sd list"
json.dump(probes, open(sys.argv[2], "w"), indent=2)
PY
  if cmp -s "$stage/probes.json" "$R$ETC/prometheus/probes.json"; then
    echo 'The probe list is unchanged: nothing to do.'
    exit 0
  fi
  install -m 0644 "$stage/probes.json" "$R$ETC/prometheus/.probes.json.new"
  mv -f "$R$ETC/prometheus/.probes.json.new" "$R$ETC/prometheus/probes.json"
  if [[ -s $R$ETC/managed.sha256 ]]; then
    sed -i "\| $R$ETC/prometheus/probes.json\$|d" "$R$ETC/managed.sha256"
    sha256sum "$R$ETC/prometheus/probes.json" >> "$R$ETC/managed.sha256"
  fi
  printf 'Probe list replaced: %s endpoints.\n' "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$R$ETC/prometheus/probes.json")"
  exit 0
fi

# --- Install --------------------------------------------------------------------------

validate
units=(monitoring-prometheus monitoring-blackbox monitoring-ntfy grafana-server)
pve_enabled=false
if [[ -n $PVE_API_HOST ]]; then
  pve_enabled=true
  units+=(monitoring-pve-exporter)
fi

if (( dry_run )); then
  printf '+ install Prometheus %s, blackbox exporter %s and ntfy %s (pinned linux-amd64 releases, SHA-256 checked)\n' \
    "$PROMETHEUS_VERSION" "$BLACKBOX_VERSION" "$NTFY_VERSION"
  printf '+ install Grafana OSS%s from apt.grafana.com; dashboards OSR Overview, Open Smart Router, OSR Proxmox, OSR Hosts, OSR TrashCanAI\n' \
    "${GRAFANA_VERSION:+ $GRAFANA_VERSION}"
  printf '+ scrape: service probes (%s endpoints)%s%s%s%s\n' \
    "$( [[ -s $PROBES_IN ]] && python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$PROBES_IN" || echo 0)" \
    "${ROUTER_TARGET:+, router metrics at $ROUTER_TARGET}" "${TEMPERATURE_TARGET:+, host temperatures at $TEMPERATURE_TARGET}" \
    "${PVE_API_HOST:+, Proxmox VE API at $PVE_API_HOST}" "${TRASHCANAI_TARGETS:+, TrashCanAI at $TRASHCANAI_TARGETS}"
  $pve_enabled && printf '+ install the Proxmox VE exporter (hash-locked pip install)\n'
  printf '+ ntfy at %s, topic %s, anonymous access denied; Grafana alerts publish there\n' "$(ntfy_base_url)" "$NTFY_TOPIC"
  printf '+ keep data for %s or %s; restart units; verify they answer; restore previous files if anything fails\n' \
    "$PROMETHEUS_RETENTION" "$PROMETHEUS_RETENTION_SIZE"
  exit 0
fi

[[ $EUID == 0 ]] || die 'Run as root inside the monitoring CT.'
[[ $(uname -m) == x86_64 ]] || die 'The pinned releases are linux-amd64: this CT is not x86_64.'
state_helper=$here/../hcom/install-state.sh
[[ -r $state_helper ]] || state_helper=$here/install-state.sh
[[ -r $state_helper ]] || die 'Missing hcom/install-state.sh; use the full checkout.'
# shellcheck source=../hcom/install-state.sh
source "$state_helper"
for f in blackbox.yml ntfy-osr-grafana.yml alert-rules.yml requirements.lock \
         dashboard-overview.json dashboard-router.json dashboard-proxmox.json dashboard-hosts.json \
         dashboard-trashcanai.json \
         monitoring-prometheus.service monitoring-blackbox.service monitoring-ntfy.service monitoring-pve-exporter.service; do
  [[ -r $here/$f ]] || die "Missing $f next to install-target.sh."
done

install -d -m 0755 "$R$ETC"
exec {lock_fd}>"$R$ETC/install.lock"
flock -n "$lock_fd" || die 'Another monitoring installer is running.'
[[ ! -d $R$ETC/rollback ]] || die "Failed rollback retained in $R$ETC/rollback; repair it before rerunning."

settings_text() {
  printf '%s\n' "MONITORING_IP=$MONITORING_IP" "MONITORING_HOST=$MONITORING_HOST" "NTFY_PORT=$NTFY_PORT" \
    "NTFY_TOPIC=$NTFY_TOPIC" "NTFY_UPSTREAM_BASE_URL=$NTFY_UPSTREAM_BASE_URL" \
    "PROMETHEUS_RETENTION=$PROMETHEUS_RETENTION" "PROMETHEUS_RETENTION_SIZE=$PROMETHEUS_RETENTION_SIZE" \
    "SCRAPE_INTERVAL=$SCRAPE_INTERVAL" "GRAFANA_VERSION=$GRAFANA_VERSION" \
    "ROUTER_TARGET=$ROUTER_TARGET" "ROUTER_CT=$ROUTER_CT" "TEMPERATURE_TARGET=$TEMPERATURE_TARGET" \
    "TEMPERATURE_NODE=$TEMPERATURE_NODE" "PVE_API_HOST=$PVE_API_HOST" "PVE_NODE_HOSTS=$PVE_NODE_HOSTS" \
    "PVE_TOKEN_USER=$PVE_TOKEN_USER" "PVE_TOKEN_NAME=$PVE_TOKEN_NAME" \
    "TRASHCANAI_TARGETS=$TRASHCANAI_TARGETS" "TRASHCANAI_PRESETS=$TRASHCANAI_PRESETS" \
    "PROMETHEUS_VERSION=$PROMETHEUS_VERSION" "BLACKBOX_VERSION=$BLACKBOX_VERSION" "NTFY_VERSION=$NTFY_VERSION"
}
input_sha=$( {
  cat -- "$here/install-target.sh" "$here"/blackbox.yml "$here"/ntfy-osr-grafana.yml "$here"/alert-rules.yml \
    "$here"/requirements.lock "$here"/dashboard-*.json "$here"/monitoring-*.service
  [[ ! -s $PROBES_IN ]] || cat -- "$PROBES_IN"
  for f in router-key temperature-token pve-token; do secret "$f"; printf '\n'; done
  for f in $TRASHCANAI_TARGETS; do secret "trashcanai-${f%%@*}-key"; printf '\n'; done
  settings_text
} | sha256sum | cut -d' ' -f1)
all_active() {
  local unit
  for unit in "${units[@]}"; do systemctl is-active --quiet "$unit.service" || return 1; done
}
if [[ -r $R$ETC/input.sha256 && $(<"$R$ETC/input.sha256") == "$input_sha" ]] &&
   files_match "$R$ETC/managed.sha256" && all_active; then
  echo 'Monitoring is configured and running: nothing to do.'
  exit 0
fi

previous=false
[[ -s $R$ETC/settings ]] && previous=true
mapfile -t managed_dests < <(file_map | awk -v r="$R" '{ print r $2 }')
links=("$R$OPT/prometheus" "$R$OPT/blackbox" "$R$OPT/ntfy" "$R$OPT/pve-exporter/venv")
# Not $GRAFANA_ETC/osr.env: Grafana sets its admin password from it once, when
# its database is created, and a failed run may already have started Grafana.
# A rollback that removed the file would leave a database whose password is
# nowhere. The file is only ever written when it is missing, so keeping it is
# always safe.
snapshot_files=("${managed_dests[@]}" "${links[@]}" "$R$ETC/settings" "$R$ETC/input.sha256" "$R$ETC/managed.sha256"
                "$R$ETC/release" "$R$ETC/secrets" "$R$LOGIN_SCRIPT")
active_before=()
for unit in "${units[@]}" monitoring-pve-exporter; do
  systemctl is-active --quiet "$unit.service" 2>/dev/null && active_before+=("$unit")
done
snapshot_save "$R$ETC/rollback" "${snapshot_files[@]}"
stage=$(mktemp -d)
rollback() {
  local status=$? recovered=true unit
  trap - EXIT
  if (( status != 0 )); then
    snapshot_restore "$R$ETC/rollback" || recovered=false
    systemctl daemon-reload || recovered=false
    if $previous; then
      for unit in "${active_before[@]}"; do
        systemctl restart "$unit.service" && systemctl is-active --quiet "$unit.service" || recovered=false
      done
      if $recovered; then echo 'Previous monitoring configuration running again.' >&2
      else echo "Monitoring rollback failed too; snapshot retained in $R$ETC/rollback." >&2; fi
    else
      for unit in "${units[@]}" monitoring-pve-exporter; do
        systemctl disable --now "$unit.service" >/dev/null 2>&1 || true
      done
      $recovered && echo 'Nothing was running before: the partial install is stopped and its files removed.' >&2 ||
        echo "Removing the partial install failed too; snapshot retained in $R$ETC/rollback." >&2
    fi
  fi
  if (( status == 0 )) || $recovered; then rm -rf -- "$R$ETC/rollback"; fi
  rm -rf -- "$stage"
  exit "$status"
}
trap rollback EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

export DEBIAN_FRONTEND=noninteractive
status_line() { printf '==> %s\n' "$*" >&2; }

status_line 'Debian packages'
apt-get update
pkgs=(ca-certificates curl python3 tar)
$pve_enabled && pkgs+=(python3-venv)
[[ -z $GRAFANA_KEY_FINGERPRINT ]] || pkgs+=(gnupg)
apt-get install -y --no-install-recommends "${pkgs[@]}"

status_line 'Grafana'
install -d -m 0755 "$R/etc/apt/keyrings" "$R/etc/apt/sources.list.d" "$R$GRAFANA_ETC" "$R$UNIT_DIR/grafana-server.service.d"
# Authentication first: a package post-install step may start Grafana at once.
if [[ ! -e $R$GRAFANA_ETC/osr.env && ! -e $R/var/lib/grafana/grafana.db ]]; then
  printf 'GF_SECURITY_ADMIN_PASSWORD=%s\n' "$(random_token)" > "$R$GRAFANA_ETC/osr.env"
elif [[ ! -e $R$GRAFANA_ETC/osr.env ]]; then
  note 'Grafana already has a database; its admin login is kept (osr-monitoring-login shows how to reset it).'
  : > "$R$GRAFANA_ETC/osr.env"
fi
chmod 0600 "$R$GRAFANA_ETC/osr.env"
( umask 022; grafana_dropin > "$R$UNIT_DIR/grafana-server.service.d/osr.conf" )
systemctl daemon-reload
key_tmp=$(mktemp "$R/etc/apt/keyrings/.grafana.XXXXXX")
curl -fsSL --proto '=https' --retry 3 -o "$key_tmp" https://apt.grafana.com/gpg-full.key ||
  { rm -f "$key_tmp"; die 'Could not download the Grafana signing key.'; }
if [[ -n $GRAFANA_KEY_FINGERPRINT ]]; then
  found=$(gpg --show-keys --with-colons "$key_tmp" 2>/dev/null |
    awk -F: '$1 == "pub" { want = 1; next } want && $1 == "fpr" { print $10; want = 0 }' | sort -u)
  if [[ ${found^^} != "${GRAFANA_KEY_FINGERPRINT^^}" ]]; then
    rm -f "$key_tmp"
    die "The Grafana signing key is not $GRAFANA_KEY_FINGERPRINT (found: ${found:-none})."
  fi
fi
chmod 0644 "$key_tmp"
mv -f "$key_tmp" "$R/etc/apt/keyrings/grafana.asc"
printf '%s\n' 'deb [signed-by=/etc/apt/keyrings/grafana.asc] https://apt.grafana.com stable main' > "$R/etc/apt/sources.list.d/grafana.list"
chmod 0644 "$R/etc/apt/sources.list.d/grafana.list"
apt-get update
apt-get install -y "grafana${GRAFANA_VERSION:+=$GRAFANA_VERSION}"
systemctl stop grafana-server.service 2>/dev/null || true

status_line 'Accounts and directories'
for account in prometheus ntfy; do
  id -u "$account" >/dev/null 2>&1 ||
    useradd --system --home-dir "$VAR/$account" --no-create-home --shell /usr/sbin/nologin "$account"
done
install -d -m 0755 "$R$OPT" "$R$OPT/releases" "$R$OPT/pve-exporter" "$R$VAR"
install -d -m 0750 -o prometheus -g prometheus "$R$VAR/prometheus"
install -d -m 0750 -o ntfy -g ntfy "$R$VAR/ntfy"
install -d -m 0755 "$R$ETC/prometheus" "$R$ETC/ntfy" "$R$ETC/ntfy/templates" \
  "$R$GRAFANA_ETC/provisioning/datasources" "$R$GRAFANA_ETC/provisioning/dashboards" \
  "$R$GRAFANA_ETC/provisioning/alerting" "$R$GRAFANA_ETC/osr-dashboards"

# fetch_release NAME VERSION SHA256 URL DIRNAME: unpack a checked tarball into
# $OPT/releases/DIRNAME (kept; reused when present) and point $OPT/NAME at it.
fetch_release() {
  local name=$1 version=$2 sum=$3 url=$4 dir=$5 tmp
  if [[ ! -d $R$OPT/releases/$dir ]]; then
    tmp=$(mktemp -d "$R$OPT/releases/.fetch.XXXXXX")
    status_line "Downloading $name $version"
    curl -fsSL --proto '=https' --retry 3 -o "$tmp/release.tar.gz" "$url" || { rm -rf -- "$tmp"; die "Could not download $url"; }
    if ! printf '%s  %s\n' "$sum" "$tmp/release.tar.gz" | sha256sum --check --status; then
      rm -rf -- "$tmp"
      die "$name $version does not have the pinned SHA-256 $sum; nothing was installed from it."
    fi
    tar -xzf "$tmp/release.tar.gz" -C "$tmp" --no-same-owner
    [[ -d $tmp/$dir ]] || { rm -rf -- "$tmp"; die "$url did not unpack to $dir."; }
    # The services run as other users: everything readable, nothing writable.
    chmod -R u+rwX,go+rX,go-w -- "$tmp/$dir"
    mv -- "$tmp/$dir" "$R$OPT/releases/$dir"
    rm -rf -- "$tmp"
  fi
  ln -sfn -- "releases/$dir" "$R$OPT/$name.new"
  mv -Tf -- "$R$OPT/$name.new" "$R$OPT/$name"
}
gh=https://github.com
fetch_release prometheus "$PROMETHEUS_VERSION" "$PROMETHEUS_SHA256" \
  "$gh/prometheus/prometheus/releases/download/v$PROMETHEUS_VERSION/prometheus-$PROMETHEUS_VERSION.linux-amd64.tar.gz" \
  "prometheus-$PROMETHEUS_VERSION.linux-amd64"
fetch_release blackbox "$BLACKBOX_VERSION" "$BLACKBOX_SHA256" \
  "$gh/prometheus/blackbox_exporter/releases/download/v$BLACKBOX_VERSION/blackbox_exporter-$BLACKBOX_VERSION.linux-amd64.tar.gz" \
  "blackbox_exporter-$BLACKBOX_VERSION.linux-amd64"
fetch_release ntfy "$NTFY_VERSION" "$NTFY_SHA256" \
  "$gh/binwiederhier/ntfy/releases/download/v$NTFY_VERSION/ntfy_${NTFY_VERSION}_linux_amd64.tar.gz" \
  "ntfy_${NTFY_VERSION}_linux_amd64"

if $pve_enabled; then
  lock_sha=$(sha256sum "$here/requirements.lock" | cut -c1-12)
  venv=$R$OPT/pve-exporter/venv-$lock_sha
  if [[ ! -x $venv/bin/pve_exporter ]]; then
    status_line 'Proxmox VE exporter (hash-locked)'
    rm -rf -- "$venv"
    # This script runs under umask 077; the exporter runs as a DynamicUser,
    # which must be able to read and run the whole environment.
    ( umask 022
      python3 -m venv "$venv"
      "$venv/bin/pip" install --quiet --no-cache-dir --require-hashes --no-deps -r "$here/requirements.lock" )
    "$venv/bin/pve_exporter" --help >/dev/null
  fi
  # Also repairs an environment an earlier version built root-only.
  chmod -R u+rwX,go+rX,go-w -- "$venv"
  ln -sfn -- "venv-$lock_sha" "$R$OPT/pve-exporter/venv.new"
  mv -Tf -- "$R$OPT/pve-exporter/venv.new" "$R$OPT/pve-exporter/venv"
fi

status_line 'Configuration'
ensure_secrets
render_all "$stage/files" "$R$ETC/secrets"
cp -- "$here"/monitoring-*.service "$stage/files/"
install_files() {
  local src dest mode owner
  while read -r src dest mode owner; do
    install -d -m 0755 "$(dirname -- "$R$dest")"
    install -m "$mode" -o "${owner%%:*}" -g "${owner#*:}" "$stage/files/$src" "$R$dest.osr-new"
    mv -f -- "$R$dest.osr-new" "$R$dest"
  done < <(file_map)
}
install_files
# The host list belongs to add-host.sh: created here, never replaced.
[[ -e $R$ETC/prometheus/hosts.json ]] || printf '[]\n' > "$R$ETC/prometheus/hosts.json"
chmod 0644 "$R$ETC/prometheus/hosts.json"
"$R$OPT/prometheus/promtool" check config "$R$ETC/prometheus/prometheus.yml" >/dev/null ||
  die 'promtool rejects the generated Prometheus configuration.'
"$R$OPT/blackbox/blackbox_exporter" --config.check --config.file="$R$ETC/blackbox.yml" >/dev/null 2>&1 ||
  die 'The blackbox exporter rejects its configuration.'
install -d -m 0755 "$(dirname -- "$R$LOGIN_SCRIPT")"
cat > "$R$LOGIN_SCRIPT" <<EOF
#!/bin/sh
# Print the monitoring target's addresses and logins (root only).
exec bash $OPT/install-target.sh login
EOF
chmod 0700 "$R$LOGIN_SCRIPT"
install -m 0700 "$here/install-target.sh" "$R$OPT/install-target.sh"

status_line 'Services'
systemctl daemon-reload
for unit in "${units[@]}"; do
  systemctl enable "$unit.service" >/dev/null
  systemctl restart "$unit.service"
done
if ! $pve_enabled; then systemctl disable --now monitoring-pve-exporter.service >/dev/null 2>&1 || true; fi

# wait_ready UNIT URL: answers within READY_TIMEOUT seconds (default 180;
# Grafana's first start migrates its database).
wait_ready() {
  local unit=$1 url=$2 waited=0 limit=${READY_TIMEOUT:-180}
  while (( waited < limit )); do
    systemctl is-failed --quiet "$unit" && break
    curl -fsS -o /dev/null --max-time 5 "$url" 2>/dev/null && return 0
    sleep 3
    waited=$((waited + 3))
  done
  note "$unit does not answer on $url. Its last log lines:"
  journalctl -u "$unit" -n 25 --no-pager >&2 2>/dev/null || true
  return 1
}
wait_ready monitoring-prometheus.service http://127.0.0.1:9090/-/ready || die 'Prometheus did not become healthy.'
wait_ready monitoring-blackbox.service http://127.0.0.1:9115/-/healthy || die 'The blackbox exporter did not become healthy.'
wait_ready monitoring-ntfy.service "http://127.0.0.1:$NTFY_PORT/v1/health" || die 'ntfy did not become healthy.'
wait_ready grafana-server.service http://127.0.0.1:3000/api/health || die 'Grafana did not become healthy.'
if $pve_enabled; then
  wait_ready monitoring-pve-exporter.service http://127.0.0.1:9221/ || die 'The Proxmox VE exporter did not become healthy.'
  # Started is not enough: the token must work against the Proxmox VE API, or
  # a rotation would revoke the old token for a new one that cannot read.
  pve_code='' tries=0
  while (( tries < ${PVE_CHECK_TRIES:-4} )); do
    pve_code=$(curl -s -o "$stage/pve-check" -w '%{http_code}' --max-time 30 \
      "http://127.0.0.1:9221/pve?target=$PVE_API_HOST&module=default&cluster=1&node=0" 2>/dev/null) || pve_code=''
    [[ $pve_code == 200 ]] && break
    tries=$((tries + 1))
    sleep 5
  done
  if [[ $pve_code != 200 ]]; then
    note "The Proxmox VE exporter cannot read the API at $PVE_API_HOST:8006 (HTTP ${pve_code:-none}):"
    head -c 400 "$stage/pve-check" >&2 2>/dev/null || true
    printf '\n' >&2
    die "The Proxmox VE API token does not work from this CT (check port 8006 from here, and the token's PVEAuditor role)."
  fi
fi

# The path an alert takes: Grafana's token may publish to the topic (and an
# anonymous client may not). The test message is low priority.
token=$(<"$R$ETC/secrets/ntfy-grafana-token")
code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 -d 'test' "http://127.0.0.1:$NTFY_PORT/$NTFY_TOPIC") || true
[[ $code == 403 || $code == 401 ]] || die "ntfy accepts anonymous messages on $NTFY_TOPIC (HTTP $code); check its access settings."
probes=$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$R$ETC/prometheus/probes.json")
curl -fsS -o /dev/null --max-time 10 -K - -H 'Priority: 2' -H 'Tags: white_check_mark' \
  -H "Title: OSR monitoring $($previous && echo reconfigured || echo installed)" \
  --data-binary "Prometheus $PROMETHEUS_VERSION watches $probes service endpoints$( [[ -n $ROUTER_TARGET ]] && echo ', the router')$($pve_enabled && echo ' and Proxmox VE'). Alerts arrive on this topic." \
  "http://127.0.0.1:$NTFY_PORT/$NTFY_TOPIC" <<< "header = \"Authorization: Bearer $token\"" ||
  die "Grafana's ntfy token cannot publish to $NTFY_TOPIC."

settings_text > "$R$ETC/settings"
{
  printf 'PROMETHEUS_VERSION=%s\nBLACKBOX_VERSION=%s\nNTFY_VERSION=%s\n' "$PROMETHEUS_VERSION" "$BLACKBOX_VERSION" "$NTFY_VERSION"
  printf 'GRAFANA_VERSION=%s\n' "$(dpkg-query -W -f '${Version}' grafana 2>/dev/null)"
  ! $pve_enabled || printf 'PVE_EXPORTER_VERSION=%s\n' "$(sed -n 's/^prometheus-pve-exporter==\([^ ]*\).*/\1/p' "$here/requirements.lock")"
} > "$R$ETC/release"
chmod 0644 "$R$ETC/settings" "$R$ETC/release"
printf '%s\n' "$input_sha" > "$R$ETC/input.sha256"
mapfile -t to_hash < <(for f in "${managed_dests[@]}"; do [[ -f $f ]] && printf '%s\n' "$f"; done)
sha256sum "${to_hash[@]}" > "$R$ETC/managed.sha256"
status_line 'Monitoring ready'
show_login
