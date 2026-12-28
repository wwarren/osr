# shellcheck shell=bash
# shellcheck disable=SC2154  # dry_run comes from the caller
# RAG helpers, sourced by the agent provisioners (Hermes, OpenClaw, OpenCode,
# DeepSeek Harness) on the Proxmox host. RAG_CT_ID names the RAG CT an agent
# searches: connect-agent.sh issues the agent a key of its own there, admits it
# through both firewalls, configures its MCP client and records the RAG CT in
# the agent CT, so a plain --reconfigure (and upgrade-all) keeps the
# connection. RAG_CT_ID= (set and empty) or "none" disconnects it. The agent
# also gets a key for adding documents, unless RAG_AGENT_UPLOAD=false.
# The caller defines die, note and dry_run, and sources pve-select.sh.
#
# Not executable on its own; every function is prefixed rag_.

RAG_CONNECTOR=$(dirname -- "${BASH_SOURCE[0]}")/connect-agent.sh
RAG_CLUSTER_PCT=$(dirname -- "${BASH_SOURCE[0]}")/../../tools/pct-cluster.sh

# rag_pct ARGUMENT...: pct for a CT on any node of the cluster (the RAG CT).
rag_pct() {
  local real
  real=$(command -v pct) || return 127
  if grep -q 'pct-cluster' "$real"; then pct "$@"
  else OSR_REAL_PCT=$real bash "$RAG_CLUSTER_PCT" "$@"; fi
}

rag_valid_ct() { [[ -z $1 ]] || pve_valid_ct_id "$1"; }

# rag_recorded AGENT_CT: the RAG CT this agent CT was connected to, or nothing.
rag_recorded() {
  pct exec "$1" -- sh -c '[ ! -r /etc/osr-rag-client/rag-ct ] || cat /etc/osr-rag-client/rag-ct' 2>/dev/null |
    tr -d '\r\n' | grep -E '^[1-9][0-9]{2,8}$' || true
}

# rag_ask MODE AGENT_CT: settle RAG_CT_ID. Asked only when a RAG CT is on this
# host or the agent already has one; unset at the end keeps what is recorded.
rag_ask() {
  local mode=$1 ct=$2 recorded='' offer=''
  [[ ${RAG_CT_ID:-} != none ]] || RAG_CT_ID=''
  [[ ${RAG_AGENT_UPLOAD:-} =~ ^(true|false)?$ ]] || die 'RAG_AGENT_UPLOAD must be true or false.'
  if [[ -z ${RAG_CT_ID+set} ]] && pve_asks; then
    [[ $mode != reconfigure ]] || (( dry_run )) || recorded=$(rag_recorded "$ct")
    offer=$(pve_tagged_ct rag-mcp)
    if [[ -n $recorded$offer ]]; then
      pve_section 'Document search (RAG)'
      pve_note 'Keys of this agent'"'"'s own to read the shared collection and add documents to it (RAG_AGENT_UPLOAD=false: read only).'
      if [[ -n $recorded ]]; then
        pve_ask RAG_CT_ID 'RAG CT ID (none to turn off)' "$recorded" rag_valid_ct
      else
        RAG_CT_ID=''
        if [[ $mode == create ]]; then
          pve_offer RAG_CT_ID 'RAG CT ID' "$offer" rag_valid_ct
        else
          pve_note "RAG CT $offer is on this host; enter its ID to connect this agent."
          pve_offer RAG_CT_ID 'RAG CT ID (Enter keeps it off)' '' rag_valid_ct
        fi
        [[ -n $RAG_CT_ID ]] || unset RAG_CT_ID
      fi
    fi
  fi
  [[ -z ${RAG_CT_ID:-} ]] && return 0
  pve_valid_ct_id "$RAG_CT_ID" || die 'RAG_CT_ID must be the ID of the RAG CT (100 or higher), or none.'
  [[ $RAG_CT_ID != "$ct" ]] || die 'RAG_CT_ID is the RAG CT, not this agent CT.'
  (( dry_run )) || rag_pct exec "$RAG_CT_ID" -- test -x /usr/local/sbin/rag-clients ||
    die "CT $RAG_CT_ID is not a running RAG CT (no rag-clients command)."
}

# rag_label MODE: the plan's row for it.
rag_label() {
  if [[ -n ${RAG_CT_ID:-} ]]; then printf 'CT %s\n' "$RAG_CT_ID"
  elif [[ -n ${RAG_CT_ID+set} || $1 == create ]]; then echo off
  else echo 'kept from the CT'; fi
}

# rag_apply KIND AGENT_CT MODE: connect (or disconnect) once the agent is installed.
rag_apply() {
  local kind=$1 ct=$2 mode=$3 recorded='' target
  local -a connector=(bash "$RAG_CONNECTOR")
  (( ! dry_run )) || connector+=(--dry-run)
  [[ $mode != reconfigure ]] || (( dry_run )) || recorded=$(rag_recorded "$ct")
  if [[ -z ${RAG_CT_ID+set} ]]; then target=$recorded; else target=$RAG_CT_ID; fi
  if [[ -n $recorded && $recorded != "$target" ]]; then
    "${connector[@]}" --disconnect "$recorded" "$kind" "$ct" ||
      die "Could not disconnect RAG CT $recorded (above)."
  fi
  [[ -n $target ]] || return 0
  "${connector[@]}" "$target" "$kind" "$ct" ||
    die "$kind is installed, but RAG is not connected (above). Then run: CT_ID=$ct RAG_CT_ID=$target bash targets/$kind/provision-lxc.sh --reconfigure"
}
