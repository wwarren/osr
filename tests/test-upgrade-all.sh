#!/usr/bin/env bash
# tools/upgrade-all.sh: its tables against the provisioners, and whole runs
# against a mocked pct (no Proxmox, CT or network needed).
set -uo pipefail
exec </dev/null

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd -- "$HERE/.." && pwd)
TOOL=$ROOT/tools/upgrade-all.sh
# shellcheck source=tests/lib/assert.sh
source "$HERE/lib/assert.sh"

tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT

# --- Tables --------------------------------------------------------------------------

# The script only defines things when sourced; read its tables in a subshell.
tables() {
    # shellcheck disable=SC1090
    ( source "$TOOL"; set +u; "$@" )
}

describe 'guest file lists match what each provisioner copies'
pushed_files() {  # the files provision-lxc.sh copies into the CT's deploy directory
    python3 - "$ROOT/targets/$1/provision-lxc.sh" <<'PY'
import re, sys
lines = open(sys.argv[1], encoding="utf-8").read().splitlines()
names = set()
for n, line in enumerate(lines):
    m = re.match(r'\s*(?:deploy_)?files=\(([^)]*)\)', line)
    if m:
        names.update(m.group(1).split())
    m = re.match(r'\s*for file in ([^;"$]+); do', line)
    if m and n + 1 < len(lines) and "pct push" in lines[n + 1]:
        names.update(m.group(1).split())
    for m in re.finditer(r'pct push "\$CT_ID" "\$source_dir/([A-Za-z0-9._-]+)"', line):
        names.add(m.group(1))
print(" ".join(sorted(names)))
PY
}
for target in strata strata-avx basalt basalt-ada maya xolotl avalon kindi colibri polystrata magnitude trashcanai airllm llamacpp ollama comfyui open-terminal; do
    listed=$(tables eval "printf '%s\n' \${GUEST_FILES[$target]} | sort | tr '\n' ' '")
    if [[ $target == strata-avx ]]; then
        expected=$(pushed_files strata | tr ' ' '\n' | sort | tr '\n' ' ')
    else
        expected=$(pushed_files "$target" | tr ' ' '\n' | sort | tr '\n' ' ')
    fi
    assert_eq "$target deploys the provisioner's files" "$expected" "$listed"
    for file in $listed; do
        [[ -f $ROOT/targets/$target/$file ]] || _fail "$target/$file exists" "a file" "missing"
    done
done

describe 'every target has an upgrade method and known services'
for target in $(tables eval 'printf "%s\n" "${TARGET_ORDER[@]}"') router open-webui hcom; do
    assert_ne "$target has a method" unknown "$(tables method_of "$target")"
    if [[ $target == freellmapi ]]; then
        # Its CT is its container image, without systemd: checked over HTTP.
        assert_eq "$target has no units (its image has no systemd)" '' "$(tables eval "printf '%s' \"\${UNITS[$target]:-}\"")"
        continue
    fi
    assert_ne "$target has services to check" '' "$(tables eval "printf '%s' \"\${UNITS[$target]:-}\"")"
done
# Circuit Breaker's installer runs its own units and disables the distribution's.
cb_units=" $(tables eval 'printf "%s" "${UNITS[circuitbreaker]}"') "
for unit in nginx circuitbreaker-postgres circuitbreaker-pgbouncer circuitbreaker-redis circuitbreaker-nats circuitbreaker-backend; do
    assert_contains "circuitbreaker checks $unit" " $unit " "$cb_units"
done
for unit in postgresql redis-server; do
    assert_not_contains "circuitbreaker does not check the disabled $unit" " $unit " "$cb_units"
done
for unit_file in "$ROOT"/targets/*/*.service "$ROOT"/services/*/*.service; do
    target=$(basename "$(dirname "$unit_file")")
    unit=$(basename "$unit_file" .service)
    case $target in osr-router|litellm-proxy|osr-monitor|open-webui) target=router ;; esac
    [[ $unit != *@ ]] || continue   # a template is never active itself
    # NAME=OLD entries (a unit renamed since) are checked as NAME.
    assert_contains "$unit.service is checked for $target" " $unit " \
      " $(tables eval "printf '%s' \"\${UNITS[$target]:-}\"" | sed -E 's/=[^ ]*//g') "
done

describe 'repository pins are found'
assert_ne 'DeepSeek Harness pin' '' "$(tables repo_default dsh)"
assert_ne 'Honcho pin' '' "$(tables repo_default honcho)"
assert_eq 'OpenCode pin' "$(sed -n 's/^DEFAULT_OPENCODE_VERSION=//p' "$ROOT/targets/opencode/install-target.sh")" "$(tables repo_default opencode)"
assert_eq 'Pithagoras pin' "$(sed -n 's/^DEFAULT_PITHAGORAS_VERSION=//p' "$ROOT/targets/pithagoras/install-target.sh")" "$(tables repo_default pithagoras)"
assert_ne 'which is set' '' "$(tables repo_default pithagoras)"
assert_eq 'Vibe pin' "$(sed -n 's/^DEFAULT_VIBE_VERSION=//p' "$ROOT/targets/vibe/install-target.sh")" "$(tables repo_default vibe)"
assert_ne 'also set' '' "$(tables repo_default vibe)"
assert_ne 'LiteLLM pin (the router row)' '' "$(tables pinned_release router)"
assert_ne 'AirLLM pin' '' "$(tables pinned_release airllm)"
assert_ne 'hcom pin' '' "$(tables pinned_release hcom)"
for target in $(tables eval 'printf "%s\n" "${TARGET_ORDER[@]}"') router open-webui hcom; do
    [[ -n $(tables upstream_spec "$target") || -n $(tables eval "printf '%s' \"\${UPSTREAM_UNPINNED[$target]:-}\"") ||
       $target == hermes ]] && _pass "$target is in the versions table" || _fail "$target is in the versions table" 'an UPSTREAM, UPSTREAM_SHOWN or UPSTREAM_UNPINNED entry' 'none'
done

# --- Mocked runs ---------------------------------------------------------------------

mkdir -p "$tmp/bin" "$tmp/nodes/pve1/lxc" "$tmp/nodes/pve2/lxc" "$tmp/nodes/pve3/lxc" "$tmp/fw" "$tmp/mock" "$tmp/remote-tmp"
# A three-node cluster: this run is on pve1; pve2 is reached over (fake) SSH;
# pve3 is offline.
cat > "$tmp/members" <<'JSON'
{"nodename": "pve1", "version": 3,
 "nodelist": {"pve1": {"id": 1, "online": 1, "ip": "10.0.0.1"},
              "pve2": {"id": 2, "online": 1, "ip": "10.0.0.2"},
              "pve3": {"id": 3, "online": 0, "ip": "10.0.0.3"}}}
JSON
# The fake ssh runs the command here, as the node named by HostKeyAlias.
cat > "$tmp/bin/ssh" <<'MOCK'
#!/usr/bin/env bash
node='' dest='' cmd='' nostdin=false
while (( $# )); do
    case $1 in
        -o) [[ $2 != HostKeyAlias=* ]] || node=${2#*=}; shift 2 ;;
        -e) shift 2 ;;
        -O|-fN) exit 0 ;;
        -n) nostdin=true; shift ;;
        -T|-tt) shift ;;
        # Like OpenSSH: a "--" after the destination is not part of the command.
        root@*) dest=$1; shift; [[ ${1:-} != -- ]] || shift; cmd=${1:-}; break ;;
        *) dest=$1; shift ;;
    esac
done
printf '%s %s\n' "$node" "$dest" >> "$MOCK/ssh.log"
if [[ -e $MOCK/down-$node ]]; then echo "ssh: connect to host $dest: Connection refused" >&2; exit 255; fi
# Like real ssh: without -n it reads all of our stdin and forwards it.
if $nostdin; then exec </dev/null
else forwarded=$(mktemp); cat > "$forwarded"; exec < "$forwarded"; rm -f -- "$forwarded"; fi
OSR_MOCK_NODE=$node TMPDIR=$MOCK_REMOTE_TMP exec bash -c "$cmd"
MOCK
cat > "$tmp/bin/id" <<'MOCK'
#!/usr/bin/env bash
if [[ ${1:-} == -u ]]; then echo 0; else /usr/bin/id "$@"; fi
MOCK
# State files: <id>.state lists what works; <id>.upgrade says what an upgrade
# does (ok, nothing, break, fail, fail-break).
cat > "$tmp/bin/pct" <<'MOCK'
#!/usr/bin/env bash
printf '%s %s\n' "${OSR_MOCK_NODE:-pve1}" "$*" >> "$MOCK/pct.log"
cmd=$1 id=${2:-}
case $cmd in
    status) if [[ -e $MOCK/$id.stopped ]]; then echo 'status: stopped'; else echo 'status: running'; fi ;;
    config) printf 'hostname: ct%s\nnet0: name=eth0,bridge=vmbr0,ip=10.0.0.%s/24,gw=10.0.0.1\n' "$id" "$((id % 250))"
            for conf in "$PVE_NODES_DIR"/*/lxc/"$id".conf; do
                [[ ! -f $conf ]] || sed -n '/^tags:/p' "$conf"
            done
            # <id>.memory: the CT's memory line (Colibri's model menu reads it).
            [[ ! -e $MOCK/$id.memory ]] || printf 'memory: %s\n' "$(cat "$MOCK/$id.memory")" ;;
    set) [[ ${3:-} == --tags ]] || exit 1
         for conf in "$PVE_NODES_DIR"/*/lxc/"$id".conf; do
             [[ -f $conf ]] || continue
             if grep -q '^tags:' "$conf"; then sed -i "s/^tags:.*/tags: $4/" "$conf"
             else printf 'tags: %s\n' "$4" >> "$conf"; fi
             exit 0
         done
         exit 1 ;;
    snapshot) [[ ! -e $MOCK/$id.nosnap ]] || exit 1 ;;
    delsnapshot|stop|start) : ;;
    rollback) cp "$MOCK/$id.state.orig" "$MOCK/$id.state" ;;
    # Like a pct that reads its stdin: a caller that pipes a secret to a later
    # pct exec must keep it away from this one.
    push) cat -- "$3" > "$MOCK/pushed-$id-${4##*/}"; [[ -t 0 ]] || cat > /dev/null ;;
    pull) echo "pulled $3" > "$4" ;;
    exec)
        shift 3
        case $1 in
            sh)
                # The versions table's probe: <id>.installed is what the CT runs.
                if [[ $3 == *osr-installed-version* ]]; then
                    [[ ! -e $MOCK/$id.installed ]] || cat "$MOCK/$id.installed"; exit 0
                fi
                if [[ $3 == *osr-apt-candidate* ]]; then
                    [[ -e $MOCK/$id.candidate ]] || exit 1
                    cat "$MOCK/$id.candidate"; exit 0
                fi
                if [[ $3 == *osr-hcom-relay* ]]; then
                    [[ -e $MOCK/$id.hcom ]] || exit 3
                    cat "$MOCK/$id.hcom"; exit 0
                fi
                if [[ $3 == webui-admin ]]; then
                    # Open WebUI's admin check: the header arrives on stdin.
                    IFS= read -r header || header=''
                    if [[ -e $MOCK/webui-down ]]; then echo 000
                    elif [[ -e $MOCK/webui-token && $header == "Authorization: Bearer $(cat "$MOCK/webui-token")" ]]; then echo 200
                    else echo 401; fi
                    exit 0
                fi
                if [[ $3 == *http:hermes-gateway* ]]; then
                    [[ ! -e $MOCK/$id.http ]] || cat "$MOCK/$id.http"; exit 0
                fi
                # The restart after hermes update: the units <id>.unit-NAME says the CT has.
                if [[ $3 == *'systemctl try-restart'* ]]; then
                    for u in hermes-gateway.service hermes-dashboard.service; do
                        [[ -e $MOCK/$id.unit-$u ]] || continue
                        printf 'SYSTEMCTL %s systemctl try-restart %s\n' "$id" "$u" >> "$MOCK/installs.log"
                    done
                    exit 0
                fi
                # The llama.cpp dashboard probe: <id>.dashboard, else installed and answering.
                if [[ $3 == *llama-dashboard.service* ]]; then
                    if [[ -e $MOCK/$id.dashboard ]]; then cat "$MOCK/$id.dashboard"
                    else printf 'dashboard=present\ndashboard_port=8082\ndashboard_state=active\ndashboard_http=ok\n'; fi
                    exit 0
                fi
                # collect_state's probe: each NAME[=OLD] argument is active when
                # either name is listed in <id>.state, and is reported as NAME.
                if [[ $3 == *systemctl* ]]; then
                    grep -v -e '^ct:' -e '^unit:' "$MOCK/$id.state"
                    for u in "${@:5}"; do
                        for c in ${u//=/ }; do grep -qx "unit:$c" "$MOCK/$id.state" && { echo "unit:${u%%=*}"; break; }; done
                    done
                fi ;;
            hostname) echo "10.0.0.$((id % 250))" ;;
            # setup-metrics.sh login: <id>.grafana is what it prints.
            bash) [[ $* == *'setup-metrics.sh login' && -e $MOCK/$id.grafana ]] || exit 1
                  cat "$MOCK/$id.grafana" ;;
            sed)
                case "$*" in
                    # An agent's recorded ports: KEY=PORT lines in <id>.ports.
                    *_PORT=*/settings*) [[ ! -e $MOCK/$id.ports ]] || sed -n "${@: -2:1}" "$MOCK/$id.ports" ;;
                    *service.env*) [[ ! -e $MOCK/$id.port ]] || cat "$MOCK/$id.port" ;;
                    # Open Terminal's recorded Open WebUI access (all or keep).
                    *webui-access*) [[ ! -e $MOCK/$id.access ]] || cat "$MOCK/$id.access" ;;
                    *requirements.txt*) [[ ! -e $MOCK/$id.ctpin ]] || cat "$MOCK/$id.ctpin" ;;
                    *DSH_VERSION*) [[ ! -e $MOCK/$id.dsh ]] || cat "$MOCK/$id.dsh" ;;
                    *FREELLMAPI_VERSION*) [[ ! -e $MOCK/$id.freellmapi ]] || cat "$MOCK/$id.freellmapi" ;;
                    *HERMES_COMMIT*) [[ ! -e $MOCK/$id.hermes-pin-read-fails ]] || exit 1
                                     [[ ! -e $MOCK/$id.hermes-pin ]] || cat "$MOCK/$id.hermes-pin" ;;
                esac ;;
            # Hermes's checkout, hermes update (moves it to <id>.hermes-next)
            # and the restart after it.
            git) [[ ! -e $MOCK/$id.hermes-commit ]] || cat "$MOCK/$id.hermes-commit" ;;
            runuser)
                if [[ $* == *' update --help' ]]; then
                    # Only a newer Hermes knows --no-gateway-restart.
                    echo 'usage: hermes update [--check] [--force]'
                    [[ ! -e $MOCK/$id.hermes-no-restart-flag ]] || echo '  --no-gateway-restart  defer the restart'
                    exit 0
                fi
                printf 'RUNUSER %s %s\n' "$id" "$*" >> "$MOCK/installs.log"
                [[ ! -e $MOCK/$id.hermes-update-fails ]] || exit 1
                [[ ! -e $MOCK/$id.hermes-next ]] || cp "$MOCK/$id.hermes-next" "$MOCK/$id.hermes-commit" ;;
            systemctl) printf 'SYSTEMCTL %s %s\n' "$id" "$*" >> "$MOCK/installs.log" ;;
            /app/openwebui/venv/bin/python) [[ ! -e $MOCK/$id.webui ]] || cat "$MOCK/$id.webui" ;;
            # Open Terminal's access in Open WebUI: the admin token arrives on stdin.
            python3)
                if [[ $* == *--access-only* ]]; then
                    IFS= read -r token || token=''
                    printf 'WEBUI_ACCESS %s %s token=%s\n' "$id" "$*" "$token" >> "$MOCK/installs.log"
                    [[ ! -e $MOCK/access-fails ]] || exit 1
                    exit 0
                fi
                echo 'mqtts://broker.lan:8883' ;;
            test) [[ -e $MOCK/$id.tls ]] ;;
            # A Colibri CT's download manifest (<id>.manifest) and free disk.
            cat) [[ -e $MOCK/$id.manifest ]] || exit 1; cat "$MOCK/$id.manifest" ;;
            df) printf 'Filesystem 1B-blocks Used Available Use%% Mounted\nfake 0 0 900000000000 0%% /\n' ;;
            # FreeLLMAPI's /api/ping probe (node in its image): <id>.ping answers.
            node) [[ $3 == *'/api/ping'* && -e $MOCK/$id.ping ]]; exit ;;
            # Circuit Breaker's readiness through nginx: <id>.cb-ready answers
            # /api/v1/readyz. Any other path is the web app's catch-all (index.html,
            # 200) in the real CT, so a probe of one must not count here either.
            curl) [[ $* == *' https://127.0.0.1/api/v1/readyz'* && -e $MOCK/$id.cb-ready ]]; exit ;;
            grep) [[ -e $MOCK/$id.webui-api ]] || exit 1 ;;
            /usr/local/bin/manage-model-servers) printf 'MANAGE %s %s\n' "$id" "$*" >> "$MOCK/installs.log" ;;
            install) : ;;
            env)
                printf 'INSTALL %s %s\n' "$id" "$*" >> "$MOCK/installs.log"
                case $(cat "$MOCK/$id.upgrade" 2>/dev/null || echo ok) in
                    # <id>.dashboard-after: what the dashboard probe finds after it.
                    ok) [[ ! -e $MOCK/$id.dashboard-after ]] || cp "$MOCK/$id.dashboard-after" "$MOCK/$id.dashboard"
                        echo 'upgraded' ;;
                    nothing) echo 'same commit: nothing to do' ;;
                    break) sed -i '/^unit:/d' "$MOCK/$id.state"; echo 'upgraded (but broke)' ;;
                    fail) echo 'failed; rolled back'; exit 1 ;;
                    fail-break) sed -i '/^unit:/d' "$MOCK/$id.state"; echo 'failed badly'; exit 1 ;;
                esac ;;
        esac ;;
