#!/usr/bin/env bash
# Run on any Proxmox node: switch the Honcho, RAG, Memora, Mem0 and Agentic Memora tools on, in Open WebUI,
# for the router's models that support tool calling (tools/webui-model-tools.py,
# run in the router CT). The Honcho, RAG, Memora, Mem0 and Agentic Memora provisioners do this themselves; run
# it again after adding models. A tool an administrator switched off stays off.
#
#   bash tools/webui-model-tools.sh [--dry-run] [honcho|osr-rag|osr-memora|mem0|agentic-memora ...]
#
# --dry-run asks Open WebUI and the router, and shows what would change.
# ROUTER_CT_ID picks the router CT (default: the one CT tagged osr-router in the
# cluster). The Open WebUI admin API key comes from OPENWEBUI_ADMIN_TOKEN, or is
# asked for on a terminal; it reaches the router CT in a 0600 file that is
# removed afterwards, never on a command line.
set -Eeuo pipefail

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
script=$here/webui-model-tools.py
args=()
for arg in "$@"; do
    case $arg in
        --dry-run|honcho|osr-rag|osr-memora|mem0|agentic-memora) args+=("$arg") ;;
        --help|-h) sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "Unknown option: $arg (see --help)" ;;
    esac
done
[[ -r $script && -r $here/pct-cluster.sh ]] || die "Missing $script or $here/pct-cluster.sh: run this from a full checkout."

# pct for a CT on any node, unless the caller already put the wrapper on PATH.
real=$(command -v pct) || die 'Missing pct: run this as root on a Proxmox node.'
cluster_pct() {
    if grep -q 'pct-cluster' "$real"; then pct "$@"; else OSR_REAL_PCT=$real bash "$here/pct-cluster.sh" "$@"; fi
}

router=${ROUTER_CT_ID:-}
if [[ -z $router ]]; then
    routers=()
    for file in "${PVE_NODES_DIR:-/etc/pve/nodes}"/*/lxc/*.conf; do
        [[ -f $file ]] || continue
        # The first section only: later [snapshot] sections repeat old settings.
        awk '/^\[/ { exit }
             /^tags:/ { sub(/^tags:[[:space:]]*/, ""); if ((";" $0 ";") ~ /[;, ]osr-router[;, ]/) found = 1 }
             END { exit !found }' "$file" || continue
        file=${file##*/}; routers+=("${file%.conf}")
    done
    (( ${#routers[@]} < 2 )) || die "Several CTs are tagged osr-router (${routers[*]}): set ROUTER_CT_ID to one."
    router=${routers[0]:-}
fi
[[ $router =~ ^[1-9][0-9]{2,8}$ ]] || die 'No CT tagged osr-router was found in the cluster: run this as root on a Proxmox node, or set ROUTER_CT_ID.'
[[ $(cluster_pct status "$router" </dev/null 2>/dev/null) == 'status: running' ]] || die "Router CT $router is not running."
token=${OPENWEBUI_ADMIN_TOKEN:-}
unset OPENWEBUI_ADMIN_TOKEN
if [[ -z $token ]]; then
    [[ -t 0 ]] || die 'Set OPENWEBUI_ADMIN_TOKEN to an Open WebUI admin API key for unattended use.'
    read -r -s -p 'Open WebUI admin API key (not shown): ' token; printf '\n' >&2
    [[ -n $token ]] || die 'No admin key given; nothing was changed.'
fi
port=$(cluster_pct exec "$router" -- sed -n 's/^PORT=//p' /app/openwebui/.env </dev/null 2>/dev/null | head -n1 || true)
port=${port//[$'\r\n ']/}
[[ $port =~ ^[0-9]{2,5}$ ]] || port=8080
stage=$(cluster_pct exec "$router" -- mktemp -d /root/webui-model-tools.XXXXXX </dev/null)
stage=${stage//[$'\r\n']/}
[[ $stage =~ ^/root/webui-model-tools\.[A-Za-z0-9]{6}$ ]] || die "Unexpected staging path in CT $router: $stage"
trap 'cluster_pct exec "$router" -- rm -rf -- "$stage" </dev/null >/dev/null 2>&1 || true' EXIT
cluster_pct push "$router" "$script" "$stage/webui-model-tools.py" --perms 0600
# shellcheck disable=SC2016  # the guest shell expands it
printf '%s\n' "$token" | cluster_pct exec "$router" -- sh -c 'umask 077; cat > "$1/admin-token"' sh "$stage"
dry=() names=()
for arg in ${args[@]+"${args[@]}"}; do
    if [[ $arg == --dry-run ]]; then dry=(--dry-run); else names+=("$arg"); fi
done
cluster_pct exec "$router" -- python3 "$stage/webui-model-tools.py" ${dry[@]+"${dry[@]}"} "http://127.0.0.1:$port" \
    "$stage/admin-token" ${names[@]+"${names[@]}"} </dev/null
