# shellcheck shell=bash
# Sourced by the tools: find a CT or a host anywhere in the Proxmox cluster and
# act on it from whichever node the tool was started on, as root over the
# cluster's own SSH (tools/pct-cluster.sh; tools/setup-cluster-ssh.sh checks and
# repairs it). Two ways to act on another node:
#
#   cluster_env      puts the cluster-wide pct first on PATH and points
#                    PVE_LXC_DIR at a view of every node's CT configurations,
#                    for work inside a CT and for the target provisioners
#   cluster_relay    runs one of this repository's tools on another node, from a
#                    private copy that is removed afterwards, for work on the
#                    host itself (drivers, exporters)
#
# On a machine without /etc/pve/nodes nothing changes: cluster_present fails.
# A tool that uses either runs cluster_cleanup when it exits.

CLUSTER_ROOT=$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
declare -A CT_NODE=()   # CT ID -> the node holding it
LOCAL_NODE=''
CLUSTER_RUN_DIR='' CLUSTER_STAGE='' CLUSTER_STAGE_NODE=''

cluster_die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
cluster_note() { printf '%s\n' "$*" >&2; }
cluster_nodes_dir() { printf '%s\n' "${PVE_NODES_DIR:-${OSR_PVE_NODES_DIR:-${PVE_ETC:-/etc/pve}/nodes}}"; }
cluster_members() { printf '%s\n' "${PVE_MEMBERS:-${OSR_PVE_MEMBERS:-${PVE_ETC:-/etc/pve}/.members}}"; }

# cluster_present: is this a Proxmox node whose cluster files we can read?
cluster_present() {
    local dir
    dir=$(cluster_nodes_dir)
    [[ -d $dir && -r $dir ]] && command -v pct >/dev/null 2>&1
}
# cluster_relayed: are we the far side of cluster_relay? Then a tool acts on
# its own node and goes no further.
cluster_relayed() { [[ ${OSR_CLUSTER_RELAY:-} == 1 ]]; }

# cluster_real_pct: Proxmox's own pct: the first pct on PATH that is not a stub
# of tools/pct-cluster.sh (one another run or shell left on PATH would send the
# wrapper back into itself), else /usr/sbin/pct.
cluster_real_pct() {
    local candidate
    while IFS= read -r candidate; do
        [[ -n $candidate && -x $candidate && ! -d $candidate ]] || continue
        if grep -q 'pct-cluster' "$candidate" 2>/dev/null; then
            cluster_note "Ignoring $candidate on PATH: it runs tools/pct-cluster.sh, not Proxmox's pct."
            continue
        fi
        printf '%s\n' "$candidate"
        return 0
    done < <(type -ap pct; echo /usr/sbin/pct)
    return 1
}

# cluster_load: LOCAL_NODE and CT_NODE from the cluster filesystem.
cluster_load() {
    local nodes dir conf id node
    nodes=$(cluster_nodes_dir)
    [[ -d $nodes ]] || cluster_die "$nodes is missing: run this on a Proxmox node."
    LOCAL_NODE=${OSR_LOCAL_NODE:-}
    # /etc/pve/lxc links to /etc/pve/nodes/<this node>/lxc.
    if [[ -z $LOCAL_NODE ]] && dir=$(readlink -f /etc/pve/lxc 2>/dev/null) && [[ $dir == */lxc ]]; then
        LOCAL_NODE=$(basename -- "$(dirname -- "$dir")")
    fi
    [[ -n $LOCAL_NODE ]] || LOCAL_NODE=$(hostname -s)
    [[ -d $nodes/$LOCAL_NODE ]] || cluster_die "This node ($LOCAL_NODE) is not in $nodes."
    CT_NODE=()
    for conf in "$nodes"/*/lxc/*.conf; do
        [[ -f $conf ]] || continue
        id=${conf##*/}; id=${id%.conf}
        node=${conf%/lxc/*}; node=${node##*/}
        CT_NODE[$id]=$node
    done
}

# cluster_shim DIR: in DIR, the CT configuration view, a "pct" that is
# tools/pct-cluster.sh (a generated stub runs it with bash, so its exec bit does
# not matter) and the shared SSH connections; exported for every child.
cluster_shim() {
    local run=$1 nodes real id
    nodes=$(cluster_nodes_dir)
    install -d -m 0700 "$run/pve-lxc" "$run/bin" "$run/ssh" || cluster_die "Cannot write to $run"
    for id in "${!CT_NODE[@]}"; do
        ln -sfn -- "$nodes/${CT_NODE[$id]}/lxc/$id.conf" "$run/pve-lxc/$id.conf"
    done
    real=$(cluster_real_pct) || cluster_die "Missing Proxmox's pct (only tools/pct-cluster.sh stubs are on PATH; run this on a Proxmox node)."
    printf '#!/bin/sh\nexec bash %q "$@"\n' "$CLUSTER_ROOT/tools/pct-cluster.sh" > "$run/bin/pct"
    chmod 0700 "$run/bin/pct"
    PVE_LXC_DIR=$run/pve-lxc
    OSR_PVE_MEMBERS=$(cluster_members)
    export PVE_LXC_DIR OSR_PVE_MEMBERS OSR_REAL_PCT=$real OSR_LOCAL_NODE=$LOCAL_NODE \
           OSR_PVE_NODES_DIR=$nodes OSR_SSH_CONTROL_DIR=$run/ssh PATH="$run/bin:$PATH"
}

