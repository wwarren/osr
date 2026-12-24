#!/usr/bin/env bash
# Connect an installed agent CT to the RAG CT, or disconnect it. Run on the
# Proxmox host; the agent provisioners call it through client-lib.sh.
set -euo pipefail

usage() {
  echo 'Usage: connect-agent.sh [--dry-run] RAG_CT_ID AGENT_KIND AGENT_CT_ID [http://RAG_IP:8091]' >&2
  echo '       connect-agent.sh [--dry-run] --disconnect RAG_CT_ID AGENT_KIND AGENT_CT_ID' >&2
  exit 2
}
dry_run=false disconnect=false
while [[ ${1:-} == --* ]]; do
  case $1 in
    --dry-run) dry_run=true ;;
    --disconnect) disconnect=true ;;
    *) usage ;;
  esac
  shift
done
(( $# == 3 || $# == 4 )) || usage
rag_ct=$1 kind=$2 agent_ct=$3 url=${4:-}
url=${url%/}
[[ $rag_ct =~ ^[1-9][0-9]{2,8}$ && $agent_ct =~ ^[1-9][0-9]{2,8}$ ]] || { echo 'Invalid CT ID' >&2; exit 2; }
[[ $kind =~ ^(hermes|openclaw|opencode|deepseek-harness)$ ]] || { echo 'Invalid agent kind' >&2; exit 2; }
rag_ip=''
if [[ -n $url ]]; then
  [[ $url =~ ^http://([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+):8091$ ]] || { echo 'Expected http://RAG_IP:8091' >&2; exit 2; }
  rag_ip=${BASH_REMATCH[1]}
fi
name=$kind-$agent_ct
source_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
pve_etc=${PVE_ETC:-/etc/pve}
if $dry_run; then
  if $disconnect; then
    printf '+ revoke RAG client %s in CT %s; remove its MCP server, key and firewall rules\n' "$name" "$rag_ct"
  else
    printf '+ keep or issue RAG client %s in CT %s; a new one may read the shared collection\n' "$name" "$rag_ct"
    printf '+ admit CT %s to port 8091 of CT %s in both firewalls and configure its RAG MCP server\n' "$agent_ct" "$rag_ct"
  fi
  exit 0
fi
stage=$(mktemp -d)
trap 'rm -rf -- "$stage"' EXIT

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
agent_python() {
  pct exec "$agent_ct" -- sh -c 'command -v python3 >/dev/null 2>&1 ||
    { apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends python3 >/dev/null; }'
  pct push "$agent_ct" "$source_dir/connect-agent.py" /root/osr-rag-connect.py --perms 0600
  pct exec "$agent_ct" -- python3 /root/osr-rag-connect.py "$@"
  pct exec "$agent_ct" -- rm -f /root/osr-rag-connect.py
}

if $disconnect; then
  admitted=$(recorded address)
  if ! pct exec "$rag_ct" -- /usr/local/sbin/rag-clients revoke "$name" --missing-ok; then
    echo "Could not revoke $name in RAG CT $rag_ct; the agent connection was left in place so you can retry." >&2
    exit 1
  fi
  agent_python remove "$kind"
  fw_rules "$agent_ct" osr-rag-mcp - ''
  [[ -z $admitted ]] || fw_rules "$rag_ct" osr-rag-client "$admitted/32" ''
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
have=$(pct exec "$agent_ct" -- sh -c "[ -s /etc/osr-rag-client/key ] && tr -d '\r\n\t ' < /etc/osr-rag-client/key | sha256sum | cut -d' ' -f1" 2>/dev/null | tr -d '\r' || true)
if [[ -z $have ]] || ! pct exec "$rag_ct" -- /usr/local/sbin/rag-clients has "$name" "$have"; then
  collection=$(pct exec "$rag_ct" -- sed -n 's/^RAG_COLLECTION=//p' /etc/osr-rag/settings | tr -d '\r' | head -n 1)
  pct exec "$rag_ct" -- /usr/local/sbin/rag-clients issue "$name" > "$stage/key"
  [[ -s $stage/key ]] || { echo "RAG CT $rag_ct returned no key" >&2; exit 1; }
  # Before the key reaches the agent: a failure here issues and grants again.
  pct exec "$rag_ct" -- /usr/local/sbin/rag-clients grant "$name" "${collection:-shared}" read --if-none
  pct exec "$agent_ct" -- install -d -m 0700 /etc/osr-rag-client
  pct push "$agent_ct" "$stage/key" /etc/osr-rag-client/key --perms 0600
fi
previous=$(recorded address)
record rag-ct "$rag_ct"
record address "$agent_ip"

# The agent may send to the gateway, and the RAG CT admits it.
fw_rules "$agent_ct" osr-rag-mcp - "OUT ACCEPT -dest $rag_ip/32 -p tcp -dport 8091 -log nolog # osr-rag-mcp"
[[ -z $previous || $previous == "$agent_ip" ]] || fw_rules "$rag_ct" osr-rag-client "$previous/32" ''
fw_rules "$rag_ct" osr-rag-client "$agent_ip/32" \
  "IN ACCEPT -source $agent_ip/32 -p tcp -dport 8091 -log nolog # osr-rag-client"
agent_python "$kind" "$url" "$name"
