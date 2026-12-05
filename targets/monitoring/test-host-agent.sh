#!/usr/bin/env bash
# targets/monitoring/host-agent.sh and add-host.sh without a real host:
# host-agent.sh runs against a temporary root (OSR_HOST_TEST_ROOT) with
# stubbed systemctl, curl, ip, ufw and nvidia-smi and a fake node_exporter
# tarball; add-host.sh runs against stubbed pct and ssh (which runs the remote
# command here). Install, unchanged rerun, rollbacks, GPU metrics, the three
# firewalls, uninstall, and adding, listing and removing hosts. Nothing is
# downloaded or started.
set -Eeuo pipefail
exec </dev/null
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
agent=$here/host-agent.sh
passed=0
out=''
pass() { passed=$((passed + 1)); printf 'PASS %s\n' "$1"; }
fail() { printf 'FAIL %s\n%s\n' "$1" "$out" >&2; exit 1; }
has() { [[ $out == *"$1"* ]] || fail "output lacks: $1"; }
lacks() { [[ $out != *"$1"* ]] || fail "output contains: $1"; }
tmp=$(mktemp -d "${TMPDIR:-/tmp}/monitoring-host-test.XXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
HASH='$2a$10$'"$(printf '%053d' 0 | tr 0 B)"
bash_bin=$(command -v bash)

# --- Stubs and the fake release --------------------------------------------------------
bin=$tmp/bin state=$tmp/state log=$tmp/calls.log rel=$tmp/releases
mkdir -p "$bin" "$state" "$rel" "$tmp/gpu-bin"
stub() { printf '#!/usr/bin/env bash\n%s\n' "$2" > "$bin/$1"; chmod +x "$bin/$1"; }
stub firewall-cmd "echo \"firewall-cmd \$*\" >> '$log'; [[ \$1 != --state ]] || [[ -e '$tmp/firewalld-active' ]]"
for name in useradd userdel journalctl sleep apt-get; do stub "$name" "echo \"$name \$*\" >> '$log'; exit 0"; done
stub ip 'echo "192.0.2.90 via 192.0.2.1 dev eth0 src ${FAKE_SRC:-192.0.2.50} uid 0"'
stub uname 'echo "${FAKE_ARCH:-x86_64}"'
stub hostname 'echo gpu1'
stub install 'a=(); while (( $# )); do case $1 in -o|-g) shift 2;; *) a+=("$1"); shift;; esac; done; exec /usr/bin/install "${a[@]}"'
stub ufw "echo \"ufw \$*\" >> '$log'; [[ \$1 != status ]] || { [[ -e '$tmp/ufw-active' ]] && echo 'Status: active' || echo 'Status: inactive'; }; [[ \$1 != allow || -z \${FAKE_UFW_ALLOW_FAIL:-} ]]"
cat > "$bin/systemctl" <<EOF
#!/usr/bin/env bash
echo "systemctl \$*" >> '$log'
args=(); for a in "\$@"; do case \$a in --quiet|--now) ;; *) args+=("\$a") ;; esac; done
case \${args[0]} in
  is-active) [[ -e '$state'/\${args[1]} ]] ;;
  is-failed) exit 1 ;;
  restart|start)
    if [[ -n \${FAKE_RESTART_FAIL:-} && \${args[1]} == "\$FAKE_RESTART_FAIL" ]]; then exit 1; fi
    touch '$state'/\${args[1]} ;;
  disable) [[ " \$* " != *' --now '* ]] || for u in "\${args[@]:1}"; do rm -f '$state'/"\$u"; done ;;
  *) exit 0 ;;
