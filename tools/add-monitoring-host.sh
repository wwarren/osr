#!/usr/bin/env bash
# Put a host (Proxmox node, GPU box, NAS, any Linux machine) under the monitoring
# target's watch, from any node: the monitoring CT is found by its tag in the
# whole cluster and reached over the cluster's root SSH (cluster-lib.sh).
set -Eeuo pipefail
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=cluster-lib.sh
source "$here/cluster-lib.sh"
if (( $# )) && [[ -z ${PVE_LXC_DIR:-} && " $* " != *' --help '* && " $* " != *' -h '* ]] && cluster_present; then
    trap cluster_cleanup EXIT
    cluster_env
    cluster_find_ct MONITORING_CT_ID monitoring 'the monitoring target'
    cluster_ct_ready "$MONITORING_CT_ID"
    export MONITORING_CT_ID
fi
bash "$here/../targets/monitoring/add-host.sh" "$@"
