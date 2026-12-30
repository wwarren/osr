#!/usr/bin/env bash
# Provision the monitoring target (Prometheus, Grafana, ntfy) from the Proxmox host.
#
# Before a new CT is created, this finds its LXC template: a Debian 13 amd64
# standard template, like the router installer's. It searches in this order:
#   1. TEMPLATE, when set, is used as it is.
#   2. The newest debian-13-standard amd64 template already downloaded on any
#      active vztmpl storage. On a terminal with several downloaded, the
#      provisioner's menu lets you pick one instead.
#   3. Otherwise the newest debian-13-standard that `pveam available` offers
#      (after `pveam update`), downloaded with `pveam download` to
#      TEMPLATE_STORAGE (default: the active vztmpl storage with the most free
#      space). A terminal confirms the download first.
# --reconfigure and --refresh-targets need no template and skip this. A dry run
# only reads: it names the template it would download. --template-only finds
# (and if needed downloads) the template, prints its reference and stops.
# --reconfigure and --refresh-targets find the CT tagged monitoring on any node
# of the cluster and run on the node that holds it (as root over the cluster's
# SSH), because they also read that host's temperature exporter. Router and
# target CTs on other nodes are reached the same way.
# FIND_TEMPLATE=false skips the finder. Everything else goes to
# targets/monitoring/provision-lxc.sh (see its --help).
set -Eeuo pipefail
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
provisioner=$here/../targets/monitoring/provision-lxc.sh
die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
# shellcheck source=../targets/monitoring/pve-select.sh
source "$here/../targets/monitoring/pve-select.sh"

readonly TEMPLATE_PATTERN='^debian-13-standard_[A-Za-z0-9._-]+_amd64\.tar\.(zst|xz|gz)$'
readonly TEMPLATE_MIN_GIB=1

find_template=${FIND_TEMPLATE:-true}
dry_run=0 template_only=false
args=()
existing=false help=false
for arg in "$@"; do
  case $arg in --reconfigure|--refresh-targets) existing=true ;; -h|--help) help=true ;; esac
  case $arg in
    --reconfigure|--refresh-targets|-h|--help) find_template=false ;;
    --dry-run) dry_run=1 ;;
    --template-only) template_only=true; continue ;;
  esac
  args+=("$arg")
done
[[ $find_template == true || $find_template == false ]] || die 'FIND_TEMPLATE must be true or false.'
interactive() { [[ ${NONINTERACTIVE:-false} != true && -t 0 ]]; }

