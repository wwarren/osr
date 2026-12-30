#!/usr/bin/env bash
# Add the hcom tool target to an existing OSR agent container, on any node of
# the cluster: the agent, broker and Mattermost CTs are found by their tags and
# reached over the cluster's root SSH (cluster-lib.sh). A terminal is asked,
# with the CTs found as defaults; an unattended run takes the only CT with the
# tag of HCOM_TARGET, and the only broker.
set -Eeuo pipefail
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=cluster-lib.sh
source "$here/cluster-lib.sh"
if cluster_present && [[ " $* " != *' --help '* && " $* " != *' -h '* ]]; then
    trap cluster_cleanup EXIT
    cluster_env
    if [[ ! -t 0 || ${NONINTERACTIVE:-false} == true ]]; then
        if [[ -z ${CT_ID:-} && -n ${HCOM_TARGET:-} && $HCOM_TARGET != observer ]]; then
            cluster_find_ct CT_ID "$HCOM_TARGET" 'the agent'
        fi
        [[ -n ${MQTT_CT_ID:-} ]] || cluster_find_ct MQTT_CT_ID mqtt 'the MQTT broker'
    fi
    for id in "${CT_ID:-}" "${MQTT_CT_ID:-}" "${MATTERMOST_CT_ID:-}"; do
        [[ -z ${CT_NODE[${id:-none}]:-} ]] || cluster_ct_ready "$id"
    done
    [[ -z ${CT_ID:-} ]] || export CT_ID
    [[ -z ${MQTT_CT_ID:-} ]] || export MQTT_CT_ID
fi
bash "$here/../targets/hcom/provision-lxc.sh" "$@"
