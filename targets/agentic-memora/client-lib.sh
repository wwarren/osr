# shellcheck shell=bash
# shellcheck disable=SC2154  # dry_run comes from the caller
# Agentic Memora helpers, sourced by the agent provisioners (Hermes, OpenClaw, OpenCode,
# DeepSeek Harness) on the Proxmox host. AGENTIC_MEMORA_CT_ID names the Agentic Memora CT an agent
# keeps its memory in: connect-agent.sh issues the agent a key there, admits it
# through both firewalls, configures its MCP client and records the Agentic Memora CT in
# the agent CT, so a plain --reconfigure (and upgrade-all) keeps the
# connection. AGENTIC_MEMORA_CT_ID= (set and empty) or "none" disconnects it.
# The caller defines die, note and dry_run, and sources pve-select.sh.
#
# Not executable on its own; every function is prefixed agentic_memora_.

AGENTIC_MEMORA_CONNECTOR=$(dirname -- "${BASH_SOURCE[0]}")/connect-agent.sh
AGENTIC_MEMORA_CLUSTER_PCT=$(dirname -- "${BASH_SOURCE[0]}")/../../tools/pct-cluster.sh

# agentic_memora_pct ARGUMENT...: pct for a CT on any node of the cluster (the Agentic Memora CT).
agentic_memora_pct() {
  local real
  real=$(command -v pct) || return 127
  if grep -q 'pct-cluster' "$real"; then pct "$@"
  else OSR_REAL_PCT=$real bash "$AGENTIC_MEMORA_CLUSTER_PCT" "$@"; fi
}

agentic_memora_valid_ct() { [[ -z $1 ]] || pve_valid_ct_id "$1"; }

# agentic_memora_recorded AGENT_CT: the Agentic Memora CT this agent CT was connected to, or nothing.
agentic_memora_recorded() {
  pct exec "$1" -- sh -c '[ ! -r /etc/osr-agentic-memora-client/agentic-memora-ct ] || cat /etc/osr-agentic-memora-client/agentic-memora-ct' 2>/dev/null |
    tr -d '\r\n' | grep -E '^[1-9][0-9]{2,8}$' || true
}

# agentic_memora_ask MODE AGENT_CT: settle AGENTIC_MEMORA_CT_ID. Asked only when an Agentic Memora CT is on this
# host or the agent already has one; unset at the end keeps what is recorded.
agentic_memora_ask() {
  local mode=$1 ct=$2 recorded='' offer=''
  [[ ${AGENTIC_MEMORA_CT_ID:-} != none ]] || AGENTIC_MEMORA_CT_ID=''
  if [[ -z ${AGENTIC_MEMORA_CT_ID+set} ]] && pve_asks; then
    [[ $mode != reconfigure ]] || (( dry_run )) || recorded=$(agentic_memora_recorded "$ct")
    offer=$(pve_tagged_ct agentic-memora)
    if [[ -n $recorded$offer ]]; then
      pve_section 'Long-term memory (Agentic Memora)'
      pve_note 'Memory tools with a memory of this agent'"'"'s own, through a key of its own.'
      if [[ -n $recorded ]]; then
        pve_ask AGENTIC_MEMORA_CT_ID 'Agentic Memora CT ID (none to turn off)' "$recorded" agentic_memora_valid_ct
      else
        AGENTIC_MEMORA_CT_ID=''
        if [[ $mode == create ]]; then
          pve_offer AGENTIC_MEMORA_CT_ID 'Agentic Memora CT ID' "$offer" agentic_memora_valid_ct
        else
          pve_note "Agentic Memora CT $offer is on this host; enter its ID to connect this agent."
          pve_offer AGENTIC_MEMORA_CT_ID 'Agentic Memora CT ID (Enter keeps it off)' '' agentic_memora_valid_ct
        fi
        [[ -n $AGENTIC_MEMORA_CT_ID ]] || unset AGENTIC_MEMORA_CT_ID
      fi
    fi
  fi
  [[ -z ${AGENTIC_MEMORA_CT_ID:-} ]] && return 0
  pve_valid_ct_id "$AGENTIC_MEMORA_CT_ID" || die 'AGENTIC_MEMORA_CT_ID must be the ID of the Agentic Memora CT (100 or higher), or none.'
  [[ $AGENTIC_MEMORA_CT_ID != "$ct" ]] || die 'AGENTIC_MEMORA_CT_ID is the Agentic Memora CT, not this agent CT.'
  (( dry_run )) || agentic_memora_pct exec "$AGENTIC_MEMORA_CT_ID" -- test -x /usr/local/sbin/agentic-memora-clients ||
    die "CT $AGENTIC_MEMORA_CT_ID is not a running Agentic Memora CT (no agentic-memora-clients command)."
}

# agentic_memora_label MODE: the plan's row for it.
agentic_memora_label() {
  if [[ -n ${AGENTIC_MEMORA_CT_ID:-} ]]; then printf 'CT %s\n' "$AGENTIC_MEMORA_CT_ID"
  elif [[ -n ${AGENTIC_MEMORA_CT_ID+set} || $1 == create ]]; then echo off
  else echo 'kept from the CT'; fi
}

# agentic_memora_apply KIND AGENT_CT MODE: connect (or disconnect) once the agent is installed.
agentic_memora_apply() {
  local kind=$1 ct=$2 mode=$3 recorded='' target
  local -a connector=(bash "$AGENTIC_MEMORA_CONNECTOR")
  (( ! dry_run )) || connector+=(--dry-run)
  [[ $mode != reconfigure ]] || (( dry_run )) || recorded=$(agentic_memora_recorded "$ct")
  if [[ -z ${AGENTIC_MEMORA_CT_ID+set} ]]; then target=$recorded; else target=$AGENTIC_MEMORA_CT_ID; fi
  if [[ -n $recorded && $recorded != "$target" ]]; then
    "${connector[@]}" --disconnect "$recorded" "$kind" "$ct" ||
      die "Could not disconnect Agentic Memora CT $recorded (above)."
  fi
  [[ -n $target ]] || return 0
  "${connector[@]}" "$target" "$kind" "$ct" ||
    die "$kind is installed, but Agentic Memora is not connected (above). Then run: CT_ID=$ct AGENTIC_MEMORA_CT_ID=$target bash targets/$kind/provision-lxc.sh --reconfigure"
}