esac
EOF
cat > "$bin/curl" <<EOF
#!/usr/bin/env bash
echo "curl \$*" >> '$log'
url=\${*: -1} output=''
while (( \$# )); do case \$1 in -o) output=\$2; shift ;; esac; shift; done
case \$url in
  https://github.com/*) cp '$rel'/"\${url##*/}" "\$output" ;;
  http://*/metrics) printf '%s' "\${FAKE_CODE:-401}" ;;
esac
EOF
chmod +x "$bin/systemctl" "$bin/curl"
cat > "$tmp/gpu-bin/nvidia-smi" <<'EOF'
#!/usr/bin/env bash
echo '0, NVIDIA GeForce RTX 4090, 61, 37, 20480, 24564, 312.40'
echo '1, NVIDIA RTX A4000, 45, 0, 512, 16376, [N/A]'
EOF
chmod +x "$tmp/gpu-bin/nvidia-smi"
mkdir -p "$tmp/build/node_exporter-9.9.9.linux-amd64"
printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/build/node_exporter-9.9.9.linux-amd64/node_exporter"
chmod +x "$tmp/build/node_exporter-9.9.9.linux-amd64/node_exporter"
tar -czf "$rel/node_exporter-9.9.9.linux-amd64.tar.gz" -C "$tmp/build" node_exporter-9.9.9.linux-amd64
SUM=$(sha256sum "$rel/node_exporter-9.9.9.linux-amd64.tar.gz" | cut -d' ' -f1)

root=$tmp/root
ha() {  # ha [ENV=VAL ...] [ARGS]: host-agent.sh as root of $root
  local -a envs=() args=()
  local arg
  for arg in "$@"; do if [[ $arg == *=* && $arg != -* ]]; then envs+=("$arg"); else args+=("$arg"); fi; done
  env -i "PATH=$bin:$PATH" HOME="$tmp" OSR_HOST_TEST_ROOT="$root" READY_TIMEOUT=2 \
    NODE_EXPORTER_PASSWORD_HASH="$HASH" MONITORING_IP=192.0.2.90 NODE_EXPORTER_VERSION=9.9.9 NODE_EXPORTER_SHA256="$SUM" GPU_METRICS=false \
    "${envs[@]}" "$bash_bin" "$agent" "${args[@]}"
}

# --- Dry runs and validation ------------------------------------------------------------
out=$(ha --dry-run 2>&1) || fail 'dry run failed'
has 'install node_exporter 9.9.9 (linux-amd64, SHA-256 checked) as osr-node-exporter.service on 192.0.2.50:9100'
has 'basic authentication'; has 'no active host firewall found'; lacks 'GPU'; has 'bind=192.0.2.50:9100'
out=$(env -i "PATH=$bin:$PATH" NODE_EXPORTER_PASSWORD_HASH="$HASH" MONITORING_IP=192.0.2.90 FAKE_ARCH=aarch64 \
      "$bash_bin" "$agent" --dry-run 2>&1) || fail 'arm64 dry run failed'
has 'node_exporter 1.13.1 (linux-arm64'
refuse() {
  local expect=$1; shift
  if out=$(ha "$@" --dry-run 2>&1); then fail "accepted: $*"; fi
  has "$expect"
}
refuse 'Set NODE_EXPORTER_PASSWORD_HASH' NODE_EXPORTER_PASSWORD_HASH=plain-password
refuse "Set MONITORING_IP" MONITORING_IP=monitoring
refuse 'Invalid NODE_EXPORTER_PORT' NODE_EXPORTER_PORT=0
refuse 'GPU_METRICS must be auto, true or false' GPU_METRICS=yes
refuse 'is not the pinned release' NODE_EXPORTER_SHA256=
refuse 'No node_exporter release for mips' FAKE_ARCH=mips
refuse 'Invalid BIND_IP' BIND_IP=300.1.1.1
pass 'dry runs pick the architecture and the address towards the monitoring CT; bad settings are refused'

# --- Install, rerun, rollbacks -----------------------------------------------------------
out=$(ha 2>&1) || fail 'install failed'
has 'osr-node-exporter 9.9.9 on 192.0.2.50:9100 (basic auth); firewall: none.'; has 'bind=192.0.2.50:9100'
unit=$(cat "$root/etc/systemd/system/osr-node-exporter.service")
[[ $unit == *'--web.listen-address=192.0.2.50:9100'* && $unit == *'--web.config.file=/etc/osr-node-exporter/web.yml'* &&
   $unit == *'ProtectSystem=strict'* && $unit == *'User=node-exporter'* && $unit == *'--collector.textfile.directory=/var/lib/osr-node-exporter/textfile'* ]] ||
  fail "unit: $unit"
[[ $(<"$root/etc/osr-node-exporter/web.yml") == "basic_auth_users:"$'\n'"  prometheus: $HASH" ]] || fail 'web.yml'
[[ $(readlink "$root/opt/osr-node-exporter/current") == releases/node_exporter-9.9.9.linux-amd64 ]] || fail 'release link'
[[ $(stat -c %a "$root/opt/osr-node-exporter/releases/node_exporter-9.9.9.linux-amd64/node_exporter") == 755 &&
   $(stat -c %a "$root/opt/osr-node-exporter/releases/node_exporter-9.9.9.linux-amd64") == 755 ]] ||
  fail 'node_exporter is not runnable by its service user'
[[ -e $state/osr-node-exporter.service ]] || fail 'not started'
[[ ! -e $root/etc/systemd/system/osr-gpu-metrics.timer ]] || fail 'GPU timer without a GPU'
pass 'install: pinned release, basic auth with the hash only, hardened unit on the address towards the monitoring CT'

out=$(ha 2>&1) || fail 'rerun failed'
has 'osr-node-exporter is configured and running: nothing to do.'; has 'bind=192.0.2.50:9100'
pass 'an unchanged rerun has nothing to do'

if out=$(ha NODE_EXPORTER_PORT=9200 FAKE_CODE=200 2>&1); then fail 'an open exporter was accepted'; fi
has 'answers http://192.0.2.50:9200/metrics without a password'
has 'Previous osr-node-exporter running again.'
grep -q '^NODE_EXPORTER_PORT=9100$' "$root/etc/osr-node-exporter/settings" || fail 'settings changed despite the rollback'
grep -q -- '--web.listen-address=192.0.2.50:9100' "$root/etc/systemd/system/osr-node-exporter.service" || fail 'unit not restored'
pass 'an exporter that answers without the password is rolled back'

if out=$(ha NODE_EXPORTER_PORT=9200 FAKE_CODE=000 FAKE_RESTART_FAIL=osr-node-exporter.service 2>&1); then fail 'a failed restart was accepted'; fi
has 'osr-node-exporter rollback failed too; snapshot retained in'
if out=$(ha 2>&1); then fail 'ran over a retained rollback'; fi
has 'Failed rollback retained'
rm -rf "$root/etc/osr-node-exporter/rollback"
out=$(ha 2>&1) || fail 'repair run failed'
pass 'a rollback that fails too keeps its snapshot and blocks the next run'

# --- GPU metrics --------------------------------------------------------------------------
PATH_SAVE=$PATH
PATH=$tmp/gpu-bin:$PATH
out=$(ha GPU_METRICS=auto 2>&1) || fail 'GPU install failed'
PATH=$PATH_SAVE
has 'GPU metrics on'
[[ -s $root/etc/systemd/system/osr-gpu-metrics.timer && -x $root/usr/local/libexec/osr-gpu-metrics ]] || fail 'GPU timer or script missing'
[[ -e $state/osr-gpu-metrics.timer ]] || fail 'GPU timer not started'
mkdir -p "$tmp/textfile"
PATH=$tmp/gpu-bin:$PATH python3 "$root/usr/local/libexec/osr-gpu-metrics" "$tmp/textfile" || fail 'GPU script failed'
out=$(cat "$tmp/textfile/osr_gpu.prom")
has 'osr_gpu_temperature_celsius{vendor="nvidia",device="0",model="NVIDIA GeForce RTX 4090",sensor="gpu"} 61'
has 'osr_gpu_utilization_ratio{vendor="nvidia",device="0",model="NVIDIA GeForce RTX 4090"} 0.37'
has 'osr_gpu_memory_used_bytes{vendor="nvidia",device="0",model="NVIDIA GeForce RTX 4090"} 2.14748e+10'
has 'osr_gpu_power_watts{vendor="nvidia",device="0",model="NVIDIA GeForce RTX 4090"} 312.4'
lacks 'osr_gpu_power_watts{vendor="nvidia",device="1"'
has '# TYPE osr_gpu_memory_total_bytes gauge'
out=$(ha GPU_METRICS=false 2>&1) || fail 'GPU off failed'
[[ ! -e $root/etc/systemd/system/osr-gpu-metrics.timer ]] || fail 'GPU timer kept after GPU_METRICS=false'
pass 'GPUs report temperature, load, memory and power under the OSR metric names (missing values skipped)'

# --- Firewalls ------------------------------------------------------------------------------
touch "$tmp/ufw-active"; : > "$log"
out=$(ha 2>&1) || fail 'ufw install failed'
has 'firewall: ufw'
grep -q 'ufw allow from 192.0.2.90 to any port 9100 proto tcp comment osr-monitoring-node' "$log" || fail 'ufw rule not added'
rm "$tmp/ufw-active"; touch "$tmp/firewalld-active"; : > "$log"
out=$(ha 2>&1) || fail 'firewalld install failed'
has 'firewall: firewalld'
grep -q 'firewall-cmd --permanent --add-rich-rule=rule family=ipv4 source address=192.0.2.90/32 port port=9100 protocol=tcp accept' "$log" ||
  fail 'firewalld rule not added'
grep -q 'ufw delete allow from 192.0.2.90 to any port 9100 proto tcp' "$log" || fail 'the old ufw rule was not removed'
touch "$tmp/ufw-active"; : > "$log"
if out=$(ha NODE_EXPORTER_PORT=9200 FAKE_UFW_ALLOW_FAIL=1 2>&1); then fail 'a failed firewall change succeeded'; fi
grep -q 'firewall-cmd --permanent --remove-rich-rule=' "$log" || fail 'the old firewalld rule was not closed'
grep -q 'ufw allow from 192.0.2.90 to any port 9200' "$log" || fail 'the new ufw rule was not attempted'
grep -q 'firewall-cmd --permanent --add-rich-rule=' "$log" || fail 'the old firewalld rule was not restored'
[[ $(<"$root/etc/osr-node-exporter/settings") == *'FIREWALL=firewalld'* ]] || fail 'the failed firewall change replaced settings'
rm "$tmp/ufw-active"
pass 'a failed firewall change restores the previous rule'
# A rule deleted by hand comes back on the next run that does anything,
# even with the firewall, address and port unchanged.
: > "$log"
rm -f "$state/osr-node-exporter.service"
out=$(ha 2>&1) || fail 'rerun with a stopped exporter failed'
grep -q 'firewall-cmd --permanent --add-rich-rule=rule family=ipv4 source address=192.0.2.90/32 port port=9100 protocol=tcp accept' "$log" ||
  fail 'the unchanged firewalld rule was not re-applied'
! grep -q 'remove-rich-rule' "$log" || fail 'an unchanged rule was closed'
pass 'every run re-applies the firewall rule, so one deleted by hand comes back'
rm "$tmp/firewalld-active"; : > "$log"
mkdir -p "$root/etc/pve/firewall" "$root/etc/pve/nodes/gpu1"
printf '[OPTIONS]\nenable: 1\n' > "$root/etc/pve/firewall/cluster.fw"
printf '[OPTIONS]\nenable: 1\n\n[RULES]\nIN SSH(ACCEPT) -log nolog\n' > "$root/etc/pve/nodes/gpu1/host.fw"
out=$(ha 2>&1) || fail 'PVE firewall install failed'
has 'firewall: pve'
grep -q 'firewall-cmd --permanent --remove-rich-rule' "$log" || fail 'the old firewalld rule was not removed'
grep -q 'IN ACCEPT -source 192.0.2.90/32 -p tcp -dport 9100 -log nolog # osr-monitoring-node' "$root/etc/pve/nodes/gpu1/host.fw" || fail 'no PVE rule'
grep -q 'IN SSH(ACCEPT)' "$root/etc/pve/nodes/gpu1/host.fw" || fail 'the host firewall lost its own rule'
out=$(ha MONITORING_IP=192.0.2.91 2>&1) || fail 'monitoring IP change failed'
[[ $(grep -c 'osr-monitoring-node' "$root/etc/pve/nodes/gpu1/host.fw") == 1 ]] && grep -q '192.0.2.91/32' "$root/etc/pve/nodes/gpu1/host.fw" ||
  fail 'the PVE rule was not replaced'
out=$(ha HOST_FIREWALL=false MONITORING_IP=192.0.2.91 --dry-run 2>&1); has 'no active host firewall found'
pass 'the port opens to the monitoring CT only, in ufw, firewalld or the Proxmox host firewall, and moves with it'

# --- Uninstall --------------------------------------------------------------------------
out=$(ha --uninstall 2>&1) || fail 'uninstall failed'
has 'osr-node-exporter removed'
[[ ! -e $root/etc/systemd/system/osr-node-exporter.service && ! -e $root/opt/osr-node-exporter && ! -e $root/etc/osr-node-exporter ]] ||
  fail 'files left after uninstall'
! grep -q 'osr-monitoring-node' "$root/etc/pve/nodes/gpu1/host.fw" || fail 'PVE rule left after uninstall'
pass 'uninstall removes the exporter, its files and its firewall rule'

root=$tmp/root-fresh
if out=$(ha FAKE_CODE=000 2>&1); then fail 'a dead first install was accepted'; fi
has 'Nothing was running before: the partial install is stopped and its files removed.'
[[ ! -e $root/etc/systemd/system/osr-node-exporter.service && ! -e $root/etc/osr-node-exporter/settings ]] || fail 'files left'
root=$tmp/root-badsum
if out=$(ha NODE_EXPORTER_SHA256="$(printf '%064d' 0)" 2>&1); then fail 'wrong checksum accepted'; fi
has 'does not have the pinned SHA-256'
pass 'a failed first install removes what it wrote; a wrong checksum is never unpacked'

# --- add-host.sh ------------------------------------------------------------------------
if (( EUID != 0 )); then
  printf 'SKIP monitoring add-host.sh runs (it insists on root, as on a Proxmox host)\n'
  printf '%d monitoring host checks passed\n' "$passed"
  exit 0
fi
pve=$tmp/pve
mkdir -p "$pve/lxc"
printf 'hostname: monitoring\nnet0: name=eth0,bridge=vmbr0,ip=192.0.2.90/24,gw=192.0.2.1\ntags: ai;ai-tools;osr-target;monitoring\n' > "$pve/lxc/290.conf"
printf '{"nodename":"gpu1","nodelist":{"gpu1":{"ip":"192.0.2.50","online":1},"pve2":{"ip":"192.0.2.2","online":1},"pve3":{"ip":"192.0.2.3","online":0}}}\n' > "$pve/.members"
cat > "$bin/pct" <<EOF
#!/usr/bin/env bash
echo "pct \$*" >> '$log'
case \$1 in
  status) echo 'status: running' ;;
  exec)
    shift 3
    case "\$*" in
      *--host-credential*) printf '%s\n' '$HASH' ;;
      *--add-host*) printf '%s\n' "\$@" >> '$tmp/registered'; echo 'Prometheus scrapes it.' ;;
      *--remove-host*) printf '%s\n' "\$@" >> '$tmp/removed'; echo 'Host removed.' ;;
      *--list-hosts*) echo 'gpu1  192.0.2.50:9100  up' ;;
    esac ;;
