#!/usr/bin/env bash
# Run on a Proxmox node: make the router wait long enough for a TrashCanAI CT.
set -Eeuo pipefail

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
usage() {
    cat <<'USAGE'
Usage: bash targets/trashcanai/set-router-timeout.sh [--dry-run]

Measures how fast each preset of the TrashCanAI CT reads a prompt, works out how
long a prompt that fills its context takes (with a margin), and raises the
router's read_timeout_seconds (router.ini) to that. It is never lowered. The
router restarts when the value changes, which cuts off running requests.

provision-lxc.sh runs this for a new CT. Run it again after changing
TRASHCANAI_CONTEXT or TRASHCANAI_MODELS. --dry-run measures and changes nothing.

The CTs are found by their tags, on any node of the cluster. CT_ID and
ROUTER_CT_ID name them instead.
USAGE
}
dry_run=false
for arg in "$@"; do
    case $arg in
        --dry-run) dry_run=true ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
done

# shellcheck source=../../tools/cluster-lib.sh
source "$here/../../tools/cluster-lib.sh"
cluster_present || die 'Run this as root on a Proxmox node.'
trap cluster_cleanup EXIT
cluster_env
cluster_find_ct CT_ID trashcanai 'the TrashCanAI target'
cluster_find_ct ROUTER_CT_ID osr-router 'the router'
cluster_ct_ready "$CT_ID"
cluster_ct_ready "$ROUTER_CT_ID"

manager=/usr/local/bin/manage-model-servers
help=$(pct exec "$ROUTER_CT_ID" -- "$manager" --help </dev/null 2>/dev/null) ||
    die "Router CT $ROUTER_CT_ID does not run $manager (is it started?)."
[[ $help == *set-read-timeout* ]] ||
    die "Router CT $ROUTER_CT_ID has an older manage-model-servers. Update it with: bash tools/update-router-services.sh, then run this again."

seconds=$(pct exec "$CT_ID" -- python3 - < "$here/read-timeout.py") ||
    die "Could not measure TrashCanAI CT $CT_ID; the router was not changed."
seconds=${seconds//[$'\r\n ']/}
[[ $seconds =~ ^[1-9][0-9]{0,6}$ ]] || die "Unexpected answer from TrashCanAI CT $CT_ID: $seconds"
# The most the router accepts: a day.
(( seconds <= 86400 )) || seconds=86400
(( seconds >= 30 )) || seconds=30
args=(set-read-timeout "$seconds" --raise-only)
if $dry_run; then args+=(--dry-run); else args+=(--apply); fi
pct exec "$ROUTER_CT_ID" -- "$manager" "${args[@]}" </dev/null
