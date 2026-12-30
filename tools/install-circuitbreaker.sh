#!/usr/bin/env bash
# Provision, or upgrade, the Circuit Breaker target from any Proxmox node.
set -Eeuo pipefail
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# The CT is found by its tag on any node of the cluster, and reached over the
# cluster's root SSH (cluster-lib.sh). A new CT is created on this node.
# shellcheck source=cluster-lib.sh
source "$here/cluster-lib.sh"
for arg in "$@"; do
    case $arg in
        -h|--help) break ;;
        --upgrade|--reconfigure)
            cluster_present || break
            trap cluster_cleanup EXIT
            cluster_env
            cluster_find_ct CT_ID circuitbreaker 'Circuit Breaker'
            cluster_ct_ready "$CT_ID"
            export CT_ID
            break ;;
    esac
done
bash "$here/../targets/circuitbreaker/provision-lxc.sh" "$@"
