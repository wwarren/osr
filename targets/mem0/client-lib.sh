# shellcheck shell=bash
# shellcheck disable=SC2154  # dry_run comes from the caller
# Mem0 helpers, sourced by the agent provisioners (Hermes, OpenClaw, OpenCode,
# DeepSeek Harness) on the Proxmox host. MEM0_CT_ID names the Mem0 CT an agent
# keeps its memory in: connect-agent.sh issues the agent a key there, admits it
# through both firewalls, configures its MCP client and records the Mem0 CT in
# the agent CT, so a plain --reconfigure (and upgrade-all) keeps the
# connection. MEM0_CT_ID= (set and empty) or "none" disconnects it.
# The caller defines die, note and dry_run, and sources pve-select.sh.
#
# Not executable on its own; every function is prefixed mem0_.

MEM0_CONNECTOR=$(dirname -- "${BASH_SOURCE[0]}")/connect-agent.sh
MEM0_CLUSTER_PCT=$(dirname -- "${BASH_SOURCE[0]}")/../../tools/pct-cluster.sh

# mem0_pct ARGUMENT...: pct for a CT on any node of the cluster (the Mem0 CT).
mem0_pct() {
  local real
  real=$(command -v pct) || return 127
  if grep -q 'pct-cluster' "$real"; then pct "$@"
  else OSR_REAL_PCT=$real bash "$MEM0_CLUSTER_PCT" "$@"; fi
}

mem0_valid_ct() { [[ -z $1 ]] || pve_valid_ct_id "$1"; }

# mem0_recorded AGENT_CT: the Mem0 CT this agent CT was connected to, or nothing.
mem0_recorded() {
  pct exec "$1" -- sh -c '[ ! -r /etc/osr-mem0-client/mem0-ct ] || cat /etc/osr-mem0-client/mem0-ct' 2>/dev/null |
    tr -d '\r\n' | grep -E '^[1-9][0-9]{2,8}$' || true
}

# mem0_ask MODE AGENT_CT: settle MEM0_CT_ID. Asked only when a Mem0 CT is on this
# host or the agent already has one; unset at the end keeps what is recorded.
mem0_ask() {
  local mode=$1 ct=$2 recorded='' offer=''
  [[ ${MEM0_CT_ID:-} != none ]] || MEM0_CT_ID=''
  if [[ -z ${MEM0_CT_ID+set} ]] && pve_asks; then
    [[ $mode != reconfigure ]] || (( dry_run )) || recorded=$(mem0_recorded "$ct")
    offer=$(pve_tagged_ct mem0)
    if [[ -n $recorded$offer ]]; then
      pve_section 'Long-term memory (Mem0)'
      pve_note 'Memory tools with a memory of this agent'"'"'s own, through a key of its own.'
      if [[ -n $recorded ]]; then
        pve_ask MEM0_CT_ID 'Mem0 CT ID (none to turn off)' "$recorded" mem0_valid_ct
      else
        MEM0_CT_ID=''
        if [[ $mode == create ]]; then
          pve_offer MEM0_CT_ID 'Mem0 CT ID' "$offer" mem0_valid_ct
        else
          pve_note "Mem0 CT $offer is on this host; enter its ID to connect this agent."
          pve_offer MEM0_CT_ID 'Mem0 CT ID (Enter keeps it off)' '' mem0_valid_ct
        fi
        [[ -n $MEM0_CT_ID ]] || unset MEM0_CT_ID
      fi
    fi
  fi
  [[ -z ${MEM0_CT_ID:-} ]] && return 0
  pve_valid_ct_id "$MEM0_CT_ID" || die 'MEM0_CT_ID must be the ID of the Mem0 CT (100 or higher), or none.'
  [[ $MEM0_CT_ID != "$ct" ]] || die 'MEM0_CT_ID is the Mem0 CT, not this agent CT.'
  (( dry_run )) || mem0_pct exec "$MEM0_CT_ID" -- test -x /usr/local/sbin/mem0-clients ||
    die "CT $MEM0_CT_ID is not a running Mem0 CT (no mem0-clients command)."
}

# mem0_label MODE: the plan's row for it.
mem0_label() {
  if [[ -n ${MEM0_CT_ID:-} ]]; then printf 'CT %s\n' "$MEM0_CT_ID"
  elif [[ -n ${MEM0_CT_ID+set} || $1 == create ]]; then echo off
  else echo 'kept from the CT'; fi
}

# mem0_apply KIND AGENT_CT MODE: connect (or disconnect) once the agent is installed.
mem0_apply() {
  local kind=$1 ct=$2 mode=$3 recorded='' target
  local -a connector=(bash "$MEM0_CONNECTOR")
  (( ! dry_run )) || connector+=(--dry-run)
  [[ $mode != reconfigure ]] || (( dry_run )) || recorded=$(mem0_recorded "$ct")
  if [[ -z ${MEM0_CT_ID+set} ]]; then target=$recorded; else target=$MEM0_CT_ID; fi
  if [[ -n $recorded && $recorded != "$target" ]]; then
    "${connector[@]}" --disconnect "$recorded" "$kind" "$ct" ||
      die "Could not disconnect Mem0 CT $recorded (above)."
  fi
  [[ -n $target ]] || return 0
  "${connector[@]}" "$target" "$kind" "$ct" ||
    die "$kind is installed, but Mem0 is not connected (above). Then run: CT_ID=$ct MEM0_CT_ID=$target bash targets/$kind/provision-lxc.sh --reconfigure"
}
