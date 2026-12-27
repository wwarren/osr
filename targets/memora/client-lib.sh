# shellcheck shell=bash
# shellcheck disable=SC2154  # dry_run comes from the caller
# Memora helpers, sourced by the agent provisioners (Hermes, OpenClaw, OpenCode,
# DeepSeek Harness) on the Proxmox host. MEMORA_CT_ID names the Memora CT an agent
# remembers in: connect-agent.sh issues the agent a key of its own there, admits it
# through both firewalls, configures its MCP client and records the Memora CT in
# the agent CT, so a plain --reconfigure (and upgrade-all) keeps the
# connection. MEMORA_CT_ID= (set and empty) or "none" disconnects it.
# The caller defines die, note and dry_run, and sources pve-select.sh.
#
# Not executable on its own; every function is prefixed memora_.

MEMORA_CONNECTOR=$(dirname -- "${BASH_SOURCE[0]}")/connect-agent.sh
MEMORA_CLUSTER_PCT=$(dirname -- "${BASH_SOURCE[0]}")/../../tools/pct-cluster.sh

# memora_pct ARGUMENT...: pct for a CT on any node of the cluster (the Memora CT).
memora_pct() {
  local real
  real=$(command -v pct) || return 127
  if grep -q 'pct-cluster' "$real"; then pct "$@"
  else OSR_REAL_PCT=$real bash "$MEMORA_CLUSTER_PCT" "$@"; fi
}

memora_valid_ct() { [[ -z $1 ]] || pve_valid_ct_id "$1"; }

# memora_recorded AGENT_CT: the Memora CT this agent CT was connected to, or nothing.
memora_recorded() {
  pct exec "$1" -- sh -c '[ ! -r /etc/osr-memora-client/memora-ct ] || cat /etc/osr-memora-client/memora-ct' 2>/dev/null |
    tr -d '\r\n' | grep -E '^[1-9][0-9]{2,8}$' || true
}

# memora_ask MODE AGENT_CT: settle MEMORA_CT_ID. Asked only when a Memora CT is on this
# host or the agent already has one; unset at the end keeps what is recorded.
memora_ask() {
  local mode=$1 ct=$2 recorded='' offer=''
  [[ ${MEMORA_CT_ID:-} != none ]] || MEMORA_CT_ID=''
  if [[ -z ${MEMORA_CT_ID+set} ]] && pve_asks; then
    [[ $mode != reconfigure ]] || (( dry_run )) || recorded=$(memora_recorded "$ct")
    offer=$(pve_tagged_ct memora)
    if [[ -n $recorded$offer ]]; then
      pve_section 'Long-term memory (Memora)'
      pve_note 'A memory of its own, which no other agent or user can read.'
      if [[ -n $recorded ]]; then
        pve_ask MEMORA_CT_ID 'Memora CT ID (none to turn off)' "$recorded" memora_valid_ct
      else
        MEMORA_CT_ID=''
        if [[ $mode == create ]]; then
          pve_offer MEMORA_CT_ID 'Memora CT ID' "$offer" memora_valid_ct
        else
          pve_note "Memora CT $offer is on this host; enter its ID to connect this agent."
          pve_offer MEMORA_CT_ID 'Memora CT ID (Enter keeps it off)' '' memora_valid_ct
        fi
        [[ -n $MEMORA_CT_ID ]] || unset MEMORA_CT_ID
      fi
    fi
  fi
  [[ -z ${MEMORA_CT_ID:-} ]] && return 0
  pve_valid_ct_id "$MEMORA_CT_ID" || die 'MEMORA_CT_ID must be the ID of the Memora CT (100 or higher), or none.'
  [[ $MEMORA_CT_ID != "$ct" ]] || die 'MEMORA_CT_ID is the Memora CT, not this agent CT.'
  (( dry_run )) || memora_pct exec "$MEMORA_CT_ID" -- test -x /usr/local/sbin/memora-clients ||
    die "CT $MEMORA_CT_ID is not a running Memora CT (no memora-clients command)."
}

# memora_label MODE: the plan's row for it.
memora_label() {
  if [[ -n ${MEMORA_CT_ID:-} ]]; then printf 'CT %s\n' "$MEMORA_CT_ID"
  elif [[ -n ${MEMORA_CT_ID+set} || $1 == create ]]; then echo off
  else echo 'kept from the CT'; fi
}

# memora_apply KIND AGENT_CT MODE: connect (or disconnect) once the agent is installed.
memora_apply() {
  local kind=$1 ct=$2 mode=$3 recorded='' target
  local -a connector=(bash "$MEMORA_CONNECTOR")
  (( ! dry_run )) || connector+=(--dry-run)
  [[ $mode != reconfigure ]] || (( dry_run )) || recorded=$(memora_recorded "$ct")
  if [[ -z ${MEMORA_CT_ID+set} ]]; then target=$recorded; else target=$MEMORA_CT_ID; fi
  if [[ -n $recorded && $recorded != "$target" ]]; then
    "${connector[@]}" --disconnect "$recorded" "$kind" "$ct" ||
      die "Could not disconnect Memora CT $recorded (above)."
  fi
  [[ -n $target ]] || return 0
  "${connector[@]}" "$target" "$kind" "$ct" ||
    die "$kind is installed, but Memora is not connected (above). Then run: CT_ID=$ct MEMORA_CT_ID=$target bash targets/$kind/provision-lxc.sh --reconfigure"
}