# cluster_inherited: did the caller (upgrade-all.sh, another tool) already set
# cluster_env up for us?
cluster_inherited() {
    [[ -n ${OSR_REAL_PCT:-} && -n ${OSR_PVE_NODES_DIR:-} ]] && grep -qs 'pct-cluster' "$(type -P pct)"
}

cluster_env() {
    cluster_load
    ! cluster_inherited || return 0
    [[ -z $CLUSTER_RUN_DIR ]] || return 0
    CLUSTER_RUN_DIR=$(mktemp -d "${TMPDIR:-/tmp}/osr-cluster.XXXXXX") || cluster_die 'Cannot create a scratch directory.'
    cluster_shim "$CLUSTER_RUN_DIR"
    # The provisioners name the node of each CT they list from here.
    PVE_NODES_DIR=$OSR_PVE_NODES_DIR
    export PVE_NODES_DIR
}

# cluster_pct ARG...: the cluster-wide pct, without changing PATH for others.
cluster_pct() {
    local real
    if cluster_inherited; then pct "$@"; return; fi
    real=$(cluster_real_pct 2>/dev/null) || cluster_die "Missing Proxmox's pct: run this on a Proxmox node."
    OSR_REAL_PCT=$real OSR_LOCAL_NODE=$LOCAL_NODE OSR_PVE_NODES_DIR=$(cluster_nodes_dir) \
        OSR_PVE_MEMBERS=$(cluster_members) bash "$CLUSTER_ROOT/tools/pct-cluster.sh" "$@"
}

# cluster_cleanup: end the shared connections and remove what this run made,
# here and on another node. Safe to call more than once.
cluster_cleanup() {
    if [[ -n $CLUSTER_STAGE ]]; then
        cluster_pct --osr-on-node "$CLUSTER_STAGE_NODE" rm -rf -- "$CLUSTER_STAGE" </dev/null >/dev/null 2>&1 ||
            cluster_note "Warning: could not remove $CLUSTER_STAGE on node $CLUSTER_STAGE_NODE; delete it by hand."
        CLUSTER_STAGE=''
    fi
    if [[ -n $CLUSTER_RUN_DIR ]]; then
        "$CLUSTER_RUN_DIR/bin/pct" --osr-close >/dev/null 2>&1 || true
        rm -rf -- "$CLUSTER_RUN_DIR"
        CLUSTER_RUN_DIR=''
    fi
}

# cluster_tagged TAG: every CT with that tag, by ID: in the whole cluster, or
# among PVE_LXC_DIR's when there is no cluster filesystem.
cluster_tagged() {
    local file nodes
    local -a files
    nodes=$(cluster_nodes_dir)
    if [[ -d $nodes ]]; then files=("$nodes"/*/lxc/*.conf); else files=("${PVE_LXC_DIR:-/etc/pve/lxc}"/*.conf); fi
    for file in "${files[@]}"; do
        [[ -f $file ]] || continue
        # The first section only: later [snapshot] sections repeat old settings.
        awk -v tag="$1" '/^\[/ { exit }
            /^tags:/ { sub(/^tags:[[:space:]]*/, ""); n = split($0, t, /[;, ]+/)
                       for (i = 1; i <= n; i++) if (t[i] == tag) f = 1 }
            END { exit !f }' "$file" || continue
        file=${file##*/}; printf '%s\n' "${file%.conf}"
    done | sort -n
}

# cluster_find_ct VAR TAG LABEL: VAR becomes the CT to act on: the one it
# names, else the only CT tagged TAG in the cluster; of several, a terminal
# chooses and an unattended run stops.
cluster_find_ct() {
    local var=$1 tag=$2 label=$3 id answer
    local -a ids
    id=${!var:-}
    if [[ -n $id ]]; then
        [[ $id =~ ^[1-9][0-9]{2,8}$ ]] || cluster_die "$var must be a numeric Proxmox CT ID of 100 or more."
        [[ -n ${CT_NODE[$id]:-} ]] || cluster_die "CT $id ($var) is not on any node of this cluster."
        return 0
    fi
    mapfile -t ids < <(cluster_tagged "$tag")
    case ${#ids[@]} in
        0) cluster_die "No CT in this cluster is tagged $tag ($label): set $var." ;;
        1) answer=${ids[0]}
           cluster_note "Found $label: CT $answer on node ${CT_NODE[$answer]:-$LOCAL_NODE}." ;;
        *) [[ -t 0 && ${NONINTERACTIVE:-false} != true ]] ||
               cluster_die "Several CTs are tagged $tag (${ids[*]}): set $var to one."
           cluster_note "CTs tagged $tag ($label):"
           for id in "${ids[@]}"; do cluster_note "  $id  on node ${CT_NODE[$id]:-$LOCAL_NODE}"; done
           while true; do
               read -r -p "$label CT ID: " answer || cluster_die 'No CT was chosen; nothing was changed.'
               [[ " ${ids[*]} " != *" $answer "* || -z $answer ]] || break
               cluster_note "  Enter one of: ${ids[*]}"
           done ;;
    esac
    printf -v "$var" '%s' "$answer"
}

