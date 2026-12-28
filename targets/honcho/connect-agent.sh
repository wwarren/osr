#!/usr/bin/env bash
# Connect installed agent CTs to the Honcho CT, or disconnect them. Run on any
# Proxmox node: the CTs may be on other nodes (tools/pct-cluster.sh). Without an
# agent it finds the Honcho CT and the agent CTs by their tags and asks which to
# connect. The setup itself is each agent's own provisioner, run as an
# unattended --reconfigure with its recorded settings plus this Honcho.
set -euo pipefail

usage() {
  cat >&2 <<'USAGE'
Usage: connect-agent.sh [--dry-run] [--all | --disconnect] [HONCHO_CT_ID]
       connect-agent.sh [--dry-run] [--disconnect] HONCHO_CT_ID AGENT_KIND AGENT_CT_ID

The first form finds the CTs in the whole cluster by their tags (honcho; hermes,
openclaw, deepseek-harness, opencode, pithagoras), shows which agents are connected and asks
which to connect or disconnect. --all connects every running agent that is not
connected yet, without asking.

Each agent is reconfigured and restarted, at the version it has. An agent that is
in Open WebUI needs the admin API key for that: OPENWEBUI_ADMIN_TOKEN, or asked
for once. Disconnecting keeps the agent's memories in Honcho.
USAGE
  exit "${1:-2}"
}
planning=false disconnect=false all=false
while [[ ${1:-} == -* ]]; do
  case $1 in
    --dry-run) planning=true ;;
    --disconnect) disconnect=true ;;
    --all) all=true ;;
    -h|--help) usage 0 2>&1 ;;
    *) usage ;;
  esac
  shift