esac
EOF
# ssh runs the remote command here, the way a remote shell would.
cat > "$bin/ssh" <<EOF
#!/usr/bin/env bash
while [[ \$1 == -* ]]; do case \$1 in -o|-p|-i) shift 2 ;; *) shift ;; esac; done
echo "ssh \$1" >> '$log'
shift
exec bash -c "\$*"
EOF
stub sudo 'exec "$@"'
chmod +x "$bin/pct" "$bin/ssh"
root=$tmp/root-hosts
ah() {
  env -i "PATH=$bin:$PATH" HOME="$tmp" OSR_HOST_TEST_ROOT="$root" READY_TIMEOUT=2 PVE_ETC="$pve" PVE_LXC_DIR="$pve/lxc" \
    NODE_EXPORTER_VERSION=9.9.9 NODE_EXPORTER_SHA256="$SUM" "$bash_bin" "$here/add-host.sh" "$@"
}
out=$(ah --name gpu1 --ssh root@192.0.2.50 --labels role=gpu --dry-run 2>&1) || fail 'add-host dry run failed'
has '== gpu1: node_exporter (over SSH to root@192.0.2.50) =='; has '+ install node_exporter 9.9.9'
has '+ register gpu1 at 192.0.2.50:9100 in monitoring CT 290 (labels role=gpu)'
[[ ! -e $root/etc/osr-node-exporter ]] || fail 'a dry run changed the host'
: > "$log"
out=$(ah --name gpu1 --ssh admin@192.0.2.50 --sudo --labels role=gpu 2>&1) || fail 'add-host over ssh failed'
has 'osr-node-exporter 9.9.9 on 192.0.2.50:9100'; has '== gpu1: registering at 192.0.2.50:9100 =='
grep -q 'ssh admin@192.0.2.50' "$log" || fail 'not run over ssh'
grep -q "prometheus: $HASH" "$root/etc/osr-node-exporter/web.yml" || fail 'the CT credential did not reach the host'
reg=$(cat "$tmp/registered")
[[ $reg == *HOST_NAME=gpu1* && $reg == *HOST_TARGET=192.0.2.50:9100* && $reg == *HOST_LABELS=role=gpu* && $reg == *--add-host* ]] ||
  fail "registration: $reg"