# cluster_node_ready NODE: can we act on NODE as root? Says why not. On a
# terminal it first offers to repair a node that does not answer over SSH.
cluster_node_ready() {
    local state answer tool=${OSR_CLUSTER_SSH_TOOL:-$CLUSTER_ROOT/tools/setup-cluster-ssh.sh}
    state=$(cluster_pct --osr-node-state "$1" 2>/dev/null </dev/null) || state=unreachable
    if [[ $state == unreachable && -t 0 && ${NONINTERACTIVE:-false} != true ]]; then
        cluster_note "Node $1 does not answer as root over SSH."
        read -r -p 'Check and repair its SSH now (tools/setup-cluster-ssh.sh)? [Y/n] ' answer || answer=n
        if [[ ${answer,,} =~ ^(|y|yes)$ ]]; then
            bash "$tool" --node "$1" || true
            state=$(cluster_pct --osr-node-state "$1" 2>/dev/null </dev/null) || state=unreachable
        fi
    fi
    case $state in
        local|ok) return 0 ;;
        offline) cluster_note "Node $1 is offline in the cluster." ;;
        unknown) cluster_note "No cluster node is named $1." ;;
        *) cluster_note "Node $1 does not answer as root over SSH. Check and repair: bash $tool --node $1" ;;
    esac
    return 1
}

# cluster_ct_ready ID: the same for the node holding CT ID, or stop.
cluster_ct_ready() {
    cluster_node_ready "${CT_NODE[$1]:-$LOCAL_NODE}" || cluster_die "CT $1 cannot be reached; nothing was changed."
}

# cluster_relay NODE SCRIPT "VAR ..." [ARG...]: run SCRIPT (a path in this
# repository) with ARGs on NODE, and return its exit status. The listed
# variables that are set go along in a 0600 file, not on a command line. The
# tool gets a terminal when we have one, so it can ask its own questions.
cluster_relay() {
    local node=$1 script=$2 names=$3 name envs stage status=0
    shift 3
    cluster_node_ready "$node" || return 1
    cluster_note "Running $script on node $node (root over SSH)."
    envs="export OSR_CLUSTER_RELAY=1"$'\n'
    for name in $names; do
        [[ -z ${!name+x} ]] || envs+="export $name=$(printf '%q' "${!name}")"$'\n'
    done
    # The copy and its settings, in one private directory on the node.
    # shellcheck disable=SC2016  # expanded on the node
    stage=$(tar -C "$CLUSTER_ROOT" --exclude=__pycache__ --exclude='test-*' --owner=0 --group=0 --numeric-owner \
                -czf - tools targets services install |
            cluster_pct --osr-on-node "$node" sh -c 'umask 077; d=$(mktemp -d "${TMPDIR:-/tmp}/osr-tool.XXXXXX") || exit 1
                tar --no-same-owner -xzf - -C "$d" || { rm -rf -- "$d"; exit 1; }; printf "%s\n" "$d"') ||
        { cluster_note "Could not copy the tools to node $node."; return 1; }
    [[ $stage =~ ^/[A-Za-z0-9_./-]*/osr-tool\.[A-Za-z0-9]{6}$ && $stage != *..* ]] ||
        { cluster_note "Unexpected staging path on node $node: $stage (not removed)."; return 1; }
    CLUSTER_STAGE=$stage CLUSTER_STAGE_NODE=$node
    # shellcheck disable=SC2016
    printf '%s' "$envs" | cluster_pct --osr-on-node "$node" sh -c 'umask 077; cat > "$1/relay.env"' sh "$stage" ||
        status=$?
    if (( status == 0 )); then
        # shellcheck disable=SC2016
        local -a cmd=(bash -c '. "$1/relay.env" && exec bash "$1/$2" "${@:3}"' osr-relay "$stage" "$script" "$@")
        if [[ -t 0 && -t 1 ]]; then OSR_PCT_TTY=1 cluster_pct --osr-on-node "$node" "${cmd[@]}" || status=$?
        else cluster_pct --osr-on-node "$node" "${cmd[@]}" </dev/null || status=$?; fi
    fi
    cluster_cleanup_stage
    return "$status"
}
cluster_cleanup_stage() {
    local run=$CLUSTER_RUN_DIR
    CLUSTER_RUN_DIR=''; cluster_cleanup; CLUSTER_RUN_DIR=$run
}