esac
exit 0
MOCK
# Upstream release lookups: curl serves $MOCK/upstream/<the URL, every
# character but letters and digits as _>; anything else is an HTTP error.
# UPSTREAM_DOWN=1 is a network that cannot be reached. The arguments and the
# headers read from files (@FILE) are logged apart.
cat > "$tmp/bin/curl" <<'MOCK'
#!/usr/bin/env bash
url='' headers=''
for a; do
    case $a in
        https://*) url=$a ;;
        @*) [[ ! -r ${a#@} ]] || headers+=$(cat -- "${a#@}") ;;
    esac
done
printf '%s\n' "$*" >> "$MOCK/curl.log"
printf '%s\n' "$headers" >> "$MOCK/curl-headers.log"
[[ -z ${UPSTREAM_DOWN:-} ]] || exit 7
f=$MOCK/upstream/$(printf '%s' "$url" | tr -c 'A-Za-z0-9' _)
[[ -f $f ]] || exit 22
cat -- "$f"
MOCK
chmod +x "$tmp/bin/"*
upstream() {  # upstream URL BODY: what the (fake) upstream serves at URL
    mkdir -p "$tmp/mock/upstream"
    printf '%s\n' "$2" > "$tmp/mock/upstream/$(printf '%s' "$1" | tr -c 'A-Za-z0-9' _)"
}

conf() {  # conf ID TAGS [NODE]: a CT configuration on NODE (pve1, this node)
    rm -f "$tmp"/nodes/*/lxc/"$1".conf
    printf 'arch: amd64\nhostname: ct%s\ntags: %s\n' "$1" "$2" > "$tmp/nodes/${3:-pve1}/lxc/$1.conf"
}
state() {  # state ID UNIT...: what works in that CT
    local id=$1; shift
    { echo ct:running; printf 'unit:%s\n' "$@"; echo 'ss: LISTEN 0 4096 0.0.0.0:22 0.0.0.0:*'; } > "$tmp/mock/$id.state"
    cp "$tmp/mock/$id.state" "$tmp/mock/$id.state.orig"
}
reset_mock() {
    rm -rf "$tmp"/nodes/*/lxc/* "$tmp/mock"/* "$tmp/remote-tmp"/* "$tmp/logs" "$tmp/cluster.lock"
    conf 251 'ai;ai-model;osr-target;strata'; state 251 strata
    conf 252 'ai;ai-model;osr-target;ollama'; state 252 ollama
}
CLUSTER_ENV=(MOCK="$tmp/mock" MOCK_REMOTE_TMP="$tmp/remote-tmp" PVE_NODES_DIR="$tmp/nodes" PVE_MEMBERS="$tmp/members"
             OSR_LOCAL_NODE=pve1 OSR_REMOTE_PCT="$tmp/bin/pct" OSR_UPGRADE_CLUSTER_LOCK="$tmp/cluster.lock")
run_tool() {  # run_tool ANSWERS ARGS...: output in $out, status in $rc
    local answers=$1; shift
    printf '%b' "$answers" > "$tmp/answers"
    rm -rf "$tmp/logs"
    rc=0
    out=$(env PATH="$tmp/bin:$PATH" "${CLUSTER_ENV[@]}" PVE_FW_DIR="$tmp/fw" \
              OSR_UPGRADE_LOG_DIR="$tmp/logs" OSR_UPGRADE_LOCK="$tmp/lock" HEALTH_TIMEOUT=0 POLL_INTERVAL=0 \
              OSR_UPGRADE_TTY="${OSR_UPGRADE_TTY:-$tmp/no-tty}" \
              ${answers:+OSR_UPGRADE_ANSWERS="$tmp/answers"} bash "$TOOL" "$@" 2>&1) || rc=$?
}
summary_line() { grep -E "^$1 +$2 " "$tmp"/logs/*/summary.txt 2>/dev/null | awk '{ print $4 }'; }

describe 'discovery'
reset_mock
conf 260 'ai;osr-target;something-new'; state 260 x
run_tool '' --list
assert_eq '--list exits 0' 0 "$rc"
assert_contains 'shows repository check before discovery' 'Status: Checking repository files and line endings ...' "$out"
assert_contains 'shows CT discovery progress' 'Status: Checking CT 251 for hcom ...' "$out"
assert_contains 'finds ollama' $'ollama\t252' "$out"
assert_contains 'finds strata' $'strata\t251' "$out"
assert_contains 'leaves unknown targets alone' 'CT 260 is tagged osr-target but names no target' "$out"
assert_contains 'says there is no router' 'No router CT' "$out"
run_tool '' --list --only strata
assert_not_contains '--only filters' $'ollama\t' "$out"
run_tool '' --list --skip 251
assert_not_contains '--skip filters by CT ID' $'strata\t' "$out"

describe 'strata-avx'
reset_mock
conf 253 'ai;ai-model;osr-target;strata-avx'; state 253 strata
run_tool '' --yes --only strata-avx --pinned
assert_eq 'its upgrade succeeds' 0 "$rc"
assert_file_contains 'with its own installer, not Strata'"'"'s' \
  "push 253 $ROOT/targets/strata-avx/install-target.sh /root/strata-target-deploy/install-target.sh --perms 0755" "$tmp/mock/pct.log"
assert_file_contains 'run in its CT' 'INSTALL 253 env bash /root/strata-target-deploy/install-target.sh --upgrade' "$tmp/mock/installs.log"
assert_not_contains 'and the Strata CT is left alone' 'INSTALL 251' "$(cat "$tmp/mock/installs.log")"

describe 'dry run'
reset_mock
run_tool '' --dry-run
assert_eq '--dry-run exits 0' 0 "$rc"
assert_contains 'shows upstream lookup progress' 'Status: Looking up pinned and latest releases for ollama ...' "$out"
assert_contains 'shows installed version progress' 'Status: Reading installed release from ollama CT 252 ...' "$out"
assert_contains 'shows per-CT plan preparation' 'Status: Preparing strata CT 251 ...' "$out"
plan=$(sed -n '/==== Plan ====/,$p' <<< "$out")
assert_contains 'plans the upgrade' 'install-target.sh --upgrade' "$plan"
[[ $(grep -n '^ollama' <<< "$plan" | cut -d: -f1) -lt $(grep -n '^strata' <<< "$plan" | cut -d: -f1) ]] &&
    _pass 'ollama before strata' || _fail 'ollama before strata' 'TARGET_ORDER' "$plan"
assert_eq 'changes nothing' '' "$(grep -E '^[^ ]+ (snapshot|push) | -- env ' "$tmp/mock/pct.log")"

describe 'successful upgrade'
reset_mock
run_tool 'y\n' --only strata --pinned
assert_eq 'exits 0' 0 "$rc"
assert_eq 'strata upgraded' upgraded "$(summary_line strata 251)"
assert_file_contains 'pushes the installer' "push 251 $ROOT/targets/strata/install-target.sh /root/strata-target-deploy/install-target.sh --perms 0755" "$tmp/mock/pct.log"
assert_file_contains 'pushes the unit' 'strata.service --perms 0644' "$tmp/mock/pct.log"
assert_file_contains 'pushes the family catalog' "push 251 $ROOT/targets/strata/families.sh /root/strata-target-deploy/families.sh" "$tmp/mock/pct.log"
assert_file_contains 'runs --upgrade' 'install-target.sh --upgrade' "$tmp/mock/installs.log"
assert_file_contains 'takes a snapshot' 'snapshot 251 osr-upg-' "$tmp/mock/pct.log"
assert_file_contains 'drops it afterwards' 'delsnapshot 251 osr-upg-' "$tmp/mock/pct.log"

describe 'a llama.cpp target without the monitor dashboard gets it'
llama_dashboard() {  # llama_dashboard STATE [http]: what the probe finds after the upgrade
    printf 'dashboard=present\ndashboard_port=8082\ndashboard_state=%s\n%s' "$1" "${2:+dashboard_http=ok$'\n'}" > "$tmp/mock/253.dashboard-after"
}
llama_note() { grep '^llamacpp' "$tmp"/logs/*/summary.txt; }
reset_mock
conf 253 'ai;ai-model;osr-target;llamacpp'; state 253 llama-server llama-ollama-bridge
echo dashboard=missing > "$tmp/mock/253.dashboard"
run_tool '' --dry-run --only llamacpp
assert_contains 'the plan says it adds the dashboard' 'adds the llama.cpp monitor dashboard (TCP 8082)' "$out"
llama_dashboard active http
run_tool 'y\n' --only llamacpp --pinned
assert_eq 'upgraded' upgraded "$(summary_line llamacpp 253)"
assert_file_contains 'pushes the dashboard service' "push 253 $ROOT/targets/llamacpp/dashboard.py /root/llama-target-deploy/dashboard.py --perms 0755" "$tmp/mock/pct.log"
assert_file_contains 'its page' "push 253 $ROOT/targets/llamacpp/monitor.html /root/llama-target-deploy/monitor.html --perms 0644" "$tmp/mock/pct.log"
assert_file_contains 'and its unit' "push 253 $ROOT/targets/llamacpp/llama-dashboard.service /root/llama-target-deploy/llama-dashboard.service --perms 0644" "$tmp/mock/pct.log"
assert_file_contains 'through install-target.sh --upgrade' 'INSTALL 253 env bash /root/llama-target-deploy/install-target.sh --upgrade' "$tmp/mock/installs.log"
assert_contains 'the summary gives its address' 'monitor dashboard added: http://10.0.0.3:8082/' "$(llama_note)"
reset_mock; conf 253 'ai;ai-model;osr-target;llamacpp'; state 253 llama-server llama-ollama-bridge
echo dashboard=missing > "$tmp/mock/253.dashboard"; llama_dashboard inactive
run_tool 'y\n' --only llamacpp --pinned
assert_contains 'stopped services: it starts with them' "monitor dashboard added (TCP 8082); it starts with the target's services" "$(llama_note)"
reset_mock; conf 253 'ai;ai-model;osr-target;llamacpp'; state 253 llama-server llama-ollama-bridge
echo dashboard=missing > "$tmp/mock/253.dashboard"; llama_dashboard failed
run_tool 'y\n' --only llamacpp --pinned
assert_eq 'a failing dashboard does not fail the upgrade' upgraded "$(summary_line llamacpp 253)"
assert_contains 'but the summary says so' 'monitor dashboard added but not answering on TCP 8082 (failed); see journalctl -u llama-dashboard' "$(llama_note)"
reset_mock; conf 253 'ai;ai-model;osr-target;llamacpp'; state 253 llama-server llama-ollama-bridge
echo dashboard=missing > "$tmp/mock/253.dashboard"
run_tool 'y\n' --only llamacpp --pinned
assert_contains 'still missing afterwards is reported' 'the monitor dashboard was not installed; see the log' "$(llama_note)"
reset_mock; conf 253 'ai;ai-model;osr-target;llamacpp'; state 253 llama-server llama-ollama-bridge llama-dashboard
run_tool '' --dry-run --only llamacpp
assert_not_contains 'one that has it is not announced' 'monitor dashboard' "$out"
run_tool 'y\n' --only llamacpp --pinned
assert_not_contains 'nor noted in the summary' 'dashboard' "$(llama_note)"
reset_mock; conf 253 'ai;ai-model;osr-target;llamacpp'; state 253 llama-server llama-ollama-bridge
echo dashboard=missing > "$tmp/mock/253.dashboard"; llama_dashboard active http
touch "$tmp/mock/253.stopped"
run_tool 'y\n' --only llamacpp --include-stopped --pinned
assert_contains 'a CT started for the run is looked at too' 'monitor dashboard added: http://10.0.0.3:8082/' "$(llama_note)"
unset -f llama_dashboard llama_note

describe 'unchanged target'
reset_mock
echo nothing > "$tmp/mock/251.upgrade"
run_tool 'y\n' --only strata --pinned
assert_eq 'reported current' current "$(summary_line strata 251)"

describe 'broken by the upgrade: roll back'
reset_mock
echo break > "$tmp/mock/252.upgrade"
run_tool 'y\nb\n' --pinned
assert_eq 'exits 1' 1 "$rc"
assert_contains 'names what broke' 'service ollama is no longer active' "$out"
assert_file_contains 'rolls back' 'rollback 252 osr-upg-' "$tmp/mock/pct.log"
assert_eq 'ollama rolled back' rolled-back "$(summary_line ollama 252)"
assert_eq 'continues with strata' upgraded "$(summary_line strata 251)"

describe 'broken by the upgrade: skip'
reset_mock
echo break > "$tmp/mock/252.upgrade"
run_tool 'y\ns\n' --pinned
assert_eq 'ollama left broken' broken "$(summary_line ollama 252)"
assert_contains 'keeps the snapshot' 'snapshot osr-upg-' "$(grep '^ollama' "$tmp"/logs/*/summary.txt)"
assert_eq 'snapshot not deleted' '' "$(grep 'delsnapshot 252' "$tmp/mock/pct.log")"
assert_eq 'continues with strata' upgraded "$(summary_line strata 251)"
reset_mock
echo fail-break > "$tmp/mock/252.upgrade"
run_tool 'y\ns\n' --pinned
line=$(grep '^ollama' "$tmp"/logs/*/summary.txt)
assert_contains 'failed and broken: the exit status is in the summary' 'exit 1' "$line"
assert_contains 'and the snapshot recovery command' 'pct rollback 252 osr-upg-' "$line"
assert_contains 'and the snapshot removal command' 'pct delsnapshot 252 osr-upg-' "$line"

describe 'failed upgrade that rolled itself back'
reset_mock
echo fail > "$tmp/mock/252.upgrade"
run_tool 'y\n\n' --pinned
assert_contains 'says the checks still pass' 'Everything that worked before still passes the checks' "$out"
assert_eq 'default is skip' skipped "$(summary_line ollama 252)"
assert_eq 'its snapshot is kept' '' "$(grep 'delsnapshot 252' "$tmp/mock/pct.log")"
line=$(grep '^ollama' "$tmp"/logs/*/summary.txt)
assert_contains 'the summary says how to roll back' 'pct rollback 252 osr-upg-' "$line"
assert_contains 'and how to drop the snapshot' 'pct delsnapshot 252 osr-upg-' "$line"
assert_contains 'with the exit status' 'exit 1' "$line"
assert_not_contains 'without claiming the old version runs' 'previous version still works' "$line"

describe 'retry'
reset_mock
echo fail > "$tmp/mock/252.upgrade"
run_tool 'y\nr\ns\n' --pinned
assert_eq 'runs the upgrade twice' 2 "$(grep -c '^INSTALL 252' "$tmp/mock/installs.log")"

describe 'abort'
reset_mock
echo fail-break > "$tmp/mock/252.upgrade"
run_tool 'y\na\n' --pinned
assert_eq 'ollama broken' broken "$(summary_line ollama 252)"
assert_eq 'strata not run' not-run "$(summary_line strata 251)"
assert_eq 'strata untouched' '' "$(grep '^INSTALL 251' "$tmp/mock/installs.log" 2>/dev/null)"
line=$(grep '^ollama' "$tmp"/logs/*/summary.txt)
assert_contains 'the aborted one gives its exit status' 'failed (exit 1)' "$line"
assert_contains 'and how to roll back' 'pct rollback 252 osr-upg-' "$line"
assert_contains 'and how to drop the snapshot' 'pct delsnapshot 252 osr-upg-' "$line"

describe 'unattended'
reset_mock
echo break > "$tmp/mock/252.upgrade"
run_tool '' --yes
assert_eq 'rolls back by default' rolled-back "$(summary_line ollama 252)"
reset_mock
echo break > "$tmp/mock/252.upgrade"
run_tool '' --yes --on-failure abort
assert_eq '--on-failure abort stops' not-run "$(summary_line strata 251)"

describe 'snapshots'
reset_mock
touch "$tmp/mock/251.nosnap"
run_tool '' --yes --only strata
assert_eq 'upgrades without one when it cannot' upgraded "$(summary_line strata 251)"
run_tool '' --yes --only strata --require-snapshot
assert_eq '--require-snapshot skips' skipped "$(summary_line strata 251)"
reset_mock
run_tool '' --yes --only strata --no-snapshot
assert_eq '--no-snapshot takes none' '' "$(grep snapshot "$tmp/mock/pct.log")"

describe 'stopped CTs'
reset_mock
touch "$tmp/mock/252.stopped"
run_tool '' --yes
assert_eq 'stopped CT left alone' not-run "$(summary_line ollama 252)"
assert_eq 'not upgraded' '' "$(grep '^INSTALL 252' "$tmp/mock/installs.log" 2>/dev/null)"

describe 'Open Terminal keeps its port'
reset_mock
conf 270 'ai;ai-tools;osr-target;open-terminal'; state 270 open-terminal
echo 8123 > "$tmp/mock/270.port"
run_tool '' --yes --only open-terminal
assert_file_contains 'passes the recorded port' 'OPEN_TERMINAL_PORT=8123 bash /root/open-terminal-deploy/install-target.sh' "$tmp/mock/installs.log"
assert_eq 'without --upgrade' '' "$(grep -- '--upgrade' "$tmp/mock/installs.log")"
assert_eq 'no router CT: Open WebUI is not touched' '' "$(grep WEBUI_ACCESS "$tmp/mock/installs.log")"

describe 'Open Terminal is enabled for all Open WebUI users'
reset_mock
conf 280 'ai;ai-tools;osr-router;openwebui'; state 280 osr-router open-webui
conf 270 'ai;ai-tools;osr-target;open-terminal'; state 270 open-terminal
echo good-token > "$tmp/mock/webui-token"
OPENWEBUI_ADMIN_TOKEN=good-token run_tool '' --dry-run --only open-terminal
assert_contains 'the plan says so' 'enable its Open WebUI connection for all users' "$out"
OPENWEBUI_ADMIN_TOKEN=good-token run_tool '' --yes --only open-terminal
assert_eq 'the upgrade succeeds' upgraded "$(summary_line open-terminal 270)"
assert_file_contains 'its connection in the router CT, by ID' \
    'WEBUI_ACCESS 280 python3 /root/.osr-open-terminal-access.py --access-only --access all --webui-url http://127.0.0.1:8080 --id open-terminal-lxc-270 --admin-token-file - token=good-token' "$tmp/mock/installs.log"
assert_ok 'after the terminal was upgraded' test "$(grep -n '^INSTALL 270' "$tmp/mock/installs.log" | cut -d: -f1)" -lt "$(grep -n '^WEBUI_ACCESS' "$tmp/mock/installs.log" | cut -d: -f1)"
assert_ok 'with the repository script' cmp -s "$ROOT/targets/open-terminal/integrate-webui.py" "$tmp/mock/pushed-280-.osr-open-terminal-access.py"
assert_not_contains 'the token is on no command line' 'good-token' "$(cat "$tmp/mock/pct.log")"
rm -f "$tmp/mock/installs.log"
run_tool '' --yes --only open-terminal
assert_eq 'without a token the terminal is still upgraded' upgraded "$(summary_line open-terminal 270)"
assert_file_contains 'by its installer' 'INSTALL 270' "$tmp/mock/installs.log"
assert_eq 'and Open WebUI is left alone' '' "$(grep WEBUI_ACCESS "$tmp/mock/installs.log")"
assert_contains 'which the plan says' 'its Open WebUI access is not changed: set OPENWEBUI_ADMIN_TOKEN' "$out"
assert_not_contains 'instead of promising it' 'enable its Open WebUI connection for all users' "$out"
rm -f "$tmp/mock/installs.log"
echo keep > "$tmp/mock/270.access"
OPENWEBUI_ADMIN_TOKEN=good-token run_tool '' --yes --only open-terminal
assert_eq 'a recorded keep leaves the access alone' '' "$(grep WEBUI_ACCESS "$tmp/mock/installs.log")"
assert_not_contains 'and the plan does not mention it' 'for all users' "$out"
OPENWEBUI_ADMIN_TOKEN=good-token OPEN_TERMINAL_WEBUI_ACCESS=all run_tool '' --yes --only open-terminal
assert_file_contains 'unless all is given for this run' 'WEBUI_ACCESS 280' "$tmp/mock/installs.log"
rm -f "$tmp/mock/installs.log" "$tmp/mock/270.access"
OPENWEBUI_ADMIN_TOKEN=good-token OPEN_TERMINAL_WEBUI_ACCESS=keep run_tool '' --yes --only open-terminal
assert_eq 'keep can be given for a run too' '' "$(grep WEBUI_ACCESS "$tmp/mock/installs.log")"
touch "$tmp/mock/access-fails"
OPENWEBUI_ADMIN_TOKEN=good-token run_tool '' --yes --only open-terminal --no-snapshot
assert_ne 'a refused change is a failure, not silence' upgraded "$(summary_line open-terminal 270)"
assert_contains 'and is named' 'enabling it for all Open WebUI users failed' "$(cat "$tmp"/logs/*/* 2>/dev/null; echo "$out")"
rm -f "$tmp/mock/access-fails"

describe 'router, Open WebUI and hcom are found'
reset_mock
conf 280 'ai;ai-tools;osr-router;openwebui'; state 280 osr-router open-webui
echo 0.11.0 > "$tmp/mock/280.webui"; echo 0.11.0 > "$tmp/mock/280.ctpin"
conf 282 'ai;ai-tools;osr-target;hermes'; state 282 hermes-gateway
printf 'target=hermes\nnative=false\n' > "$tmp/mock/282.hcom"
conf 290 'ai;ai-tools;osr-target;mqtt'; state 290 mosquitto
printf 'target=observer\nnative=false\n' > "$tmp/mock/290.hcom"
run_tool '' --list
assert_contains 'router first' $'router\t280' "$(grep -v '^Status: ' <<< "$out" | head -n 3)"   # progress lines go to stderr
assert_contains 'hcom in the agent' $'hcom\t282\tpve1\ttarget=hermes' "$out"
[[ $(grep -n $'^hcom\t290' <<< "$out" | cut -d: -f1) -gt $(grep -n $'^hcom\t282' <<< "$out" | cut -d: -f1) ]] &&
    _pass 'observer after the agents' || _fail 'observer after the agents' 'observer last' "$out"
assert_not_contains '--list leaves hcom tags alone' 'hcom' "$(sed -n 's/^tags: //p' "$tmp/nodes/pve1/lxc/282.conf")"
conf 291 'hcom'; state 291 osr-hcom-relay
printf 'target=opencode\nnative=false\n' > "$tmp/mock/291.hcom"
run_tool '' --list --only hcom
assert_contains 'hcom tag finds a CT without other target tags' $'hcom\t291\tpve1\ttarget=opencode' "$out"
rm "$tmp/nodes/pve1/lxc/291.conf"
# --only probes for hcom just the CTs whose hcom item it can select.
hcom_checked() { sed -n 's/^Status: Checking CT \([0-9]*\) for hcom .*/\1/p' <<< "$out" | paste -sd' ' -; }
: > "$tmp/mock/pct.log"
run_tool '' --list --only strata
assert_eq '--only a target checks no CT for hcom' '' "$(hcom_checked)"
assert_not_contains 'and runs no hcom probe' 'osr-hcom-relay' "$(cat "$tmp/mock/pct.log")"
assert_contains 'and still finds the target' $'strata\t251' "$out"
run_tool '' --list --only hermes@282
assert_eq '--only name@ID of a target checks no CT for hcom' '' "$(hcom_checked)"
run_tool '' --list --only strata,282
assert_eq '--only a CT ID checks that CT for hcom' 282 "$(hcom_checked)"
assert_contains 'and finds its hcom' $'hcom\t282' "$out"
run_tool '' --list --only hcom@290
assert_eq '--only hcom@ID checks that CT' 290 "$(hcom_checked)"
assert_contains 'and finds its observer' $'hcom\t290' "$out"
run_tool '' --list --only hcom
assert_eq '--only hcom checks every CT' '251 252 280 282 290' "$(hcom_checked)"
run_tool '' --list --skip hcom
assert_eq '--skip leaves the search complete' '251 252 280 282 290' "$(hcom_checked)"
run_tool '' --dry-run --only hcom
assert_not_contains '--dry-run leaves hcom tags alone' 'hcom' "$(sed -n 's/^tags: //p' "$tmp/nodes/pve1/lxc/282.conf")"
run_tool '' --yes --only strata --pinned
assert_not_contains '--only a target leaves other CTs alone' ' set 282 --tags' "$(cat "$tmp/mock/pct.log")"
only_strata=(--yes --skip 'router,open-webui,ollama,hermes,mqtt,hcom' --pinned)   # a full search
run_tool '' "${only_strata[@]}"
assert_contains 'an actual run tags a detected agent' 'tags: ai;ai-tools;osr-target;hermes;hcom' "$(cat "$tmp/nodes/pve1/lxc/282.conf")"
assert_contains 'an actual run tags a detected observer' 'tags: ai;ai-tools;osr-target;mqtt;hcom' "$(cat "$tmp/nodes/pve1/lxc/290.conf")"
tag_sets=$(grep -c ' set \(282\|290\) --tags' "$tmp/mock/pct.log")
run_tool '' "${only_strata[@]}"
assert_eq 'a later run does not set the hcom tags again' "$tag_sets" "$(grep -c ' set \(282\|290\) --tags' "$tmp/mock/pct.log")"
run_tool '' --dry-run --skip router
assert_contains 'Open WebUI moves to the pin' "set-webui-version $(sed -n 's/^open-webui==//p' "$ROOT/services/open-webui/requirements.txt")" "$out"
assert_contains 'hcom uses the one broker' 'broker CT 290' "$out"
echo 99.0.0 > "$tmp/mock/280.webui"
run_tool '' --dry-run --skip router
assert_contains 'never downgrades Open WebUI' 'keeps Open WebUI 99.0.0' "$out"
rm "$tmp/nodes/pve1/lxc/290.conf"
run_tool '' --dry-run --skip router
assert_contains 'hcom needs a broker' 'set MQTT_CT_ID' "$out"

# Functions called directly, with the mocked pct on PATH.
in_tool() {
    ( export PATH="$tmp/bin:$PATH" "${CLUSTER_ENV[@]}" PVE_FW_DIR="$tmp/fw" \
             OSR_UPGRADE_TTY="${OSR_UPGRADE_TTY:-$tmp/no-tty}"
      # shellcheck disable=SC1090
      source "$TOOL"; set +u
      RUN_DIR=$tmp/run; mkdir -p "$RUN_DIR"
      setup_cluster
      # shellcheck disable=SC2034  # read by the sourced functions
      DRY_RUN=false INTERACTIVE=false KEEP_PINS=false ROUTER_CT=280 REPO_REV=test
      "$@" )
}

describe 'router units with their pre-rename names count as the renamed ones'
reset_mock
state_of() { add_item "$1" "$2" "${3:-}"; collect_state 0; }
conf 280 'ai;ai-tools;osr-router;openwebui'; state 280 ollama-router ollama-monitor litellm-proxy open-webui
before=$(in_tool state_of router 280 | grep '^unit:' | LC_ALL=C sort)
assert_contains 'ollama-router counts as osr-router' 'unit:osr-router' "$before"
assert_contains 'ollama-monitor counts as osr-monitor' 'unit:osr-monitor' "$before"
assert_not_contains 'the old name is not reported' 'unit:ollama-' "$before"
state 280 osr-router osr-monitor litellm-proxy open-webui
after=$(in_tool state_of router 280 | grep '^unit:' | LC_ALL=C sort)
assert_eq 'so renaming the units in an upgrade loses nothing' "$before" "$after"
state 280 litellm-proxy open-webui
assert_not_contains 'neither name active: not reported' 'unit:osr-router' "$(in_tool state_of router 280)"

describe 'servers started from a workspace or by an agent are not checked'
reset_mock
listen() { local id=$1 p; shift; for p in "$@"; do echo "ss: LISTEN 0 128 127.0.0.1:$p 0.0.0.0:*"; done >> "$tmp/mock/$id.state"; }
ports_of() { in_tool state_of "$1" "$2" | sed -n 's/^port://p' | LC_ALL=C sort -n | paste -sd' ' -; }
conf 283 'ai;ai-tools;osr-target;open-terminal'
state 283 open-terminal-gateway open-terminal-spawner; listen 283 8000 8123 8888 20000
assert_eq 'no recorded port: the default gateway port' '22 8000' "$(ports_of open-terminal 283)"
echo 8123 > "$tmp/mock/283.port"
assert_eq 'the recorded gateway port, not a workspace server on 8888' '22 8123' "$(ports_of open-terminal 283)"
state 283 open-terminal-gateway open-terminal-spawner
assert_eq 'a gateway that stopped listening is still noticed' '22' "$(ports_of open-terminal 283)"
conf 285 'ai;ai-tools;osr-target;hermes'
state 285 hermes-gateway; listen 285 8642 8765 8888 9119
assert_eq "Hermes: its own ports, not a server its agent started" '22 8642 8765 9119' "$(ports_of hermes 285)"
echo HERMES_API_PORT=8700 > "$tmp/mock/285.ports"; listen 285 8700
assert_eq 'and its recorded API port' '22 8700 8765 9119' "$(ports_of hermes 285)"
assert_eq 'an hcom item follows its agent' '22 8700 8765 9119' \
    "$(in_tool state_of hcom 285 target=hermes | sed -n 's/^port://p' | LC_ALL=C sort -n | paste -sd' ' -)"
state 286 openclaw-gateway; listen 286 8765 8888 18789
assert_eq 'OpenClaw' '22 8765 18789' "$(ports_of openclaw 286)"
state 287 opencode; listen 287 4096 4097 8765 8888
assert_eq 'OpenCode' '22 4096 4097 8765' "$(ports_of opencode 287)"
state 289 pithagoras; listen 289 4100 4101 8765 8888
assert_eq 'Pithagoras' '22 4100 4101 8765' "$(ports_of pithagoras 289)"
state 285 vibe-api; listen 285 4111 8765 8888
assert_eq 'Vibe' '22 4111 8765' "$(ports_of vibe 285)"
state 288 deepseek-harness; listen 288 3080 3081 8888
echo DSH_API_PORT=3082 > "$tmp/mock/288.ports"; listen 288 3082
assert_eq 'DeepSeek Harness' '22 3080 3082' "$(ports_of deepseek-harness 288)"
state 284 ollama; listen 284 8888 20000 40000
assert_eq 'other targets: every port below 32768, as before' '22 8888 20000' "$(ports_of ollama 284)"

describe 'hcom checks its bus socket as well as its services'
reset_mock
conf 282 'ai;ai-tools;osr-target;hermes;hcom'
state 282 osr-hcom-relay osr-hcom-bus.socket hermes-gateway
before=$(in_tool state_of hcom 282 target=hermes | grep '^unit:' | LC_ALL=C sort)
assert_contains 'an active bus socket is recorded' 'unit:osr-hcom-bus.socket' "$before"
sed -i '/^unit:osr-hcom-bus.socket$/d' "$tmp/mock/282.state"
after=$(in_tool state_of hcom 282 target=hermes | grep '^unit:' | LC_ALL=C sort)
assert_not_contains 'a stopped bus socket is missing' 'unit:osr-hcom-bus.socket' "$after"
assert_contains 'the missing socket is reported' 'socket osr-hcom-bus.socket is no longer active' \
    "$(in_tool describe_missing <<< unit:osr-hcom-bus.socket)"
state 281 deepseek-harness deepseek-harness-api deepseek-harness-acp.socket
before=$(in_tool state_of deepseek-harness 281 | grep '^unit:' | LC_ALL=C sort)
assert_contains 'an active Harness ACP socket is recorded' 'unit:deepseek-harness-acp.socket' "$before"
sed -i '/^unit:deepseek-harness-acp.socket$/d' "$tmp/mock/281.state"
after=$(in_tool state_of deepseek-harness 281 | grep '^unit:' | LC_ALL=C sort)
assert_not_contains 'a stopped Harness ACP socket is missing' 'unit:deepseek-harness-acp.socket' "$after"

describe 'MQTT settings are read back from the broker'
reset_mock
printf 'hostname: mqtt\n' > "$tmp/nodes/pve1/lxc/290.conf"
printf '[RULES]\nIN ACCEPT -source 10.0.0.0/24 -p tcp -dport 8883 -log nolog # osr-hcom-mqtt\n' > "$tmp/fw/290.fw"
touch "$tmp/mock/290.tls"
settings=$(in_tool mqtt_env 290 "$tmp/run/mqtt-290")
assert_contains 'client CIDR from the firewall' 'MQTT_CLIENT_CIDR=10.0.0.0/24' "$settings"
assert_contains 'address from net0' 'IP_CIDR=10.0.0.40/24' "$settings"
assert_contains 'gateway from net0' 'GATEWAY=10.0.0.1' "$settings"
assert_contains 'host from the bundle' 'MQTT_HOST=broker.lan' "$settings"
assert_contains 'port from the bundle' 'MQTT_PORT=8883' "$settings"
assert_contains 'TLS files handed back' "MQTT_TLS_KEY_FILE=$tmp/run/mqtt-290/tls.key" "$settings"
rm "$tmp/fw/290.fw"
assert_fail 'refuses without its firewall rule' in_tool mqtt_env 290 "$tmp/run/mqtt-290"

describe 'pinned releases'
pin_case() {
    # shellcheck disable=SC2034  # read by decide_pin
    KEEP_PINS=${2:-false}
    add_item deepseek-harness 281
    decide_pin 0 DSH_VERSION "$1" 0.3.0-rc.4
    echo "${I_INFO[0]}|${I_NOTE[0]}"
}
pin_result() { in_tool pin_case "$@"; }
assert_contains 'moves an older pin' 'DSH_VERSION=0.3.0-rc.4' "$(pin_result 0.2.0)"
assert_contains 'keeps latest' 'keeps DSH_VERSION=latest' "$(pin_result latest)"
assert_contains '--keep-pins keeps it' 'keeps DSH_VERSION=0.2.0' "$(pin_result 0.2.0 true)"
assert_eq 'nothing when already pinned' '|' "$(pin_result 0.3.0-rc.4)"
assert_contains 'never downgrades' 'newer than the pin' "$(pin_result 0.4.0)"
assert_contains 'a final release is newer than its rc' 'newer than the pin' "$(pin_result 0.3.0)"
assert_contains 'an older rc moves' 'DSH_VERSION=0.3.0-rc.4' "$(pin_result 0.3.0-rc.3)"
pinned_no_prompt_case() {
    # shellcheck disable=SC2034  # read by decide_pin
    INTERACTIVE=true PINNED_ONLY=true DRY_RUN=${1:-false}
    ask_yes() { echo ASKED; return 1; }
    add_item deepseek-harness 281
    decide_pin 0 DSH_VERSION 0.2.0 0.3.0-rc.4
    echo "${I_INFO[0]}|${I_NOTE[0]}"
}
assert_eq '--pinned moves an older CT pin without asking' ' DSH_VERSION=0.3.0-rc.4|0.2.0 -> 0.3.0-rc.4' "$(in_tool pinned_no_prompt_case)"
assert_eq '--dry-run --pinned plans the pin without a question' ' DSH_VERSION=0.3.0-rc.4|0.2.0 -> 0.3.0-rc.4' "$(in_tool pinned_no_prompt_case true)"
opencode_pin_case() {
    add_item opencode 284
    decide_pin 0 OPENCODE_VERSION "$1" 2.6.6
    echo "${I_INFO[0]}|${I_NOTE[0]}"
}
assert_contains 'an older OpenCode pin moves' 'OPENCODE_VERSION=2.6.6' "$(in_tool opencode_pin_case 2.2.7)"
assert_contains 'OpenCode on latest stays there' 'keeps OPENCODE_VERSION=latest' "$(in_tool opencode_pin_case latest)"
pithagoras_pin_case() {
    add_item pithagoras 284
    decide_pin 0 PITHAGORAS_VERSION "$1" 0.3.0
    echo "${I_INFO[0]}|${I_NOTE[0]}"
}
assert_contains 'an older Pithagoras pin moves' 'PITHAGORAS_VERSION=0.3.0' "$(in_tool pithagoras_pin_case 0.2.0)"
vibe_pin_case() {
    add_item vibe 284
    decide_pin 0 VIBE_VERSION "$1" 3.2.10
    echo "${I_INFO[0]}|${I_NOTE[0]}"
}
assert_contains 'an older Vibe pin moves' 'VIBE_VERSION=3.2.10' "$(in_tool vibe_pin_case 3.2.9)"
assert_contains 'Vibe on latest stays there' 'keeps VIBE_VERSION=latest' "$(in_tool vibe_pin_case latest)"
latest_pin_case() {  # latest_pin_case RECORDED KEEP_PINS: the latest upstream 0.3.0 was chosen
    # shellcheck disable=SC2034  # read by decide_pin
    KEEP_PINS=${2:-false}
    add_item deepseek-harness 281
    decide_pin 0 DSH_VERSION "$1" 0.3.0-rc.4 0.3.0
    echo "${I_INFO[0]}|${I_NOTE[0]}"
}
assert_eq 'the chosen latest replaces the pin, unasked' ' DSH_VERSION=0.3.0|0.3.0-rc.4 -> 0.3.0 (latest upstream)' "$(in_tool latest_pin_case 0.3.0-rc.4)"
assert_contains 'and an older pin of your own' 'DSH_VERSION=0.3.0' "$(in_tool latest_pin_case 0.2.0)"
assert_contains 'but not with --keep-pins' 'keeps DSH_VERSION=0.2.0 (--keep-pins)' "$(in_tool latest_pin_case 0.2.0 true)"
assert_contains 'a channel stays' 'keeps DSH_VERSION=latest' "$(in_tool latest_pin_case latest)"
assert_contains 'a newer release stays' 'newer than the latest upstream 0.3.0' "$(in_tool latest_pin_case 0.4.0)"
assert_eq 'nothing when already there' '|' "$(in_tool latest_pin_case 0.3.0)"

describe 'versions: installed and upstream releases shown beside the pin, asked, and given to the installer'
ollama_pin=$(sed -n 's/^readonly OLLAMA_DEFAULT_VERSION=//p' "$ROOT/targets/ollama/install-target.sh")
strata_pin=$(sed -n 's/^STRATA_DEFAULT_COMMIT=//p' "$ROOT/targets/strata/install-target.sh")
strata_tip=$(printf 'c%.0s' {1..40})
upstream_fixtures() {
    upstream 'https://api.github.com/repos/ollama/ollama/releases?per_page=50' \
        '[{"tag_name": "v99.1.0-rc1", "prerelease": true}, {"tag_name": "v99.0.0"}, {"tag_name": "v9.9.9"}, {"tag_name": "v100.0.0", "draft": true}]'
    upstream https://api.github.com/repos/Niko1221/Strata/commits/main "$strata_tip"
}
reset_mock; upstream_fixtures
echo 0.30.0 > "$tmp/mock/252.installed"
printf 'e%.0s' {1..40} > "$tmp/mock/251.installed"
run_tool '' --dry-run
table=$(sed -n '/==== Versions ====/,/==== Plan ====/p' <<< "$out")
assert_contains 'the table has an installed column' "$(printf '%-18s %-6s %-22s %-22s %-17s %s' COMPONENT CT INSTALLED PINNED STATUS 'LATEST UPSTREAM')" "$table"
assert_contains 'Ollama: installed, the pin and the newest release (no pre-release or draft)' "$(printf '%-18s %-6s %-22s %-22s %-17s %s' ollama 252 0.30.0 "${ollama_pin#v}" 'update available' 99.0.0)" "$table"
assert_contains 'Strata: the installed commit (shortened), the pinned commit and the tip of main' "$(printf '%-18s %-6s %-22s %-22s %-17s %s' strata 251 "$(printf 'e%.0s' {1..12})" "${strata_pin:0:12}" 'update available' "main @ ${strata_tip:0:12}")" "$table"
rm "$tmp/mock/252.installed"; echo 'not a version; rm -rf /' > "$tmp/mock/251.installed"
run_tool '' --dry-run
table=$(sed -n '/==== Versions ====/,/==== Plan ====/p' <<< "$out")
assert_contains 'nothing recorded: ?' "$(printf '%-18s %-6s %-22s' ollama 252 '?')" "$table"
assert_contains 'and anything that is not a version is not shown' "$(printf '%-18s %-6s %-22s' strata 251 '?')" "$table"
assert_not_contains 'a dry run plans the pins' 'latest upstream)' "$(sed -n '/==== Plan ====/,$p' <<< "$out")"
reset_mock; upstream_fixtures
run_tool 'u\np\ny\n'
assert_eq 'asked, then upgraded' 0 "$rc"
assert_contains 'asks with latest as the default' "ollama: install the pinned ${ollama_pin#v} (P), upgrade to latest 99.0.0 (U), keep ? (K)? [p/U/k]" "$out"
assert_contains 'the plan shows the choice' 'install-target.sh --upgrade with OLLAMA_VERSION=v99.0.0 (latest upstream)' "$out"
assert_contains 'and warns it is untested' 'ollama: installing the latest upstream release 99.0.0, which this repository has not tested' "$out"
assert_file_contains 'the installer gets the latest' 'INSTALL 252 env OLLAMA_VERSION=v99.0.0 bash /root/ollama-target-deploy/install-target.sh --upgrade' "$tmp/mock/installs.log"
assert_eq 'the pinned one gets nothing' '' "$(grep '^INSTALL 251' "$tmp/mock/installs.log" | grep STRATA_COMMIT)"
reset_mock; upstream_fixtures
run_tool '\np\ny\n'
assert_eq 'Enter chooses latest when a newer release is available' upgraded "$(summary_line ollama 252)"
assert_file_contains 'the default latest reaches the installer' 'INSTALL 252 env OLLAMA_VERSION=v99.0.0 bash /root/ollama-target-deploy/install-target.sh --upgrade' "$tmp/mock/installs.log"
reset_mock; upstream_fixtures
run_tool '' --yes
assert_eq 'unattended: the pins, unasked' '' "$(grep -E 'OLLAMA_VERSION|STRATA_COMMIT' "$tmp/mock/installs.log")"
assert_not_contains 'and no question' ' (K)? [' "$out"
reset_mock; upstream_fixtures
run_tool '' --yes --latest strata
assert_file_contains '--latest names one' "INSTALL 251 env STRATA_COMMIT=$strata_tip bash" "$tmp/mock/installs.log"
assert_eq 'and only that one' '' "$(grep OLLAMA_VERSION "$tmp/mock/installs.log")"
reset_mock; upstream_fixtures
run_tool '' --dry-run --latest all
assert_contains '--latest all' 'with OLLAMA_VERSION=v99.0.0 (latest upstream)' "$out"
assert_contains 'every one' "with STRATA_COMMIT=$strata_tip (latest upstream)" "$out"
reset_mock; upstream_fixtures
run_tool 'y\n' --pinned
assert_eq '--pinned: no question either' '' "$(grep -E 'OLLAMA_VERSION|STRATA_COMMIT' "$tmp/mock/installs.log")"
assert_not_contains '--pinned asks nothing' ' (K)? [' "$out"
reset_mock
upstream 'https://api.github.com/repos/ollama/ollama/releases?per_page=50' "[{\"tag_name\": \"$ollama_pin\"}]"
run_tool 'u\ny\n' --only ollama
assert_contains 'a current pin is said so' '(the pin is current)' "$out"
assert_contains 'and still asks before upgrading' "ollama: upgrade to latest ${ollama_pin#v} (U), keep ? (K)? [U/k]" "$out"
assert_eq 'ollama upgraded on its pin' upgraded "$(summary_line ollama 252)"
echo "${ollama_pin#v}" > "$tmp/mock/252.installed"
run_tool 'k\ny\n' --only ollama
assert_contains 'the question says the CT is up to date' "ollama CT 252: installed ${ollama_pin#v} - up to date (pinned ${ollama_pin#v}, latest ${ollama_pin#v})" "$out"
assert_contains 'installed at the pin can still be kept' "ollama: re-apply its setup (R), keep ${ollama_pin#v} (K)? [R/k]" "$out"
assert_eq 'k skips an already pinned CT' kept "$(summary_line ollama 252)"
# k: keep what is installed, and skip every CT of that component.
reset_mock; upstream_fixtures
echo 0.30.0 > "$tmp/mock/252.installed"
run_tool 'k\np\ny\n'
assert_eq 'k: the run succeeds' 0 "$rc"
assert_contains 'the question starts with what is installed and that it is behind' "ollama CT 252: installed 0.30.0 - update available (pinned ${ollama_pin#v}, latest 99.0.0)" "$out"
assert_contains 'k shows what is kept' "ollama: install the pinned ${ollama_pin#v} (P), upgrade to latest 99.0.0 (U), keep 0.30.0 (K)? [p/U/k]" "$out"
assert_contains 'the plan says it is kept' 'kept: not upgraded: kept at 0.30.0 (K)' "$out"
assert_eq 'kept in the summary' kept "$(summary_line ollama 252)"
assert_eq 'not installed' '' "$(grep '^INSTALL 252' "$tmp/mock/installs.log")"
assert_file_contains 'the others still run' 'INSTALL 251 env bash /root/strata-target-deploy/install-target.sh --upgrade' "$tmp/mock/installs.log"
conf 254 'ai;ai-model;osr-target;ollama'; state 254 ollama; echo 0.31.0 > "$tmp/mock/254.installed"
run_tool 'k\np\ny\n'
assert_contains 'several CTs: each one'"'"'s version' 'keep 0.30.0 in CT 252, 0.31.0 in CT 254 (K)?' "$out"
assert_eq 'all of them kept' 'kept kept' "$(summary_line ollama 252) $(summary_line ollama 254)"
assert_eq 'and the run still succeeds' 0 "$rc"
# Enter keeps a CT already at latest, even though the repository pin is older.
reset_mock; upstream_fixtures
echo 99.0.0 > "$tmp/mock/252.installed"
run_tool '\n' --only ollama
assert_contains 'latest installed makes keep the default' "ollama: re-apply its setup (R), go back to the pinned ${ollama_pin#v} (P), keep 99.0.0 (K)? [r/p/K]" "$out"
assert_eq 'Enter keeps a current CT' kept "$(summary_line ollama 252)"
assert_eq 'a kept CT is not installed' '' "$(grep '^INSTALL 252' "$tmp/mock/installs.log")"
# If one of several CTs is behind, Enter still installs latest for the group.
conf 254 'ai;ai-model;osr-target;ollama'; state 254 ollama; echo 0.30.0 > "$tmp/mock/254.installed"
run_tool '\ny\n' --only ollama
assert_contains 'one older CT makes latest the default' '[p/U/k]' "$out"
assert_file_contains 'the older CT gets latest' 'INSTALL 254 env OLLAMA_VERSION=v99.0.0 bash' "$tmp/mock/installs.log"
# No newer upstream, but the pin would change the CT: p or k.
reset_mock
upstream 'https://api.github.com/repos/ollama/ollama/releases?per_page=50' "[{\"tag_name\": \"$ollama_pin\"}]"
echo 0.1.0 > "$tmp/mock/252.installed"
run_tool 'r\nk\ny\n' --only ollama
assert_contains 'the pin would change it: asked' "ollama: upgrade to latest ${ollama_pin#v} (U), keep 0.1.0 (K)? [U/k]" "$out"
assert_eq 'r is not an answer there; k is' kept "$(summary_line ollama 252)"
run_tool 'u\ny\n' --only ollama
assert_eq 'p upgrades it to the pin' upgraded "$(summary_line ollama 252)"
run_tool '' --yes --only ollama
assert_eq 'unattended: the pin, unasked' upgraded "$(summary_line ollama 252)"
echo 99.0.0 > "$tmp/mock/252.installed"
run_tool 'k\ny\n' --only ollama
assert_contains 'p on a newer Ollama is called going back' "ollama: go back to the pinned ${ollama_pin#v} (P), keep 99.0.0 (K)? [P/k]" "$out"
assert_eq 'k skips a newer installed CT' kept "$(summary_line ollama 252)"
echo 0.1.0 > "$tmp/mock/252.installed"
run_tool 'k\n' --dry-run --only ollama
assert_not_contains 'a dry run never asks' ' (K)? [' "$out"
assert_contains 'but says a run would' 'a run asks for each selected component' "$out"

describe 'every selected component can be kept before the plan'
choice_case() {
    INTERACTIVE=true DRY_RUN=${CHOICE_DRY_RUN:-false} PINNED_ONLY=${CHOICE_PINNED_ONLY:-false}
    INCLUDE_STOPPED=false UPDATE_HERMES=false LATEST=${CHOICE_LATEST:-}
    ct_running() { return 0; }
    installed_release() { echo 1.0.0; }
    latest_release() { return 1; }
    ask() { printf '%s\n' "$1" >&2; REPLY=${CHOICE_ANSWER:-$2}; }
    add_item "$1" 901
    [[ $1 != hcom ]] || add_item hcom 902
    decide_releases
    printf 'choice=%s results=%s\n' "${REL_CHOICE[$1]:-}" "${I_RESULT[*]}"
}
for target in router open-webui gitea mattermost llamacpp colibri openclaw mqtt hcom; do
    result=$(CHOICE_ANSWER=k tables choice_case "$target" 2>&1)
    assert_contains "$target asks before its upgrade" "$(tables component_label "$target"): " "$result"
    assert_contains "$target offers keep" 'keep 1.0.0' "$result"
    if [[ $target == hcom ]]; then
        assert_contains 'k keeps every hcom CT' 'choice=keep results=kept kept' "$result"
    else
        assert_contains "$target: k skips its CT" 'choice=keep results=kept' "$result"
    fi
done
for target in gitea mattermost openclaw; do
    result=$(CHOICE_ANSWER=r tables choice_case "$target" 2>&1)
    assert_contains "$target offers its setup step" 're-apply its setup (R), keep' "$result"
    assert_contains "$target: r proceeds" 'choice=pinned results=' "$result"
done
for target in basalt mqtt; do
    result=$(CHOICE_ANSWER=u tables choice_case "$target" 2>&1)
    assert_contains "$target, whose step installs the newest, calls it an upgrade" 'upgrade to latest (U), keep' "$result"
    assert_contains "$target: u proceeds" 'choice=pinned results=' "$result"
done
result=$(CHOICE_ANSWER=p tables choice_case router 2>&1)
assert_contains 'router p proceeds' 'choice=pinned results=' "$result"
result=$(CHOICE_DRY_RUN=true CHOICE_ANSWER=k tables choice_case hcom 2>&1)
assert_not_contains 'dry run does not ask hcom' ' (K)? [' "$result"
result=$(CHOICE_PINNED_ONLY=true CHOICE_ANSWER=k tables choice_case hcom 2>&1)
assert_not_contains '--pinned does not ask hcom' ' (K)? [' "$result"
result=$(CHOICE_LATEST=all CHOICE_ANSWER=k tables choice_case gitea 2>&1)
assert_not_contains '--latest all does not ask unpinned services' ' (K)? [' "$result"

describe 'lookups that do not read the release list'
latest_case() { latest_release "$1" && latest_label "$1"; }
reset_mock
upstream https://api.github.com/repos/ggml-org/llama.cpp/releases/latest '{"tag_name": "v9.1.0"}'
upstream https://api.github.com/repos/ggml-org/llama.cpp/commits/v9.1.0 "$(printf 'd%.0s' {1..40})"
assert_eq 'llama.cpp: the release marked latest' '9.1.0 (dddddddddddd)' "$(in_tool latest_case llamacpp)"
upstream 'https://api.github.com/repos/go-gitea/gitea/tags?per_page=100' '[{"name": "v29.0.0-dev"}, {"name": "v9.9.9"}, {"name": "v28.5.0"}]'
assert_eq 'Gitea: the highest release tag, no -dev' 28.5.0 "$(in_tool latest_case gitea)"

describe 'what a question says about the installed version'
status_case() {  # status_case TARGET INSTALLED PINNED LATEST COMMIT
    # shellcheck disable=SC2034  # read by the sourced functions
    REL_PINNED[$1]=$3 REL_LATEST[$1]=$4 REL_COMMIT[$1]=$5
    release_status "$1" "$2"
}
pin_commit=$(printf 'a%.0s' {1..40}) tip_commit=$(printf 'b%.0s' {1..40})
assert_eq 'installed is the latest, the pin older' 'up to date' "$(tables status_case freellmapi 0.16.84 v0.16.80 v0.16.84 '')"
assert_eq 'the pin, which is the latest' 'up to date' "$(tables status_case open-webui 0.14.3 0.14.3 0.14.3 '')"
assert_eq 'the pin, with a newer upstream' 'at the pin' "$(tables status_case router 1.114.2 1.114.2 1.115.1 '')"
assert_eq 'the pin, upstream unknown' 'at the pin' "$(tables status_case router 1.114.2 1.114.2 '' '')"
assert_eq 'older than the pin, upstream unknown' 'update available' "$(tables status_case router 1.114.1 1.114.2 '' '')"
assert_eq 'between the pin and the latest' 'newer than pin' "$(tables status_case ollama 0.41.0 v0.40.25 v0.42.0 '')"
assert_eq 'the pinned commit, main has moved' 'at the pin' "$(tables status_case strata aaaaaaaaaaaa "$pin_commit" main "$tip_commit")"
assert_eq 'the tip of main' 'up to date' "$(tables status_case strata bbbbbbbbbbbb "$pin_commit" main "$tip_commit")"
assert_eq 'another commit' 'update available' "$(tables status_case strata cccccccccccc "$pin_commit" main "$tip_commit")"
assert_eq 'another commit, upstream unknown' 'differs from pin' "$(tables status_case strata cccccccccccc "$pin_commit" '' '')"
assert_eq 'Basalt (no pin) behind main' 'update available' "$(tables status_case basalt cccccccccccc '' main "$tip_commit")"
assert_eq 'Basalt at the tip' 'up to date' "$(tables status_case basalt bbbbbbbbbbbb '' main "$tip_commit")"
assert_eq 'Gitea behind its newest release' 'update available' "$(tables status_case gitea 28.2.0 '' v28.5.0 '')"
assert_eq 'the RAG release of this clone' 'up to date' "$(tables status_case rag-mcp 2b29390f75da7020 2b29390f75da7020 '' '')"
assert_eq 'another RAG release' 'differs from pin' "$(tables status_case rag-mcp 2b29390f75da7020 848061bcc22c80c2 '' '')"
assert_eq "Mem0's release is this clone's pin" "$(sed -n 's/^mem0_ref=//p' "$ROOT/targets/mem0/install-target.sh")" "$(tables pinned_release mem0)"
assert_eq 'Mem0 at the pin' 'up to date' "$(tables status_case mem0 2.2.1 v2.2.1 '' '')"
assert_eq 'Mem0 behind it' 'update available' "$(tables status_case mem0 2.1.0 v2.2.1 '' '')"
assert_eq "Agentic Memora's release is this clone's pin" "$(sed -n 's/^memora_ref=//p' "$ROOT/targets/agentic-memora/install-target.sh")" "$(tables pinned_release agentic-memora)"
assert_eq 'Agentic Memora at the pin' 'up to date' "$(tables status_case agentic-memora 0.5.7.21 v0.5.7.21 '' '')"
assert_eq 'Agentic Memora behind it' 'update available' "$(tables status_case agentic-memora 0.5.7.6 v0.5.7.21 '' '')"
assert_eq 'nothing to compare with' unknown "$(tables status_case mqtt 2.0.21 '' '' '')"
assert_eq 'the Debian package its repository offers' 'up to date' "$(tables status_case mqtt 2.0.21-1 '' 2.0.21-1 '')"
assert_eq 'a Debian security update of the same release' 'update available' "$(tables status_case mqtt 2.0.21-1 '' 2.0.21-1+deb13u1 '')"
assert_eq 'installed version not known' unknown "$(tables status_case router '?' 1.114.2 1.115.1 '')"
step_case() {  # step_case TARGET INSTALLED PINNED LATEST OFFERED: the pin as a choice
    add_item "$1" 901
    # shellcheck disable=SC2034  # read by the sourced functions
    I_INSTALLED[0]=$2 REL_PINNED[$1]=$3 REL_LATEST[$1]=$4
    pinned_step "$1" "$5"; echo "$STEP_LETTER $STEP_TEXT"
}
assert_eq 'at the pin: R' 'r re-apply its setup' "$(tables step_case router 1.114.2 1.114.2 1.115.1 false)"
assert_eq 'newer than a pin that never downgrades: R' 'r re-apply its setup' "$(tables step_case freellmapi 0.16.82 v0.16.80 v0.16.84 true)"
assert_eq 'newer than one that does: P, and says so' 'p go back to the pinned 0.40.25' "$(tables step_case ollama 0.41.0 v0.40.25 v0.42.0 true)"
assert_eq 'the pin is the latest: U' 'u upgrade to latest 0.14.3' "$(tables step_case open-webui 0.14.1 0.14.3 0.14.3 false)"
assert_eq 'the pin, not the latest: P' 'p upgrade to the pinned 1.114.2' "$(tables step_case router 1.113.0 1.114.2 1.115.1 false)"
result=$(CHOICE_ANSWER=k tables choice_case gitea 2>&1)
assert_contains 'Gitea: the step leaves its version alone' 'gitea: re-apply its setup (R), keep 1.0.0 (K)? [R/k]' "$result"
# The RAG release ID is made as its provisioner and installer make it.
rag_tmp=$(mktemp -d)
eval "$(sed -n '/^tar -C "\$root\/services\/rag"/,/ osr_rag$/p' "$ROOT/targets/rag-mcp/provision-lxc.sh" | sed "s#\$root#$ROOT#; s#\$stage#$rag_tmp#")"
assert_eq 'the RAG release of this clone matches its installer' \
    "$(cat "$rag_tmp/app.tar" "$ROOT/services/rag/requirements.lock" | sha256sum | cut -c1-16)" "$(tables rag_release)"
rm -r "$rag_tmp"
# So is Memora's, over the files its installer hashes, in that order.
memora_tmp=$(mktemp -d)
eval "$(sed -n '/^tar -C "\$root\/services\/memora"/,/ osr_memora$/p' "$ROOT/targets/memora/provision-lxc.sh" | sed "s#\$root#$ROOT#; s#\$stage#$memora_tmp#")"
sed -n 's/^memora_commit=//p' "$ROOT/targets/memora/install-target.sh" > "$memora_tmp/commit"
assert_eq 'which hashes these files' 'sources=(app.tar requirements.lock memora-proxy.py direct_dispatch.py)' \
    "$(grep '^sources=' "$ROOT/targets/memora/install-target.sh")"
assert_eq 'the Memora release of this clone matches its installer' \
    "$(cat "$memora_tmp/commit" "$memora_tmp/app.tar" "$ROOT/services/memora/requirements.lock" "$ROOT/targets/memora/memora-proxy.py" \
        "$ROOT/targets/honcho/direct_dispatch.py" | sha256sum | cut -c1-16)" "$(tables memora_release)"
rm -r "$memora_tmp"

# Hermes: k skips it.
hermes_keep_case() {
    # shellcheck disable=SC2034  # read by decide_releases
    INTERACTIVE=true INCLUDE_STOPPED=false PINNED_ONLY=false UPDATE_HERMES=false LATEST=''
    ask() { printf '%s\n' "$1" >&2; REPLY=${HERMES_ANSWER:-$2}; }   # Enter takes the default
    add_item hermes 282
    decide_releases
    echo "${I_RESULT[0]}|${I_NOTE[0]}|$UPDATE_HERMES"
}
reset_mock
conf 282 'ai;ai-tools;osr-target;hermes'; state 282 hermes-gateway
printf 'a%.0s' {1..40} > "$tmp/mock/282.installed"
assert_eq 'hermes k: kept' 'kept|not upgraded: kept at aaaaaaaaaaaa (K)|false' "$(HERMES_ANSWER=k in_tool hermes_keep_case 2>/dev/null)"
assert_eq 'hermes u: hermes update' '||true' "$(HERMES_ANSWER=u in_tool hermes_keep_case 2>/dev/null)"
assert_eq 'hermes r: the integration only' '||false' "$(HERMES_ANSWER=r in_tool hermes_keep_case 2>/dev/null)"
assert_contains 'the question' 'hermes: re-apply its setup (R), upgrade to latest (U), keep aaaaaaaaaaaa (K)? [r/U/k]' "$(HERMES_ANSWER=r in_tool hermes_keep_case 2>&1)"
upstream https://api.github.com/repos/NousResearch/hermes-agent/releases/latest '{"tag_name": "v1.1.1"}'
upstream https://api.github.com/repos/NousResearch/hermes-agent/commits/v1.1.1 "$(printf 'a%.0s' {1..40})"
result=$(HERMES_ANSWER='' in_tool hermes_keep_case 2>&1)
assert_contains 'Hermes at the latest release says so' 'hermes CT 282: installed aaaaaaaaaaaa - up to date (latest 1.1.1 (aaaaaaaaaaaa))' "$result"
assert_contains 'and Enter keeps it' 'hermes: re-apply its setup (R), keep aaaaaaaaaaaa (K)? [r/K]' "$result"
rm -r "$tmp/mock/upstream"
assert_eq 'Hermes Enter runs hermes update' '||true' "$(HERMES_ANSWER='' in_tool hermes_keep_case 2>/dev/null)"
reset_mock
export UPSTREAM_DOWN=1
run_tool '' --dry-run
unset UPSTREAM_DOWN
assert_contains 'no network: said so' 'unknown: upstream not reachable' "$out"
assert_eq 'and asked only once' 1 "$(wc -l < "$tmp/mock/curl.log")"
assert_contains 'the plan goes on with the pins' 'install-target.sh --upgrade' "$out"
reset_mock; upstream_fixtures
export GITHUB_TOKEN=ghp_testtoken0123456789
run_tool '' --dry-run
unset GITHUB_TOKEN
assert_not_contains 'GITHUB_TOKEN never on curl'"'"'s command line' ghp_testtoken "$(cat "$tmp/mock/curl.log")"
assert_file_contains 'but in a header file' 'Authorization: Bearer ghp_testtoken0123456789' "$tmp/mock/curl-headers.log"
# A commit the installer checks: the tag's, looked up with it.
reset_mock
conf 157 'ai;osr-target;comfyui'; state 157 comfyui
comfy_commit=$(printf 'd%.0s' {1..40})
upstream 'https://api.github.com/repos/Comfy-Org/ComfyUI/releases?per_page=50' '[{"tag_name": "v0.50.0"}]'
run_tool '' --yes --only comfyui --latest comfyui
assert_contains 'no commit, nothing offered' 'unknown: the lookup failed' "$out"
assert_eq 'so the pin is installed' '' "$(grep COMFYUI_ "$tmp/mock/installs.log")"
upstream https://api.github.com/repos/Comfy-Org/ComfyUI/commits/v0.50.0 "$comfy_commit"
run_tool '' --yes --only comfyui --latest comfyui
assert_file_contains 'ComfyUI gets the tag and its commit' "INSTALL 157 env COMFYUI_VERSION=v0.50.0 COMFYUI_COMMIT=$comfy_commit bash" "$tmp/mock/installs.log"
# Magnitude tags its releases @magnitudedev/cli@X.Y.Z, beside its other packages'.
reset_mock
conf 287 'ai;ai-model;osr-target;magnitude'; state 287 magnitude
echo 0.3.40 > "$tmp/mock/287.installed"
upstream 'https://api.github.com/repos/magnitudedev/magnitude/releases?per_page=50' \
    '[{"tag_name": "@magnitudedev/pi@9.9.9"}, {"tag_name": "@magnitudedev/cli@99.2.0-alpha.1", "prerelease": true}, {"tag_name": "@magnitudedev/cli@99.1.0"}, {"tag_name": "@magnitudedev/cli@99.0.9"}]'
run_tool '' --yes --only magnitude --latest magnitude
assert_contains 'Magnitude: installed, the pin and the latest CLI release' "$(printf '%-18s %-6s %-22s %-22s %-17s %s' magnitude 287 0.3.40 "$(sed -n 's/^version=//p' "$ROOT/targets/magnitude/magnitude-release.txt")" 'update available' 99.1.0)" "$out"
assert_file_contains 'which its installer gets' 'INSTALL 287 env MAGNITUDE_VERSION=99.1.0 bash /root/magnitude-target-deploy/install-target.sh --upgrade' "$tmp/mock/installs.log"
# TrashCanAI: the tip of main as a commit; its llama.cpp stays at the pin.
reset_mock
conf 288 'ai;ai-model;osr-target;trashcanai'; state 288 trashcanai
trash_commit=$(printf 'e%.0s' {1..40})
upstream https://api.github.com/repos/devwithzachary/TrashCanAI/commits/main "$trash_commit"
run_tool '' --yes --only trashcanai --latest trashcanai
assert_file_contains 'TrashCanAI gets the commit' "INSTALL 288 env TRASHCANAI_COMMIT=$trash_commit bash /root/trashcanai-target-deploy/install-target.sh --upgrade" "$tmp/mock/installs.log"
# Open WebUI, Honcho, DeepSeek Harness and OpenCode: the chosen release replaces the pin.
reset_mock
conf 280 'ai;ai-tools;osr-router;openwebui'; state 280 osr-router open-webui
echo 0.11.0 > "$tmp/mock/280.webui"; echo 0.11.0 > "$tmp/mock/280.ctpin"
upstream https://pypi.org/pypi/open-webui/json '{"info": {"version": "0.99.1"}}'
run_tool '' --dry-run --skip router --latest open-webui
assert_contains 'Open WebUI moves to the latest' 'set-webui-version 0.99.1 --apply' "$out"
upstream https://registry.npmjs.org/-/package/@opencode%2Fcli/dist-tags '{"latest": "9.0.0"}'
conf 284 'ai;ai-tools;osr-target;opencode'; state 284 opencode
run_tool '' --dry-run --only opencode --latest opencode
assert_contains 'npm: the scoped package'"'"'s latest tag' 'OPENCODE_VERSION=9.0.0 targets/opencode/provision-lxc.sh --reconfigure' "$out"
# Pithagoras is released on GitHub only.
upstream 'https://api.github.com/repos/thecodacus/pithagoras/releases?per_page=50' '[{"tag_name": "v9.1.0", "draft": false, "prerelease": false}]'
conf 288 'ai;ai-tools;osr-target;pithagoras'; state 288 pithagoras
run_tool '' --dry-run --only pithagoras --latest pithagoras
assert_contains 'Pithagoras moves to the latest GitHub release' 'PITHAGORAS_VERSION=9.1.0 targets/pithagoras/provision-lxc.sh --reconfigure' "$out"
# Vibe is a PyPI package.
upstream 'https://pypi.org/pypi/mistral-vibe/json' '{"info": {"version": "9.2.0"}}'
conf 285 'ai;ai-tools;osr-target;vibe'; state 285 vibe-direct
run_tool '' --dry-run --only vibe --latest vibe
assert_contains 'Vibe moves to the latest PyPI release' 'VIBE_VERSION=9.2.0 targets/vibe/provision-lxc.sh --reconfigure' "$out"
# Hermes: no pin here; the choice is hermes update.
reset_mock
conf 282 'ai;ai-tools;osr-target;hermes'; state 282 hermes-gateway
run_tool '' --dry-run --only hermes
assert_contains 'Hermes is listed' 'hermes update; never past a HERMES_COMMIT pin' "$out"
assert_contains 'and stays by default' 'Hermes itself stays at its installed version' "$out"
run_tool '' --dry-run --only hermes --latest hermes
assert_contains '--latest hermes is --update-hermes' 'then hermes update and a restart' "$out"
# A pin whose upstream is shown but not offered (hcom, AirLLM, the router's LiteLLM).
reset_mock
conf 287 'ai;ai-tools;osr-target;hermes'; state 287 hermes-gateway osr-hcom-relay
echo target=hermes > "$tmp/mock/287.hcom"; echo 0.7.30 > "$tmp/mock/287.installed"
upstream 'https://api.github.com/repos/aannoo/hcom/releases?per_page=50' '[{"tag_name": "v9.0.0"}]'
run_tool '' --dry-run --only hcom
assert_contains 'hcom: installed, pin and latest' "$(printf '%-18s %-6s %-22s %-22s %-17s %s' hcom 287 0.7.30 "$(sed -n "s/.*== 'hcom \([^']*\)'.*/\1/p" "$ROOT/targets/hcom/install-target.sh")" 'update available' '9.0.0 (not offered: this run installs the pin)')" "$out"
run_tool '' --dry-run --only hcom --latest hcom
assert_contains '--latest refuses it' 'hcom has no upstream release to choose here' "$out"
# Components with no pin here are shown, not asked about.
conf 286 'ai;ai-tools;osr-target;openclaw'; state 286 openclaw-gateway
run_tool '' --dry-run --only openclaw
assert_contains 'OpenClaw keeps its version on upgrade' 'npm latest at install; moves only when you choose the latest' "$out"

describe 'router configuration is pushed only after a good router step'
reset_mock
# shellcheck disable=SC2034  # I_RESULT is read by push_router_config
push_case() {
    add_item router 280; add_item open-webui 280
    I_RESULT[0]=$1
    I_RESULT[1]=$2
    push_router_config
}
push_with() {  # push_with ROUTER_RESULT WEBUI_RESULT: how many pushes
    rm -f "$tmp/mock/installs.log"
    in_tool push_case "$@" 2>/dev/null
    cat "$tmp/mock/installs.log" 2>/dev/null | grep -c 'manage-model-servers commit'
}
assert_eq 'after an upgrade' 1 "$(push_with upgraded current)"
assert_eq 'after an Open WebUI upgrade' 1 "$(push_with current upgraded)"
assert_eq 'not when nothing changed' 0 "$(push_with current current)"
assert_eq 'not after a rollback' 0 "$(push_with rolled-back upgraded)"

describe 'the Grafana login is shown after the summary, on the terminal only'
reset_mock
# shellcheck disable=SC2034  # I_RESULT is read by show_grafana_login
login_case() {
    add_item router 280
    I_RESULT[0]=$1
    print_summary
    show_grafana_login
}
printf 'Grafana:  http://10.0.0.30:3000\nUsername: admin\nPassword: s3cr3t-first\n' > "$tmp/mock/280.grafana"
out=$(in_tool login_case upgraded 2>&1)
assert_contains 'the address' 'Grafana:  http://10.0.0.30:3000' "$out"
assert_contains 'the user name' 'Username: admin' "$out"
assert_contains 'the password on its own line' $'\nPassword: s3cr3t-first' "$out"
[[ $(grep -n 'Password:' <<< "$out" | cut -d: -f1) -gt $(grep -n '^COMPONENT' <<< "$out" | cut -d: -f1) ]] &&
    _pass 'below the summary' || _fail 'below the summary' 'after the table' "$out"
assert_eq 'no log holds the password' '' "$(grep -rl 's3cr3t-first' "$tmp/run" 2>/dev/null)"
assert_file_contains 'it asks the CT copy of the script' 'exec 280 -- bash /app/config-repo/install/setup-metrics.sh login' "$tmp/mock/pct.log"
out=$(in_tool login_case filtered 2>&1)
assert_not_contains 'not when the router was left out of the run' 'Password:' "$out"
rm "$tmp/mock/280.grafana"
out=$(in_tool login_case upgraded 2>&1)
assert_not_contains 'a router without the stack shows no Grafana section' 'Grafana' "$out"
echo 'metrics setup: usage: setup-metrics.sh [install|sync-key]' > "$tmp/mock/280.grafana"
out=$(in_tool login_case upgraded 2>&1)
assert_not_contains 'nor does anything that is not the login' 'Grafana' "$out"

describe 'the hcom probe reads what the installer recorded'
probe_root=$tmp/probe
mkdir -p "$tmp/probe-bin"
cat > "$tmp/probe-bin/systemctl" <<'MOCK'
#!/bin/sh
# list-unit-files --no-legend NAME.service: listed when $PROBE_UNITS names it.
for u in $PROBE_UNITS; do [ "$u.service" = "$3" ] && echo "$3 enabled enabled"; done
exit 0
MOCK
chmod +x "$tmp/probe-bin/systemctl"
probe() {  # probe UNITS...: the probe's output for the fake CT in $probe_root
    PROBE_UNITS="$*" OSR_PROBE_ROOT=$probe_root PATH="$tmp/probe-bin:$PATH" \
        sh -c "$(tables eval 'printf "%s" "$HCOM_PROBE"')"
}
reset_probe() { rm -rf "$probe_root"; mkdir -p "$probe_root/etc/osr-hcom" "$probe_root/home/hermes/.hermes" "$probe_root/var/lib" "$probe_root/root"; }
reset_probe
assert_status 'exits 3 without hcom' 3 probe hermes-gateway
echo openclaw > "$probe_root/etc/osr-hcom/target"
assert_contains 'target from /etc/osr-hcom/target' 'target=openclaw' "$(probe osr-hcom-relay hermes-gateway openclaw-gateway)"
reset_probe
echo hermes > "$probe_root/etc/osr-hcom/target"
mkdir -p "$probe_root/home/hermes/.osr-hcom"; touch "$probe_root/home/hermes/.osr-hcom/config.toml"
printf '<!-- osr-hcom:start -->\nold block\n<!-- osr-hcom:end -->\n' > "$probe_root/home/hermes/.hermes/AGENTS.md"
out=$(probe osr-hcom-relay hermes-gateway)
assert_contains 'legacy state in the agent account is not native mode' 'native=false' "$out"
assert_not_contains 'the legacy instructions file is left to the installer to migrate' 'instructions=' "$out"
mkdir -p "$probe_root/etc/systemd/system/hermes-gateway.service.d"
printf '[Service]\nEnvironment=HCOM_DIR=/home/hermes/.osr-hcom\n' > "$probe_root/etc/systemd/system/hermes-gateway.service.d/30-osr-hcom.conf"
assert_contains 'the HCOM_DIR drop-in means native mode' 'native=true' "$(probe osr-hcom-relay hermes-gateway)"
reset_probe
echo deepseek-harness > "$probe_root/etc/osr-hcom/target"
mkdir -p "$probe_root/root/profiles"
printf '<!-- osr-hcom:start -->\nblock\n<!-- osr-hcom:end -->\n' > "$probe_root/root/profiles/CUSTOM.md"
out=$(probe osr-hcom-relay deepseek-harness)
assert_contains 'a custom instructions file is kept, as a CT path' 'instructions=/root/profiles/CUSTOM.md' "$out"
assert_contains 'native mode is only for Hermes' 'native=false' "$out"
reset_probe
assert_contains 'an OpenCode CT without a target record is found by its unit' 'target=opencode' "$(probe osr-hcom-relay opencode)"
echo opencode > "$probe_root/etc/osr-hcom/target"
mkdir -p "$probe_root/home/opencode/.config/opencode"
printf '<!-- osr-hcom:start -->\nblock\n<!-- osr-hcom:end -->\n' > "$probe_root/home/opencode/.config/opencode/AGENTS.md"
out=$(probe osr-hcom-relay opencode)
assert_contains 'OpenCode from the target record' 'target=opencode' "$out"
assert_not_contains 'its global AGENTS.md is the default instructions file' 'instructions=' "$out"
reset_probe
assert_contains 'so is a Pithagoras CT' 'target=pithagoras' "$(probe osr-hcom-relay pithagoras)"
echo pithagoras > "$probe_root/etc/osr-hcom/target"
mkdir -p "$probe_root/home/pithagoras/.pi/agent"
printf '<!-- osr-hcom:start -->\nblock\n<!-- osr-hcom:end -->\n' > "$probe_root/home/pithagoras/.pi/agent/AGENTS.md"
assert_not_contains 'whose global AGENTS.md is its default too' 'instructions=' "$(probe osr-hcom-relay pithagoras)"
reset_probe
assert_contains 'and a Vibe CT, by its dispatcher' 'target=vibe' "$(probe osr-hcom-relay vibe-direct)"
echo vibe > "$probe_root/etc/osr-hcom/target"
mkdir -p "$probe_root/home/vibe/.vibe"
printf '<!-- osr-hcom:start -->\nblock\n<!-- osr-hcom:end -->\n' > "$probe_root/home/vibe/.vibe/AGENTS.md"
assert_not_contains 'its global AGENTS.md is the default there' 'instructions=' "$(probe osr-hcom-relay vibe-direct)"
reset_probe
echo observer > "$probe_root/etc/osr-hcom/target"; touch "$probe_root/etc/osr-hcom/mattermost-webhook"
out=$(probe osr-hcom-relay)
assert_contains 'an observer' 'target=observer' "$out"
assert_contains 'that posts to Mattermost' 'mattermost=true' "$out"

describe 'unattended runs need the Open WebUI token for agents registered there'
reset_mock
conf 282 'ai;ai-tools;osr-target;hermes'; state 282 hermes-gateway
touch "$tmp/mock/282.webui-api"
run_tool '' --dry-run --only hermes
assert_contains 'says what to set' 'not-run: set OPENWEBUI_ADMIN_TOKEN' "$out"
OPENWEBUI_ADMIN_TOKEN=test-token run_tool '' --dry-run --only hermes
assert_contains 'runs with the token' 'provision-lxc.sh --reconfigure' "$out"
rm "$tmp/mock/282.webui-api"
run_tool '' --dry-run --only hermes
assert_contains 'runs without an Open WebUI connection' 'provision-lxc.sh --reconfigure' "$out"
conf 284 'ai;ai-tools;osr-target;opencode'; state 284 opencode opencode-direct
touch "$tmp/mock/284.webui-api"
run_tool '' --dry-run --only opencode
assert_contains 'OpenCode with its chat endpoint on needs the token too' 'not-run: set OPENWEBUI_ADMIN_TOKEN' "$out"
rm "$tmp/mock/284.webui-api"
run_tool '' --dry-run --only opencode
assert_contains 'OpenCode without it (or made before it existed) runs without one' 'provision-lxc.sh --reconfigure' "$out"
conf 288 'ai;ai-tools;osr-target;pithagoras'; state 288 pithagoras pithagoras-direct
touch "$tmp/mock/288.webui-api"
run_tool '' --dry-run --only pithagoras
assert_contains 'Pithagoras with its chat endpoint on needs the token too' 'not-run: set OPENWEBUI_ADMIN_TOKEN' "$out"
conf 285 'ai;ai-tools;osr-target;vibe'; state 285 vibe-direct vibe-api
touch "$tmp/mock/285.webui-api"
run_tool '' --dry-run --only vibe
assert_contains 'so does Vibe' 'not-run: set OPENWEBUI_ADMIN_TOKEN' "$out"
conf 286 'ai;ai-tools;osr-target;deepseek-harness'; state 286 deepseek-harness deepseek-harness-api
touch "$tmp/mock/286.webui-api"
run_tool '' --dry-run --only deepseek-harness
assert_contains 'DeepSeek Harness with its chat endpoint on needs the token too' 'not-run: set OPENWEBUI_ADMIN_TOKEN' "$out"
rm "$tmp/mock/286.webui-api"
run_tool '' --dry-run --only deepseek-harness
assert_contains 'DeepSeek Harness without it runs without one' 'provision-lxc.sh --reconfigure' "$out"
conf 285 'ai;ai-tools;osr-target;honcho'; state 285 honcho-api
run_tool '' --dry-run --only honcho
assert_contains 'Honcho always registers' 'not-run: set OPENWEBUI_ADMIN_TOKEN' "$out"
run_tool 'n\n' --only honcho
assert_not_contains 'asked when there is a terminal' 'not-run: set OPENWEBUI_ADMIN_TOKEN' "$out"
conf 289 'ai;ai-tools;osr-target;rag-mcp'; state 289 osr-rag-api
run_tool '' --dry-run --only rag-mcp
assert_contains 'RAG always registers too' 'not-run: set OPENWEBUI_ADMIN_TOKEN' "$out"
OPENWEBUI_ADMIN_TOKEN=t run_tool '' --dry-run --only rag-mcp
assert_contains 'and is reconfigured with the token' 'targets/rag-mcp/provision-lxc.sh --reconfigure' "$out"
conf 289 'ai;ai-tools;osr-target;memora'; state 289 osr-memora
run_tool '' --dry-run --only memora
assert_contains 'so does Memora' 'not-run: set OPENWEBUI_ADMIN_TOKEN' "$out"
OPENWEBUI_ADMIN_TOKEN=t run_tool '' --dry-run --only memora
assert_contains 'also reconfigured with the token' 'targets/memora/provision-lxc.sh --reconfigure' "$out"
conf 289 'ai;ai-tools;osr-target;mem0'; state 289 mem0-api
run_tool '' --dry-run --only mem0
assert_contains 'and so does Mem0' 'not-run: set OPENWEBUI_ADMIN_TOKEN' "$out"
OPENWEBUI_ADMIN_TOKEN=t run_tool '' --dry-run --only mem0
assert_contains 'reconfigured with the token too' 'targets/mem0/provision-lxc.sh --reconfigure' "$out"
conf 289 'ai;ai-tools;osr-target;agentic-memora'; state 289 agentic-memora-server
run_tool '' --dry-run --only agentic-memora
assert_contains 'and Agentic Memora' 'not-run: set OPENWEBUI_ADMIN_TOKEN' "$out"
OPENWEBUI_ADMIN_TOKEN=t run_tool '' --dry-run --only agentic-memora
assert_contains 'which is reconfigured as itself, not as Memora' 'targets/agentic-memora/provision-lxc.sh --reconfigure' "$out"
rm -f "$tmp/nodes/pve1/lxc/289.conf"
printf 'unused\n' > "$tmp/tty"
OSR_UPGRADE_TTY=$tmp/tty run_tool '' --dry-run --yes --only honcho
assert_contains 'a dry run with a terminal says it will ask' 'asks for the Open WebUI admin token when the run starts' "$out"
assert_not_contains 'and does not ask' 'admin API key' "$out"

describe 'unattended runs ask for the token at the start'
token_needed_case() {
    add_item deepseek-harness 286
    ct_running() { return 0; }
    needs_webui_token() { return 0; }
    if token_needed; then echo needed; else echo omitted; fi
}
assert_eq 'DeepSeek Harness is included in the upfront token request' needed "$(in_tool token_needed_case)"
# token_case TTY_LINES...: ask_token_unattended for router 280 and Hermes 282
# with an Open WebUI connection; prints the token it kept and whether it is
# exported.
token_case() {
    # shellcheck disable=SC2034  # read by ask_token_unattended
    DRY_RUN=false
    add_item router 280; add_item hermes 282
    ask_token_unattended
    printf 'TOKEN=%s EXPORTED=%s\n' "${OPENWEBUI_ADMIN_TOKEN:-}" "$(env | grep -c '^OPENWEBUI_ADMIN_TOKEN=')"
}
ask_with() {  # ask_with LINES: the run's output with LINES typed on the terminal
    printf '%b' "$1" > "$tmp/tty"
    OSR_UPGRADE_TTY=$tmp/tty in_tool token_case 2>&1
}
reset_mock
conf 280 'ai;ai-tools;osr-router;openwebui'; state 280 osr-router open-webui
conf 282 'ai;ai-tools;osr-target;hermes'; state 282 hermes-gateway
touch "$tmp/mock/282.webui-api"
echo good-token > "$tmp/mock/webui-token"
out=$(ask_with 'good-token\n')
assert_contains 'keeps an accepted token in OPENWEBUI_ADMIN_TOKEN' 'TOKEN=good-token ' "$out"
assert_contains 'without exporting it to every child' 'EXPORTED=0' "$out"
assert_contains 'says Open WebUI accepted it' 'accepted it as an administrator' "$out"
assert_eq 'never on a pct command line' '' "$(grep -F good-token "$tmp/mock/pct.log")"
assert_contains 'says it is kept for the whole run' 'Kept for this whole run (10 characters)' "$out"
out=$(ask_with '\ngood-token\n')
assert_contains 'one empty line is asked again, not taken for no token' 'Nothing was entered' "$out"
assert_contains 'and the token typed after it is kept' 'TOKEN=good-token ' "$out"
out=$(ask_with '\n\ngood-token\n')
assert_contains 'Enter twice goes on without a token' 'TOKEN= ' "$out"
out=$(ask_with '  \e[200~good-token\e[201~ \r\n')
assert_contains 'paste markers, blanks and a carriage return are not part of the token' 'TOKEN=good-token ' "$out"
out=$(ask_with 'wrong\ngood-token\n')
assert_contains 'asks again after a refused token' 'Open WebUI refused it' "$out"
assert_contains 'then keeps the good one' 'TOKEN=good-token ' "$out"
out=$(ask_with 'a\nb\nc\ngood-token\n')
assert_contains 'gives up after three refusals' 'TOKEN= ' "$out"
assert_contains 'and says what that means' 'not upgraded in this run' "$out"
out=$(ask_with '\n')
assert_contains 'Enter skips them' 'TOKEN= ' "$out"
touch "$tmp/mock/webui-down"
out=$(ask_with 'any-token\n')
assert_contains 'keeps a token it cannot check' 'TOKEN=any-token ' "$out"
assert_contains 'and says the provisioners check it' 'each provisioner checks it' "$out"
rm "$tmp/mock/webui-down"
out=$(OSR_UPGRADE_TTY=$tmp/no-tty in_tool token_case 2>&1)
assert_contains 'without a terminal it says what to set' 'No terminal to ask for the Open WebUI admin token' "$out"
out=$(OPENWEBUI_ADMIN_TOKEN=from-env ask_with 'typed\n')
assert_not_contains 'a token in the environment is not asked for' 'admin API key' "$out"
printf 'a\nb\nc\n' > "$tmp/tty"
OSR_UPGRADE_TTY=$tmp/tty run_tool '' --yes --only hermes
assert_contains 'a --yes run asks before its plan' 'admin API key' "$(sed -n '1,/==== Plan ====/p' <<< "$out")"
assert_eq 'without a token Hermes is not run' not-run "$(summary_line hermes 282)"
assert_eq 'and its upgrade never starts' '' "$(ls "$tmp"/logs/*/hermes@282.log 2>/dev/null)"
rm "$tmp/mock/282.webui-api"
out=$(ask_with 'typed\n')
assert_not_contains 'not asked when nothing needs it' 'admin API key' "$out"

describe 'FreeLLMAPI'
assert_eq 'it is upgraded by its provisioner' reconfigure "$(tables method_of freellmapi)"
assert_eq 'its pin is the provisioner'"'"'s tested release' \
    "$(sed -n 's/^DEFAULT_FREELLMAPI_VERSION=//p' "$ROOT/targets/freellmapi/provision-lxc.sh")" "$(tables repo_default freellmapi)"
assert_eq 'and the release this run lists as pinned' "$(tables repo_default freellmapi)" "$(tables pinned_release freellmapi)"
assert_eq 'it follows the model servers' 'kindi freellmapi' \
    "$(tables eval 'printf "%s\n" "${TARGET_ORDER[@]}"' | grep -E '^(kindi|freellmapi)$' | paste -sd' ')"
freellmapi_snapshot_case() {
    # shellcheck disable=SC2034  # read by take_snapshot
    SNAPSHOTS=true REQUIRE_SNAPSHOT=true
    add_item freellmapi 287 "${1:-}"
    take_snapshot 0 "$RUN_DIR/log" && echo "SNAP=[$SNAP]"
}
reset_mock
printf 'v0.16.80\n' > "$tmp/mock/287.freellmapi"
out=$(in_tool freellmapi_snapshot_case 2>&1)
assert_contains 'same-release reconfigure has a snapshot' 'SNAP=[osr-upg-' "$out"
assert_file_contains 'pct snapshot is called' 'snapshot 287 osr-upg-' "$tmp/mock/pct.log"
touch "$tmp/mock/287.nosnap"
out=$(in_tool freellmapi_snapshot_case 2>&1)
assert_not_contains '--require-snapshot refuses a same-release run without a snapshot' 'SNAP=[' "$out"
rm -f "$tmp/mock/287.nosnap"
reset_mock
printf 'v0.16.80\n' > "$tmp/mock/287.freellmapi"
out=$(in_tool freellmapi_snapshot_case FREELLMAPI_VERSION=v0.99.1 2>&1)
assert_contains 'replacement uses the provisioner backup' 'SNAP=[]' "$out"
assert_contains 'and it says why' 'backs the CT up before replacing it' "$out"
assert_eq 'pct snapshot is not called for replacement' '' "$(grep ' snapshot 287' "$tmp/mock/pct.log")"
freellmapi_state_case() {
    add_item freellmapi 287
    collect_state 0
}
conf 287 'ai;ai-model;osr-target;freellmapi'; state 287
touch "$tmp/mock/287.ping"
assert_contains 'its /api/ping is part of what works' 'http:freellmapi-ping' "$(in_tool freellmapi_state_case)"
rm "$tmp/mock/287.ping"
assert_not_contains 'and missing when it does not answer' 'http:freellmapi-ping' "$(in_tool freellmapi_state_case)"
assert_contains 'which is described' 'FreeLLMAPI no longer answers /api/ping' "$(in_tool describe_missing <<< http:freellmapi-ping)"
circuitbreaker_state_case() {
    add_item circuitbreaker 295
    collect_state 0
}
conf 295 'ai;ai-tools;osr-target;circuitbreaker'; state 295
touch "$tmp/mock/295.cb-ready"
assert_contains "Circuit Breaker's backend readiness is part of what works" 'http:circuitbreaker-ready' "$(in_tool circuitbreaker_state_case)"
rm "$tmp/mock/295.cb-ready"
assert_not_contains 'and missing when /api/v1/readyz does not answer' 'http:circuitbreaker-ready' "$(in_tool circuitbreaker_state_case)"
assert_contains 'which is described' 'Circuit Breaker no longer answers /api/v1/readyz' "$(in_tool describe_missing <<< http:circuitbreaker-ready)"
assert_not_contains "the probe is not the web app's catch-all /readyz" 'https://127.0.0.1/readyz' "$(cat "$ROOT/tools/upgrade-all.sh")"
freellmapi_pin_case() {
    add_item freellmapi 287
    decide_pin 0 FREELLMAPI_VERSION "$1" v0.16.80
    echo "${I_INFO[0]}|${I_NOTE[0]}"
}
assert_contains 'an older release moves to the pin' 'FREELLMAPI_VERSION=v0.16.80' "$(in_tool freellmapi_pin_case v0.15.2)"
assert_contains 'a newer one stays' 'newer than the pin' "$(in_tool freellmapi_pin_case v0.17.0)"
assert_not_contains 'and names no release (run_reconfigure passes keep)' 'FREELLMAPI_VERSION=' "$(in_tool freellmapi_pin_case v0.17.0 | cut -d'|' -f1)"
freellmapi_keep_snapshot_case() {
    # shellcheck disable=SC2034  # read by take_snapshot and decide_pin
    SNAPSHOTS=true REQUIRE_SNAPSHOT=true KEEP_PINS=true
    add_item freellmapi 287
    decide_pin 0 FREELLMAPI_VERSION v0.15.2 v0.16.80
    take_snapshot 0 "$RUN_DIR/log" && echo "SNAP=[$SNAP]"
}
reset_mock
printf 'v0.15.2\n' > "$tmp/mock/287.freellmapi"
out=$(in_tool freellmapi_keep_snapshot_case 2>&1)
assert_contains 'with --keep-pins an older release is kept and snapshotted (the CT stays)' 'SNAP=[osr-upg-' "$out"
conf 287 'ai;ai-model;osr-target;freellmapi'; state 287
echo v0.15.2 > "$tmp/mock/287.freellmapi"
run_tool '' --dry-run --only freellmapi --pinned
assert_contains 'the plan runs its provisioner with the pin' \
    "FREELLMAPI_VERSION=$(tables repo_default freellmapi) targets/freellmapi/provision-lxc.sh --reconfigure" "$out"
upstream 'https://api.github.com/repos/tashfeenahmed/freellmapi/releases?per_page=50' '[{"tag_name": "v0.99.1"}]'
run_tool '' --dry-run --only freellmapi --latest freellmapi
assert_contains 'or with the latest GitHub release' 'FREELLMAPI_VERSION=v0.99.1 targets/freellmapi/provision-lxc.sh --reconfigure' "$out"

describe 'only the agents that register get the token, through their environment'
# reconf_case TARGET: what run_reconfigure hands its provisioner.
reconf_case() {
    # shellcheck disable=SC2317  # replaces env for run_reconfigure
    env() { printf 'ARGS %s\n' "$*"; printf 'GOT %s\n' "$(command env | sed -n 's/^OPENWEBUI_ADMIN_TOKEN=//p')"; }
    # shellcheck disable=SC2034  # read by run_reconfigure
    WEBUI_TOKEN=secret-token
    add_item "$1" 282
    ( run_reconfigure 0 unattended )
    printf 'AFTER %s\n' "$(command env | grep -c '^OPENWEBUI_ADMIN_TOKEN=')"
}
reset_mock
out=$(in_tool reconf_case hermes 2>&1)
assert_contains 'Hermes gets it' 'GOT secret-token' "$out"
assert_contains 'and the log says it is not asked for it' 'the one this run was given (12 characters); hermes is not asked' "$out"
assert_eq 'not on its command line' '' "$(grep '^ARGS' <<< "$out" | grep -F secret-token)"
assert_contains 'the export ends with the provisioner' 'AFTER 0' "$out"
out=$(in_tool reconf_case gitea 2>&1)
assert_contains 'Gitea does not get it' $'GOT \nAFTER' "$out"
out=$(in_tool reconf_case freellmapi 2>&1)
assert_contains 'FreeLLMAPI does not get it' $'GOT \nAFTER' "$out"
assert_eq 'nor a router CT (it registered itself when it was made)' '' "$(grep '^ARGS' <<< "$out" | grep -F ROUTER_CT_ID)"
# freellmapi_reconf_case INFO: the release words run_reconfigure hands FreeLLMAPI.
freellmapi_reconf_case() {
    # shellcheck disable=SC2317  # replaces env for run_reconfigure
    env() { printf 'ARGS %s\n' "$*"; }
    add_item freellmapi 287 "$1"
    ( run_reconfigure 0 unattended )
}
out=$(in_tool freellmapi_reconf_case '' 2>&1)
assert_contains 'a kept release is named as keep, so a CT following the pin is not replaced' 'FREELLMAPI_VERSION=keep' "$out"
out=$(in_tool freellmapi_reconf_case 'FREELLMAPI_VERSION=v0.99.1' 2>&1)
assert_contains 'a chosen release is passed as it is' 'FREELLMAPI_VERSION=v0.99.1' "$out"
assert_not_contains 'and not as keep' 'FREELLMAPI_VERSION=keep' "$out"
out=$(in_tool reconf_case opencode 2>&1)
assert_not_contains 'keep is for FreeLLMAPI only' 'FREELLMAPI_VERSION' "$out"
out=$(in_tool reconf_case opencode 2>&1)
assert_contains 'OpenCode gets it (its chat endpoint is registered in Open WebUI)' 'GOT secret-token' "$out"
assert_eq 'not on its command line either' '' "$(grep '^ARGS' <<< "$out" | grep -F secret-token)"
out=$(in_tool reconf_case deepseek-harness 2>&1)
assert_contains 'DeepSeek Harness gets it (its chat endpoint is registered in Open WebUI)' 'GOT secret-token' "$out"
assert_eq 'and not on its command line' '' "$(grep '^ARGS' <<< "$out" | grep -F secret-token)"
out=$(in_tool reconf_case hermes 2>&1)
assert_eq 'Hermes gets no pin, channel, port or name, so it keeps what the CT records' '' \
    "$(grep '^ARGS' <<< "$out" | grep -E 'HERMES_(COMMIT|CHANNEL|API_PORT|API_MODEL_NAME)=')"

describe 'the Hermes HTTP checks'
reset_probe
mkdir -p "$tmp/curl"
cat > "$tmp/probe-bin/curl" <<'MOCK'
#!/bin/sh
# Serves $CURL_DIR/<port>_<path> for http://127.0.0.1:<port>/<path>; honours -o and -w.
out='' write='' url='' prev=''
for a do
    case $prev in -o) out=$a ;; -w) write=$a ;; esac
    case $a in http://*) url=$a ;; esac
    prev=$a
done
f=$CURL_DIR/$(printf '%s' "${url#http://127.0.0.1:}" | tr / _)
if [ -n "$write" ]; then if [ -f "$f" ]; then echo 200; else echo 404; fi; exit 0; fi
[ -f "$f" ] || exit 22
if [ -z "$out" ]; then cat "$f"; fi
MOCK
chmod +x "$tmp/probe-bin/curl"
hermes_probe() {
    local probe
    probe=$(tables eval 'printf "%s" "$HERMES_HTTP_PROBE"')
    # Simulate a CT without curl without relying on Windows-executable symlinks.
    [[ ${PROBE_NO_CURL:-} != true ]] || probe=$'command() { return 1; }\n'"$probe"
    CURL_DIR=$tmp/curl OSR_PROBE_ROOT=$probe_root PATH="$tmp/probe-bin:$PATH" sh -c "$probe"
}
assert_eq 'nothing answers: nothing reported' '' "$(hermes_probe)"
# The router's inventory is polled every POLL_INTERVAL while a target is
# awaited: it must not make the router ask every Ollama model about itself.
router_probe_text=$(tables write_probe /dev/stdout)
assert_contains 'the inventory check refreshes without re-probing capabilities' \
    "-X POST 'http://127.0.0.1:8000/routing/refresh?probe=false'" "$router_probe_text"
assert_eq 'and that is the only refresh it makes' 1 "$(grep -c 'routing/refresh' <<< "$router_probe_text")"
echo '{"status": "ok", "platform": "hermes-agent"}' > "$tmp/curl/8642_health"
echo ok > "$tmp/curl/8765_healthz"
echo '{}' > "$tmp/curl/9119_api_status"
out=$(hermes_probe)
assert_contains 'the gateway health' 'http:hermes-gateway' "$out"
assert_contains 'the dispatcher' 'http:hermes-direct' "$out"
assert_contains 'the dashboard' 'http:hermes-dashboard' "$out"
echo '{"status": "starting"}' > "$tmp/curl/8642_health"
assert_not_contains 'a gateway that is not ok' 'http:hermes-gateway' "$(hermes_probe)"
echo '{"status":"ok"}' > "$tmp/curl/8650_health"
printf 'API_SERVER_KEY=x\nAPI_SERVER_PORT="8650"\n' > "$probe_root/home/hermes/.hermes/.env"
assert_contains 'the port from the agent .env' 'http:hermes-gateway' "$(hermes_probe)"
rm -- "$tmp/curl/8650_health"
assert_not_contains 'and only that port' 'http:hermes-gateway' "$(hermes_probe)"
rc=0; out=$(PROBE_NO_CURL=true hermes_probe) || rc=$?
assert_eq 'no curl in the CT: no HTTP checks' '' "$out"
assert_eq 'and no failure' 0 "$rc"
# The restart after hermes update: only the units the CT has.
mkdir -p "$tmp/restart-bin" "$probe_root/etc/systemd/system"
cat > "$tmp/restart-bin/systemctl" <<'MOCK'
#!/bin/sh
echo "systemctl $*" >> "$RESTART_LOG"
[ "$2" != "${RESTART_FAILS:-}" ]
MOCK
chmod +x "$tmp/restart-bin/systemctl"
hermes_restart() {
    local script
    script=$(tables eval 'printf "%s" "$HERMES_RESTART"')
    : > "$tmp/restart.log"
    RESTART_LOG=$tmp/restart.log OSR_PROBE_ROOT=$probe_root PATH="$tmp/restart-bin:$PATH" sh -c "$script"
}
touch "$probe_root/etc/systemd/system/hermes-gateway.service"
assert_ok 'the restart succeeds' hermes_restart
assert_eq 'a CT with the gateway (and its Webapp): only the gateway is restarted' \
    'systemctl try-restart hermes-gateway.service' "$(cat "$tmp/restart.log")"
touch "$probe_root/etc/systemd/system/hermes-dashboard.service"
assert_ok 'the restart succeeds with both units' hermes_restart
assert_eq 'an older Hermes with its dashboard: both' \
    $'systemctl try-restart hermes-gateway.service\nsystemctl try-restart hermes-dashboard.service' "$(cat "$tmp/restart.log")"
rc=0; RESTART_FAILS=hermes-gateway.service hermes_restart || rc=$?
assert_eq 'a failed restart fails the step' 1 "$rc"
rm -f "$probe_root/etc/systemd/system/hermes-"*.service
reset_mock
conf 282 'ai;ai-tools;osr-target;hermes'; state 282 hermes-gateway
printf 'http:hermes-gateway\nhttp:hermes-dashboard\n' > "$tmp/mock/282.http"
collect_state_case() { add_item hermes 282; collect_state 0; }
out=$(in_tool collect_state_case 2>/dev/null)
assert_contains 'collected for Hermes' 'http:hermes-gateway' "$out"
assert_contains 'with the dashboard' 'http:hermes-dashboard' "$out"
# The gateway's Webapp replaced hermes-dashboard.service: a dashboard active
# before and a gateway active afterwards is no regression.
assert_contains 'the gateway counts as the dashboard it replaced' 'unit:hermes-dashboard' "$out"
state 282 hermes-dashboard hermes-direct
before=$(in_tool collect_state_case 2>/dev/null | grep '^unit:' | LC_ALL=C sort)
state 282 hermes-gateway hermes-direct
after=$(in_tool collect_state_case 2>/dev/null | grep '^unit:' | LC_ALL=C sort)
assert_eq 'so moving from the dashboard to the Webapp loses no unit' '' "$(comm -23 <(echo "$before") <(echo "$after"))"
conf 251 'ai;ai-model;osr-target;strata'
printf 'http:hermes-gateway\n' > "$tmp/mock/251.http"
collect_strata() { add_item strata 251; collect_state 0; }
assert_not_contains 'not for other targets' 'http:hermes' "$(in_tool collect_strata 2>/dev/null)"
assert_contains 'a lost check is named' 'API server /health' "$(printf 'http:hermes-gateway\n' | tables describe_missing)"

describe 'Hermes itself'
# hermes_case UPDATE OUTPUT: process Hermes 282 whose reconfigure prints OUTPUT;
# prints RESULT|NOTE.
hermes_case() {
    # shellcheck disable=SC2034  # read by prepare and process_item
    SNAPSHOTS=false KEEP_SNAPSHOTS=false NOTIFY=false ON_FAILURE=skip HEALTH_TIMEOUT=0 POLL_INTERVAL=0 \
        INCLUDE_STOPPED=false UPDATE_HERMES=$1
    # shellcheck disable=SC2317  # called by run_item
    run_reconfigure() {
        printf '%s\n' "$item_output"
        [[ ! -e $MOCK/282.hermes-pin-after ]] || cp "$MOCK/282.hermes-pin-after" "$MOCK/282.hermes-pin"
    }
    item_output=$2
    add_item hermes 282
    prepare 2>/dev/null
    process_item 0 2>/dev/null
    echo "${I_RESULT[0]}|${I_NOTE[0]}"
}
hermes_reset() {
    reset_mock
    rm -rf -- "${tmp:?}/run"
    conf 282 'ai;ai-tools;osr-target;hermes'; state 282 hermes-gateway
    printf '%040d\n' 0 | tr 0 a > "$tmp/mock/282.hermes-commit"
    touch "$tmp/mock/282.unit-hermes-gateway.service"
}
hermes_reset
out=$(in_tool hermes_case false 'Hermes reconfigured')
assert_eq 'without --update-hermes: the integration is upgraded' \
    'upgraded|integration upgraded; Hermes itself stays at its installed version (--update-hermes updates it)' "$out"
assert_eq 'and hermes update is not run' '' "$(grep RUNUSER "$tmp/mock/installs.log" 2>/dev/null)"
hermes_reset
assert_eq 'a no-op is current, and says Hermes stayed' 'current|Hermes itself stays at its installed version (--update-hermes updates it)' \
    "$(in_tool hermes_case false 'settings unchanged; nothing to do')"
hermes_reset
printf '%040d\n' 0 | tr 0 b > "$tmp/mock/282.hermes-next"
out=$(in_tool hermes_case true 'settings unchanged; nothing to do')
assert_eq '--update-hermes: a moved checkout is an upgrade' \
    "upgraded|Hermes updated: aaaaaaaaaaaa to bbbbbbbbbbbb" "$out"
assert_file_contains 'runs hermes update as the hermes user' \
    'RUNUSER 282 runuser -u hermes -- env -C /home/hermes HOME=/home/hermes /home/hermes/.local/bin/hermes update' "$tmp/mock/installs.log"
assert_file_contains 'restarts the gateway' \
    'SYSTEMCTL 282 systemctl try-restart hermes-gateway.service' "$tmp/mock/installs.log"
assert_eq 'and no dashboard the CT does not have (the Webapp replaced it)' '' \
    "$(grep 'try-restart hermes-dashboard' "$tmp/mock/installs.log")"
assert_eq 'an older Hermes gets no flag it does not know' '' "$(grep -- '--no-gateway-restart' "$tmp/mock/installs.log")"
hermes_reset
touch "$tmp/mock/282.hermes-no-restart-flag" "$tmp/mock/282.unit-hermes-dashboard.service"
printf '%040d\n' 0 | tr 0 b > "$tmp/mock/282.hermes-next"
out=$(in_tool hermes_case true 'settings unchanged; nothing to do')
assert_file_contains 'a Hermes that can leaves the restarts to root' \
    'RUNUSER 282 runuser -u hermes -- env -C /home/hermes HOME=/home/hermes /home/hermes/.local/bin/hermes update --no-gateway-restart' "$tmp/mock/installs.log"
assert_file_contains 'which restarts the gateway' \
    'SYSTEMCTL 282 systemctl try-restart hermes-gateway.service' "$tmp/mock/installs.log"
assert_file_contains 'and an older dashboard the CT still has' \
    'SYSTEMCTL 282 systemctl try-restart hermes-dashboard.service' "$tmp/mock/installs.log"
assert_contains 'and it is still an upgrade' 'upgraded|Hermes updated' "$out"
hermes_reset
assert_eq 'nothing newer: still current' 'current|hermes update found nothing newer (aaaaaaaaaaaa)' \
    "$(in_tool hermes_case true 'settings unchanged; nothing to do')"
hermes_reset
assert_eq 'nothing newer after a reconfigure' 'upgraded|integration upgraded; hermes update found nothing newer (aaaaaaaaaaaa)' \
    "$(in_tool hermes_case true 'Hermes reconfigured')"
hermes_reset
printf '%040d\n' 3 > "$tmp/mock/282.hermes-pin"  # what sed prints from the settings
out=$(in_tool hermes_case true 'settings unchanged; nothing to do')
assert_eq 'a HERMES_COMMIT pin is kept' 'current|Hermes stays at its HERMES_COMMIT pin 000000000000' "$out"
assert_eq 'and hermes update is not run under a pin' '' "$(grep RUNUSER "$tmp/mock/installs.log" 2>/dev/null)"
hermes_reset
printf '%040d\n' 3 > "$tmp/mock/282.hermes-pin-after"
out=$(in_tool hermes_case true 'Hermes reconfigured')
assert_eq 'a pin recorded during reconfigure also prevents the update' \
    'upgraded|integration upgraded; Hermes stays at its HERMES_COMMIT pin 000000000000' "$out"
assert_eq 'and does not run hermes update' '' "$(grep RUNUSER "$tmp/mock/installs.log" 2>/dev/null)"
hermes_reset
touch "$tmp/mock/282.hermes-pin-read-fails"
out=$(in_tool hermes_case true 'Hermes reconfigured')
assert_contains 'an unreadable pin stops the update' 'skipped|upgrade failed (exit 1)' "$out"
assert_eq 'before running hermes update' '' "$(grep RUNUSER "$tmp/mock/installs.log" 2>/dev/null)"
hermes_reset
rm "$tmp/mock/282.hermes-commit"
out=$(in_tool hermes_case true 'Hermes reconfigured')
assert_contains 'an unreadable installed commit stops the update' 'skipped|upgrade failed (exit 1)' "$out"
assert_eq 'before running it' '' "$(grep RUNUSER "$tmp/mock/installs.log" 2>/dev/null)"
hermes_reset
touch "$tmp/mock/282.hermes-update-fails"
out=$(in_tool hermes_case true 'Hermes reconfigured')
assert_contains 'a failed hermes update fails the item' 'skipped|upgrade failed (exit 1) and may have changed the CT' "$out"
assert_contains 'and says no snapshot was taken' 'no snapshot was taken' "$out"
assert_eq 'no restart after a failed update' '' "$(grep SYSTEMCTL "$tmp/mock/installs.log" 2>/dev/null)"
hermes_reset
run_tool '' --dry-run --only hermes
assert_contains 'the plan says Hermes stays' 'Hermes itself stays at its installed version' "$out"
run_tool '' --dry-run --only hermes --update-hermes
assert_contains 'the plan with --update-hermes' 'then hermes update and a restart' "$out"
printf '%040d\n' 3 > "$tmp/mock/282.hermes-pin"  # what sed prints from the settings
run_tool '' --dry-run --only hermes --update-hermes
assert_contains 'the plan under a pin' '--update-hermes does not move a pin' "$out"
assert_eq 'a dry run updates nothing' '' "$(grep RUNUSER "$tmp/mock/installs.log" 2>/dev/null)"

describe 'a provisioner that fails keeps its snapshot and defaults to rolling back'
# fail_case TARGET ID POLICY: an upgrade that exits 1 with every check passing.
fail_case() {
    # shellcheck disable=SC2034  # read by process_item
    SNAPSHOTS=true REQUIRE_SNAPSHOT=false KEEP_SNAPSHOTS=false NOTIFY=false ON_FAILURE=$3 HEALTH_TIMEOUT=0 POLL_INTERVAL=0
    # shellcheck disable=SC2317  # called by process_item
    run_item() { echo 'Hermes is reconfigured, but its firewall sync failed'; return 1; }
    add_item "$1" "$2"
    process_item 0 2>/dev/null
    echo "${I_RESULT[0]}|${I_NOTE[0]}"
}
hermes_reset
out=$(in_tool fail_case hermes 282 rollback)
assert_contains 'Hermes: rolled back' 'rolled-back|' "$out"
assert_file_contains 'to its snapshot' 'rollback 282 osr-upg-' "$tmp/mock/pct.log"
hermes_reset
out=$(in_tool fail_case strata 251 rollback)
assert_contains 'an installer that restores itself is skipped' 'skipped|upgrade failed (exit 1); its own rollback' "$out"
assert_contains 'with its snapshot kept' 'pct rollback 251 osr-upg-' "$out"
assert_eq 'not rolled back' '' "$(grep 'rollback 251' "$tmp/mock/pct.log" | grep -v delsnapshot)"
assert_eq 'nor deleted' '' "$(grep 'delsnapshot 251' "$tmp/mock/pct.log")"
hermes_reset
out=$(in_tool fail_case hermes 282 skip)
assert_contains '--on-failure skip keeps the snapshot' 'snapshot osr-upg-' "$out"
assert_contains 'and says it may have changed the CT' 'may have changed the CT' "$out"

describe 'Gitea and Mattermost keep their release'
reset_mock
conf 275 'ai;ai-tools;osr-target;gitea'; state 275 gitea
run_tool '' --dry-run --only gitea
assert_contains 'the plan says so' 'does not pin the gitea release' "$out"
item_case() {  # item_case TARGET ID OUTPUT: run one item whose upgrade prints OUTPUT
    # shellcheck disable=SC2034  # read by process_item
    SNAPSHOTS=false KEEP_SNAPSHOTS=false NOTIFY=false ON_FAILURE=skip HEALTH_TIMEOUT=0 POLL_INTERVAL=0
    # shellcheck disable=SC2317  # called by process_item
    run_item() { printf '%s\n' "$item_output"; }
    item_output=$3
    add_item "$1" "$2"
    [[ ! -f $RUN_DIR/seed.log ]] || cp "$RUN_DIR/seed.log" "$RUN_DIR/$1@$2.log"
    process_item 0 2>/dev/null
    echo "${I_RESULT[0]}"
}
rm -rf "$tmp/run"
assert_eq 'reported as re-applied' reapplied "$(in_tool item_case gitea 275 'Gitea setup done')"

describe 'Gitea, Mattermost and OpenClaw move to a newer release when asked'
move_fixtures() {
    reset_mock
    upstream 'https://api.github.com/repos/go-gitea/gitea/tags?per_page=100' '[{"name": "v28.5.0"}]'
    upstream 'https://api.github.com/repos/mattermost/mattermost/releases?per_page=50' '[{"tag_name": "v11.7.18"}, {"tag_name": "v12.2.1"}]'
    upstream https://registry.npmjs.org/-/package/openclaw/dist-tags '{"latest": "2026.12.20"}'
}
# move_case TARGET INSTALLED ANSWER: the question, the choice, the plan and what the provisioner gets.
move_case() {
    # shellcheck disable=SC2034  # read by decide_releases
    INTERACTIVE=${MOVE_INTERACTIVE:-true} INCLUDE_STOPPED=false PINNED_ONLY=false UPDATE_HERMES=false LATEST=${MOVE_LATEST:-} WEBUI_TOKEN=x
    ct_running() { return 0; }
    ask() { printf '%s\n' "$1"; REPLY=${ANSWER:-$2}; }
    installed_release() { echo "$INSTALLED"; }
    local INSTALLED=$2 ANSWER=$3
    add_item "$1" 275
    decide_releases 2>&1
    [[ -n ${I_RESULT[0]} ]] || decide_move 0
    printf 'RESULT %s|%s\nPLAN %s\n' "${I_RESULT[0]}" "${I_NOTE[0]}" "$(describe_item 0)"
    env() { printf 'ARGS %s\n' "$*"; }
    [[ -n ${I_RESULT[0]} ]] || run_reconfigure 0 unattended 2>/dev/null
}
move_fixtures
out=$(in_tool move_case gitea 28.2.0 '')
assert_contains 'Gitea offers the newer release, as the default' 'gitea: re-apply its setup (R), upgrade to latest 28.5.0 (U), keep 28.2.0 (K)? [r/U/k]' "$out"
assert_contains 'its provisioner gets it' ' GITEA_VERSION=28.5.0 bash ' "$(grep '^ARGS' <<< "$out")"
assert_contains 'the plan says so' 'PLAN GITEA_VERSION=28.5.0 targets/gitea/provision-lxc.sh --reconfigure (moves it' "$out"
assert_contains 'and the note' 'RESULT |28.2.0 -> 28.5.0 (latest upstream)' "$out"
out=$(in_tool move_case gitea 28.2.0 r)
assert_eq 'r leaves the release alone' '' "$(grep '^ARGS' <<< "$out" | grep GITEA_VERSION)"
out=$(in_tool move_case gitea 28.5.0 '')
assert_contains 'nothing newer: not offered' 'gitea: re-apply its setup (R), keep 28.5.0 (K)? [R/k]' "$out"
out=$(in_tool move_case mattermost 12.0.1 u)
assert_contains 'Mattermost: highest release, not the newest listed' ' MATTERMOST_VERSION=12.2.1 bash ' "$(grep '^ARGS' <<< "$out")"
assert_contains 'and says it needs a snapshot' 'upgrade to latest 12.2.1 after a snapshot (U)' "$out"
out=$(in_tool move_case openclaw 2026.10.9 u)
assert_contains 'OpenClaw' ' OPENCLAW_VERSION=2026.12.20 bash ' "$(grep '^ARGS' <<< "$out")"
out=$(MOVE_INTERACTIVE=false in_tool move_case openclaw 2026.10.9 '')
assert_eq 'unattended: the release stays' '' "$(grep '^ARGS' <<< "$out" | grep OPENCLAW_VERSION)"
out=$(MOVE_INTERACTIVE=false MOVE_LATEST=openclaw in_tool move_case openclaw 2026.10.9 '')
assert_contains 'unless --latest names it' ' OPENCLAW_VERSION=2026.12.20 bash ' "$(grep '^ARGS' <<< "$out")"
out=$(MOVE_LATEST=all in_tool move_case gitea '?' '')
assert_eq 'an unknown installed release is not moved' '' "$(grep '^ARGS' <<< "$out" | grep GITEA_VERSION)"
rm -rf "$tmp/run"
assert_eq 'a move is reported as upgraded' upgraded "$(in_tool item_case gitea 275 'OSR-RELEASE: moved 28.2.0 to 28.5.0')"
rm -rf "$tmp/run"
assert_eq 'an apt repository without it is not' reapplied "$(in_tool item_case mattermost 275 'OSR-RELEASE: unavailable 12.2.1; stays at 12.0.1')"
snapshot_case() {  # snapshot_case TARGET INFO SNAPSHOTS
    # shellcheck disable=SC2034  # read by take_snapshot
    SNAPSHOTS=$3 REQUIRE_SNAPSHOT=false RUN_STAMP=t
    add_item "$1" 275; I_INFO[0]=$2
    if take_snapshot 0 "$RUN_DIR/snap.log" 2>/dev/null; then echo goes on; else echo not upgraded; fi
}
touch "$tmp/mock/275.nosnap"
assert_eq 'Mattermost does not move without a snapshot' 'not upgraded' "$(in_tool snapshot_case mattermost ' MATTERMOST_VERSION=12.2.1' true)"
assert_eq 'nor OpenClaw with --no-snapshot' 'not upgraded' "$(in_tool snapshot_case openclaw ' OPENCLAW_VERSION=2026.12.20' false)"
assert_eq 'its setup alone does' 'goes on' "$(in_tool snapshot_case mattermost '' true)"
assert_eq 'and Gitea, which restores itself' 'goes on' "$(in_tool snapshot_case gitea ' GITEA_VERSION=28.5.0' true)"
rm -rf "$tmp/run"

describe 'MQTT is compared with the package its CT is offered'
reset_mock
conf 290 'ai;ai-tools;osr-target;mqtt'; state 290 mosquitto
echo 2.0.21-1 > "$tmp/mock/290.installed"; echo 2.0.21-1+deb13u1 > "$tmp/mock/290.candidate"
run_tool '' --dry-run --only mqtt
assert_contains 'an update is seen' "$(printf '%-18s %-6s %-22s %-22s %-17s %s' 'mqtt (Mosquitto)' 290 2.0.21-1 - 'update available' '2.0.21-1+deb13u1')" "$out"
rm "$tmp/mock/290.candidate"
run_tool '' --dry-run --only mqtt
assert_contains 'an unreachable repository is not "up to date"' 'unknown: the lookup failed' "$out"

describe 'only the last attempt says whether anything changed'
reset_mock
rm -rf "$tmp/run"; mkdir -p "$tmp/run"
echo 'earlier attempt: same commit: nothing to do' > "$tmp/run/seed.log"
assert_eq 'an upgrade after an earlier no-op' upgraded "$(in_tool item_case strata 251 'upgraded to the new commit')"
assert_eq 'a no-op' current "$(in_tool item_case strata 251 'Strata is up to date and healthy; nothing to do.')"
rm -rf "$tmp/run"

describe 'CTs on other cluster nodes'
reset_mock
conf 280 'ai;ai-tools;osr-router;openwebui'; state 280 osr-router
conf 351 'ai;ai-model;osr-target;strata' pve2; state 351 strata
conf 361 'ai;ai-model;osr-target;maya' pve3; state 361 maya
run_tool '' --list
assert_contains 'lists a CT on another node with its node' $'strata\t351\tpve2' "$out"
assert_contains 'and one on this node' $'ollama\t252\tpve1' "$out"
run_tool '' --dry-run --skip router,open-webui
plan=$(sed -n '/==== Plan ====/,$p' <<< "$out")
assert_contains 'the plan shows the node' 'pve2' "$(grep '^strata  *351' <<< "$plan")"
assert_contains 'an offline node is reported' 'not-run: node pve3 is offline in the cluster' "$(grep '^maya' <<< "$plan")"
assert_eq 'without trying to reach it' '' "$(grep '^pve3 ' "$tmp/mock/ssh.log" 2>/dev/null)"
run_tool '' --yes --only strata
assert_eq 'a CT on another node is upgraded' upgraded "$(summary_line strata 351)"
assert_file_contains 'through SSH to its node, at its cluster address' 'pve2 root@10.0.0.2' "$tmp/mock/ssh.log"
assert_file_contains 'snapshotted there' 'pve2 snapshot 351 osr-upg-' "$tmp/mock/pct.log"
assert_file_contains 'upgraded there' 'pve2 exec 351 -- env bash /root/strata-target-deploy/install-target.sh --upgrade' "$tmp/mock/pct.log"
assert_eq 'with the files from this clone' "$(cat "$ROOT/targets/strata/install-target.sh")" "$(cat "$tmp/mock/pushed-351-install-target.sh" 2>/dev/null)"
assert_eq 'leaving no copies on that node' '' "$(ls -A "$tmp/remote-tmp")"
assert_contains 'the summary names the node' 'pve2' "$(grep '^strata' "$tmp"/logs/*/summary.txt)"
echo break > "$tmp/mock/351.upgrade"
run_tool '' --yes --only strata
assert_eq 'a broken upgrade there is rolled back there' rolled-back "$(summary_line strata 351)"
assert_file_contains 'by that node' 'pve2 rollback 351 osr-upg-' "$tmp/mock/pct.log"
rm "$tmp/mock/351.upgrade"
touch "$tmp/mock/down-pve2"
rm -f "$tmp/mock/pct.log"
run_tool '' --yes --only strata
assert_eq 'an unreachable node is not run' not-run "$(summary_line strata 351)"
assert_contains 'saying how to check it' 'node pve2 does not answer as root over SSH' "$(grep '^strata' "$tmp"/logs/*/summary.txt)"
assert_eq 'and the run does not count it as upgraded' 0 "$(grep -c 'pve2 exec 351 -- env' "$tmp/mock/pct.log")"
rm "$tmp/mock/down-pve2"

describe '--node limits the run to some nodes'
run_tool '' --list --node pve2
assert_contains 'keeps that node' $'strata\t351\tpve2' "$out"
assert_not_contains 'drops the others' $'ollama\t252' "$out"
assert_not_contains 'including the router' $'router\t280' "$out"
run_tool '' --dry-run --node pve2
assert_not_contains 'still uses the one router for checks' 'No router CT' "$out"

describe 'several OSR installations in one cluster'
conf 380 'ai;ai-tools;osr-router;openwebui' pve2; state 380 osr-router
run_tool '' --list
assert_eq 'two routers need a choice' 1 "$rc"
assert_contains 'naming both with their nodes' '280 on pve1, 380 on pve2' "$out"
run_tool '' --list --node pve2
assert_contains '--node picks the one on that node' $'router\t380\tpve2' "$out"
ROUTER_CT_ID=280 run_tool '' --list
assert_contains 'ROUTER_CT_ID picks one' $'router\t280\tpve1' "$out"
rm "$tmp/nodes/pve2/lxc/380.conf"

describe 'what a CT needs on another node'
reset_mock
conf 280 'ai;ai-tools;osr-router;openwebui' pve2; state 280 osr-router
conf 282 'ai;ai-tools;osr-target;hermes'; state 282 hermes-gateway
conf 290 'ai;ai-tools;osr-target;mqtt' pve2; state 290 mosquitto
printf 'target=hermes\nnative=false\n' > "$tmp/mock/282.hcom"
touch "$tmp/mock/down-pve2"
run_tool '' --dry-run --skip router,open-webui,mqtt
assert_contains 'an agent whose router is unreachable is not run' \
    'not-run: needs the router CT 280: node pve2 does not answer' "$(grep '^hermes' <<< "$out")"
assert_contains 'hcom whose broker is unreachable is not run' \
    'not-run: needs the broker CT 290: node pve2 does not answer' "$(grep '^hcom' <<< "$out")"
assert_contains 'and router checks are off' 'The router CT 280: node pve2 does not answer' "$out"
rm "$tmp/mock/down-pve2"

describe 'a node without SSH can be repaired from the run'
reset_mock
conf 351 'ai;ai-model;osr-target;strata' pve2; state 351 strata
# The SSH tool's stand-in: records its arguments and repairs pve2.
cat > "$tmp/cluster-ssh-tool" <<'EOF'
printf '%s\n' "$*" >> "$MOCK/ssh-tool.log"
rm -f "$MOCK/down-pve2"
EOF
touch "$tmp/mock/down-pve2"
OSR_CLUSTER_SSH_TOOL=$tmp/cluster-ssh-tool run_tool 'y\nn\n' --only strata
assert_contains 'names the node before the plan' 'do not answer as root over SSH: pve2' "$(sed -n '1,/==== Plan ====/p' <<< "$out")"
assert_eq 'runs the SSH tool for that node only' '--node pve2' "$(cat "$tmp/mock/ssh-tool.log" 2>/dev/null)"
assert_contains 'then plans its CTs' 'install-target.sh --upgrade' "$(grep '^strata  *351' <<< "$out")"
touch "$tmp/mock/down-pve2"; rm -f "$tmp/mock/ssh-tool.log"
OSR_CLUSTER_SSH_TOOL=$tmp/cluster-ssh-tool run_tool 'n\nn\n' --only strata
assert_eq 'declined: the tool is not run' '' "$(cat "$tmp/mock/ssh-tool.log" 2>/dev/null)"
assert_contains 'and its CTs are not run' 'not-run: node pve2 does not answer' "$(grep '^strata  *351' <<< "$out")"
OSR_CLUSTER_SSH_TOOL=$tmp/cluster-ssh-tool run_tool '' --yes --only strata
assert_contains 'unattended: says what to run' 'Check and repair with: bash '"$tmp"'/cluster-ssh-tool --node pve2' "$out"
assert_eq 'without running it' '' "$(cat "$tmp/mock/ssh-tool.log" 2>/dev/null)"
rm -f "$tmp/mock/down-pve2"
rm -f "$tmp/mock/ssh-tool.log"
OSR_CLUSTER_SSH_TOOL=$tmp/cluster-ssh-tool run_tool 'n\n' --only strata
assert_not_contains 'nothing to offer when every node answers' 'do not answer as root over SSH' "$out"

describe '--only checks the nodes of the selected CTs and the router'
nodes_checked() { sed -n 's/^Status: Checking cluster node \([^ ]*\) .*/\1/p' <<< "$out" | sort | paste -sd' ' -; }
reset_mock
conf 282 'ai;ai-tools;osr-target;hermes' pve2; state 282 hermes-gateway
printf 'target=hermes\nnative=false\n' > "$tmp/mock/282.hcom"
touch "$tmp/mock/down-pve2"
OSR_CLUSTER_SSH_TOOL=$tmp/cluster-ssh-tool run_tool 'n\n' --only strata --pinned
assert_eq 'another node is not checked' pve1 "$(nodes_checked)"
assert_not_contains 'nor offered for repair' 'do not answer as root over SSH' "$out"
assert_contains 'and the target is planned' 'install-target.sh --upgrade' "$(grep '^strata  *251' <<< "$out")"
for only in hermes 282 hermes@282 hcom hcom@282 strata,hermes; do
    run_tool '' --dry-run --only "$only"
    assert_contains "--only $only names its node" 'do not answer as root over SSH: pve2' "$out"
done
run_tool '' --dry-run --only strata,hermes --skip hermes
assert_eq 'a skipped target does not count' pve1 "$(nodes_checked)"
run_tool '' --dry-run
assert_contains 'without --only every node is checked' 'do not answer as root over SSH: pve2' "$out"
conf 280 'ai;ai-tools;osr-router;openwebui' pve2; state 280 osr-router
run_tool '' --dry-run --only strata
assert_contains 'the router node is always checked' 'do not answer as root over SSH: pve2' "$out"
rm -f "$tmp/mock/down-pve2"

describe 'one run at a time in the cluster'
reset_mock
printf 'node=pve2 pid=4242 started=2026-11-07T12:00:00-08:00\n' > "$tmp/cluster.lock"
run_tool '' --yes --only strata
assert_eq 'refuses while another node holds the lock' 1 "$rc"
assert_contains 'naming the holder' 'node=pve2 pid=4242' "$out"
assert_eq 'and leaves its lock alone' 'node=pve2 pid=4242 started=2026-11-07T12:00:00-08:00' "$(cat "$tmp/cluster.lock")"
run_tool '' --dry-run
assert_eq 'a dry run does not need it' 0 "$rc"
( exit 0 ) & dead_pid=$!; wait "$dead_pid"
printf 'node=pve1 pid=%s started=then\n' "$dead_pid" > "$tmp/cluster.lock"
run_tool '' --yes --only strata
assert_contains 'takes over a lock left by a finished run on this node' 'Taking over the cluster lock' "$out"
assert_eq 'and upgrades' upgraded "$(summary_line strata 251)"
assert_eq 'releasing the lock afterwards' '' "$(cat "$tmp/cluster.lock" 2>/dev/null)"

describe 'provisioners see the whole cluster'
reset_mock
conf 280 'ai;ai-tools;osr-router;openwebui' pve2; state 280 osr-router
printf 'net0: name=eth0,bridge=vmbr0,ip=10.0.2.80/24,gw=10.0.2.1\n' >> "$tmp/nodes/pve2/lxc/280.conf"
cluster_case() {
    printf 'LXC %s\n' "$(cd "$PVE_LXC_DIR" && ls | tr '\n' ' ')"
    printf 'PCT %s\n' "$(bash -c 'command -v pct')"
    pct status 280 >/dev/null && printf 'STATUS ok\n'
    # The shared helpers every provisioner sources look tags and addresses up
    # there; a provisioner is a separate process, so they run in one here.
    # shellcheck disable=SC2016  # expanded by the child
    bash -c 'source "$1"; printf "ROUTER %s\nNET %s\n" "$(pve_tagged_ct osr-router)" "$(pve_ct_net 280 ip)"' \
        _ "$ROOT/targets/pve-select.sh"
}
rm -rf "$tmp/run"
out=$(in_tool cluster_case 2>&1)
assert_contains 'PVE_LXC_DIR holds every node'"'"'s CTs' 'LXC 251.conf 252.conf 280.conf' "$out"
assert_contains 'children run the wrapper as pct' "PCT $tmp/run/bin/pct" "$out"
assert_contains 'which reaches the other node' 'STATUS ok' "$out"
assert_file_contains 'over SSH' 'pve2 status 280' "$tmp/mock/pct.log"
assert_contains 'pve-select finds a router on another node' 'ROUTER 280' "$out"
assert_contains 'and reads its address' 'NET 10.0.2.80' "$out"
rm -rf "$tmp/run"

describe 'a pct-cluster stub left on PATH is not taken for the real pct'
reset_mock
conf 251 'ai;osr-target'; state 251 x
mkdir -p "$tmp/stale"
printf '#!/bin/sh\nexec bash %q "$@"\n' "$ROOT/tools/pct-cluster.sh" > "$tmp/stale/pct"
chmod +x "$tmp/stale/pct"
stale_case() {
    ( export PATH="$tmp/stale:$tmp/bin:$PATH" "${CLUSTER_ENV[@]}" PVE_FW_DIR="$tmp/fw" \
             OSR_UPGRADE_TTY="${OSR_UPGRADE_TTY:-$tmp/no-tty}"
      # shellcheck disable=SC1090
      source "$TOOL"; set +u
      RUN_DIR=$tmp/run; mkdir -p "$RUN_DIR"
      setup_cluster
      printf 'REAL %s\n' "$OSR_REAL_PCT"
      pct status 251 && printf 'LOCAL ok\n' )
}
out=$(stale_case 2>&1)
assert_contains 'the stub is skipped' "REAL $tmp/bin/pct" "$out"
assert_contains 'and the run says why' "Ignoring $tmp/stale/pct on PATH" "$out"
assert_contains 'so a CT on this node is reached' 'LOCAL ok' "$out"
assert_not_contains 'without the wrapper looping' 'leads back to this wrapper' "$out"
rm -rf "$tmp/run" "$tmp/stale"

describe 'options'
assert_status 'unknown option' 2 env PATH="$tmp/bin:$PATH" bash "$TOOL" --bogus
assert_status 'bad --on-failure' 1 env PATH="$tmp/bin:$PATH" "${CLUSTER_ENV[@]}" bash "$TOOL" --on-failure maybe
assert_status 'snapshot options conflict' 1 env PATH="$tmp/bin:$PATH" "${CLUSTER_ENV[@]}" bash "$TOOL" --no-snapshot --require-snapshot
assert_status 'empty --only is refused' 1 env PATH="$tmp/bin:$PATH" "${CLUSTER_ENV[@]}" bash "$TOOL" --only=
assert_status '--pinned with --latest is refused' 1 env PATH="$tmp/bin:$PATH" "${CLUSTER_ENV[@]}" bash "$TOOL" --pinned --latest all
assert_status '--latest with an unknown component is refused' 1 env PATH="$tmp/bin:$PATH" "${CLUSTER_ENV[@]}" bash "$TOOL" --latest mqtt --list
assert_status 'empty --latest is refused' 1 env PATH="$tmp/bin:$PATH" "${CLUSTER_ENV[@]}" bash "$TOOL" --latest=
assert_status 'empty --node is refused' 1 env PATH="$tmp/bin:$PATH" "${CLUSTER_ENV[@]}" bash "$TOOL" --node=
assert_status 'unknown --node is refused' 1 env PATH="$tmp/bin:$PATH" "${CLUSTER_ENV[@]}" bash "$TOOL" --node=pve9 --list
assert_status 'unknown --only is refused' 1 env PATH="$tmp/bin:$PATH" "${CLUSTER_ENV[@]}" bash "$TOOL" --only=unknown --list
assert_status 'missing cluster lock directory is refused' 1 env PATH="$tmp/bin:$PATH" "${CLUSTER_ENV[@]}" OSR_UPGRADE_CLUSTER_LOCK="$tmp/no-lock-dir/lock" bash "$TOOL" --yes --only=ollama
# A lock the cluster filesystem will not take (read-only without quorum):
# nothing can create a file where a directory is, not even root.
reset_mock
mkdir -p "$tmp/lock-unwritable/lock"
rc=0
out=$(env PATH="$tmp/bin:$PATH" "${CLUSTER_ENV[@]}" OSR_UPGRADE_CLUSTER_LOCK="$tmp/lock-unwritable/lock" \
          OSR_UPGRADE_LOG_DIR="$tmp/logs" OSR_UPGRADE_LOCK="$tmp/lock" bash "$TOOL" --yes --only=ollama 2>&1) || rc=$?
assert_eq 'a lock that cannot be created stops the run' 1 "$rc"
assert_contains 'saying the cluster filesystem would not take it' 'Cannot create the cluster lock' "$out"
assert_contains 'and how to check quorum' 'pvecm status' "$out"
assert_not_contains 'not blaming another run' 'Another upgrade-all.sh holds' "$out"

describe 'a Colibri CT keeps its model unless --colibri-model asks'
colibri_ct() {
    reset_mock
    conf 270 'ai;ai-model;osr-target;colibri'; state 270 colibri
    echo 65536 > "$tmp/mock/270.memory"
    printf '{"repo": "Justvugg/Qwen3-Coder-30B-A3B-colibri-int4", "revision": "d839110a17d31b4e6fa9f3d973b751f779b6b9c6", "complete": true}\n' \
        > "$tmp/mock/270.manifest"
}
colibri_ct
run_tool 'y\n' --only colibri --pinned
assert_eq 'a plain run succeeds' 0 "$rc"
assert_not_contains 'a plain run does not ask about the model' 'Serve another model' "$out"
assert_not_contains 'nor shows the model menu' 'glm-5.3 ' "$out"
assert_contains 'it still upgrades' 'bash /root/colibri-target-deploy/install-target.sh --upgrade' "$(cat "$tmp/mock/installs.log" 2>/dev/null)"
assert_not_contains 'and keeps the model' 'install-target.sh --model' "$(cat "$tmp/mock/installs.log" 2>/dev/null)"
assert_eq 'reported as upgraded' upgraded "$(summary_line colibri 270)"
colibri_ct
run_tool 'y\n' --only colibri --pinned --dry-run
assert_not_contains 'a plain dry run says nothing about the model' 'whether to change it' "$out"
colibri_ct
run_tool 'y\nglm-5.3\ny\n' --only colibri --pinned --colibri-model
assert_eq 'the run succeeds' 0 "$rc"
assert_contains 'it names the served model' 'Colibri CT 270 serves Qwen3-Coder-30B-A3B int4 (19.4 GB)' "$out"
assert_contains 'the menu shows what fits' 'glm-5.3                 GLM-5.3                          419.3 GB  RAM  16- 24 GiB  fits' "$out"
assert_contains 'the plan names the model change' 'then install-target.sh --model: serve GLM-5.3 (419.3 GB)' "$out"
install_lines=$(grep '^INSTALL 270 ' "$tmp/mock/installs.log")
assert_contains 'the upgrade runs first' 'bash /root/colibri-target-deploy/install-target.sh --upgrade' "$install_lines"
assert_contains 'then the model change' 'NONINTERACTIVE=true COLIBRI_MODEL_ID=glm-5.3 bash /root/colibri-target-deploy/install-target.sh --model' "$install_lines"
assert_eq 'in that order' '--upgrade --model' "$(sed -n 's/.*install-target.sh \(--[a-z]*\)$/\1/p' <<< "$install_lines" | paste -sd' ')"
assert_eq 'reported as upgraded' upgraded "$(summary_line colibri 270)"
colibri_ct
run_tool 'n\ny\n' --only colibri --pinned --colibri-model
assert_eq 'keeping the model succeeds' 0 "$rc"
assert_not_contains 'no model change without a yes' 'install-target.sh --model' "$(cat "$tmp/mock/installs.log" 2>/dev/null)"
colibri_ct
run_tool '' --only colibri --pinned --yes --colibri-model
assert_not_contains 'an unattended run never asks' 'Serve another model' "$out"
assert_contains 'and says why the model is kept' 'Colibri CT 270 keeps its model: --colibri-model asks on a terminal' "$out"
assert_not_contains 'nor changes the model' 'install-target.sh --model' "$(cat "$tmp/mock/installs.log" 2>/dev/null)"
colibri_ct
run_tool 'y\n' --only colibri --pinned --dry-run --colibri-model
assert_contains 'a dry run only says it would ask' 'without --dry-run, a run asks whether to change it' "$out"

summary
