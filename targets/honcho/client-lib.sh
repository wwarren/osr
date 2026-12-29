# shellcheck shell=bash
# shellcheck disable=SC2154  # dry_run and stage come from the caller
# Honcho client helpers, sourced by the agent provisioners (Hermes, OpenClaw,
# DeepSeek Harness) on the Proxmox host. An agent CT becomes a client of the
# Honcho CT's gateway: it gets its own key (Honcho stores only its hash),
# pinned to a workspace of its own named after the client, as an agent's Open
# Terminal workspace is. It can be revoked on its own and reaches neither
# another agent's memory nor an Open WebUI user's. The Honcho CT's firewall
# admits agents by address (HONCHO_CLIENT_IPS of targets/honcho/provision-lxc.sh).
# The caller defines die, note and dry_run, and for hc_admission a private,
# existing stage directory ($stage).
#
# Not executable on its own; every function is prefixed hc_.

HC_CLIENTS=/usr/local/sbin/honcho-clients
HC_LIB_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

# Pure helpers (tested in targets/honcho/test-client-lib.sh) ------------------

# hc_client_name KIND CT_ID: the client name the Honcho CT knows this agent by.
hc_client_name() { printf '%s-%s\n' "$1" "$2"; }
# hc_url_ip URL: the IPv4 address in an http(s)://IPv4:port[/path] URL, or nothing.
hc_url_ip() {
  [[ $1 =~ ^https?://([0-9]+(\.[0-9]+){3})[:/] ]] && printf '%s\n' "${BASH_REMATCH[1]}"
  return 0
}
# End pure helpers. -------------------------------------------------------------

# hc_key_sha256 AGENT_CT FILE: the SHA-256 of the key in FILE inside AGENT_CT
# (whitespace removed, as honcho-clients hashes it), or nothing.
hc_key_sha256() {
  pct exec "$1" -- sh -c "[ -s '$2' ] && tr -d '\\r\\n\\t ' < '$2' | sha256sum | cut -d' ' -f1" 2>/dev/null |
    tr -d '\r' || true
}

# hc_connect HONCHO_CT NAME KEY_SHA256 OUTFILE: make sure client NAME has a
# gateway key, pinned to the workspace NAME. KEY_SHA256 is the hash of the
# key the agent already holds (or empty): when the Honcho CT accepts it for
# that workspace, the key is kept and OUTFILE stays empty; otherwise a new key
# is issued into OUTFILE (0600; the old one stops working at once).
hc_connect() {
  local ct=$1 name=$2 have=$3 out=$4
  if (( dry_run )); then
    printf '+ keep Honcho client %s'\''s key if Honcho CT %s accepts it, else: pct exec %s -- /usr/local/sbin/honcho-clients issue %s --workspace %s\n' \
      "$name" "$ct" "$ct" "$name" "$name"
    return 0
  fi
  pct exec "$ct" -- test -x "$HC_CLIENTS" ||
    die "Honcho CT $ct has no client gateway (an install from before per-user memory). Run targets/honcho/provision-lxc.sh --reconfigure for it first."
  : > "$out"
  chmod 0600 "$out"
  if [[ -n $have ]] && pct exec "$ct" -- "$HC_CLIENTS" has "$name" "$have" --workspace "$name"; then
    note "Keeping Honcho client $name's key."
    return 0
  fi
  pct exec "$ct" -- "$HC_CLIENTS" issue "$name" --workspace "$name" > "$out" ||
    die "Could not issue a Honcho key for $name in CT $ct."
  [[ $(tr -d '\r\n' < "$out") =~ ^[A-Za-z0-9._~+/=-]{16,}$ ]] || die "Honcho CT $ct returned no usable key."
  note "Issued a new Honcho key for client $name."
}

# hc_disconnect HONCHO_CT NAME: revoke NAME's key. Its workspace (the memories
# it wrote) stays in Honcho.
hc_disconnect() {
  local ct=$1 name=$2
  if (( dry_run )); then
    printf '+ pct exec %s -- /usr/local/sbin/honcho-clients revoke %s --missing-ok\n' "$ct" "$name"
    return 0
  fi
  pct exec "$ct" -- "$HC_CLIENTS" revoke "$name" --missing-ok ||
    note "Warning: could not revoke Honcho client $name in CT $ct; run honcho-clients revoke $name there."
}

# hc_admission HONCHO_CT IP add|remove: the agent's two rules in the Honcho CT's
# firewall, as targets/honcho/provision-lxc.sh writes them. Every other line is
# kept, and the shared swap checks that the file did not change meanwhile.
# Prints "changed" when it did change the file.
hc_admission() {
  local ct=$1 ip=$2 action=$3 pve_etc=${PVE_ETC:-/etc/pve} firewall
  firewall=$pve_etc/firewall/$ct.fw
  [[ -f $firewall ]] || return 0
  cp -- "$firewall" "$stage/hc-firewall.seen" || die "Could not read $firewall."
  python3 - "$stage/hc-firewall.seen" "$stage/hc-firewall.new" "$ip" "$action" <<'PYTHON' || die "Could not prepare the change to $firewall."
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
PYTHON
  ! cmp -s "$stage/hc-firewall.seen" "$stage/hc-firewall.new" || return 0
  perl "$HC_LIB_DIR/../pve-firewall-swap.pl" "$firewall" "$stage/hc-firewall.seen" "$stage/hc-firewall.new" "$ct" "$pve_etc" >&2 ||
    die "Could not safely update $firewall."
  echo changed
}
