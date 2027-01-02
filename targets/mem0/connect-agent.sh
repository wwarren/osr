#!/usr/bin/env bash
# Connect installed agent CTs to the Mem0 CT, or disconnect them. Run on any
# Proxmox node: the CTs may be on other nodes (tools/pct-cluster.sh). Without
# an agent it finds the Mem0 CT and the agent CTs by their tags and asks which
# to connect; the agent provisioners name theirs, through client-lib.sh.
set -euo pipefail

usage() {
  cat >&2 <<'USAGE'
Usage: connect-agent.sh [--dry-run] [--all | --disconnect] [MEM0_CT_ID]
       connect-agent.sh [--dry-run] MEM0_CT_ID AGENT_KIND AGENT_CT_ID [http://MEM0_IP:8888]
       connect-agent.sh [--dry-run] --disconnect MEM0_CT_ID AGENT_KIND AGENT_CT_ID

The first form finds the CTs in the whole cluster by their tags (mem0;
hermes, openclaw, deepseek-harness, opencode, pithagoras, vibe), shows which agents are connected
and asks which to connect or disconnect. --all connects every running agent
that is not connected yet, without asking.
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
(( $# <= 1 || $# == 3 || $# == 4 )) || usage
if $all; then (( $# <= 1 )) && ! $disconnect || usage; fi
mem0_ct=${1:-} kind=${2:-} agent_ct=${3:-} url=${4:-}
url=${url%/}
valid_ct() { [[ $1 =~ ^[1-9][0-9]{2,8}$ ]]; }
[[ -z $mem0_ct ]] || valid_ct "$mem0_ct" || { echo 'Invalid CT ID' >&2; exit 2; }
if (( $# >= 3 )); then
  valid_ct "$mem0_ct" && valid_ct "$agent_ct" || { echo 'Invalid CT ID' >&2; exit 2; }
  [[ $kind =~ ^(hermes|openclaw|opencode|deepseek-harness|pithagoras|vibe)$ ]] || { echo 'Invalid agent kind' >&2; exit 2; }
fi
mem0_ip=''
if [[ -n $url ]]; then
  [[ $url =~ ^http://([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+):8888$ ]] || { echo 'Expected http://MEM0_IP:8888' >&2; exit 2; }
  mem0_ip=${BASH_REMATCH[1]}
fi
name=$kind-$agent_ct
source_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
pve_etc=${PVE_ETC:-/etc/pve}
if $planning && (( $# >= 3 )); then
  if $disconnect; then
    printf '+ revoke Mem0 client %s in CT %s; remove its MCP server, key and firewall rules\n' "$name" "$mem0_ct"
  else
    printf '+ keep or issue Mem0 client %s in CT %s, with a memory of its own\n' "$name" "$mem0_ct"
    printf '+ admit CT %s to port 8888 of CT %s in both firewalls and configure its Mem0 MCP server\n' "$agent_ct" "$mem0_ct"
  fi
  exit 0
fi
stage=$(mktemp -d)
own_pct=false
cleanup() {
  ! $own_pct || pct --osr-close </dev/null >/dev/null 2>&1 || true
  rm -rf -- "$stage"
}
trap cleanup EXIT
# pct for the whole cluster, unless the caller (tools/upgrade-all.sh, or this
# script for each agent) already put the wrapper on PATH.
real_pct=$(command -v pct) || { echo 'Missing pct: run this as root on a Proxmox node.' >&2; exit 1; }
if ! grep -q 'pct-cluster' "$real_pct"; then
  cluster_pct=$source_dir/../../tools/pct-cluster.sh
  [[ -r $cluster_pct ]] || { echo "Missing $cluster_pct: run this from a full checkout." >&2; exit 1; }
  install -d -m 0700 "$stage/bin" "$stage/ssh"
  printf '#!/bin/sh\nexec bash %q "$@"\n' "$cluster_pct" > "$stage/bin/pct"
  chmod 0700 "$stage/bin/pct"
  export OSR_REAL_PCT=$real_pct OSR_SSH_CONTROL_DIR=$stage/ssh PATH=$stage/bin:$PATH
  own_pct=true
fi

# first_ip CT: the CT's first IPv4 address (static or DHCP).
first_ip() {
  pct exec "$1" -- hostname -I | tr -d '\r' | tr ' ' '\n' | grep -m1 -E '^[0-9]+(\.[0-9]+){3}$' || true
}
# source_ip CT DEST: the address CT sends from when it talks to DEST.
source_ip() {
  pct exec "$1" -- ip -4 route get "$2" | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -n 1
}
# record FILE VALUE: a note in the agent CT's /etc/osr-mem0-client.
record() {
  # shellcheck disable=SC2016  # the guest shell expands them
  pct exec "$agent_ct" -- sh -c 'printf "%s\n" "$2" > "/etc/osr-mem0-client/$1"' sh "$1" "$2"
}
recorded() {
  # shellcheck disable=SC2016
  pct exec "$agent_ct" -- sh -c '[ ! -r "/etc/osr-mem0-client/$1" ] || cat "/etc/osr-mem0-client/$1"' sh "$1" 2>/dev/null |
    tr -d '\r\n' || true
}
# fw_rules CT TAG DROP RULE: in CT's Proxmox firewall, drop the lines tagged
# "# TAG" that have the word DROP (all of them when DROP is "-") and put RULE
# (may be empty) first under [RULES]. Every other line is kept, and a file that
# already holds exactly this is left alone. The shared Proxmox swap helper
# checks that the file did not change while we prepared the edit.
fw_rules() {
  local ct=$1 tag=$2 drop=$3 rule=$4 firewall=$pve_etc/firewall/$1.fw
  [[ -f $firewall ]] || return 0
  cp -- "$firewall" "$stage/seen"
  python3 - "$stage/seen" "$stage/new" "$tag" "$drop" "$rule" <<'PY'
import pathlib, sys
seen, new, tag, drop, rule = sys.argv[1:]
old = pathlib.Path(seen).read_text()
lines = old.splitlines()
owned = [line for line in lines if line.endswith("# " + tag) and (drop == "-" or drop in line.split())]
if owned == ([rule] if rule else []):
    pathlib.Path(new).write_text(old)
    raise SystemExit
lines = [line for line in lines if line not in owned]
if rule:
    if "[RULES]" not in lines:
        raise SystemExit("The firewall file has no [RULES] section")
    lines.insert(lines.index("[RULES]") + 1, rule)
pathlib.Path(new).write_text("\n".join(lines) + "\n")
PY
  perl "$source_dir/../pve-firewall-swap.pl" "$firewall" "$stage/seen" "$stage/new" "$ct" "$pve_etc" || {
    echo "Could not safely update $firewall" >&2; return 1;
  }
}
# key_accepted: the Mem0 CT accepts the key in the agent CT, as this agent's.
key_accepted() {
  local have
  have=$(pct exec "$agent_ct" -- sh -c "[ -s /etc/osr-mem0-client/key ] && tr -d '\r\n\t ' < /etc/osr-mem0-client/key | sha256sum | cut -d' ' -f1" 2>/dev/null | tr -d '\r' || true)
  [[ -n $have ]] && pct exec "$mem0_ct" -- /usr/local/sbin/mem0-clients has "$kind-$agent_ct" "$have"
}
agent_python() {
  pct exec "$agent_ct" -- sh -c 'command -v python3 >/dev/null 2>&1 ||
    { apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends python3 >/dev/null; }'
  pct push "$agent_ct" "$source_dir/connect-agent.py" /root/osr-mem0-connect.py --perms 0600
  pct exec "$agent_ct" -- python3 /root/osr-mem0-connect.py "$@"
  pct exec "$agent_ct" -- rm -f /root/osr-mem0-connect.py
}

# --- No agent named: find the CTs and ask ---------------------------------------
die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
# find_mem0_cts: the CTs tagged mem0 on every node, one ID a line.
find_mem0_cts() {
  local file
  for file in "$PVE_NODES_DIR"/*/lxc/*.conf; do
    [[ -f $file ]] || continue
    # The first section only: later [snapshot] sections repeat old settings.
    awk '/^\[/ { exit }
         /^tags:/ { sub(/^tags:[[:space:]]*/, ""); if ((";" $0 ";") ~ /[;, ]mem0[;, ]/) found = 1 }
         END { exit !found }' "$file" || continue
    file=${file##*/}; printf '%s\n' "${file%.conf}"
  done
}
# agent_state: what $agent_ct is to $mem0_ct. Sets state (new, connected, other
# or down), its label, and other_mem0 for an agent of another Mem0 CT.
agent_state() {
  local status recorded_mem0
  other_mem0=''
  status=$(pct status "$agent_ct" </dev/null 2>/dev/null) || {
    state=down label='not reachable: its node is offline or refuses SSH (tools/setup-cluster-ssh.sh)'; return
  }
  [[ $status == *running* ]] || { state=down label='stopped: start it, then run this again'; return; }
  recorded_mem0=$(recorded mem0-ct </dev/null)
  if [[ -z $recorded_mem0 ]]; then state=new label='not connected'
  elif [[ $recorded_mem0 == "$mem0_ct" ]]; then
    if key_accepted </dev/null; then state=connected label=connected
    else state=new label='not connected: the Mem0 CT does not know its key'; fi
  elif [[ " $mem0_cts " == *" $recorded_mem0 "* ]]; then
    state=other other_mem0=$recorded_mem0 label="connected to Mem0 CT $recorded_mem0"
  else state=new label="not connected: its Mem0 CT $recorded_mem0 is gone"; fi
}
choose_agents() {
  local verb=connect line id connected=false chosen='' offer='' choices='' failed='' self=$source_dir/connect-agent.sh
  local state label other_mem0
  local -A kinds=() others=()
  local -a flags=()
  ! $disconnect || verb=disconnect
  ! $planning || flags=(--dry-run)
  # shellcheck source=pve-select.sh
  source "$source_dir/pve-select.sh"
  # shellcheck source=../webui-status.sh
  source "$source_dir/../webui-status.sh"
  export PVE_NODES_DIR=${PVE_NODES_DIR:-$pve_etc/nodes}
  export OSR_PVE_NODES_DIR=${OSR_PVE_NODES_DIR:-$PVE_NODES_DIR}

  mem0_cts=$(find_mem0_cts | paste -sd' ' -)
  if [[ -z $mem0_ct ]]; then
    [[ -n $mem0_cts ]] || die 'No CT tagged mem0 was found in the cluster. Run this as root on a Proxmox node, or name the Mem0 CT.'
    if [[ $mem0_cts != *' '* ]]; then mem0_ct=$mem0_cts
    else
      pve_interactive || die "The cluster has several Mem0 CTs ($mem0_cts): name one."
      # shellcheck disable=SC2329  # called by pve_suggest
      valid_mem0() { [[ -n $1 && $1 != *' '* && " $mem0_cts " == *" $1 "* ]]; }
      pve_section 'Mem0 container'
      pve_note "Found: $mem0_cts"
      pve_suggest mem0_ct 'Mem0 CT ID' '' valid_mem0 'Enter one of the IDs above.'
    fi
  fi
  pct exec "$mem0_ct" -- test -x /usr/local/sbin/mem0-clients </dev/null 2>/dev/null ||
    die "CT $mem0_ct is not a running Mem0 CT (no mem0-clients command)."

  pve_scan_agents
  printf '\n== Agents for Mem0 CT %s ==\n' "$mem0_ct" >&2
  # For information: the provisioner connects it, not this script.
  webui_status mem0 'Mem0 Memory' "$mem0_ct" /usr/local/sbin/mem0-clients mem0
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
      others[$agent_ct]=$other_mem0
    fi
    kinds[$agent_ct]=$kind choices+="${choices:+ }$agent_ct"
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
    if $disconnect; then echo '  This revokes the key of each agent you name and restarts the agent.' >&2
    else echo '  Each agent gets a key and a memory of its own, and is restarted.' >&2; fi
    _pve_read chosen "Agent CT IDs to $verb$([[ -z $offer ]] && echo ' (Enter for none)' || echo ' (none to skip)')" \
      "$offer" valid_choice "Choose from: $choices (space-separated), or none."
  fi
  chosen=$(pve_unique_words "$chosen")
  [[ -n $chosen ]] || { echo 'Nothing was changed.' >&2; return 0; }

  # Each in a process of its own: one that fails does not stop the others.
  for id in $chosen; do
    printf '\n%s CT %s:\n' "${kinds[$id]}" "$id"
    if $disconnect; then
      bash "$self" "${flags[@]}" --disconnect "$mem0_ct" "${kinds[$id]}" "$id" </dev/null || failed+=" $id"
      continue
    fi
    if [[ -n ${others[$id]} ]] &&
       ! bash "$self" "${flags[@]}" --disconnect "${others[$id]}" "${kinds[$id]}" "$id" </dev/null; then
      failed+=" $id"; continue
    fi
    bash "$self" "${flags[@]}" "$mem0_ct" "${kinds[$id]}" "$id" </dev/null || failed+=" $id"
  done
  [[ -z $failed ]] || die "Could not $verb agent CT$failed (reason above). Fix it, then run this again: bash targets/mem0/connect-agent.sh"
}
if (( $# <= 1 )); then
  choose_agents
  exit 0
fi

# --- One agent --------------------------------------------------------------------
if $disconnect; then
  admitted=$(recorded address)
  if ! pct exec "$mem0_ct" -- /usr/local/sbin/mem0-clients revoke "$name" --missing-ok; then
    echo "Could not revoke $name in Mem0 CT $mem0_ct; the agent connection was left in place so you can retry." >&2
    exit 1
  fi
  agent_python remove "$kind"
  fw_rules "$agent_ct" osr-mem0-agent - ''
  [[ -z $admitted ]] || fw_rules "$mem0_ct" osr-mem0-client "$admitted/32" ''
  pct exec "$agent_ct" -- rm -rf /etc/osr-mem0-client
  echo "$kind CT $agent_ct is disconnected from Mem0."
  exit 0
fi

pct exec "$mem0_ct" -- test -x /usr/local/sbin/mem0-clients || {
  echo "Mem0 CT $mem0_ct has no mem0-clients command; upgrade it first" >&2; exit 1;
}
if [[ -z $mem0_ip ]]; then
  mem0_ip=$(first_ip "$mem0_ct")
  [[ -n $mem0_ip ]] || { echo "Could not find the address of Mem0 CT $mem0_ct" >&2; exit 1; }
  url=http://$mem0_ip:8888
fi
agent_ip=$(source_ip "$agent_ct" "$mem0_ip")
[[ -n $agent_ip ]] || { echo "Could not find the address of CT $agent_ct" >&2; exit 1; }

# A key the Mem0 CT still accepts is kept, with the scope it has there.
if ! key_accepted; then
  pct exec "$mem0_ct" -- /usr/local/sbin/mem0-clients issue "$name" > "$stage/key"
  [[ -s $stage/key ]] || { echo "Mem0 CT $mem0_ct returned no key" >&2; exit 1; }
  pct exec "$agent_ct" -- install -d -m 0700 /etc/osr-mem0-client
  pct push "$agent_ct" "$stage/key" /etc/osr-mem0-client/key --perms 0600
fi
previous=$(recorded address)
record mem0-ct "$mem0_ct"
record address "$agent_ip"

# The agent may send to the gateway, and the Mem0 CT admits it.
fw_rules "$agent_ct" osr-mem0-agent - "OUT ACCEPT -dest $mem0_ip/32 -p tcp -dport 8888 -log nolog # osr-mem0-agent"
[[ -z $previous || $previous == "$agent_ip" ]] || fw_rules "$mem0_ct" osr-mem0-client "$previous/32" ''
fw_rules "$mem0_ct" osr-mem0-client "$agent_ip/32" \
  "IN ACCEPT -source $agent_ip/32 -p tcp -dport 8888 -log nolog # osr-mem0-client"
agent_python "$kind" "$url" "$name"
