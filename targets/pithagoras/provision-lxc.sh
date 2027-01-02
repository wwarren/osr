#!/usr/bin/env bash
# Run on a Proxmox VE host. Creates an unprivileged CT for Pithagoras, points it
# at an existing open-smart-router with the router's API key, serves
# Pithagoras's web UI to the access range, and adds Pithagoras to Open WebUI
# through an OpenAI-compatible chat endpoint in the CT. The router can be a CT
# on any node of the cluster or any LXC or VM that root can log in to over SSH.
set -Eeuo pipefail
umask 077

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
source "$(dirname -- "${BASH_SOURCE[0]}")/pve-select.sh"
# shellcheck source=targets/open-terminal/client-lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/../open-terminal/client-lib.sh"
# shellcheck source=targets/honcho/client-lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/../honcho/client-lib.sh"
# shellcheck source=targets/rag-mcp/client-lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/../rag-mcp/client-lib.sh"
# shellcheck source=targets/memora/client-lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/../memora/client-lib.sh"
# shellcheck source=targets/mem0/client-lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/../mem0/client-lib.sh"
# shellcheck source=targets/agentic-memora/client-lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/../agentic-memora/client-lib.sh"
note() { printf '%s\n' "$*" >&2; }
usage() {
  cat <<'USAGE'
Usage: bash provision-lxc.sh [--dry-run] [--reconfigure | --integrate-only]

Creates a dedicated unprivileged Debian 12/13 LXC, builds Pithagoras (a web
portal around the pi coding agent) there from its source at a pinned release,
and configures a CT-local dispatcher to discover models from the router and
call their servers directly. Pithagoras's web UI and HTTP API listen on
PITHAGORAS_PORT, password-protected, admitted from PITHAGORAS_ACCESS_CIDR.
Pithagoras has no OpenAI-compatible endpoint of its own, so the CT also runs
one (pithagoras-api, on PITHAGORAS_API_PORT, admitted from the router only), and
it is added to Open WebUI as the model "pithagoras". That asks for an Open WebUI
admin API key unless OPENWEBUI_ADMIN_TOKEN is set (or
OPENWEBUI=false).

The router is given as ROUTER:
  ROUTER=<CT ID>            a CT on any node of this Proxmox cluster
  ROUTER=<IP or hostname>   any LXC or VM, reached as root over SSH
When ROUTER is not set, the CT tagged osr-router in the cluster is used. With
several, the one on this node is; otherwise the script asks. ROUTER_CT_ID or
ROUTER_SSH_HOST force one kind.

Other OSR services are found by their CTs' tags, on any node of the cluster
(over root's SSH between the nodes: tools/setup-cluster-ssh.sh), and connected without a
question: Honcho, Open Terminal, RAG, Memora, Mem0, Agentic Memora and hcom
(through the MQTT broker). The plan names them before anything is made. Leave
one out with its setting below as "none"; that is remembered in the CT.
PITHAGORAS_AUTO_CONNECT=false connects only what you name. A --reconfigure at a
terminal also connects what it finds; an unattended one (an upgrade) keeps what
the CT has, unless PITHAGORAS_AUTO_CONNECT=true.

Required: ROUTER (or a router CT found here); for a new CT also TEMPLATE (Debian
          12/13 amd64), STORAGE (active rootdir storage), IP_CIDR, GATEWAY.
          A new CT's CT_ID defaults to the cluster's next free ID (set it to
          choose another); --reconfigure and --integrate-only ask for it.
Interactive runs list downloaded templates and eligible rootdir storage when
those values are unset. CT_ID is the Pithagoras CT, separate from the existing
router CT ID or IP address.
Pithagoras: PITHAGORAS_SUBAGENT_MODEL=subagent (the model of sub-tasks: OSR sends
          each to the least busy capable server; inherit: the parent's
          model; or a model ID), PITHAGORAS_MODEL=auto, PITHAGORAS_CONTEXT_LENGTH=auto (each model's window
          as its server serves it, from the router's discovery, applied on each
          run; or a number >=32768 the model's host must serve), PITHAGORAS_MAX_TOKENS=8192,
          PITHAGORAS_VERSION=0.3.0 (exact release of thecodacus/pithagoras,
          or latest), PITHAGORAS_PORT=4100,
          PITHAGORAS_EXTENSIONS=terminal,files,themes,git,subagent (the
          extensions a new portal starts with; later ones are switched in its
          Settings).
Web UI:   PITHAGORAS_ACCESS_CIDR (the range admitted to the web UI; default the
          CT's own network, on --reconfigure the range in its firewall).
Open WebUI: OPENWEBUI=true (false: no chat endpoint, no registration; a
          --reconfigure keeps the recorded choice), OPENWEBUI_PORT (read from
          the router), TASK_MODEL=small (router model for Open WebUI titles and
          tags; blank leaves the setting alone), PITHAGORAS_API_PORT=4101,
          PITHAGORAS_API_PERMISSIONS=reject (how the endpoint answers when
          Pithagoras asks to confirm something, since nobody is there to ask.
          Pithagoras asks only when its guard suspects a prompt injection;
          allow confirms those too).
Router:   ROUTER_URL (default http://<router address>:<router port>),
          ROUTER_IP (the address the router uses to reach this CT; detected),
          ROUTER_SSH_PORT=22.
Network:  EGRESS=restricted (outbound to router, registered model servers,
          DNS and internet HTTP(S); other private destinations dropped) or open.
          Model server host names are resolved inside the Pithagoras CT; a URL
          without a port means port 80 (http) or 443 (https).
Honcho:   HONCHO_URL (the Honcho API, http://IP:8000; default: the CT tagged
          honcho in the cluster) adds long-term memory through Honcho's MCP
          server (port 3000 of the same address), in a Honcho workspace of
          Pithagoras's own. With HONCHO_CT_ID (detected from the address) this
          script has the Honcho CT issue this CT's key and admits it in
          Honcho's firewall; HONCHO_API_KEY_FILE
          uses a key issued by hand. --reconfigure keeps it; HONCHO_URL= turns
          it off and revokes.
Open Terminal: OPEN_TERMINAL_URL (the terminal CT's gateway, http://IP:port;
          default: the CT tagged open-terminal in the cluster) gives
          Pithagoras its own workspace there, as MCP server open-terminal. With
          OPEN_TERMINAL_CT_ID (detected from the address) this script issues
          the CT's client key and admits it in the terminal's firewall;
          OPEN_TERMINAL_KEY_FILE uses a key issued by hand instead.
          --reconfigure keeps it; OPEN_TERMINAL_URL= disconnects and revokes.
CT:       BRIDGE=vmbr0, CT_HOSTNAME=pithagoras, CORES=2, MEMORY_MB=4096,
          SWAP_MB=1024, ROOTFS_GB=32, ONBOOT=1, NAMESERVER, VLAN_TAG.

--dry-run         print the plan without touching Proxmox or the router.
--reconfigure     an existing Pithagoras CT (CT_ID): push the current router key,
                  installer, dispatcher and units, rerun with these settings
                  and update its firewall rules. Use after set-api-key on the
                  router, after adding a model server or models, or to move to
                  another Pithagoras release. With Open WebUI on, it registers
                  the chat endpoint again.
--integrate-only  register an existing Pithagoras CT's chat endpoint in Open
                  WebUI (after reinstalling Open WebUI, say).

RAG_CT_ID=<id> lets the agent search a RAG CT in this cluster (targets/rag-mcp),
with a key of its own, and add documents to its shared collection with another
(RAG_AGENT_UPLOAD=false: search only). A reconfigure keeps both;
RAG_CT_ID=none disconnects.
MEMORA_CT_ID=<id> does the same with a Memora CT (targets/memora), for a
long-term memory of the agent's own.
MEM0_CT_ID=<id> does the same for the Mem0 CT (targets/mem0): memory tools with
a memory of the agent's own. So does AGENTIC_MEMORA_CT_ID=<id> for the Agentic
Memora CT (targets/agentic-memora).
MQTT_CT_ID=<id> installs hcom (targets/hcom), the message bus between agents,
through that broker CT. An hcom already there is left alone.
USAGE
}

# The Pithagoras release this target was checked against; tools/upgrade-all.sh
# offers to move CTs pinned to an older one here.
DEFAULT_PITHAGORAS_VERSION=0.3.0

# Provision helpers (sourced by test-provision.sh) -----------------------------
ipv4() {
  local addr=$1 octet
  local -a parts
  [[ $addr =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  IFS=. read -r -a parts <<< "$addr"
  for octet in "${parts[@]}"; do
    [[ $octet =~ ^(0|[1-9][0-9]{0,2})$ ]] && (( 10#$octet <= 255 )) || return 1
  done
}
valid_cidr() {
  local address prefix
  [[ $1 =~ ^([^/]+)/([0-9]{1,2})$ ]] || return 1
  address=${BASH_REMATCH[1]}; prefix=${BASH_REMATCH[2]}
  ipv4 "$address" && (( 10#$prefix >= 1 && 10#$prefix <= 32 ))
}
# cidr_network CIDR: the network of an address/prefix (192.0.2.84/24 -> 192.0.2.0/24).
cidr_network() {
  local address=${1%/*} prefix=${1#*/} a b c d value mask
  IFS=. read -r a b c d <<< "$address"
  value=$(( (a << 24) | (b << 16) | (c << 8) | d ))
  mask=$(( prefix == 0 ? 0 : (0xFFFFFFFF << (32 - prefix)) & 0xFFFFFFFF ))
  value=$(( value & mask ))
  printf '%d.%d.%d.%d/%d\n' $(( value >> 24 & 255 )) $(( value >> 16 & 255 )) $(( value >> 8 & 255 )) $(( value & 255 )) "$prefix"
}
valid_hostname() {
  [[ ${#1} -le 253 && $1 =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$ ]]
}

# classify_router VALUE: "ct <id>" for a Proxmox CT ID, "ssh <host>" for an
# IPv4 address or hostname; returns 1 for anything else.
classify_router() {
  local value=$1
  if [[ $value =~ ^[0-9]+$ ]]; then
    [[ $value =~ ^[1-9][0-9]{2,8}$ ]] || return 1
    printf 'ct %s\n' "$value"
  elif [[ $value =~ ^[0-9.]+$ ]]; then
    ipv4 "$value" || return 1
    printf 'ssh %s\n' "$value"
  elif valid_hostname "$value"; then
    printf 'ssh %s\n' "$value"
  else
    return 1
  fi
}

# route_src: the "src" address from `ip -4 route get` output on stdin.
route_src() { sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -n1; }

# remote_command ARG...: one string a POSIX remote shell splits back into ARGs.
remote_command() {
  local arg out=''
  for arg in "$@"; do
    out+="'${arg//\'/\'\\\'\'}' "
  done
  printf '%s' "${out% }"
}

# url_host URL / url_port URL: the host and port of http(s)://host:port.
url_host() { local rest=${1#*://}; rest=${rest%%/*}; printf '%s\n' "${rest%:*}"; }
url_port() { local rest=${1#*://}; rest=${rest%%/*}; printf '%s\n' "${rest##*:}"; }

# The rules this target owns carry a rule comment, which Proxmox keeps when
# the firewall is edited in its GUI or API (comment-only lines are dropped).
FW_TAG='open-smart-router pithagoras'
PITHAGORAS_CT_DESCRIPTION='Pithagoras for Open Smart Router'
# pithagoras_fw_rules ACCESS_CIDR WEB_PORT ROUTER_DEST ROUTER_PORT RESTRICTED
# [API_SOURCE API_PORT]: the owned rules. Inbound: the access range to the web
# UI port, and the router (Open WebUI) to
# the chat endpoint (an empty API_PORT admits nothing). Restricted egress also
# admits the router and the inventory's model hosts (model_rules).
pithagoras_fw_rules() {
  local rule
  printf 'IN ACCEPT -source %s -p tcp -dport %s -log nolog # %s-web\n' "$1" "$2" "$FW_TAG"
  [[ -z ${7:-} ]] || printf 'IN ACCEPT -source %s/32 -p tcp -dport %s -log nolog # %s-api\n' "$6" "$7" "$FW_TAG"
  [[ $5 != true ]] || printf 'OUT ACCEPT -dest %s/32 -p tcp -dport %s -log nolog # %s-router\n' "$3" "$4" "$FW_TAG"
  if [[ $5 == true ]]; then
    for rule in "${model_rules[@]-}"; do [[ -z $rule ]] || printf '%s\n' "$rule"; done
  fi
}

# firewall_config EGRESS ACCESS_CIDR ROUTER_DEST ROUTER_PORT WEB_PORT
# [API_SOURCE API_PORT]: the CT's /etc/pve/firewall/<id>.fw. The owned rules,
# then for restricted outbound: DNS, then HTTP(S) to anything that is not a
# private, CGNAT or link-local address (GitHub, the npm registry, extension
# installs, web pages). Proxmox applies the first matching rule.
firewall_config() {
  local egress=$1 access=$2 router_dest=$3 router_port=$4 web_port=$5 api_source=${6:-} api_port=${7:-} net restricted=false
  [[ $egress != restricted ]] || restricted=true
  printf '[OPTIONS]\nenable: 1\npolicy_in: DROP\n'
  if $restricted; then printf 'policy_out: DROP\n'; else printf 'policy_out: ACCEPT\n'; fi
  printf '\n[RULES]\n'
  pithagoras_fw_rules "$access" "$web_port" "$router_dest" "$router_port" "$restricted" "$api_source" "$api_port"
  if $restricted; then
    printf 'OUT ACCEPT -p udp -dport 53 -log nolog\n'
    printf 'OUT ACCEPT -p tcp -dport 53 -log nolog\n'
    for net in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10 169.254.0.0/16; do
      printf 'OUT DROP -dest %s -log nolog\n' "$net"
    done
    printf 'OUT ACCEPT -p tcp -dport 443 -log nolog\n'
    printf 'OUT ACCEPT -p tcp -dport 80 -log nolog\n'
  fi
}

# fw_access FILE: the web UI's access range in a Pithagoras firewall file.
fw_access() {
  sed -nE "s/^IN ACCEPT -source ([0-9.]+\/[0-9]+) -p tcp -dport [0-9]+ -log nolog # ${FW_TAG}-web\$/\1/p" "$1" 2>/dev/null | head -n 1
}

# pithagoras_fw_update FILE KEEP ACCESS_CIDR WEB_PORT ROUTER_DEST ROUTER_PORT
# [API_SOURCE API_PORT]:
# FILE with this target's rules (found by their comment, wherever they are)
# replaced by the current ones, at the top of [RULES] so they match first;
# every other line is kept as it is. KEEP=keep also keeps the old owned rules,
# so a reconfigure that fails half-way leaves the CT reachable as before. The
# egress mode is read from the file's policy_out.
pithagoras_fw_update() {
  local file=$1 keep=$2 access=$3 web_port=$4 router_dest=$5 router_port=$6 api_source=${7:-} api_port=${8:-}
  local mark_re=" # ${FW_TAG}-(web|api|router|model)\$"
  local -a lines=() old=() rules=()
  local -A owned=()
  local i line section='' sections=0 restricted=false idx have seen_rules=0
  [[ -f $file ]] || { printf 'Missing firewall file: %s\n' "$file" >&2; return 1; }
  mapfile -t lines < "$file" || return 1
  for i in "${!lines[@]}"; do
    line=${lines[$i]%$'\r'}
    if [[ $line =~ ^\[([A-Za-z_]+)\]$ ]]; then
      section=${BASH_REMATCH[1]}
      [[ $section != RULES ]] || sections=$((sections + 1))
      continue
    fi
    if [[ $section == OPTIONS && $line =~ ^policy_out:[[:space:]]*DROP[[:space:]]*$ ]]; then restricted=true; fi
    [[ $section == RULES ]] || continue
    if [[ $line =~ $mark_re ]]; then owned[$i]=1; old+=("$line"); fi
  done
  if (( sections > 1 )); then
    printf 'Multiple [RULES] sections in %s; inspect the file before reconfiguring.\n' "$file" >&2
    return 1
  fi
  mapfile -t rules < <(pithagoras_fw_rules "$access" "$web_port" "$router_dest" "$router_port" "$restricted" "$api_source" "$api_port")
  if [[ $keep == keep ]]; then
    for line in "${old[@]}"; do
      have=0
      for idx in "${rules[@]}"; do [[ $idx != "$line" ]] || have=1; done
      (( have )) || rules+=("$line")
    done
  fi
  for i in "${!lines[@]}"; do
    [[ -z ${owned[$i]:-} ]] || continue
    printf '%s\n' "${lines[$i]}"
    if [[ ${lines[$i]%$'\r'} == '[RULES]' ]]; then
      seen_rules=1
      (( ${#rules[@]} == 0 )) || printf '%s\n' "${rules[@]}"
    fi
  done
  if (( ! seen_rules )); then
    printf '\n[RULES]\n'
    (( ${#rules[@]} == 0 )) || printf '%s\n' "${rules[@]}"
  fi
}

# fw_replace FILE SEEN CONTENT: FILE becomes CONTENT through the shared
# targets/pve-firewall-swap.pl (the CT's Proxmox firewall lock and a staged
# rename), only while FILE still holds SEEN, the copy CONTENT was built from.
# An edit made meanwhile (the GUI, another provisioner) is never overwritten.
# 0: replaced or unchanged; 1: FILE changed meanwhile, left as it is; 2: failed.
fw_replace() {
  local vmid=${1##*/} new
  vmid=${vmid%.fw}
  new=$(mktemp "$stage/firewall.new.XXXXXX") || return 2
  printf '%s\n' "$3" > "$new" || { rm -f -- "$new"; return 2; }
  local status=0
  perl "$source_dir/../pve-firewall-swap.pl" "$1" "$2" "$new" "$vmid" "$PVE_ETC" || status=$?
  rm -f -- "$new"
  return "$status"
}
# fw_snapshot FILE: a private copy of FILE in the stage, to build its update from.
fw_snapshot() {
  cp -- "$1" "$stage/firewall.seen" || die "Could not read $1."
  printf '%s\n' "$stage/firewall.seen"
}
# inventory_endpoints FILE: one host and port per registered model server. A
# URL without a port uses its scheme's default (80 for http, 443 for https).
# Validation is deliberately strict: the firewall only admits exact endpoints.
inventory_endpoints() {
  python3 - "$1" <<'PY'
import json, sys
from urllib.parse import urlsplit
data = json.load(open(sys.argv[1], encoding="utf-8"))
if not data.get("enabled") or not isinstance(data.get("servers"), list):
    raise SystemExit("Router discovery is disabled; enable [discovery] before installing Pithagoras")
seen = set()
for item in data["servers"]:
    if not isinstance(item, str):
        raise SystemExit("Invalid model server in router inventory")
    url = item.split("+", 1)[-1]
    parsed = urlsplit(url)
    try:
        port = parsed.port
        if port is None:
            port = {"http": 80, "https": 443}[parsed.scheme]
    except (KeyError, ValueError):
        port = None
    if parsed.scheme not in ("http", "https") or not port or not parsed.hostname \
            or parsed.username or parsed.password \
            or parsed.query or parsed.fragment:
        raise SystemExit("Invalid model server URL in router inventory: " + item)
    pair = (parsed.hostname, port)
    if pair not in seen:
        seen.add(pair)
        print(*pair)
PY
}
# inventory_targets FILE: NAME=ENTRY per registered model server, the direct
# targets Pithagoras can pick as provider NAME without the router. Plain HTTP
# IPv4 endpoints keep their kind-host-port name; other endpoints get a suffix
# derived from their URL so removing a peer cannot rename them. The names are
# the Hermes target's, so every agent calls a server the same.
inventory_targets() {
  python3 - "$1" <<'PY'
import hashlib, ipaddress, json, re, sys
from urllib.parse import urlsplit
data = json.load(open(sys.argv[1], encoding="utf-8"))
if not data.get("enabled") or not isinstance(data.get("servers"), list):
    raise SystemExit("Router discovery is disabled; enable [discovery] before installing Pithagoras")
kinds = ("lmstudio", "strata", "basalt", "maya", "xolotl", "avalon", "kindi", "colibri", "polystrata", "magnitude", "trashcanai")
names = {}
seen = set()
for item in data["servers"]:
    if not isinstance(item, str):
        raise SystemExit("Invalid model server in router inventory")
    kind, _, url = item.partition("+")
    if kind not in kinds or not url:
        kind, url = "ollama", item
    parsed = urlsplit(url)
    try:
        # Port 0 is invalid, not "no port": only None takes the default.
        port = parsed.port
        if port is None:
            port = {"http": 80, "https": 443}[parsed.scheme]
    except (KeyError, ValueError):
        port = None
    if parsed.scheme not in ("http", "https") or not port or not parsed.hostname \
            or parsed.username or parsed.password or parsed.query or parsed.fragment \
            or any(c.isspace() for c in item):
        raise SystemExit("Invalid model server URL in router inventory: " + item)
    host = re.sub(r"[^a-z0-9]+", "-", parsed.hostname.lower()).strip("-")
    identity = f"{kind}|{parsed.scheme}|{parsed.hostname.lower()}|{port}|{parsed.path.rstrip('/')}"
    if identity in seen:
        continue
    seen.add(identity)
    base = f"{kind}-{host}-{port}"
    try:
        ipv4 = isinstance(ipaddress.ip_address(parsed.hostname), ipaddress.IPv4Address)
    except ValueError:
        ipv4 = False
    if ipv4 and parsed.scheme == "http" and parsed.path in ("", "/"):
        name = base
    else:
        suffix = hashlib.sha256(identity.encode()).hexdigest()[:12]
        name = f"{base[:50].rstrip('-')}-{suffix}"
    if name in names:
        raise SystemExit("Direct target name collision in router inventory: " + name)
    names[name] = identity
    print(f"{name}={item.rstrip('/')}")
PY
}

# tagged_cts TAG: the IDs of the CTs tagged TAG in PVE_LXC_DIR (every node of the
# cluster, see "The whole cluster" below), templates left out.
tagged_cts() {
  local file
  for file in "${PVE_LXC_DIR:-/etc/pve/lxc}"/*.conf; do
    [[ -f $file ]] || continue
    # The first section only: later [snapshot] sections repeat old settings.
    awk -v tag="$1" '/^\[/ { exit }
      /^template:[[:space:]]*1/ { template = 1 }
      /^tags:/ { sub(/^tags:[[:space:]]*/, ""); n = split($0, t, /[;, ]+/)
                 for (i = 1; i <= n; i++) if (t[i] == tag) found = 1 }
      END { exit !(found && !template) }' "$file" || continue
    file=${file##*/}; printf '%s\n' "${file%.conf}"
  done
}
# mqtt_admits FILE IP: the broker CT's firewall (FILE) lets IP reach the broker.
# Without a file, or without the MQTT target's rule in it, there is nothing to tell.
mqtt_admits() {
  [[ -f $1 ]] || return 0
  python3 - "$1" "$2" <<'PY'
import ipaddress, re, sys
sources = [m.group(1) for line in open(sys.argv[1], encoding="utf-8")
           if (m := re.match(r"IN ACCEPT -source (\S+) .*# osr-hcom-mqtt\s*$", line))]
ip = ipaddress.IPv4Address(sys.argv[2])
sys.exit(bool(sources) and not any(ip in ipaddress.IPv4Network(s, strict=False) for s in sources))
PY
}
# without_word WORD LIST: the space-separated LIST without WORD.
without_word() {
  local drop=$1 word out=''
  for word in $2; do [[ $word == "$drop" ]] || out+="${out:+ }$word"; done
  printf '%s\n' "$out"
}
# End provision helpers. --------------------------------------------------------

positive() { [[ $2 =~ ^[1-9][0-9]{0,8}$ ]] || die "$1 must be a positive integer."; }

# model_rules_for ips|all: the egress rules for model_endpoints. A host name is
# resolved INSIDE the Pithagoras CT, by the same resolver (glibc getaddrinfo)
# its dispatcher connects with, so the rules admit the addresses the
# dispatcher will actually use; every IPv4 address is admitted. "ips" leaves
# host names out, for a CT that is not running yet.
model_rules_for() {
  local pass=$1 entry host port addr
  local -a addrs
  local -A seen=()
  model_rules=()
  for entry in "${model_endpoints[@]}"; do
    read -r host port <<< "$entry"
    [[ -n $host ]] || continue
    if ipv4 "$host" || (( dry_run )); then
      addrs=("$host")
    elif [[ $pass == ips ]]; then
      continue
    else
      mapfile -t addrs < <(pct exec "$CT_ID" -- getent ahostsv4 "$host" 2>/dev/null | awk '{print $1}' | sort -u)
      if (( ${#addrs[@]} == 0 )); then
        note "Warning: CT $CT_ID cannot resolve model server $host, so it is not admitted; Pithagoras skips it. Fix the CT's DNS, then rerun --reconfigure."
        continue
      fi
    fi
    for addr in "${addrs[@]}"; do
      ipv4 "$addr" || (( dry_run )) || continue
      [[ -z ${seen[$addr:$port]:-} ]] || continue
      seen[$addr:$port]=1
      model_rules+=("OUT ACCEPT -dest $addr/32 -p tcp -dport $port -log nolog # ${FW_TAG}-model")
    done
  done
}
run() {
  printf '+'; printf ' %q' "$@"; printf '\n'
  if (( ! dry_run )); then "$@"; fi
}

dry_run=0
mode=create
while (( $# )); do
  case $1 in
    --dry-run) dry_run=1 ;;
    --reconfigure) [[ $mode == create ]] || die 'Use only one of --reconfigure and --integrate-only.'; mode=reconfigure ;;
    --integrate-only) [[ $mode == create ]] || die 'Use only one of --reconfigure and --integrate-only.'; mode=integrate ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
  shift
done

CT_ID=${CT_ID:-}
ROUTER=${ROUTER:-}
ROUTER_CT_ID=${ROUTER_CT_ID:-}
ROUTER_SSH_HOST=${ROUTER_SSH_HOST:-}
ROUTER_SSH_PORT=${ROUTER_SSH_PORT:-22}
ROUTER_SSH_USER=${ROUTER_SSH_USER:-root}
ROUTER_URL=${ROUTER_URL:-}
ROUTER_IP=${ROUTER_IP:-}
TEMPLATE=${TEMPLATE:-}
STORAGE=${STORAGE:-}
IP_CIDR=${IP_CIDR:-}
GATEWAY=${GATEWAY:-}
BRIDGE=${BRIDGE:-vmbr0}
CT_HOSTNAME=${CT_HOSTNAME:-pithagoras}
CORES=${CORES:-2}
MEMORY_MB=${MEMORY_MB:-4096}
SWAP_MB=${SWAP_MB:-1024}
ROOTFS_GB=${ROOTFS_GB:-32}
ONBOOT=${ONBOOT:-1}
NAMESERVER=${NAMESERVER:-}
VLAN_TAG=${VLAN_TAG:-}
EGRESS=${EGRESS:-restricted}
PITHAGORAS_MODEL=${PITHAGORAS_MODEL:-}
PITHAGORAS_CONTEXT_LENGTH=${PITHAGORAS_CONTEXT_LENGTH:-}
PITHAGORAS_SUBAGENT_MODEL=${PITHAGORAS_SUBAGENT_MODEL:-}
PITHAGORAS_MAX_TOKENS=${PITHAGORAS_MAX_TOKENS:-}
PITHAGORAS_VERSION=${PITHAGORAS_VERSION:-}
PITHAGORAS_PORT=${PITHAGORAS_PORT:-}
PITHAGORAS_ACCESS_CIDR=${PITHAGORAS_ACCESS_CIDR:-}
PITHAGORAS_EXTENSIONS=${PITHAGORAS_EXTENSIONS:-}
PITHAGORAS_API_PORT=${PITHAGORAS_API_PORT:-}
PITHAGORAS_API_PERMISSIONS=${PITHAGORAS_API_PERMISSIONS:-}
OPENWEBUI=${OPENWEBUI:-}
OPENWEBUI_PORT=${OPENWEBUI_PORT:-}
TASK_MODEL=${TASK_MODEL-small}
# Taken out of the environment at once so no child process (pct, ssh) inherits it.
saved_admin_token=${OPENWEBUI_ADMIN_TOKEN:-}
unset OPENWEBUI_ADMIN_TOKEN
# Overridable for tests only.
PVE_ETC=${PVE_ETC:-/etc/pve}
[[ $PVE_ETC == / ]] || PVE_ETC=${PVE_ETC%/}
SYS_NET_DIR=${SYS_NET_DIR:-/sys/class/net}

stage=$(mktemp -d "${TMPDIR:-/tmp}/pithagoras-setup.XXXXXX")
router_stage=''
setup_started=false own_pct=false
cleanup() {
  local rc=$?
  if [[ -n $router_stage ]] && (( ! dry_run )); then
    router_exec rm -rf -- "$router_stage" >/dev/null 2>&1 || true
  fi
  if [[ ${router_kind:-} == ssh ]] && (( ! dry_run )); then
    ssh "${ssh_opts[@]}" -O exit "$ssh_dest" >/dev/null 2>&1 || true
  fi
  ! $own_pct || pct --osr-close </dev/null >/dev/null 2>&1 || true
  rm -f -- "$stage/admin-token" "$stage/pithagoras-api-key" "$stage/router-api-key" "$stage/backend-keys" "$stage/router-auth" "$stage/honcho-api-key" "$stage/open-terminal-key" 2>/dev/null || true
  rm -rf -- "$stage" 2>/dev/null || true
  if $setup_started && (( rc != 0 && ! dry_run )); then
    printf 'Setup stopped. CT %s, if created, is retained: fix the error and re-run with --reconfigure.\n' "$CT_ID" >&2
    if (( ${#auto_found[@]} )); then
      printf 'Services found by their tags were part of this run. To leave one out, add its setting as none: %s\n' \
        "$(printf '%s=none ' "${auto_found[@]#*=}")" >&2
    fi
  fi
}
trap cleanup EXIT

# --- The whole cluster ---------------------------------------------------------
# The router, the services and an existing Pithagoras CT can be on any node.
# tools/pct-cluster.sh stands in for pct, here and in every script this one runs:
# it uses the real pct for a CT on this node, and root's SSH between the nodes
# for the others. A caller that did this already (tools/upgrade-all.sh, a
# connect-agent.sh) is left alone. A dry run makes no Proxmox calls.
if (( ! dry_run )) && real_pct=$(command -v pct) && ! grep -q 'pct-cluster' "$real_pct"; then
  cluster_pct=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)/tools/pct-cluster.sh
  [[ -r $cluster_pct ]] || die "Missing $cluster_pct: run this from a full checkout."
  install -d -m 0700 "$stage/bin" "$stage/ssh"
  printf '#!/bin/sh\nexec bash %q "$@"\n' "$cluster_pct" > "$stage/bin/pct"
  chmod 0700 "$stage/bin/pct"
  export OSR_REAL_PCT=$real_pct OSR_SSH_CONTROL_DIR=$stage/ssh PATH=$stage/bin:$PATH
  export OSR_PVE_NODES_DIR=${OSR_PVE_NODES_DIR:-$PVE_ETC/nodes} OSR_PVE_MEMBERS=${OSR_PVE_MEMBERS:-$PVE_ETC/.members}
  own_pct=true
fi
# Every node's CT configurations in one directory, where the helpers look a CT
# up by its tag or address.
if [[ -z ${PVE_LXC_DIR:-} && -d $PVE_ETC/nodes ]]; then
  install -d -m 0700 "$stage/lxc"
  for file in "$PVE_ETC"/nodes/*/lxc/*.conf; do
    [[ ! -f $file ]] || ln -sfn -- "$file" "$stage/lxc/${file##*/}"
  done
  export PVE_LXC_DIR=$stage/lxc
fi

# --- Questions, one section at a time -----------------------------------------
template_re='^[A-Za-z0-9][A-Za-z0-9._-]*:vztmpl/debian-(12|13)-[A-Za-z0-9._-]+_amd64\.tar\.(zst|xz|gz)$'
valid_template() { [[ $1 =~ $template_re ]]; }
valid_storage() { [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; }
valid_router() { classify_router "$1" >/dev/null; }
valid_model() { [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9._:/+-]*$ ]]; }
valid_context() { [[ $1 == auto ]] || { [[ $1 =~ ^[1-9][0-9]{4,6}$ ]] && (( $1 >= 32768 )); }; }
# context_floor: the least context a model must serve under PITHAGORAS_CONTEXT_LENGTH.
context_floor() { if [[ $PITHAGORAS_CONTEXT_LENGTH =~ ^[1-9][0-9]{4,6}$ ]]; then echo "$PITHAGORAS_CONTEXT_LENGTH"; else echo 32768; fi; }
# valid_tokens: a reply limit that leaves half of that context for the prompt.
valid_tokens() { [[ $1 =~ ^[1-9][0-9]{2,6}$ ]] && (( $1 >= 256 && $1 * 2 <= $(context_floor) )); }
valid_port() { [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && (( $1 <= 65535 && $1 != 8765 )); }
valid_version() { [[ $1 == latest || $1 =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9.]+)?$ ]]; }
valid_extensions() { [[ $1 =~ ^[a-z0-9][a-z0-9-]*(,[a-z0-9][a-z0-9-]*)*$ ]]; }
valid_honcho_url() { [[ -z $1 || $1 =~ ^https?://[A-Za-z0-9][A-Za-z0-9._-]*:[0-9]{1,5}/?$ ]]; }
# recorded_or KEY DEFAULT: the CT's recorded KEY (a reconfigure), else DEFAULT.
pithagoras_recorded=''
recorded_or() {
  local value
  value=$(awk -v key="$1" 'index($0, key "=") == 1 { print substr($0, length(key) + 2); exit }' <<< "$pithagoras_recorded")
  printf '%s\n' "${value:-$2}"
}
if [[ -n $ROUTER_CT_ID && -n $ROUTER_SSH_HOST ]] ||
   [[ -n $ROUTER && ( -n $ROUTER_CT_ID || -n $ROUTER_SSH_HOST ) ]]; then
  die 'Set only one of ROUTER, ROUTER_CT_ID, or ROUTER_SSH_HOST.'
fi
# ask_router: the router. A CT ID in the cluster, or the IP/hostname of the
# router's LXC/VM, reached as root over SSH. Not set, it is the CT a reconfigured
# CT already uses, or the one tagged osr-router; asked for when neither is
# known. A CT whose router is elsewhere is never moved to one found here.
router_elsewhere=false
ask_router() {
  [[ -z $ROUTER_CT_ID && -z $ROUTER_SSH_HOST && -z $ROUTER ]] || return 0
  ROUTER=${PVE_ROUTER_SUGGESTION:-}
  [[ -n $ROUTER ]] || $router_elsewhere || ROUTER=$(pve_tagged_ct osr-router)
  # Several in the cluster: the one on this node, if there is just one here.
  [[ -n $ROUTER ]] || $router_elsewhere || ROUTER=$(PVE_LXC_DIR=$PVE_ETC/lxc pve_tagged_ct osr-router)
  if [[ -n $ROUTER ]]; then note "Found the router: CT $ROUTER."; return 0; fi
  pve_interactive ||
    die 'Set ROUTER to the router CT ID in this cluster, or the IP/hostname of the router LXC/VM (root SSH login).'
  pve_section 'Router'
  pve_note "A router CT ID in this Proxmox cluster, or the IP/hostname of its LXC/VM (reached as $ROUTER_SSH_USER over SSH)."
  pve_suggest ROUTER 'Router CT ID or address' '' valid_router \
    'Use a CT ID (100 or more), an IPv4 address or a hostname.'
}
services_off=''
firewall_file=''
if [[ $mode == create ]]; then
  ask_router
else
  if [[ $mode == integrate ]]; then pve_ask_existing_ct pithagoras Pithagoras register; else pve_ask_existing_ct pithagoras Pithagoras; fi
  [[ $CT_ID =~ ^[1-9][0-9]{2,8}$ ]] || die 'Pithagoras CT_ID must be numeric and at least 100; it is separate from the router CT ID or IP.'
  firewall_file=$PVE_ETC/firewall/${CT_ID}.fw
  if (( ! dry_run )) && command -v pct >/dev/null && pct status "$CT_ID" 2>/dev/null | grep -q 'status: running'; then
    # What the CT records: the defaults for every question below.
    pithagoras_recorded=$(pct exec "$CT_ID" -- cat /etc/pithagoras-target/settings 2>/dev/null | tr -d '\r' || true)
    if [[ $(recorded_or ROUTER_URL '') =~ ^https?://([0-9.]+): ]]; then
      # shellcheck disable=SC2034  # read by ask_router
      PVE_ROUTER_SUGGESTION=$(pve_ct_with_ip "${BASH_REMATCH[1]}")
    fi
    [[ -z $(recorded_or ROUTER_URL '') || -n ${PVE_ROUTER_SUGGESTION:-} ]] || router_elsewhere=true
    # The services this CT was told to leave out.
    services_off=$(pct exec "$CT_ID" -- cat /etc/pithagoras-target/services-off 2>/dev/null | tr -d '\r\n' || true)
    [[ $services_off =~ ^[a-z0-9\ -]*$ ]] || services_off=''
  fi
  ask_router
fi
if [[ -z $ROUTER_CT_ID && -z $ROUTER_SSH_HOST ]]; then
  [[ -n $ROUTER ]] || die 'Set ROUTER to the router CT ID in this cluster, or the IP/hostname of the router LXC/VM (root SSH login).'
  router_spec=$(classify_router "$ROUTER") ||
    die "ROUTER '$ROUTER' is neither a CT ID (100 or more) nor an IPv4 address or hostname."
  case $router_spec in
    ct\ *) ROUTER_CT_ID=${router_spec#ct } ;;
    ssh\ *) ROUTER_SSH_HOST=${router_spec#ssh } ;;
  esac
fi
if [[ -n $ROUTER_CT_ID ]]; then
  [[ $ROUTER_CT_ID =~ ^[1-9][0-9]{2,8}$ ]] || die 'ROUTER_CT_ID must be numeric and at least 100.'
  router_kind=ct
  router_label="router CT ${ROUTER_CT_ID}"
else
  [[ $(classify_router "$ROUTER_SSH_HOST") == "ssh $ROUTER_SSH_HOST" ]] ||
    die 'ROUTER_SSH_HOST must be an IPv4 address or hostname.'
  [[ $ROUTER_SSH_USER == root ]] || die 'ROUTER_SSH_USER must be root (it reads /app/router/secrets.env).'
  [[ $ROUTER_SSH_PORT =~ ^[1-9][0-9]{0,4}$ ]] && (( ROUTER_SSH_PORT <= 65535 )) || die 'Invalid ROUTER_SSH_PORT.'
  router_kind=ssh
  router_label="router ${ROUTER_SSH_USER}@${ROUTER_SSH_HOST}"
fi
if [[ $mode == create ]]; then
  pve_ask_new_ct Pithagoras
  [[ $CT_ID =~ ^[1-9][0-9]{2,8}$ ]] || die 'Pithagoras CT_ID must be numeric and at least 100; it is separate from the router CT ID or IP.'
  firewall_file=$PVE_ETC/firewall/${CT_ID}.fw
  pve_select_template TEMPLATE "$template_re"
  positive ROOTFS_GB "$ROOTFS_GB"
  pve_select_storage STORAGE rootdir "$ROOTFS_GB"
  pve_suggest TEMPLATE 'Debian 12/13 amd64 template' '' valid_template 'Use a downloaded Debian 12/13 amd64 template (storage:vztmpl/...).'
  pve_suggest STORAGE 'Root disk storage' '' valid_storage
  pve_ask_network Pithagoras
fi
[[ $router_kind == ssh || $CT_ID != "$ROUTER_CT_ID" ]] || die 'Pithagoras and router CT IDs must differ.'

if [[ $mode != integrate ]]; then
  pve_section 'Pithagoras settings'
  pve_note 'Pithagoras needs an OSR model that calls tools, with 32768 tokens of context or more.'
  pve_ask_model PITHAGORAS_MODEL 'OSR model or tier' "$(recorded_or PITHAGORAS_MODEL '')" valid_model
  pve_note "Context window: auto follows what each model's server serves (Strata started with 131072"
  pve_note 'tokens gets 131072); a number pins that window for every model.'
  pve_ask PITHAGORAS_CONTEXT_LENGTH 'Context window (auto, or tokens)' "$(recorded_or PITHAGORAS_CONTEXT_LENGTH auto)" valid_context \
    'Use auto, or a whole number of tokens, 32768 or more.'
  tokens_max=$(( $(context_floor) / 2 ))
  tokens_default=$(recorded_or PITHAGORAS_MAX_TOKENS 8192)
  # A recorded limit can be too large for the window just chosen.
  if pve_asks && ! valid_tokens "$tokens_default"; then tokens_default=$tokens_max; fi
  pve_ask PITHAGORAS_MAX_TOKENS "Max reply tokens (256 to $tokens_max)" "$tokens_default" valid_tokens \
    "Use 256 to $tokens_max: at most half the context window (auto counts as 32768). For longer replies, set the window to a number."
  pve_ask PITHAGORAS_VERSION 'Pithagoras release (exact, or latest)' "$(recorded_or PITHAGORAS_VERSION "$DEFAULT_PITHAGORAS_VERSION")" valid_version \
    'Use an exact Pithagoras release (e.g. 0.3.0) or latest.'
  if [[ $PITHAGORAS_VERSION != "$DEFAULT_PITHAGORAS_VERSION" && $PITHAGORAS_VERSION != latest ]]; then
    note "This target is checked with Pithagoras $DEFAULT_PITHAGORAS_VERSION; answer $DEFAULT_PITHAGORAS_VERSION to move to it."
  fi
  pve_ask PITHAGORAS_PORT 'Web UI and API port' "$(recorded_or PITHAGORAS_PORT 4100)" valid_port 'Use a port from 1 to 65535 (not 8765).'
  access_default=''
  if [[ $mode == reconfigure && -r $firewall_file ]]; then
    access_default=$(fw_access "$firewall_file")
  elif valid_cidr "${IP_CIDR:-}"; then
    access_default=$(cidr_network "$IP_CIDR")
  fi
  # Empty is checked below, after the network settings: a dry-run reconfigure
  # cannot read the CT's firewall and plans without a range.
  valid_access() { [[ -z $1 ]] || valid_cidr "$1"; }
  pve_ask PITHAGORAS_ACCESS_CIDR 'Web UI allowed from (IPv4 CIDR)' "$access_default" valid_access 'Use a.b.c.d/nn, e.g. your LAN.'
  # Open WebUI: on for a new CT; a reconfigure keeps what the CT records.
  webui_default=true
  [[ $mode == create ]] || webui_default=$(recorded_or PITHAGORAS_API false)
  pve_ask_yes_no OPENWEBUI 'Offer Pithagoras in Open WebUI (as pithagoras)?' "$webui_default"
  if [[ $OPENWEBUI == true ]]; then
    pve_ask PITHAGORAS_API_PORT 'Chat endpoint port (for Open WebUI)' "$(recorded_or PITHAGORAS_API_PORT 4101)" valid_port \
      'Use a port from 1 to 65535 (not 8765).'
    valid_permissions() { [[ $1 =~ ^(allow|reject)$ ]]; }
    pve_ask PITHAGORAS_API_PERMISSIONS 'When its prompt-injection guard asks in an Open WebUI chat (reject or allow)' \
      "$(recorded_or PITHAGORAS_API_PERMISSIONS reject)" valid_permissions 'Answer reject or allow.'
  fi
fi

# --- The other OSR services: found by their tags, connected without a question ------
# A service named in the environment is taken as given ("none" or empty: left
# out, now and on later runs), one the CT already has is kept, and otherwise the
# one CT with its tag is used. What was found is in auto_found (NAME=SETTING) and
# in the plan, before anything changes.
PITHAGORAS_AUTO_CONNECT=${PITHAGORAS_AUTO_CONNECT:-}
[[ $PITHAGORAS_AUTO_CONNECT =~ ^(true|false)?$ ]] || die 'PITHAGORAS_AUTO_CONNECT must be true or false.'
if [[ -z $PITHAGORAS_AUTO_CONNECT ]]; then
  PITHAGORAS_AUTO_CONNECT=false
  # A CT without recorded settings is an install that did not finish. A dry run
  # cannot tell what an existing CT has, so it looks for nothing there.
  if [[ $mode == create ]] ||
     { [[ $mode == reconfigure ]] && (( ! dry_run )) && { [[ -z $pithagoras_recorded ]] || pve_asks; }; }; then
    PITHAGORAS_AUTO_CONNECT=true
  fi
fi
[[ $mode != integrate ]] || PITHAGORAS_AUTO_CONNECT=false
services_off_before=$services_off
auto_found=()
is_auto() { [[ " ${auto_found[*]-} " == *" $1="* ]]; }
# service_wanted NAME SETTING: look for service NAME, which SETTING names?
service_wanted() {
  local setting=$2
  if [[ -n ${!setting+set} ]]; then
    services_off=$(without_word "$1" "$services_off")
    if [[ -z ${!setting} || ${!setting} == none ]]; then services_off+="${services_off:+ }$1"; fi
    return 1
  fi
  [[ $PITHAGORAS_AUTO_CONNECT == true && " $services_off " != *" $1 "* ]]
}
# service_find NAME SETTING LABEL FILE_TEST FILE: sets found_ct to the one running
# CT tagged NAME, on any node, in which FILE exists (test FILE_TEST FILE), or to
# nothing, with a note when a tagged CT cannot be used.
service_find() {
  local name=$1 setting=$2 label=$3 ids status
  found_ct=''
  ids=$(tagged_cts "$name" | paste -sd' ' -)
  [[ -n $ids ]] || return 0
  if [[ $ids == *' '* ]]; then
    note "Several CTs are tagged $name ($ids), so $label is not connected. Name one with $setting."
    return 0
  fi
  if (( ! dry_run )); then
    status=$(pct status "$ids" </dev/null 2>/dev/null) || status=''
    if [[ -z $status ]]; then
      note "$label CT $ids cannot be reached: its node is offline or refuses SSH (tools/setup-cluster-ssh.sh). It is not connected; rerun --reconfigure later."
      return 0
    fi
    if [[ $status != *'status: running'* ]] || ! pct exec "$ids" -- test "$4" "$5" </dev/null 2>/dev/null; then
      note "$label CT $ids is stopped or not completely installed, so it is not connected. Start or repair it, then rerun --reconfigure."
      return 0
    fi
  fi
  found_ct=$ids
  auto_found+=("$name=$setting")
}
# service_ip CT: its IPv4 address, static or (asked of the running CT) by DHCP.
service_ip() {
  local ip
  ip=$(pve_ct_net "$1" ip)
  if [[ -z $ip ]] && (( ! dry_run )); then
    ip=$(pct exec "$1" -- hostname -I </dev/null 2>/dev/null | tr -d '\r' | tr ' ' '\n' | grep -m1 -E '^[0-9]+(\.[0-9]+){3}$' || true)
  fi
  printf '%s\n' "$ip"
}
hcom_recorded=false
if [[ $mode != integrate ]]; then
  if service_wanted honcho HONCHO_URL && [[ -z $(recorded_or HONCHO_URL '') ]]; then
    service_find honcho HONCHO_URL Honcho -x "$HC_CLIENTS"
    if [[ -n $found_ct ]]; then
      service_addr=$(service_ip "$found_ct")
      if [[ -n $service_addr ]]; then HONCHO_URL=http://$service_addr:8000 HONCHO_CT_ID=$found_ct
      else unset 'auto_found[-1]'; note "Honcho CT $found_ct has no readable address, so it is not connected. Set HONCHO_URL."; fi
    fi
  fi
  if service_wanted open-terminal OPEN_TERMINAL_URL && [[ -z $(recorded_or OPEN_TERMINAL_URL '') ]]; then
    service_find open-terminal OPEN_TERMINAL_URL 'Open Terminal' -x /usr/local/sbin/open-terminal-clients
    if [[ -n $found_ct ]]; then
      service_addr=$(service_ip "$found_ct") service_port=8000
      (( dry_run )) || service_port=$(ot_terminal_port "$found_ct")
      if [[ -n $service_addr ]]; then OPEN_TERMINAL_URL=http://$service_addr:$service_port OPEN_TERMINAL_CT_ID=$found_ct
      else unset 'auto_found[-1]'; note "Open Terminal CT $found_ct has no readable address, so it is not connected. Set OPEN_TERMINAL_URL."; fi
    fi
  fi
  # RAG and the memory targets with connectors of their own: NAME, SETTING, the
  # prefix of its client-lib.sh, its command, its label.
  while read -r service setting prefix clients label; do
    service_wanted "$service" "$setting" || continue
    if [[ $mode == reconfigure ]] && (( ! dry_run )) && [[ -n $("${prefix}_recorded" "$CT_ID" </dev/null) ]]; then continue; fi
    service_find "$service" "$setting" "$label" -x "/usr/local/sbin/$clients"
    [[ -z $found_ct ]] || printf -v "$setting" '%s' "$found_ct"
  done <<'SERVICES'
rag-mcp RAG_CT_ID rag rag-clients RAG
memora MEMORA_CT_ID memora memora-clients Memora
mem0 MEM0_CT_ID mem0 mem0-clients Mem0
agentic-memora AGENTIC_MEMORA_CT_ID agentic_memora agentic-memora-clients Agentic Memora
SERVICES
  # hcom: installed in this CT, through the broker CT.
  if [[ $mode == reconfigure ]] && (( ! dry_run )) &&
     pct exec "$CT_ID" -- test -s /etc/osr-hcom/target </dev/null 2>/dev/null; then hcom_recorded=true; fi
  if service_wanted mqtt MQTT_CT_ID && [[ $hcom_recorded == false ]]; then
    service_find mqtt MQTT_CT_ID 'MQTT broker' -s /etc/mqtt-target/relay.json
    [[ -z $found_ct ]] || MQTT_CT_ID=$found_ct
  fi
  [[ ${MQTT_CT_ID:-} != none ]] || MQTT_CT_ID=''
  [[ -z ${MQTT_CT_ID:-} ]] || pve_valid_ct_id "$MQTT_CT_ID" || die 'MQTT_CT_ID must be the ID of the MQTT broker CT (100 or higher), or none.'
fi
[[ ${HONCHO_URL:-} != none ]] || HONCHO_URL=''
[[ ${OPEN_TERMINAL_URL:-} != none ]] || OPEN_TERMINAL_URL=''
PITHAGORAS_MODEL=${PITHAGORAS_MODEL:-auto}
PITHAGORAS_CONTEXT_LENGTH=${PITHAGORAS_CONTEXT_LENGTH:-auto}
# The model of sub-tasks: as recorded, else OSR's "subagent".
PITHAGORAS_SUBAGENT_MODEL=${PITHAGORAS_SUBAGENT_MODEL:-$(recorded_or PITHAGORAS_SUBAGENT_MODEL subagent)}
PITHAGORAS_MAX_TOKENS=${PITHAGORAS_MAX_TOKENS:-8192}
PITHAGORAS_VERSION=${PITHAGORAS_VERSION:-$DEFAULT_PITHAGORAS_VERSION}
PITHAGORAS_PORT=${PITHAGORAS_PORT:-$(recorded_or PITHAGORAS_PORT 4100)}
PITHAGORAS_EXTENSIONS=${PITHAGORAS_EXTENSIONS:-$(recorded_or PITHAGORAS_EXTENSIONS terminal,files,themes,git,subagent)}
# Settled above, so these only check the CT they are given.
[[ $mode == integrate ]] || PVE_ACCEPT_DEFAULTS=true rag_ask "$mode" "$CT_ID"
[[ $mode == integrate ]] || PVE_ACCEPT_DEFAULTS=true memora_ask "$mode" "$CT_ID"
[[ $mode == integrate ]] || PVE_ACCEPT_DEFAULTS=true mem0_ask "$mode" "$CT_ID"
[[ $mode == integrate ]] || PVE_ACCEPT_DEFAULTS=true agentic_memora_ask "$mode" "$CT_ID"
OPENWEBUI=${OPENWEBUI:-true}
PITHAGORAS_API_PORT=${PITHAGORAS_API_PORT:-$(recorded_or PITHAGORAS_API_PORT 4101)}
PITHAGORAS_API_PERMISSIONS=${PITHAGORAS_API_PERMISSIONS:-$(recorded_or PITHAGORAS_API_PERMISSIONS reject)}
for name in CORES MEMORY_MB ROOTFS_GB; do positive "$name" "${!name}"; done
valid_port "$PITHAGORAS_PORT" || die 'PITHAGORAS_PORT must be a port from 1 to 65535, not 8765 (the local dispatcher).'
[[ $SWAP_MB =~ ^(0|[1-9][0-9]{0,8})$ ]] || die 'Invalid SWAP_MB.'
[[ $ONBOOT =~ ^[01]$ ]] || die 'ONBOOT must be 0 or 1.'
[[ $BRIDGE =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die 'Invalid BRIDGE.'
[[ $CT_HOSTNAME =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]] || die 'Invalid CT_HOSTNAME.'
[[ -z $NAMESERVER ]] || ipv4 "$NAMESERVER" || die 'NAMESERVER must be IPv4.'
[[ -z $ROUTER_IP ]] || ipv4 "$ROUTER_IP" || die 'ROUTER_IP must be IPv4.'
if [[ -n $VLAN_TAG ]]; then
  positive VLAN_TAG "$VLAN_TAG"
  (( VLAN_TAG <= 4094 )) || die 'VLAN_TAG must be <=4094.'
fi
[[ $EGRESS =~ ^(restricted|open)$ ]] || die 'EGRESS must be restricted or open.'
valid_extensions "$PITHAGORAS_EXTENSIONS" ||
  die 'PITHAGORAS_EXTENSIONS must be off, a preset (minimal, developer, creative, everything) or a comma list of extension folders.'
[[ $OPENWEBUI =~ ^(true|false)$ ]] || die 'OPENWEBUI must be true or false.'
[[ $mode != integrate || $OPENWEBUI == true ]] || die '--integrate-only needs OPENWEBUI=true.'
valid_port "$PITHAGORAS_API_PORT" && (( PITHAGORAS_API_PORT != PITHAGORAS_PORT )) ||
  die 'PITHAGORAS_API_PORT must be a port from 1 to 65535, other than PITHAGORAS_PORT and 8765.'
[[ $PITHAGORAS_API_PERMISSIONS =~ ^(allow|reject)$ ]] || die 'PITHAGORAS_API_PERMISSIONS must be allow or reject.'
if [[ -n $OPENWEBUI_PORT ]]; then
  positive OPENWEBUI_PORT "$OPENWEBUI_PORT"
  (( OPENWEBUI_PORT <= 65535 )) || die 'OPENWEBUI_PORT must be <=65535.'
fi
[[ -z $TASK_MODEL || $TASK_MODEL =~ ^[A-Za-z0-9][A-Za-z0-9._:/+-]*$ ]] || die 'Invalid TASK_MODEL.'
[[ $TASK_MODEL != pithagoras && $TASK_MODEL != pithagoras/* && $TASK_MODEL != pithagoras:* ]] ||
  die 'TASK_MODEL must be a router model, not the Pithagoras agent.'
if [[ $mode != integrate ]]; then
  [[ -z $PITHAGORAS_ACCESS_CIDR ]] || valid_cidr "$PITHAGORAS_ACCESS_CIDR" || die 'PITHAGORAS_ACCESS_CIDR must be an IPv4 CIDR.'
  [[ -z $PITHAGORAS_ACCESS_CIDR ]] || PITHAGORAS_ACCESS_CIDR=$(cidr_network "$PITHAGORAS_ACCESS_CIDR")
  if [[ -z $PITHAGORAS_ACCESS_CIDR ]] && (( ! dry_run )); then
    die 'Set PITHAGORAS_ACCESS_CIDR (the range admitted to the web UI).'
  fi
fi
if [[ -n $ROUTER_URL ]]; then
  [[ $ROUTER_URL =~ ^https?://[A-Za-z0-9][A-Za-z0-9._-]*:[0-9]{1,5}/?$ ]] ||
    die 'ROUTER_URL must be an HTTP(S) host and port, such as http://router-address:8000 (no /v1).'
  ROUTER_URL=${ROUTER_URL%/}
fi
valid_model "$PITHAGORAS_MODEL" || die 'Invalid PITHAGORAS_MODEL.'
[[ $PITHAGORAS_SUBAGENT_MODEL =~ ^[A-Za-z0-9][A-Za-z0-9._:/+-]*$ ]] || die 'Invalid PITHAGORAS_SUBAGENT_MODEL.'
valid_context "$PITHAGORAS_CONTEXT_LENGTH" ||
  die 'PITHAGORAS_CONTEXT_LENGTH must be auto or at least 32768 (Pithagoras needs room for its prompt, tools and history).'
valid_tokens "$PITHAGORAS_MAX_TOKENS" ||
  die 'PITHAGORAS_MAX_TOKENS must be at least 256 and at most half of PITHAGORAS_CONTEXT_LENGTH (of 32768 with auto).'
valid_version "$PITHAGORAS_VERSION" || die 'PITHAGORAS_VERSION must be latest or an exact Pithagoras release such as 0.3.0.'
if [[ $mode == create ]]; then
  [[ $TEMPLATE =~ ^[A-Za-z0-9][A-Za-z0-9._-]*:vztmpl/debian-(12|13)-[A-Za-z0-9._-]+_amd64\.tar\.(zst|xz|gz)$ ]] ||
    die 'TEMPLATE must be a downloaded Debian 12/13 amd64 LXC template.'
  [[ $STORAGE =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die 'Invalid STORAGE.'
  valid_cidr "$IP_CIDR" || die 'IP_CIDR must be a static IPv4/CIDR address.'
  ipv4 "$GATEWAY" || die 'GATEWAY must be IPv4.'
fi
valid_honcho_url "${HONCHO_URL:-}" || die 'HONCHO_URL must be the Honcho API as http(s)://host:port.'
[[ -z ${HONCHO_CT_ID:-} || $HONCHO_CT_ID =~ ^[1-9][0-9]{2,8}$ ]] || die 'HONCHO_CT_ID must be a CT ID.'
[[ -z ${HONCHO_API_KEY_FILE:-} || -s ${HONCHO_API_KEY_FILE:-} ]] || die "HONCHO_API_KEY_FILE is empty or missing: ${HONCHO_API_KEY_FILE:-}"

source_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# Open WebUI is checked with the Open Terminal target's probe (same router);
# the dispatcher is the Hermes target's, run with this target's files.
verify_webui=$source_dir/../open-terminal/verify-webui.py
direct_dispatch=$source_dir/../hermes/direct-dispatch.py
for file in "$source_dir/../pve-firewall-swap.pl" "$source_dir/install-target.sh" "$source_dir/pithagoras.service" \
            "$source_dir/pithagoras-direct.service" "$direct_dispatch" "$source_dir/pithagoras-api.service" \
            "$source_dir/openai-proxy.py" "$source_dir/integrate-webui.py" "$verify_webui"; do
  [[ -r $file ]] || die "Deployment file is missing: $file"
done
# A given OPEN_TERMINAL_URL is checked now; unset, a reconfigure takes the
# recorded one below.
ot_valid_url "${OPEN_TERMINAL_URL:-}" || die 'OPEN_TERMINAL_URL must be the terminal gateway as http://IPv4:port.'
[[ -z ${OPEN_TERMINAL_CT_ID:-} || $OPEN_TERMINAL_CT_ID =~ ^[1-9][0-9]{2,8}$ ]] || die 'OPEN_TERMINAL_CT_ID must be a CT ID.'
[[ -z ${OPEN_TERMINAL_KEY_FILE:-} || -s ${OPEN_TERMINAL_KEY_FILE:-} ]] || die "OPEN_TERMINAL_KEY_FILE is empty or missing: ${OPEN_TERMINAL_KEY_FILE:-}"
deploy=/root/pithagoras-deploy

ssh_opts=(-p "$ROUTER_SSH_PORT" -o ConnectTimeout=15 -o ServerAliveInterval=15
  -o ControlMaster=auto -o "ControlPath=$stage/ssh-%C" -o ControlPersist=yes)
ssh_dest="${ROUTER_SSH_USER}@${ROUTER_SSH_HOST:-}"

# router_exec ARG...: run a command on the router (no dry-run handling).
router_exec() {
  if [[ $router_kind == ct ]]; then
    pct exec "$ROUTER_CT_ID" -- "$@"
  else
    ssh "${ssh_opts[@]}" "$ssh_dest" "$(remote_command "$@")"
  fi
}
# router_run ARG...: the same, but printed and skipped in a dry run.
router_run() {
  if [[ $router_kind == ct ]]; then
    run pct exec "$ROUTER_CT_ID" -- "$@"
  else
    printf '+ ssh %s@%s -- %s\n' "$ROUTER_SSH_USER" "$ROUTER_SSH_HOST" "$(remote_command "$@")"
    if (( ! dry_run )); then router_exec "$@"; fi
  fi
}
# router_push SRC DEST: copy a local file to the router, mode 0600.
router_push() {
  if [[ $router_kind == ct ]]; then
    run pct push "$ROUTER_CT_ID" "$1" "$2" --perms 0600
  else
    printf '+ ssh %s@%s -- write %s (0600) < %s\n' "$ROUTER_SSH_USER" "$ROUTER_SSH_HOST" "$2" "$1"
    if (( ! dry_run )); then
      ssh "${ssh_opts[@]}" "$ssh_dest" "umask 077 && cat > $(remote_command "$2")" < "$1"
    fi
  fi
}

setup_started=true

# --- the router: reachable, its key, its address and port ----------------------------
# The router's Kindi read budget; a dry run shows where it comes from.
kindi_timeout='<router.ini kindi_read_timeout_seconds>'
if (( ! dry_run )); then
  # id, not $EUID, so the tests can run the whole flow without root.
  [[ $(id -u) == 0 ]] || die 'Run as root on the Proxmox host.'
  for command_name in pveversion pct pvesh pvesm curl python3 perl; do
    command -v "$command_name" >/dev/null || die "Missing command: $command_name"
  done
  [[ -d $PVE_ETC/nodes ]] || die 'Proxmox cluster filesystem is unavailable.'
  if [[ $router_kind == ct ]]; then
    pct status "$ROUTER_CT_ID" 2>/dev/null | grep -q 'status: running' ||
      die "Router CT ${ROUTER_CT_ID} is not a running CT that this node can reach (over SSH when it is on another node: tools/setup-cluster-ssh.sh). For a router outside the cluster, set ROUTER to its IP address or hostname."
  else
    command -v ssh >/dev/null || die 'Missing command: ssh'
    note "Connecting to ${router_label} over SSH..."
    router_exec true || die "Cannot log in to ${router_label} on port ${ROUTER_SSH_PORT}."
  fi
  router_exec test -f /app/router/router.py ||
    die "No open-smart-router at /app/router on ${router_label}."
  kindi_timeout=$(router_exec python3 -c 'import configparser, math, sys; c=configparser.ConfigParser(); c.read(sys.argv[1]); print(math.ceil(max(c.getfloat("http", "read_timeout_seconds", fallback=300), c.getfloat("http", "kindi_read_timeout_seconds", fallback=3600))))' /app/router/router.ini) ||
    die "Cannot read the router timeout on ${router_label}."
  kindi_timeout=${kindi_timeout//[$'\r\n ']/}
  [[ $kindi_timeout =~ ^[1-9][0-9]{0,5}$ ]] || die "Invalid router Kindi timeout: $kindi_timeout"
  # Straight into a 0600 file: the key never passes through argv or a variable.
  router_exec awk -F= '$1=="ROUTER_API_KEY" {sub(/^[^=]*=/,""); print; exit}' /app/router/secrets.env \
    > "$stage/router-api-key" 2>/dev/null || : > "$stage/router-api-key"
  router_exec awk -F= '$1 ~ /^(LMSTUDIO_API_TOKEN|STRATA_API_KEY|BASALT_API_KEY|MAYA_API_KEY|XOLOTL_API_KEY|AVALON_API_KEY|KINDI_API_KEY|COLIBRI_API_KEY|POLYSTRATA_API_KEY|MAGNITUDE_API_KEY|TRASHCANAI_API_KEY)$/ {print}' /app/router/secrets.env \
    > "$stage/backend-keys" 2>/dev/null || : > "$stage/backend-keys"
  if [[ -s $stage/router-api-key ]]; then
    note "Read ROUTER_API_KEY from ${router_label}."
  else
    note "Warning: ${router_label} has no ROUTER_API_KEY (authentication is off). Pithagoras will use a placeholder key."
  fi
  router_port=$(router_exec sh -c "sed -n 's/^ROUTER_PORT=//p' /app/router/.env 2>/dev/null | head -n1" || true)
  router_port=${router_port//[$'\r\n ']/}
  router_port=${router_port:-8000}
  positive ROUTER_PORT "$router_port"
  if [[ $OPENWEBUI == true ]]; then
    router_exec systemctl is-active --quiet open-webui.service ||
      die "Open WebUI (open-webui.service) is not active on ${router_label}. Set OPENWEBUI=false for a Pithagoras without Open WebUI."
    router_exec sh -c 'command -v python3 >/dev/null' || die "python3 is missing on ${router_label}."
    if [[ -z $OPENWEBUI_PORT ]]; then
      OPENWEBUI_PORT=$(router_exec sh -c "sed -n 's/^PORT=//p' /app/openwebui/.env 2>/dev/null | head -n1" || true)
      OPENWEBUI_PORT=${OPENWEBUI_PORT//[$'\r\n ']/}
      OPENWEBUI_PORT=${OPENWEBUI_PORT:-8080}
      positive OPENWEBUI_PORT "$OPENWEBUI_PORT"
    fi
  fi
else
  router_port=8000
  OPENWEBUI_PORT=${OPENWEBUI_PORT:-8080}
  printf '+ read ROUTER_API_KEY from /app/router/secrets.env on %s into a 0600 file\n' "$router_label"
  printf '+ read model-server keys from /app/router/secrets.env on %s into a 0600 file\n' "$router_label"
fi

# --- the Pithagoras CT's address, and the router's address as seen from it --------
if [[ $mode == create ]]; then
  PITHAGORAS_IP=${IP_CIDR%%/*}
  if (( ! dry_run )); then
    pvesh get /cluster/nextid --vmid "$CT_ID" >/dev/null 2>&1 || die "CT ID $CT_ID is already used. To change an existing Pithagoras CT, use --reconfigure."
    [[ -d $SYS_NET_DIR/$BRIDGE ]] || die "Bridge does not exist: $BRIDGE"
    [[ -r $(pvesm path "$TEMPLATE") ]] || die "Template is unreadable: $TEMPLATE"
    pvesm status --content rootdir | awk -v s="$STORAGE" '$1==s && $3=="active" {found=1} END {exit !found}' ||
      die 'STORAGE is inactive or does not support rootdir.'
    [[ ! -e $firewall_file ]] || die "Refusing to replace existing firewall file: $firewall_file"
  fi
elif (( dry_run )); then
  PITHAGORAS_IP='<pithagoras-eth0-ip>'
else
  pct status "$CT_ID" 2>/dev/null | grep -q 'status: running' || die "Pithagoras CT $CT_ID is not running, or its node does not answer."
  if pct exec "$CT_ID" -- test -f /etc/pithagoras-target/settings; then
    :
  elif [[ $mode == reconfigure && -f $firewall_file ]] && pve_ct_described "$CT_ID" "$PITHAGORAS_CT_DESCRIPTION"; then
    note "CT $CT_ID has no completed Pithagoras settings; resuming its partial installation."
  else
    die "CT $CT_ID has no completed Pithagoras installation. A partial install can be resumed only when this target's CT description and firewall file remain."
  fi
  if [[ $mode == integrate ]]; then
    [[ $(recorded_or PITHAGORAS_API false) == true ]] ||
      die "CT $CT_ID has Pithagoras's chat endpoint off; use --reconfigure (with OPENWEBUI=true) to turn it on."
  fi
  PITHAGORAS_IP=$(pct exec "$CT_ID" -- sh -c "ip -4 -o addr show dev eth0 | awk 'NR==1 {split(\$4,a,\"/\"); print a[1]}'")
  ipv4 "$PITHAGORAS_IP" || die "Cannot detect CT $CT_ID's IPv4 on eth0."
  # Unset, HONCHO_URL keeps the Honcho memory recorded by the last run, so a
  # plain --reconfigure keeps its firewall rule; HONCHO_URL= turns it off.
  # The recorded URL also names the Honcho to revoke this CT's key on when
  # Honcho is turned off or moved.
  honcho_prev_url=$(recorded_or HONCHO_URL '')
  [[ -n ${HONCHO_URL+set} ]] || HONCHO_URL=$honcho_prev_url
  if [[ -n $honcho_prev_url && ${HONCHO_URL%/} == "$honcho_prev_url" ]]; then
    note "Keeping Honcho memory at $honcho_prev_url (set HONCHO_URL= to turn it off)."
  fi
  # The same for Open Terminal; the recorded URL also names the terminal to
  # disconnect from when it is turned off or moved.
  ot_prev_url=$(recorded_or OPEN_TERMINAL_URL '')
  [[ -n ${OPEN_TERMINAL_URL+set} ]] || OPEN_TERMINAL_URL=$ot_prev_url
  if [[ -n $ot_prev_url && ${OPEN_TERMINAL_URL%/} == "$ot_prev_url" ]]; then
    note "Keeping the Open Terminal workspace at $ot_prev_url (set OPEN_TERMINAL_URL= to disconnect)."
  fi
fi
HONCHO_URL=${HONCHO_URL:-}
HONCHO_URL=${HONCHO_URL%/}
valid_honcho_url "$HONCHO_URL" || die "The recorded HONCHO_URL is invalid: $HONCHO_URL"
OPEN_TERMINAL_URL=${OPEN_TERMINAL_URL:-}
OPEN_TERMINAL_URL=${OPEN_TERMINAL_URL%/}
ot_valid_url "$OPEN_TERMINAL_URL" || die "The recorded OPEN_TERMINAL_URL is invalid: $OPEN_TERMINAL_URL"
ot_prev_url=${ot_prev_url:-}
honcho_prev_url=${honcho_prev_url:-}
if [[ -n $HONCHO_URL && -z ${HONCHO_CT_ID:-} && -z ${HONCHO_API_KEY_FILE:-} ]]; then
  # This CT's gateway key comes from the Honcho CT at that address, when it is in the cluster.
  HONCHO_CT_ID=$(pve_ct_with_ip "$(hc_url_ip "$HONCHO_URL")")
fi
HONCHO_CT_ID=${HONCHO_CT_ID:-}
if [[ -n $OPEN_TERMINAL_URL && -z ${OPEN_TERMINAL_CT_ID:-} && -z ${OPEN_TERMINAL_KEY_FILE:-} ]]; then
  # The key is issued by the terminal CT at that address, when it is in the cluster.
  OPEN_TERMINAL_CT_ID=$(pve_ct_with_ip "$(ot_url_ip "$OPEN_TERMINAL_URL")")
fi
OPEN_TERMINAL_CT_ID=${OPEN_TERMINAL_CT_ID:-}
# webui_admin_token: check Open WebUI on the router and take the admin key
# into a 0600 file in the stage (never argv), before anything is created.
webui_admin_token() {
  local admin_token webui_version
  [[ $OPENWEBUI == true ]] && (( ! dry_run )) || return 0
  note "Verifying Open WebUI on ${router_label} (localhost:${OPENWEBUI_PORT})..."
  webui_version=$(router_exec python3 -c "$(cat "$verify_webui")" "$OPENWEBUI_PORT") ||
    die "No healthy Open WebUI responded on ${router_label} port ${OPENWEBUI_PORT}; nothing was changed."
  note "Verified Open WebUI ${webui_version} on ${router_label}."
  admin_token=$saved_admin_token
  if [[ -z $admin_token ]]; then
    [[ -t 0 ]] || die 'Set OPENWEBUI_ADMIN_TOKEN to an Open WebUI admin API key for unattended use (or OPENWEBUI=false).'
    printf '\n== Open WebUI ==\n' >&2
    read -r -s -p '  Open WebUI admin API key (not shown): ' admin_token
    printf '\n' >&2
  fi
  [[ -n $admin_token ]] || die 'An Open WebUI admin API key is required.'
  printf '%s\n' "$admin_token" > "$stage/admin-token"
}
# register_webui: add (or update) the chat endpoint as an OpenAI connection in
# Open WebUI on the router, with the bearer key the CT made. The key and the
# admin token go to the router as 0600 files in a private directory.
register_webui() {
  local made
  [[ $OPENWEBUI == true ]] || return 0
  run pct pull "$CT_ID" /etc/pithagoras-target/api-key "$stage/pithagoras-api-key"
  if (( dry_run )); then
    router_stage='<router-stage>'
    router_run mktemp -d /root/pithagoras-integration.XXXXXX
  else
    # Validated before it is recorded: cleanup removes router_stage recursively.
    made=$(router_exec mktemp -d /root/pithagoras-integration.XXXXXX)
    made=${made//[$'\r\n']/}
    [[ $made =~ ^/root/pithagoras-integration\.[A-Za-z0-9]{6}$ ]] ||
      die "Unexpected router staging path: $made (not removed; check ${router_label} by hand)"
    router_stage=$made
  fi
  router_push "$stage/pithagoras-api-key" "$router_stage/pithagoras-api-key"
  router_push "$stage/admin-token" "$router_stage/admin-token"
  router_push "$source_dir/integrate-webui.py" "$router_stage/integrate-webui.py"
  router_run python3 "$router_stage/integrate-webui.py" \
    --webui-url "http://127.0.0.1:${OPENWEBUI_PORT}" \
    --endpoint-url "http://${PITHAGORAS_IP}:${PITHAGORAS_API_PORT}/v1" \
    --model-name pithagoras --task-model "$TASK_MODEL" \
    --admin-token-file "$router_stage/admin-token" --endpoint-key-file "$router_stage/pithagoras-api-key"
  if (( dry_run )); then router_stage=''; fi
}
webui_notes() {
  [[ $OPENWEBUI == true ]] || return 0
  printf 'Open WebUI: choose "pithagoras" in the model list. Check its visibility under Admin Settings > Models before sharing it:\n'
  printf 'whoever can chat with it runs tools as the pithagoras account in CT %s (guard questions: %s) and shares its workspace and memory.\n' \
    "$CT_ID" "$PITHAGORAS_API_PERMISSIONS"
}

# --integrate-only: register the chat endpoint the CT already runs, and stop.
if [[ $mode == integrate ]]; then
  if (( ! dry_run )); then
    PITHAGORAS_API_PORT=$(recorded_or PITHAGORAS_API_PORT "$PITHAGORAS_API_PORT")
    valid_port "$PITHAGORAS_API_PORT" || die "CT $CT_ID records an invalid PITHAGORAS_API_PORT: $PITHAGORAS_API_PORT"
  fi
  pve_summary 'Pithagoras: register in Open WebUI'
  pve_row 'Router' "$router_label (Open WebUI on port $OPENWEBUI_PORT)"
  pve_row 'Pithagoras CT' "$CT_ID, chat endpoint http://$PITHAGORAS_IP:$PITHAGORAS_API_PORT/v1"
  pve_confirm "Register Pithagoras CT $CT_ID in Open WebUI?"
  webui_admin_token
  register_webui
  webui_notes
  exit 0
fi

if [[ -z $ROUTER_IP ]]; then
  if (( dry_run )); then
    ROUTER_IP='<router-source-ip>'
  else
    ROUTER_IP=$(router_exec ip -4 route get "$PITHAGORAS_IP" | route_src)
    ipv4 "$ROUTER_IP" || die "Cannot tell which address ${router_label} uses to reach ${PITHAGORAS_IP}; set ROUTER_IP."
  fi
fi
ROUTER_URL=${ROUTER_URL:-http://$ROUTER_IP:$router_port}
router_host=$(url_host "$ROUTER_URL")
router_dest=$router_host
if ! ipv4 "$router_dest"; then
  if (( dry_run )); then
    router_dest="<$router_host>"
  else
    router_dest=$(getent ahostsv4 "$router_host" | awk 'NR==1 {print $1}')
    ipv4 "$router_dest" || die "Cannot resolve $router_host to IPv4 for the firewall; use an IPv4 ROUTER_URL or EGRESS=open."
  fi
fi

# The router's API must answer with this key before a CT is made for it.
if (( dry_run )); then
  printf '+ verify %s/v1/models answers with the router key\n' "$ROUTER_URL"
  printf '+ discover model servers from %s/routing/inventory for direct targets and firewall rules\n' "$ROUTER_URL"
else
  : > "$stage/router-auth"
  if [[ -s $stage/router-api-key ]]; then
    printf 'Authorization: Bearer %s\n' "$(tr -d '\r\n' < "$stage/router-api-key")" > "$stage/router-auth"
  fi
  status=$(curl --silent --max-time 10 -o /dev/null -w '%{http_code}' -H "@$stage/router-auth" "$ROUTER_URL/v1/models" || true)
  case $status in
    200) ;;
    401|403) die "The router at $ROUTER_URL rejected the key from ${router_label}'s secrets.env (HTTP $status)." ;;
    *) die "The router at $ROUTER_URL did not answer /v1/models from this host (HTTP ${status:-none}). Check ROUTER_URL and the router CT's firewall (API_ALLOW_CIDR must include $PITHAGORAS_IP)." ;;
  esac
fi

model_rules=()
model_endpoints=()
model_egress=$EGRESS
if [[ $mode == reconfigure && -f $firewall_file ]]; then
  if grep -Eq '^policy_out:[[:space:]]*DROP[[:space:]]*$' "$firewall_file"; then model_egress=restricted; else model_egress=open; fi
fi
# The registered model servers: Pithagoras's direct targets, and with restricted
# egress the firewall's model endpoints.
: > "$stage/targets"
if (( ! dry_run )); then
  status=$(curl --silent --show-error --max-time 15 -o "$stage/inventory" -w '%{http_code}' \
    -H "@$stage/router-auth" "$ROUTER_URL/routing/inventory" || true)
  [[ $status == 200 ]] || die "Could not read router model inventory (HTTP ${status:-none})."
  inventory_targets "$stage/inventory" > "$stage/targets" || die 'Could not parse router model inventory.'
fi
if [[ $model_egress == restricted ]]; then
  if (( ! dry_run )); then
    endpoints=$(inventory_endpoints "$stage/inventory") || die 'Could not parse router model inventory.'
    mapfile -t model_endpoints <<< "$endpoints"
  else
    model_endpoints=('<inventory-model-server> <port>')
  fi
  # An existing CT resolves model server host names now; a new one once it runs.
  if [[ $mode == create ]]; then model_rules_for ips; else model_rules_for all; fi
fi
# Honcho and the Open Terminal gateway, owned like the model rules (replaced
# on reconfigure).
add_service_rules() {
  [[ $model_egress == restricted ]] || return 0
  if [[ -n $HONCHO_URL ]]; then
    [[ -n $(hc_url_ip "$HONCHO_URL") ]] || die 'HONCHO_URL must use an IPv4 address and port for restricted egress.'
    # Honcho's MCP server, which install-target.sh derives from the API's address.
    model_rules+=("OUT ACCEPT -dest $(hc_url_ip "$HONCHO_URL")/32 -p tcp -dport 3000 -log nolog # ${FW_TAG}-model")
  fi
  if [[ -n $OPEN_TERMINAL_URL ]]; then
    model_rules+=("OUT ACCEPT -dest $(ot_url_ip "$OPEN_TERMINAL_URL")/32 -p tcp -dport $(ot_url_port "$OPEN_TERMINAL_URL") -log nolog # ${FW_TAG}-model")
  fi
}
add_service_rules

api_rule_port=''
[[ $OPENWEBUI != true ]] || api_rule_port=$PITHAGORAS_API_PORT
fw_router_port=$(url_port "$ROUTER_URL")

pve_summary "Pithagoras: $mode"
pve_row 'Router' "$router_label, $ROUTER_URL"
if [[ $mode == create ]]; then
  pve_row 'Pithagoras CT' "$CT_ID ($CT_HOSTNAME), $CORES cores, ${MEMORY_MB} MiB, ${ROOTFS_GB} GiB on $STORAGE"
  pve_row 'Template' "$TEMPLATE"
  pve_row 'Network' "$IP_CIDR via $GATEWAY on $BRIDGE${VLAN_TAG:+ (VLAN $VLAN_TAG)}"
else
  pve_row 'Pithagoras CT' "$CT_ID at $PITHAGORAS_IP"
fi
pve_row 'Model' "$PITHAGORAS_MODEL (context $PITHAGORAS_CONTEXT_LENGTH, replies up to $PITHAGORAS_MAX_TOKENS tokens)"
pve_row 'Sub-tasks' "$PITHAGORAS_SUBAGENT_MODEL"
pve_row 'Pithagoras release' "$PITHAGORAS_VERSION"
pve_row 'Web UI' "port $PITHAGORAS_PORT, allowed from ${PITHAGORAS_ACCESS_CIDR:-<firewall range>}"
pve_row 'Open WebUI' "$( [[ $OPENWEBUI == true ]] && printf 'offered as pithagoras (chat endpoint port %s, from %s; guard questions: %s)' "$PITHAGORAS_API_PORT" "$ROUTER_IP" "$PITHAGORAS_API_PERMISSIONS" || printf 'not offered')"
pve_row 'Egress' "$model_egress"
pve_row 'Honcho memory' "${HONCHO_URL:-off}"
pve_row 'Open Terminal' "${OPEN_TERMINAL_URL:-off}"
pve_row 'RAG' "$(rag_label "$mode")"
pve_row 'Memora' "$(memora_label "$mode")"
pve_row 'Mem0' "$(mem0_label "$mode")"
pve_row 'Agentic Memora' "$(agentic_memora_label "$mode")"
if [[ -n ${MQTT_CT_ID:-} ]]; then pve_row 'hcom' "through MQTT broker CT $MQTT_CT_ID"
elif [[ $hcom_recorded == true ]]; then pve_row 'hcom' 'kept as it is'
else pve_row 'hcom' off; fi
if (( ${#auto_found[@]} )); then
  pve_row 'Found by their tags' "$(printf '%s ' "${auto_found[@]%%=*}")"
  printf '  To leave one out, stop here and rerun with its setting as none: %s\n' "$(printf '%s=none ' "${auto_found[@]#*=}")" >&2
fi
case $mode in
  create) pve_confirm "Create Pithagoras CT $CT_ID?" ;;
  *) pve_confirm "Reconfigure Pithagoras CT $CT_ID?" ;;
esac
webui_admin_token

# --- the Pithagoras CT ---------------------------------------------------------------
if [[ $mode == create ]]; then
  net="name=eth0,bridge=$BRIDGE,ip=$IP_CIDR,gw=$GATEWAY,firewall=1"
  [[ -z $VLAN_TAG ]] || net+=",tag=$VLAN_TAG"
  create=(pct create "$CT_ID" "$TEMPLATE" --hostname "$CT_HOSTNAME" --ostype debian
    --unprivileged 1 --features nesting=1 --cores "$CORES" --memory "$MEMORY_MB" --swap "$SWAP_MB"
    --rootfs "$STORAGE:$ROOTFS_GB" --net0 "$net" --onboot "$ONBOOT" --tags 'ai;ai-tools;osr-target;pithagoras'
    --description "$PITHAGORAS_CT_DESCRIPTION")
  [[ -z $NAMESERVER ]] || create+=(--nameserver "$NAMESERVER")
  # Keep the mapped rootfs traversable while Proxmox extracts the template.
  (umask 022; run "${create[@]}")

  firewall=$(firewall_config "$EGRESS" "$PITHAGORAS_ACCESS_CIDR" "$router_dest" "$fw_router_port" "$PITHAGORAS_PORT" "$ROUTER_IP" "$api_rule_port")
  if (( dry_run )); then
    printf '+ write %s:\n%s\n' "$firewall_file" "$firewall"
  else
    printf '%s\n' "$firewall" > "$firewall_file"
  fi
  run pct start "$CT_ID"
  if (( ! dry_run )); then
    ready=0
    for (( attempt=0; attempt<60; attempt++ )); do
      if pct exec "$CT_ID" -- sh -c 'test -d /run/systemd/system && ip route show default | grep -q . && getent hosts deb.debian.org >/dev/null && getent hosts registry.npmjs.org >/dev/null && getent hosts github.com >/dev/null' 2>/dev/null; then
        ready=1; break
      fi
      sleep 3
    done
    (( ready )) || die "CT $CT_ID has no systemd, default route or DNS after 180 seconds; check GATEWAY, NAMESERVER and the bridge."
  else
    printf '+ wait for systemd, a default route and DNS in CT %s\n' "$CT_ID"
  fi
  # Model servers given by host name: admitted now that the CT can resolve them.
  if (( ${#model_endpoints[@]} )); then
    if (( dry_run )); then
      printf '+ resolve model server host names inside CT %s and admit their addresses in %s\n' "$CT_ID" "$firewall_file"
    else
      model_rules_for all
      add_service_rules
      fw_seen=$(fw_snapshot "$firewall_file")
      fw_replace "$firewall_file" "$fw_seen" "$(firewall_config "$EGRESS" "$PITHAGORAS_ACCESS_CIDR" "$router_dest" "$fw_router_port" "$PITHAGORAS_PORT" "$ROUTER_IP" "$api_rule_port")" ||
        die "Could not update $firewall_file (it changed meanwhile, or the write failed). CT $CT_ID is kept: fix the file, then rerun --reconfigure."
    fi
  fi
fi
# A reconfigured CT made by hand or by an older version gets the tags
# tools/upgrade-all.sh finds it by.
if [[ $mode == reconfigure ]]; then pve_ensure_tags "$CT_ID" ai ai-tools osr-target pithagoras; fi

# --reconfigure: the CT's owned firewall rules follow the new settings (router
# address, port, web UI). Before anything in the CT changes, the file must be
# readable as ours, and the new rules are added next to the old ones: the guest
# installer reaches the router through them, and a failed run leaves the CT
# reachable as before. After the guest step, only the new rules stay.
if [[ $mode == reconfigure ]]; then
  if (( dry_run )); then
    printf '+ check the Pithagoras rules in %s, and admit the new router address and port next to the old ones\n' "$firewall_file"
  elif [[ -e $firewall_file ]]; then
    fw_seen=$(fw_snapshot "$firewall_file")
    fw_new=$(pithagoras_fw_update "$fw_seen" keep "$PITHAGORAS_ACCESS_CIDR" "$PITHAGORAS_PORT" "$router_dest" "$fw_router_port" "$ROUTER_IP" "$api_rule_port") ||
      die "Nothing was changed. Fix $firewall_file (or move it aside), then rerun --reconfigure."
    fw_replace "$firewall_file" "$fw_seen" "$fw_new" ||
      die "Nothing was changed: $firewall_file changed while it was read, or could not be written. Rerun --reconfigure."
  else
    note "Warning: $firewall_file does not exist, so CT $CT_ID's traffic is not filtered by Proxmox. Leaving it that way; a new Pithagoras CT gets one."
  fi
fi

guest_env=("ROUTER_URL=$ROUTER_URL" "PITHAGORAS_MODEL=$PITHAGORAS_MODEL"
  "PITHAGORAS_SUBAGENT_MODEL=$PITHAGORAS_SUBAGENT_MODEL" "PITHAGORAS_CONTEXT_LENGTH=$PITHAGORAS_CONTEXT_LENGTH" "PITHAGORAS_MAX_TOKENS=$PITHAGORAS_MAX_TOKENS"
  "PITHAGORAS_VERSION=$PITHAGORAS_VERSION" "PITHAGORAS_PORT=$PITHAGORAS_PORT"
  "PITHAGORAS_EXTENSIONS=$PITHAGORAS_EXTENSIONS"
  "PITHAGORAS_API=$OPENWEBUI" "PITHAGORAS_API_PORT=$PITHAGORAS_API_PORT" "PITHAGORAS_API_PERMISSIONS=$PITHAGORAS_API_PERMISSIONS")
# Empty turns off a Honcho memory set up earlier.
guest_env+=("HONCHO_URL=$HONCHO_URL")
# Empty disconnects an Open Terminal workspace set up earlier.
guest_env+=("OPEN_TERMINAL_URL=$OPEN_TERMINAL_URL")
guest_env+=("KINDI_READ_TIMEOUT_SECONDS=$kindi_timeout")
run pct exec "$CT_ID" -- install -d -m 0700 "$deploy"
run pct push "$CT_ID" "$source_dir/install-target.sh" "$deploy/install-target.sh" --perms 0755
run pct push "$CT_ID" "$source_dir/pithagoras.service" "$deploy/pithagoras.service" --perms 0644
run pct push "$CT_ID" "$source_dir/pithagoras-direct.service" "$deploy/pithagoras-direct.service" --perms 0644
run pct push "$CT_ID" "$direct_dispatch" "$deploy/direct-dispatch.py" --perms 0644
run pct push "$CT_ID" "$source_dir/pithagoras-api.service" "$deploy/pithagoras-api.service" --perms 0644
run pct push "$CT_ID" "$source_dir/openai-proxy.py" "$deploy/openai-proxy.py" --perms 0644
run pct push "$CT_ID" "$stage/backend-keys" "$deploy/backend-keys" --perms 0600
run pct push "$CT_ID" "$stage/targets" "$deploy/targets" --perms 0644
if (( dry_run )) || [[ -s $stage/router-api-key ]]; then
  run pct push "$CT_ID" "$stage/router-api-key" "$deploy/router-api-key" --perms 0600
fi
firewall_opened=false
if [[ -n $HONCHO_URL ]]; then
  honcho_key_push=true
  if [[ -n $HONCHO_CT_ID ]]; then
    if (( dry_run )); then
      printf '+ admit %s to ports 8000 and 3000 in Honcho CT %s'\''s firewall\n' "$PITHAGORAS_IP" "$HONCHO_CT_ID"
    else
      opened=$(hc_admission "$HONCHO_CT_ID" "$PITHAGORAS_IP" add) || exit 1
      [[ -z $opened ]] || firewall_opened=true
    fi
    # This CT's own key for the Honcho CT's gateway, pinned to a workspace
    # of this CT's own. A key Honcho still accepts is kept, so a
    # reconfigure does not rotate it.
    honcho_have=''
    (( dry_run )) || honcho_have=$(hc_key_sha256 "$CT_ID" "$deploy/honcho-api-key")
    hc_connect "$HONCHO_CT_ID" "$(hc_client_name pithagoras "$CT_ID")" "$honcho_have" "$stage/honcho-api-key"
    if (( ! dry_run )) && [[ ! -s $stage/honcho-api-key ]]; then honcho_key_push=false; fi
  elif (( ! dry_run )); then
    if [[ -n ${HONCHO_API_KEY_FILE:-} ]]; then
      cp -- "$HONCHO_API_KEY_FILE" "$stage/honcho-api-key"
    elif pct exec "$CT_ID" -- test -s "$deploy/honcho-api-key"; then
      honcho_key_push=false
      note "Using the Honcho key already in CT $CT_ID; set HONCHO_CT_ID to fetch it again."
    else
      die 'Set HONCHO_CT_ID or HONCHO_API_KEY_FILE with HONCHO_URL.'
    fi
    [[ $honcho_key_push == false || -s $stage/honcho-api-key ]] || die 'Honcho API key is empty.'
  fi
  [[ $honcho_key_push == false ]] ||
    run pct push "$CT_ID" "$stage/honcho-api-key" "$deploy/honcho-api-key" --perms 0600
fi
# Open Terminal: this CT's own client key, issued by the terminal CT, which
# also admits this CT in its firewall. A key the terminal still accepts is
# kept, so a reconfigure does not rotate it.
ot_client=$(ot_client_name pithagoras "$CT_ID")
if [[ -n $OPEN_TERMINAL_URL ]]; then
  if [[ -n ${OPEN_TERMINAL_KEY_FILE:-} ]]; then
    run pct push "$CT_ID" "$OPEN_TERMINAL_KEY_FILE" "$deploy/open-terminal-key" --perms 0600
  elif [[ -n $OPEN_TERMINAL_CT_ID ]]; then
    ot_have=''
    if (( ! dry_run )); then
      ot_have=$(pct exec "$CT_ID" -- sh -c "[ -s $deploy/open-terminal-key ] && tr -d '\\r\\n\\t ' < $deploy/open-terminal-key | sha256sum | cut -d' ' -f1" | tr -d '\r' || true)
    fi
    ot_firewall=$PVE_ETC/firewall/${OPEN_TERMINAL_CT_ID}.fw
    ot_firewall_before=$(cat "$ot_firewall" 2>/dev/null || true)
    ot_connect "$OPEN_TERMINAL_CT_ID" "$PITHAGORAS_IP" "$ot_client" "$ot_have" "$stage/open-terminal-key"
    [[ $(cat "$ot_firewall" 2>/dev/null || true) == "$ot_firewall_before" ]] || firewall_opened=true
    if (( ! dry_run )) && [[ -s $stage/open-terminal-key ]]; then
      run pct push "$CT_ID" "$stage/open-terminal-key" "$deploy/open-terminal-key" --perms 0600
    fi
  elif (( ! dry_run )) && pct exec "$CT_ID" -- test -s "$deploy/open-terminal-key"; then
    note "Using the Open Terminal key already in CT $CT_ID; set OPEN_TERMINAL_CT_ID to connect it again."
  else
    die 'Set OPEN_TERMINAL_CT_ID (the terminal CT) or OPEN_TERMINAL_KEY_FILE with OPEN_TERMINAL_URL.'
  fi
fi
if [[ $firewall_opened == true ]]; then
  note "Waiting for Proxmox to apply the new firewall rules."
  sleep 12     # pve-firewall compiles changed rules every 10 seconds
fi
run pct exec "$CT_ID" -- env "${guest_env[@]}" bash "$deploy/install-target.sh"
# The services left out on purpose, so that a later run does not find them again.
if (( ! dry_run )) && [[ $services_off != "$services_off_before" ]]; then
  # shellcheck disable=SC2016  # the guest shell expands it
  pct exec "$CT_ID" -- sh -c 'printf "%s\n" "$1" > /etc/pithagoras-target/services-off' sh "$services_off" ||
    note "Warning: could not record the services left out ($services_off); a later --reconfigure may connect them."
fi

# The guest step succeeded: drop the old rules (a stale router address or port).
if [[ $mode == reconfigure ]]; then
  if (( dry_run )); then
    printf '+ sync Pithagoras rules in %s (router %s, web UI %s, chat endpoint %s)\n' "$firewall_file" "$router_dest" \
      "$PITHAGORAS_PORT" "${api_rule_port:-closed}"
  elif [[ -e $firewall_file ]]; then
    fw_seen=$(fw_snapshot "$firewall_file")
    fw_new=$(pithagoras_fw_update "$fw_seen" replace "$PITHAGORAS_ACCESS_CIDR" "$PITHAGORAS_PORT" "$router_dest" "$fw_router_port" "$ROUTER_IP" "$api_rule_port") ||
      die "Pithagoras is reconfigured, but $firewall_file changed meanwhile and still admits the old router address or port. Fix it, then rerun --reconfigure."
    fw_replace "$firewall_file" "$fw_seen" "$fw_new" ||
      die "Pithagoras is reconfigured, but $firewall_file changed while its old rules were being removed (or could not be written); it still admits the old and new rules. Check it, then rerun --reconfigure."
  fi
fi

# The guest no longer uses the Honcho it was connected to (turned off, or moved
# to another one): revoke its key there. Its memories stay in its workspace.
# (The same Honcho CT at another URL keeps the key it just checked.)
if [[ -n $honcho_prev_url && $honcho_prev_url != "$HONCHO_URL" ]] &&
   [[ -z $HONCHO_URL || $(hc_url_ip "$honcho_prev_url") != "$(hc_url_ip "$HONCHO_URL")" ]]; then
  honcho_prev_ct=$(pve_ct_with_ip "$(hc_url_ip "$honcho_prev_url")")
  if [[ -n $honcho_prev_ct ]]; then
    hc_disconnect "$honcho_prev_ct" "$(hc_client_name pithagoras "$CT_ID")"
    (hc_admission "$honcho_prev_ct" "$PITHAGORAS_IP" remove >/dev/null) ||
      note "Warning: Honcho CT $honcho_prev_ct's firewall still admits $PITHAGORAS_IP."
  else
    note "Revoke client $(hc_client_name pithagoras "$CT_ID") on the Honcho at $honcho_prev_url by hand (honcho-clients revoke)."
  fi
fi

# The guest no longer uses the terminal it was connected to (turned off, or
# moved to another one): revoke its key and firewall rule there.
if [[ -n $ot_prev_url && $ot_prev_url != "$OPEN_TERMINAL_URL" ]]; then
  ot_prev_ct=$(pve_ct_with_ip "$(ot_url_ip "$ot_prev_url")")
  if [[ -n $ot_prev_ct ]]; then
    ot_disconnect "$ot_prev_ct" "$ot_client"
  else
    note "Revoke client $ot_client on the Open Terminal at $ot_prev_url by hand (open-terminal-clients revoke)."
  fi
fi

# --- register the chat endpoint with Open WebUI on the router ------------------------
register_webui

# connect_service NAME LABEL COMMAND...: connect a service. One that was only
# found by its tag does not fail the install.
not_connected=()
connect_service() {
  local name=$1 label=$2; shift 2
  if is_auto "$name"; then ( "$@" ) || not_connected+=("$label"); else "$@"; fi
}
# hcom_apply: hcom in this CT, by its own provisioner.
hcom_apply() {
  local -a flags=()
  [[ -n ${MQTT_CT_ID:-} ]] || return 0
  if (( dry_run )); then flags=(--dry-run)
  elif ! mqtt_admits "$PVE_ETC/firewall/${MQTT_CT_ID}.fw" "$PITHAGORAS_IP"; then
    die "MQTT broker CT $MQTT_CT_ID does not admit $PITHAGORAS_IP. Widen MQTT_CLIENT_CIDR (targets/mqtt/provision-lxc.sh --reconfigure), then run: CT_ID=$CT_ID MQTT_CT_ID=$MQTT_CT_ID HCOM_TARGET=pithagoras bash targets/hcom/provision-lxc.sh"
  fi
  env -u MATTERMOST_CT_ID -u HCOM_HERMES_NATIVE "CT_ID=$CT_ID" "MQTT_CT_ID=$MQTT_CT_ID" HCOM_TARGET=pithagoras NONINTERACTIVE=true PVE_INTERACTIVE=false \
    bash "$source_dir/../hcom/provision-lxc.sh" "${flags[@]}" </dev/null ||
    die "Pithagoras is installed, but hcom is not (above). Then run: CT_ID=$CT_ID MQTT_CT_ID=$MQTT_CT_ID HCOM_TARGET=pithagoras bash targets/hcom/provision-lxc.sh"
}
connect_service rag-mcp RAG rag_apply pithagoras "$CT_ID" "$mode"
connect_service memora Memora memora_apply pithagoras "$CT_ID" "$mode"
connect_service mem0 Mem0 mem0_apply pithagoras "$CT_ID" "$mode"
connect_service agentic-memora 'Agentic Memora' agentic_memora_apply pithagoras "$CT_ID" "$mode"
connect_service mqtt hcom hcom_apply
printf 'Pithagoras CT %s discovers via %s and dispatches model osr/%s directly.\n' "$CT_ID" "$ROUTER_URL" "$PITHAGORAS_MODEL"
printf 'Web UI: http://%s:%s/. The password, read on this host with:\n' "$PITHAGORAS_IP" "$PITHAGORAS_PORT"
printf '  pct exec %s -- cat /etc/pithagoras-target/password\n' "$CT_ID"
printf 'Everyone who can sign in runs tools as the pithagoras account in CT %s and shares its projects and memory.\n' "$CT_ID"
webui_notes
if (( ${#not_connected[@]} )); then
  note "Warning: Pithagoras works, but these services were found and could not be connected (reasons above): $(printf '%s, ' "${not_connected[@]}" | sed 's/, $//')."
fi