done
(( $# <= 1 || $# == 3 )) || usage
if $all; then (( $# <= 1 )) && ! $disconnect || usage; fi
honcho_ct=${1:-} kind=${2:-} agent_ct=${3:-}
valid_ct() { [[ $1 =~ ^[1-9][0-9]{2,8}$ ]]; }
[[ -z $honcho_ct ]] || valid_ct "$honcho_ct" || { echo 'Invalid CT ID' >&2; exit 2; }
if (( $# == 3 )); then
  valid_ct "$agent_ct" || { echo 'Invalid CT ID' >&2; exit 2; }
  [[ $kind =~ ^(hermes|openclaw|opencode|deepseek-harness|pithagoras)$ ]] || { echo 'Invalid agent kind' >&2; exit 2; }
  if $planning; then
    if $disconnect; then
      printf '+ reconfigure %s CT %s without Honcho, revoke client %s-%s in CT %s and close its firewall to the agent\n' \
        "$kind" "$agent_ct" "$kind" "$agent_ct" "$honcho_ct"
    else
      printf '+ admit CT %s to ports 8000 and 3000 of Honcho CT %s\n' "$agent_ct" "$honcho_ct"
      printf '+ reconfigure %s CT %s with that Honcho; keep or issue client %s-%s, with a workspace of its own\n' \
        "$kind" "$agent_ct" "$kind" "$agent_ct"
    fi
    exit 0
  fi
fi
die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
note() { printf '%s\n' "$*" >&2; }
source_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
self=$source_dir/connect-agent.sh
targets=$(cd -- "$source_dir/.." && pwd)
pve_etc=${PVE_ETC:-/etc/pve}
export PVE_NODES_DIR=${PVE_NODES_DIR:-$pve_etc/nodes}
export OSR_PVE_NODES_DIR=${OSR_PVE_NODES_DIR:-$PVE_NODES_DIR}
# The admin key is given to the agents' provisioners only, through their environment.
admin_token=${OPENWEBUI_ADMIN_TOKEN:-}
unset OPENWEBUI_ADMIN_TOKEN
# shellcheck disable=SC2034  # read by the sourced helpers
dry_run=0
# shellcheck source=pve-select.sh
source "$source_dir/pve-select.sh"
# shellcheck source=client-lib.sh
source "$source_dir/client-lib.sh"
# shellcheck source=../webui-status.sh
source "$targets/webui-status.sh"

stage=$(mktemp -d)
own_pct=false
cleanup() {
  ! $own_pct || pct --osr-close </dev/null >/dev/null 2>&1 || true
  rm -rf -- "$stage"
}
trap cleanup EXIT
# pct for the whole cluster, for this script and the provisioners it runs,
# unless the caller (this script, for each agent) already put it on PATH.
real_pct=$(command -v pct) || die 'Missing pct: run this as root on a Proxmox node.'
if ! grep -q 'pct-cluster' "$real_pct"; then
  cluster_pct=$targets/../tools/pct-cluster.sh
  [[ -r $cluster_pct ]] || die "Missing $cluster_pct: run this from a full checkout."
  install -d -m 0700 "$stage/bin" "$stage/ssh"
  printf '#!/bin/sh\nexec bash %q "$@"\n' "$cluster_pct" > "$stage/bin/pct"
  chmod 0700 "$stage/bin/pct"
  export OSR_REAL_PCT=$real_pct OSR_SSH_CONTROL_DIR=$stage/ssh PATH=$stage/bin:$PATH
  own_pct=true
fi
# Every node's CT configurations in one directory, where the provisioners'
# helpers look a CT up by tag or address.
if [[ -z ${PVE_LXC_DIR:-} ]]; then
  install -d -m 0700 "$stage/lxc"
  for file in "$PVE_NODES_DIR"/*/lxc/*.conf; do
    [[ ! -f $file ]] || ln -sfn -- "$file" "$stage/lxc/${file##*/}"
  done
  export PVE_LXC_DIR=$stage/lxc
fi

# --- What an agent CT records -----------------------------------------------------
# setting NAME: NAME from the settings $agent_ct records.
setting() {
  local file=/etc/$kind-target/settings
  [[ $kind != deepseek-harness ]] || file=/etc/deepseek-harness/settings
  # shellcheck disable=SC2016  # the guest shell expands them
  pct exec "$agent_ct" -- sh -c '[ ! -r "$2" ] || sed -n "s/^$1=//p" "$2"' sh "$1" "$file" </dev/null 2>/dev/null |
    tail -n 1 | tr -d "\"'\r\n" || true
}
# honcho_address: the IPv4 address of the Honcho $agent_ct uses, or nothing.
honcho_address() {
  local name=HONCHO_URL
  [[ $kind != deepseek-harness ]] || name=DSH_HONCHO_MCP_URL
  hc_url_ip "$(setting "$name")"
}
# key_accepted: the Honcho CT accepts the key in $agent_ct, for its own workspace.
key_accepted() {
  local file=/root/$kind-deploy/honcho-api-key name have
  [[ $kind != deepseek-harness ]] || file=/etc/deepseek-harness/honcho-api-key
  name=$(hc_client_name "$kind" "$agent_ct")
  have=$(hc_key_sha256 "$agent_ct" "$file" </dev/null)
  [[ -n $have ]] && pct exec "$honcho_ct" -- "$HC_CLIENTS" has "$name" "$have" --workspace "$name" </dev/null >/dev/null 2>&1
}
# in_webui: the agent is offered in Open WebUI, so its reconfigure needs the key.
in_webui() {
  local name
  case $kind in
    hermes) name=HERMES_API_SERVER ;;
    openclaw) name=OPENCLAW_API ;;
    opencode) name=OPENCODE_API ;;
    pithagoras) name=PITHAGORAS_API ;;
    *) name=DSH_API ;;
  esac
  [[ $(setting "$name") == true ]]
}
ask_admin_token() {
  [[ -z $admin_token ]] || return 0
  [[ ${NONINTERACTIVE:-false} != true && -t 0 ]] ||
    die 'Set OPENWEBUI_ADMIN_TOKEN: the agent is in Open WebUI, and its reconfigure registers it there again.'
  IFS= read -r -s -p '  Open WebUI admin API key (not shown): ' admin_token || true
  printf '\n' >&2
  [[ -n $admin_token ]] || die 'No admin key given; nothing was changed.'
}
# honcho_ip: the Honcho CT's address, once the CT is known to be one.
find_honcho_ip() {
  pct exec "$honcho_ct" -- test -x "$HC_CLIENTS" </dev/null 2>/dev/null ||
    die "CT $honcho_ct is not a running Honcho CT with a client gateway (no honcho-clients command)."
  honcho_ip=$(pve_ct_net "$honcho_ct" ip)
  [[ -n $honcho_ip ]] || honcho_ip=$(pct exec "$honcho_ct" -- hostname -I </dev/null | tr -d '\r' | tr ' ' '\n' |
    grep -m1 -E '^[0-9]+(\.[0-9]+){3}$' || true)
  [[ -n $honcho_ip ]] || die "Could not find the address of Honcho CT $honcho_ct."
}

