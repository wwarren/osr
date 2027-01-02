#!/usr/bin/env bash
# Connect installed agent CTs to the RAG CT, or disconnect them. Run on any
# Proxmox node: the CTs may be on other nodes (tools/pct-cluster.sh). Without
# an agent it finds the RAG CT and the agent CTs by their tags and asks which
# to connect; the agent provisioners name theirs, through client-lib.sh.
set -euo pipefail

usage() {
  cat >&2 <<'USAGE'
Usage: connect-agent.sh [--dry-run] [--all | --disconnect] [RAG_CT_ID]
       connect-agent.sh [--dry-run] RAG_CT_ID AGENT_KIND AGENT_CT_ID [http://RAG_IP:8091]
       connect-agent.sh [--dry-run] --disconnect RAG_CT_ID AGENT_KIND AGENT_CT_ID

The first form finds the CTs in the whole cluster by their tags (rag-mcp;
hermes, openclaw, deepseek-harness, opencode, pithagoras, vibe), shows which agents are connected
and asks which to connect or disconnect. --all connects every running agent
that is not connected yet, without asking.

An agent gets two keys: one for the MCP tools, which only read, and one for the
REST API (8090) that may add, replace and delete documents of the first
collection. The osr-rag-upload command uses the second one, and a block in the
agent's AGENTS.md tells it when to. RAG_AGENT_UPLOAD=false leaves the second out, or revokes it; the
choice is recorded in the agent CT. RAG_AGENT_UPLOAD=true gives it back.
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
rag_ct=${1:-} kind=${2:-} agent_ct=${3:-} url=${4:-}
url=${url%/}
valid_ct() { [[ $1 =~ ^[1-9][0-9]{2,8}$ ]]; }
[[ -z $rag_ct ]] || valid_ct "$rag_ct" || { echo 'Invalid CT ID' >&2; exit 2; }
if (( $# >= 3 )); then
  valid_ct "$rag_ct" && valid_ct "$agent_ct" || { echo 'Invalid CT ID' >&2; exit 2; }
  [[ $kind =~ ^(hermes|openclaw|opencode|deepseek-harness|pithagoras|vibe)$ ]] || { echo 'Invalid agent kind' >&2; exit 2; }
fi
rag_ip=''
if [[ -n $url ]]; then
  [[ $url =~ ^http://([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+):8091$ ]] || { echo 'Expected http://RAG_IP:8091' >&2; exit 2; }
  rag_ip=${BASH_REMATCH[1]}
fi
name=$kind-$agent_ct
[[ ${RAG_AGENT_UPLOAD:-} =~ ^(true|false)?$ ]] || { echo 'RAG_AGENT_UPLOAD must be true or false' >&2; exit 2; }
source_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
pve_etc=${PVE_ETC:-/etc/pve}
if $planning && (( $# >= 3 )); then
  if $disconnect; then
    printf '+ revoke RAG client %s in CT %s; remove its MCP server, keys and firewall rules\n' "$name" "$rag_ct"
  else
    printf '+ keep or issue RAG client %s in CT %s; a new one may read the shared collection\n' "$name" "$rag_ct"
    printf '+ admit CT %s to port 8091 of CT %s in both firewalls and configure its RAG MCP server\n' "$agent_ct" "$rag_ct"
    case ${RAG_AGENT_UPLOAD:-} in
      false) printf '+ revoke RAG client %s-upload, if there is one\n' "$name" ;;
      *) printf '+ keep or issue RAG client %s-upload, which may write to the shared collection through port 8090%s\n' "$name" \
           "$([[ -n ${RAG_AGENT_UPLOAD:-} ]] || echo ', unless the agent CT records RAG_AGENT_UPLOAD=false')" ;;
    esac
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
# record FILE VALUE: a note in the agent CT's /etc/osr-rag-client.
record() {
  # shellcheck disable=SC2016  # the guest shell expands them
  pct exec "$agent_ct" -- sh -c 'printf "%s\n" "$2" > "/etc/osr-rag-client/$1"' sh "$1" "$2"
}
recorded() {
  # shellcheck disable=SC2016
  pct exec "$agent_ct" -- sh -c '[ ! -r "/etc/osr-rag-client/$1" ] || cat "/etc/osr-rag-client/$1"' sh "$1" 2>/dev/null |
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
# key_accepted [upload]: the RAG CT accepts the key in the agent CT, as this
# agent's; with "upload", its key for the REST API.
key_accepted() {
  local have file=/etc/osr-rag-client/${1:+$1-}key
  have=$(pct exec "$agent_ct" -- sh -c "[ -s $file ] && tr -d '\r\n\t ' < $file | sha256sum | cut -d' ' -f1" 2>/dev/null | tr -d '\r' || true)
  [[ -n $have ]] && pct exec "$rag_ct" -- /usr/local/sbin/rag-clients has "$kind-$agent_ct${1:+-$1}" "$have"
}
# new_key PERMISSION [upload]: a new key of the agent, which may reach the first
# collection. Granted before the key gets to the agent: a failure in between
# issues and grants again.
new_key() {
  local permission=$1 suffix=${2:-} client=$name${2:+-$2} collection
  local -a options=()
  [[ -z $suffix ]] || options=(--surface api)
  collection=$(pct exec "$rag_ct" -- sed -n 's/^RAG_COLLECTION=//p' /etc/osr-rag/settings | tr -d '\r' | head -n 1)
  pct exec "$rag_ct" -- /usr/local/sbin/rag-clients issue "$client" ${options[@]+"${options[@]}"} > "$stage/key"
  [[ -s $stage/key ]] || { echo "RAG CT $rag_ct returned no key for $client" >&2; exit 1; }
  pct exec "$rag_ct" -- /usr/local/sbin/rag-clients grant "$client" "${collection:-shared}" "$permission" --if-none
  pct exec "$agent_ct" -- install -d -m 0700 /etc/osr-rag-client
  pct push "$agent_ct" "$stage/key" "/etc/osr-rag-client/${suffix:+$suffix-}key" --perms 0600
}
agent_python() {
  pct exec "$agent_ct" -- sh -c 'command -v python3 >/dev/null 2>&1 ||
    { apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends python3 >/dev/null; }'
  pct push "$agent_ct" "$source_dir/connect-agent.py" /root/osr-rag-connect.py --perms 0600
  pct exec "$agent_ct" -- python3 /root/osr-rag-connect.py "$@"
  pct exec "$agent_ct" -- rm -f /root/osr-rag-connect.py
}

# --- No agent named: find the CTs and ask ---------------------------------------
die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
# find_rag_cts: the CTs tagged rag-mcp on every node, one ID a line.
find_rag_cts() {
  local file
  for file in "$PVE_NODES_DIR"/*/lxc/*.conf; do
    [[ -f $file ]] || continue
    # The first section only: later [snapshot] sections repeat old settings.
    awk '/^\[/ { exit }
         /^tags:/ { sub(/^tags:[[:space:]]*/, ""); if ((";" $0 ";") ~ /[;, ]rag-mcp[;, ]/) found = 1 }
         END { exit !found }' "$file" || continue
    file=${file##*/}; printf '%s\n' "${file%.conf}"
  done
}
# agent_state: what $agent_ct is to $rag_ct. Sets state (new, connected, other
# or down), its label, and other_rag for an agent of another RAG CT.
agent_state() {
  local status recorded_rag
  other_rag=''
  status=$(pct status "$agent_ct" </dev/null 2>/dev/null) || {
    state=down label='not reachable: its node is offline or refuses SSH (tools/setup-cluster-ssh.sh)'; return
  }
  [[ $status == *running* ]] || { state=down label='stopped: start it, then run this again'; return; }
  recorded_rag=$(recorded rag-ct </dev/null)
  if [[ -z $recorded_rag ]]; then state=new label='not connected'
  elif [[ $recorded_rag == "$rag_ct" ]]; then
    if key_accepted </dev/null; then
      state=connected label=connected
      # Connected by a release before upload keys: offered again, for that key.
      if ! $disconnect && [[ $(recorded upload </dev/null) != false ]] && ! key_accepted upload </dev/null; then
        state=new label='connected, but it cannot add documents: no upload key yet'
      fi
    else state=new label='not connected: the RAG CT does not know its key'; fi
  elif [[ " $rag_cts " == *" $recorded_rag "* ]]; then
    state=other other_rag=$recorded_rag label="connected to RAG CT $recorded_rag"
  else state=new label="not connected: its RAG CT $recorded_rag is gone"; fi
}
choose_agents() {
  local verb=connect line id connected=false chosen='' offer='' choices='' failed='' self=$source_dir/connect-agent.sh
  local state label other_rag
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

  rag_cts=$(find_rag_cts | paste -sd' ' -)
  if [[ -z $rag_ct ]]; then
    [[ -n $rag_cts ]] || die 'No CT tagged rag-mcp was found in the cluster. Run this as root on a Proxmox node, or name the RAG CT.'
    if [[ $rag_cts != *' '* ]]; then rag_ct=$rag_cts
    else
      pve_interactive || die "The cluster has several RAG CTs ($rag_cts): name one."
      # shellcheck disable=SC2329  # called by pve_suggest
      valid_rag() { [[ -n $1 && $1 != *' '* && " $rag_cts " == *" $1 "* ]]; }
      pve_section 'RAG container'
      pve_note "Found: $rag_cts"
      pve_suggest rag_ct 'RAG CT ID' '' valid_rag 'Enter one of the IDs above.'
    fi
  fi
  pct exec "$rag_ct" -- test -x /usr/local/sbin/rag-clients </dev/null 2>/dev/null ||
    die "CT $rag_ct is not a running RAG CT (no rag-clients command)."

  pve_scan_agents
  printf '\n== Agents for RAG CT %s ==\n' "$rag_ct" >&2
  # For information: the provisioner connects it, not this script.
  webui_status osr-rag 'RAG Memory' "$rag_ct" /usr/local/sbin/rag-clients rag-mcp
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
      others[$agent_ct]=$other_rag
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
    else echo '  Each agent gets keys of its own to read and add documents in the first collection, and is restarted.' >&2; fi
    _pve_read chosen "Agent CT IDs to $verb$([[ -z $offer ]] && echo ' (Enter for none)' || echo ' (none to skip)')" \
      "$offer" valid_choice "Choose from: $choices (space-separated), or none."
  fi
  chosen=$(pve_unique_words "$chosen")
  [[ -n $chosen ]] || { echo 'Nothing was changed.' >&2; return 0; }

  # Each in a process of its own: one that fails does not stop the others.
  for id in $chosen; do
    printf '\n%s CT %s:\n' "${kinds[$id]}" "$id"
    if $disconnect; then
      bash "$self" "${flags[@]}" --disconnect "$rag_ct" "${kinds[$id]}" "$id" </dev/null || failed+=" $id"
      continue
    fi
    if [[ -n ${others[$id]} ]] &&
       ! bash "$self" "${flags[@]}" --disconnect "${others[$id]}" "${kinds[$id]}" "$id" </dev/null; then
      failed+=" $id"; continue
    fi
    bash "$self" "${flags[@]}" "$rag_ct" "${kinds[$id]}" "$id" </dev/null || failed+=" $id"
  done
  [[ -z $failed ]] || die "Could not $verb agent CT$failed (reason above). Fix it, then run this again: bash targets/rag-mcp/connect-agent.sh"
}
if (( $# <= 1 )); then
  choose_agents
  exit 0
fi

# --- One agent --------------------------------------------------------------------
if $disconnect; then
  admitted=$(recorded address)
  for client in "$name-upload" "$name"; do
    pct exec "$rag_ct" -- /usr/local/sbin/rag-clients revoke "$client" --missing-ok || {
      echo "Could not revoke $client in RAG CT $rag_ct; the agent connection was left in place so you can retry." >&2
      exit 1
    }
  done
  agent_python remove "$kind"
  for tag in osr-rag-mcp osr-rag-upload; do fw_rules "$agent_ct" "$tag" - ''; done
  if [[ -n $admitted ]]; then
    for tag in osr-rag-client osr-rag-upload; do fw_rules "$rag_ct" "$tag" "$admitted/32" ''; done
  fi
  pct exec "$agent_ct" -- rm -rf /etc/osr-rag-client
  echo "$kind CT $agent_ct is disconnected from RAG."
  exit 0
fi

pct exec "$rag_ct" -- test -x /usr/local/sbin/rag-clients || {
  echo "RAG CT $rag_ct has no rag-clients command; upgrade it first" >&2; exit 1;
}
if [[ -z $rag_ip ]]; then
  rag_ip=$(first_ip "$rag_ct")
  [[ -n $rag_ip ]] || { echo "Could not find the address of RAG CT $rag_ct" >&2; exit 1; }
  url=http://$rag_ip:8091
fi
agent_ip=$(source_ip "$agent_ct" "$rag_ip")
[[ -n $agent_ip ]] || { echo "Could not find the address of CT $agent_ct" >&2; exit 1; }

# A key the RAG CT still accepts is kept, with whatever it may reach there.
key_accepted || new_key read
previous=$(recorded address)
record rag-ct "$rag_ct"
record address "$agent_ip"

# The agent may send to the gateway, and the RAG CT admits it.
fw_rules "$agent_ct" osr-rag-mcp - "OUT ACCEPT -dest $rag_ip/32 -p tcp -dport 8091 -log nolog # osr-rag-mcp"
[[ -z $previous || $previous == "$agent_ip" ]] || fw_rules "$rag_ct" osr-rag-client "$previous/32" ''
fw_rules "$rag_ct" osr-rag-client "$agent_ip/32" \
  "IN ACCEPT -source $agent_ip/32 -p tcp -dport 8091 -log nolog # osr-rag-client"
agent_python "$kind" "$url" "$name"

# The MCP tools only read. Adding documents takes the REST API and a client of
# its own there, so that the key in the agent's MCP configuration stays read-only.
upload=${RAG_AGENT_UPLOAD:-$(recorded upload)}
[[ -z $previous || $previous == "$agent_ip" ]] || fw_rules "$rag_ct" osr-rag-upload "$previous/32" ''
if [[ $upload == false ]]; then
  pct exec "$rag_ct" -- /usr/local/sbin/rag-clients revoke "$name-upload" --missing-ok
  agent_python remove-upload "$kind"
  fw_rules "$agent_ct" osr-rag-upload - ''
  fw_rules "$rag_ct" osr-rag-upload "$agent_ip/32" ''
  record upload false
else
  key_accepted upload || new_key write upload
  fw_rules "$agent_ct" osr-rag-upload - "OUT ACCEPT -dest $rag_ip/32 -p tcp -dport 8090 -log nolog # osr-rag-upload"
  fw_rules "$rag_ct" osr-rag-upload "$agent_ip/32" \
    "IN ACCEPT -source $agent_ip/32 -p tcp -dport 8090 -log nolog # osr-rag-upload"
  record upload true
  pct push "$agent_ct" "$source_dir/osr_rag_upload.py" /usr/local/bin/osr-rag-upload --perms 0755
  agent_python upload "$kind" "http://$rag_ip:8090" "$name"
fi
