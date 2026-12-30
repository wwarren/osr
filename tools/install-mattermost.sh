#!/usr/bin/env bash
# Kept for existing instructions and scripts: the Mattermost service is now the
# targets/mattermost target. This runs its provisioner with --create-only, which is
# what this script always did (the community script, then the browser setup
# steps). Run targets/mattermost/provision-lxc.sh directly to have Mattermost configured
# too; see targets/mattermost/README.md.
set -Eeuo pipefail
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
target=$here/../targets/mattermost/provision-lxc.sh
[[ -r $target ]] || { printf 'Error: %s is missing; run this from the full repository checkout.\n' "$target" >&2; exit 1; }
# The CT is found by its tag on any node of the cluster, and reached over the
# cluster's root SSH (cluster-lib.sh). A new CT is created on this node.
# shellcheck source=cluster-lib.sh
source "$here/cluster-lib.sh"
mode=''
for arg in "$@"; do
    case $arg in
        -h|--help) exec bash "$target" "$@" ;;
        --create-only|--reconfigure) mode=$arg ;;
    esac
done
if [[ $mode == --reconfigure ]] && cluster_present; then
    trap cluster_cleanup EXIT
    cluster_env
    cluster_find_ct CT_ID mattermost 'Mattermost'
    cluster_ct_ready "$CT_ID"
    export CT_ID
    bash "$target" "$@"
    exit
fi
[[ -z $mode ]] || exec bash "$target" "$@"
exec bash "$target" --create-only "$@"