pass 'add-host installs over SSH with the CT credential and registers the address the host binds'

: > "$tmp/registered"
out=$(ah --name nas --local --address nas.lan --port 9101 2>&1) || fail 'add-host --local failed'
[[ $(cat "$tmp/registered") == *HOST_TARGET=nas.lan:9101* ]] || fail '--address not used'
out=$(ah --list 2>&1) || fail 'list failed'; has 'gpu1  192.0.2.50:9100  up'
pass 'add-host runs locally, honours --address and --port, and lists the hosts'

: > "$tmp/registered"
if out=$(ah --pve-nodes 2>&1); then fail 'an offline node was not reported'; fi
has 'Node pve3 is offline: skipped.'; has 'Not done for: pve3'
grep -q 'ssh root@192.0.2.2' "$log" || fail 'the other node was not reached over ssh'
reg=$(cat "$tmp/registered")
[[ $reg == *HOST_NAME=gpu1* && $reg == *HOST_NAME=pve2* && $reg == *role=pve-node* ]] || fail "nodes: $reg"
pass '--pve-nodes covers this node locally and the others over SSH, and names offline ones'

out=$(ah --remove gpu1 --ssh root@192.0.2.50 2>&1) || fail 'remove failed'
has 'osr-node-exporter removed'
[[ $(cat "$tmp/removed") == *HOST_NAME=gpu1* ]] || fail 'not unregistered'
[[ ! -e $root/etc/osr-node-exporter ]] || fail 'agent not uninstalled'
for bad in '--name -x --local' '--name x' '--name x --local --ssh y' '--name x --local --labels host=y' \
           '--name x --local --gpu maybe' '--name x --local --port 70000' '--name x --ssh a;b'; do
  # shellcheck disable=SC2086
  if out=$(ah $bad --dry-run 2>&1); then fail "accepted: $bad"; fi
done
out=$(env -i "PATH=$bin:$PATH" PVE_ETC="$tmp/nowhere" PVE_LXC_DIR="$tmp/nowhere" "$bash_bin" "$here/add-host.sh" --list 2>&1) &&
  fail 'ran without a monitoring CT'
has 'No CT on this node is tagged monitoring'
pass 'remove unregisters and uninstalls; bad options and a missing monitoring CT are refused'

printf '%d monitoring host checks passed\n' "$passed"