# --- No agent named: find the CTs and ask -------------------------------------------
# honcho_tagged: the CTs tagged honcho, one ID a line.
honcho_tagged() {
  local file
  for file in "$PVE_LXC_DIR"/*.conf; do
    [[ -f $file ]] || continue
    # The first section only: later [snapshot] sections repeat old settings.
    awk '/^\[/ { exit }
         /^tags:/ { sub(/^tags:[[:space:]]*/, ""); if ((";" $0 ";") ~ /[;, ]honcho[;, ]/) found = 1 }
         END { exit !found }' "$file" || continue
    file=${file##*/}; printf '%s\n' "${file%.conf}"
  done
}
# agent_state: what $agent_ct is to $honcho_ct. Sets state (new, connected,
# other or down) and its label.
agent_state() {
  local status address
  status=$(pct status "$agent_ct" </dev/null 2>/dev/null) || {
    state=down label='not reachable: its node is offline or refuses SSH (tools/setup-cluster-ssh.sh)'; return
  }
  [[ $status == *running* ]] || { state=down label='stopped: start it, then run this again'; return; }
  address=$(honcho_address)
  if [[ -z $address ]]; then state=new label='not connected'
  elif [[ $address != "$honcho_ip" ]]; then
    if [[ -n $(pve_ct_with_ip "$address") ]]; then state=other label="connected to another Honcho, at $address"
    else state=new label="not connected: no CT has its Honcho's address, $address"; fi
  elif key_accepted; then state=connected label=connected
  else state=new label='not connected: Honcho does not know its key'; fi
}
choose_agents() {
  local verb=connect line id connected=false chosen='' offer='' choices='' failed='' honcho_cts state label needs_token=''
  local -A kinds=()
  local -a flags=()
  ! $disconnect || { verb=disconnect; flags=(--disconnect); }
  ! $planning || flags+=(--dry-run)
  honcho_cts=$(honcho_tagged | paste -sd' ' -)
  if [[ -z $honcho_ct ]]; then
    [[ -n $honcho_cts ]] || die 'No CT tagged honcho was found in the cluster. Run this as root on a Proxmox node, or name the Honcho CT.'
    if [[ $honcho_cts != *' '* ]]; then honcho_ct=$honcho_cts
    else
      pve_interactive || die "The cluster has several Honcho CTs ($honcho_cts): name one."
      # shellcheck disable=SC2329  # called by pve_suggest
      valid_honcho() { [[ -n $1 && $1 != *' '* && " $honcho_cts " == *" $1 "* ]]; }
      pve_section 'Honcho container'
      pve_note "Found: $honcho_cts"
      pve_suggest honcho_ct 'Honcho CT ID' '' valid_honcho 'Enter one of the IDs above.'
    fi
  fi
  find_honcho_ip
  pve_scan_agents
  printf '\n== Agents for Honcho CT %s (%s) ==\n' "$honcho_ct" "$honcho_ip" >&2
  # For information: the provisioner connects it, not this script.
  webui_status honcho 'Honcho Memory' "$honcho_ct" "$HC_CLIENTS" honcho
  (( ${#PVE_AGENTS[@]} )) || { echo '  No agent CT was found in the cluster.' >&2; return 0; }
  for line in "${PVE_AGENTS[@]}"; do
    [[ $line =~ ^([a-z-]+):\ CT\ ([0-9]+) ]] || continue
    kind=${BASH_REMATCH[1]} agent_ct=${BASH_REMATCH[2]}
    agent_state
    printf '  %s\n      %s\n' "$line" "$label" >&2
    [[ $state != connected ]] || connected=true
    if $disconnect; then [[ $state == connected ]] || continue
    else
      [[ $state == new || $state == other ]] || continue
      [[ $state == other ]] || offer+="${offer:+ }$agent_ct"
    fi
    kinds[$agent_ct]=$kind choices+="${choices:+ }$agent_ct"
    ! in_webui || needs_token+=" $agent_ct "
  done
  if $connected && ! $disconnect; then
    echo '  To disconnect an agent, run this again with --disconnect.' >&2
  fi
  [[ -n $choices ]] || { printf '  Nothing to %s.\n' "$verb" >&2; return 0; }
  if $all; then chosen=$offer
  else
    pve_interactive || { printf 'Nothing was changed. Name an agent%s, or run this at a terminal.\n' \
      "$($disconnect || echo ', add --all to connect the new ones')" >&2; exit 2; }
    # shellcheck disable=SC2329  # called by _pve_read
    valid_choice() { local id; for id in $1; do [[ " $choices " == *" $id "* ]] || return 1; done; }
    if $disconnect; then echo '  This revokes the key of each agent you name and restarts the agent. Its memories stay in Honcho.' >&2
    else echo '  Each agent gets a key and a memory of its own. It is reconfigured and restarted, which takes a few minutes.' >&2; fi
    _pve_read chosen "Agent CT IDs to $verb$([[ -z $offer ]] && echo ' (Enter for none)' || echo ' (none to skip)')" \
      "$offer" valid_choice "Choose from: $choices (space-separated), or none."
  fi
  chosen=$(pve_unique_words "$chosen")
  [[ -n $chosen ]] || { echo 'Nothing was changed.' >&2; return 0; }
  for id in $chosen; do
    if [[ $needs_token == *" $id "* ]] && ! $planning; then ask_admin_token; fi
  done
  # Each in a process of its own: one that fails does not stop the others.
  for id in $chosen; do
    printf '\n%s CT %s:\n' "${kinds[$id]}" "$id"
    OPENWEBUI_ADMIN_TOKEN=$admin_token bash "$self" ${flags[@]+"${flags[@]}"} "$honcho_ct" "${kinds[$id]}" "$id" </dev/null ||
      failed+=" $id"
  done
  [[ -z $failed ]] || die "Could not $verb agent CT$failed (reason above). Fix it, then run this again: bash targets/honcho/connect-agent.sh"
}
if (( $# <= 1 )); then
  choose_agents
  exit 0
fi

# --- One agent ------------------------------------------------------------------------
# honcho_admission IP add|remove: the agent's two rules in the Honcho CT's
# firewall, as targets/honcho/provision-lxc.sh writes them. Every other line is
# kept, and the shared swap checks that the file did not change meanwhile.
# Prints "changed" when it did change the file.
honcho_admission() {
  local ip=$1 action=$2 firewall=$pve_etc/firewall/$honcho_ct.fw
  [[ -f $firewall ]] || return 0
  cp -- "$firewall" "$stage/seen"
  python3 - "$stage/seen" "$stage/new" "$ip" "$action" <<'PY' || die "Could not prepare the change to $firewall."
import pathlib, sys
seen, new, ip, action = sys.argv[1:]
lines = pathlib.Path(seen).read_text().splitlines()
rules = [f"IN ACCEPT -source {ip}/32 -p tcp -dport {port} -log nolog # osr-honcho-{tag}"
         for port, tag in (("8000", "api"), ("3000", "client-mcp"))]
if action == "remove":
    lines = [line for line in lines if line not in rules]
elif missing := [rule for rule in rules if rule not in lines]:
    if "[RULES]" not in lines:
        raise SystemExit("The Honcho CT's firewall file has no [RULES] section")
    at = lines.index("[RULES]") + 1
    lines[at:at] = missing
pathlib.Path(new).write_text("\n".join(lines) + "\n")
PY
  ! cmp -s "$stage/seen" "$stage/new" || return 0
  perl "$targets/pve-firewall-swap.pl" "$firewall" "$stage/seen" "$stage/new" "$honcho_ct" "$pve_etc" >&2 ||
    die "Could not safely update $firewall."
  echo changed
}
# reconfigure NAME=VALUE...: the agent's own provisioner with its recorded
# settings, asking nothing.
reconfigure() {
  local router='' address
  address=$(setting "$([[ $kind == deepseek-harness ]] && echo DSH_ROUTER_URL || echo ROUTER_URL)")
  address=$(hc_url_ip "$address/")
  [[ -z $address ]] || router=$(pve_ct_with_ip "$address")
  router=${router:-$(pve_tagged_ct osr-router)}
  [[ -n $router ]] || die "Could not tell which CT is the router of $kind CT $agent_ct."
  OPENWEBUI_ADMIN_TOKEN=$admin_token env "$@" "CT_ID=$agent_ct" "ROUTER_CT_ID=$router" NONINTERACTIVE=true \
    bash "$targets/$kind/provision-lxc.sh" --reconfigure </dev/null
}

pct status "$agent_ct" </dev/null 2>/dev/null | grep -q 'status: running' || die "$kind CT $agent_ct is not running."
find_honcho_ip
agent_ip=$(pct exec "$agent_ct" -- ip -4 route get "$honcho_ip" </dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -n 1)
[[ -n $agent_ip ]] || die "Could not find the address of CT $agent_ct."
if $disconnect; then
  [[ $(honcho_address) == "$honcho_ip" ]] || die "$kind CT $agent_ct is not connected to Honcho CT $honcho_ct."
  ! in_webui || ask_admin_token
  reconfigure HONCHO_URL= || die "$kind CT $agent_ct was not disconnected (above)."
  honcho_admission "$agent_ip" remove >/dev/null || die "$kind CT $agent_ct is disconnected, but Honcho CT $honcho_ct's firewall still admits it (above)."
  echo "$kind CT $agent_ct is disconnected from Honcho; its memories stay in CT $honcho_ct."
  exit 0
fi
! in_webui || ask_admin_token
changed=$(honcho_admission "$agent_ip" add) || exit 1
if [[ -n $changed ]]; then
  note "Honcho CT $honcho_ct admits $agent_ip. Waiting for Proxmox to apply the rule."
  sleep 12     # pve-firewall compiles changed rules every 10 seconds
fi
reconfigure "HONCHO_URL=http://$honcho_ip:8000" "HONCHO_CT_ID=$honcho_ct" ||
  die "$kind CT $agent_ct was not connected (above)."
key_accepted || die "$kind CT $agent_ct was reconfigured, but Honcho CT $honcho_ct does not accept its key."
echo "$kind CT $agent_ct is connected to Honcho CT $honcho_ct as $(hc_client_name "$kind" "$agent_ct")."