# downloaded_templates: every compatible downloaded template, newest first
# (storage:vztmpl/name).
downloaded_templates() {
  local storage _ ref
  while IFS=$'\t' read -r storage _; do
    [[ -n $storage ]] || continue
    while IFS= read -r ref; do
      [[ ! ${ref#*:vztmpl/} =~ $TEMPLATE_PATTERN ]] || printf '%s\n' "$ref"
    done < <(pveam list "$storage" 2>/dev/null | awk 'NR > 1 {print $1}')
  done < <(pve_select_storage_rows vztmpl)
}
newest() { awk -F/ '{print $NF "\t" $0}' | sort -V -r | head -n 1 | cut -f2-; }

# template_storage: TEMPLATE_STORAGE if it is an active vztmpl storage, else
# the active vztmpl storage with the most free space (at least 1 GiB).
template_storage() {
  local rows best
  rows=$(pve_select_storage_rows vztmpl) || rows=''
  [[ -n $rows ]] || die 'No active storage holds LXC templates (vztmpl): check pvesm status -content vztmpl.'
  if [[ -n ${TEMPLATE_STORAGE:-} ]]; then
    awk -F '\t' -v s="$TEMPLATE_STORAGE" '$1 == s { found = 1 } END { exit !found }' <<< "$rows" ||
      die "TEMPLATE_STORAGE=$TEMPLATE_STORAGE is not an active storage for LXC templates. Candidates: $(cut -f1 <<< "$rows" | paste -sd' ' -)."
    printf '%s\n' "$TEMPLATE_STORAGE"
    return 0
  fi
  best=$(awk -F '\t' -v need=$((TEMPLATE_MIN_GIB * 1048576)) '$3 ~ /^[0-9]+$/ && $3 >= need { print $3 "\t" $1 }' <<< "$rows" |
         sort -n -r | head -n 1 | cut -f2)
  [[ -n $best ]] || die "No LXC template storage has ${TEMPLATE_MIN_GIB} GiB free. Free space, or set TEMPLATE_STORAGE."
  printf '%s\n' "$best"
}

# find_template: sets TEMPLATE (or leaves it to the provisioner's menu).
find_template() {
  local found count name storage answer
  command -v pveam >/dev/null && command -v pvesm >/dev/null ||
    die 'pveam and pvesm are needed to find the LXC template (run this on the Proxmox host), or set TEMPLATE.'
  found=$(downloaded_templates)
  if [[ -n $found ]]; then
    count=$(wc -l <<< "$found")
    if interactive && (( count > 1 )) && (( ! dry_run )); then
      printf 'Found %s downloaded Debian 13 templates: choose one below.\n' "$count" >&2
      return 0
    fi
    TEMPLATE=$(newest <<< "$found")
    printf 'Template: %s (already downloaded)\n' "$TEMPLATE" >&2
    return 0
  fi
  storage=$(template_storage)
  if (( ! dry_run )); then
    printf 'No Debian 13 template is downloaded: updating the template index.\n' >&2
    pveam update >&2 || die 'pveam update failed; check the host'"'"'s network, or download a template and set TEMPLATE.'
  fi
  name=$(pveam available --section system 2>/dev/null | awk '{print $2}' |
         while IFS= read -r line; do [[ ! $line =~ $TEMPLATE_PATTERN ]] || printf '%s\n' "$line"; done | sort -V | tail -n 1)
  [[ -n $name ]] ||
    die "pveam offers no debian-13-standard amd64 template. Inspect: pveam available --section system | grep debian-13"
  TEMPLATE=$storage:vztmpl/$name
  if (( dry_run )); then
    printf 'Template: %s (not downloaded yet; a real run downloads it)\n' "$TEMPLATE" >&2
    return 0
  fi
  if interactive; then
    printf 'Download %s to storage %s? [Y/n] ' "$name" "$storage" >&2
    IFS= read -r answer || answer=n
    [[ ${answer,,} =~ ^(|y|yes)$ ]] || die 'No template was downloaded; nothing was changed.'
  fi
  printf 'Downloading %s to %s.\n' "$name" "$storage" >&2
  pveam download "$storage" "$name" >&2 || die "pveam download $storage $name failed."
  downloaded_templates | grep -Fxq -- "$TEMPLATE" || die "$TEMPLATE is still not listed by pveam after the download."
  printf 'Template: %s (downloaded)\n' "$TEMPLATE" >&2
}

# A caller that gives its own PVE_LXC_DIR has already chosen what is searched.
# shellcheck source=cluster-lib.sh
source "$here/cluster-lib.sh"
readonly RELAY_ENV='CT_ID IP_CIDR GATEWAY BRIDGE CT_HOSTNAME MONITORING_ACCESS_CIDR ROUTER_CT_ID PVE_EXPORTER PVE_API_HOST
  PVE_ROTATE_TOKEN PVE_TOKEN_NAME TEMPERATURE MONITORING_PROBE_FIREWALL MONITORING_ALLOW_UNFIREWALLED
  MONITORING_EXTRA_PROBES NTFY_PORT NTFY_TOPIC NTFY_UPSTREAM_BASE_URL PROMETHEUS_RETENTION PROMETHEUS_RETENTION_SIZE
  SCRAPE_INTERVAL GRAFANA_VERSION GRAFANA_KEY_FINGERPRINT NONINTERACTIVE PVE_ACCEPT_DEFAULTS PVE_CONFIRM'
if [[ $help == false && -z ${PVE_LXC_DIR:-} ]] && cluster_present; then
  trap cluster_cleanup EXIT
  if $existing; then
    cluster_load
    cluster_find_ct CT_ID monitoring 'the monitoring target'
    export CT_ID
    if [[ ${CT_NODE[$CT_ID]} != "$LOCAL_NODE" ]]; then
      ! cluster_relayed || die "CT $CT_ID moved to node ${CT_NODE[$CT_ID]} meanwhile; run this again."
      cluster_relay "${CT_NODE[$CT_ID]}" tools/install-monitoring.sh "$RELAY_ENV" "$@"
      exit
    fi
  fi
  cluster_env
fi
if [[ $find_template == true && -z ${TEMPLATE:-} ]]; then
  find_template
fi
if $template_only; then
  [[ -n ${TEMPLATE:-} ]] || die 'Several templates are downloaded: set TEMPLATE, or run without --template-only to choose.'
  printf '%s\n' "$TEMPLATE"
  exit 0
fi
[[ -z ${TEMPLATE:-} ]] || export TEMPLATE
bash "$provisioner" "${args[@]}"
