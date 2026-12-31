#!/usr/bin/env bash
# targets/monitoring/provision-lxc.sh and discover.py without Proxmox:
#   1. discovery from fixture CT configurations, the probe firewall rewrite,
#      dry-run plans and validation;
#   2. (root) whole runs against stubbed pct, pveum and systemctl and a fixture
#      /etc/pve: create, reconfigure (recorded settings, token reuse) and
#      --refresh-targets. Nothing is created and no network is used.
set -Eeuo pipefail
exec </dev/null
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
tool=$here/provision-lxc.sh
discover=$here/discover.py
bash_bin=$(command -v bash)
passed=0
out=''
pass() { passed=$((passed + 1)); printf 'PASS %s\n' "$1"; }
fail() { printf 'FAIL %s\n%s\n' "$1" "$out" >&2; exit 1; }
has() { [[ $out == *"$1"* ]] || fail "output lacks: $1"; }
lacks() { [[ $out != *"$1"* ]] || fail "output contains: $1"; }
tmp=$(mktemp -d "${TMPDIR:-/tmp}/monitoring-provision-test.XXXXXX")
trap 'rm -rf -- "$tmp"' EXIT

# --- Fixture cluster ------------------------------------------------------------------
pve=$tmp/pve
mkdir -p "$pve/nodes/pve1/lxc" "$pve/nodes/pve2/lxc" "$pve/firewall" "$pve/lxc"
conf() {  # conf NODE ID TAGS NET [EXTRA]
  printf 'hostname: ct%s\nnet0: name=eth0,bridge=vmbr0,%s,type=veth\ntags: %s\n%s' "$2" "$4" "$3" "${5:-}" > "$pve/nodes/$1/lxc/$2.conf"
}
conf pve1 280 'ai;ai-tools;osr-router;openwebui' 'gw=192.0.2.1,hwaddr=AA,ip=192.0.2.80/24'
conf pve1 282 'ai;ai-tools;osr-target;hermes;hcom' 'ip=192.0.2.82/24,gw=192.0.2.1'
conf pve1 286 'ai;ai-tools;osr-target;mqtt;hcom' 'ip=192.0.2.86/24,gw=192.0.2.1'
conf pve1 301 'ai;ai-model;osr-target;strata' 'ip=192.0.2.101/24,gw=192.0.2.1' $'\n[snap1]\ntags: ai;osr-target;ollama\n'
conf pve1 302 'ai;ai-model;osr-target;strata-avx' 'ip=192.0.2.102/24,gw=192.0.2.1'
conf pve1 303 'ai;ai-model;osr-target;basalt-ada' 'ip=192.0.2.103/24,gw=192.0.2.1'
conf pve1 275 'ai;ai-tools;osr-target;gitea' 'ip=dhcp'
conf pve1 299 'ai;osr-target;mystery' 'ip=192.0.2.99/24'
conf pve1 298 'other' 'ip=192.0.2.98/24'
conf pve1 297 'ai;ai-model;osr-target;ollama' 'ip=192.0.2.97/24' 'template: 1'$'\n'
conf pve1 290 'ai;ai-tools;osr-target;monitoring' 'ip=192.0.2.90/24,gw=192.0.2.1,firewall=1'
conf pve2 310 'ai;ai-model;osr-target;ollama' 'ip=192.0.2.110/24,gw=192.0.2.1'
printf '[OPTIONS]\nenable: 1\npolicy_in: DROP\n\n[RULES]\nIN ACCEPT -source 192.0.2.0/24 -p tcp -dport 1883 -log nolog # osr-hcom-mqtt\n' > "$pve/firewall/286.fw"
printf '[OPTIONS]\nenable: 1\npolicy_in: DROP\n\n[RULES]\nIN ACCEPT -source 192.0.2.80/32 -p tcp -dport 8642 -log nolog # osr-hermes-api\n' > "$pve/firewall/282.fw"
printf '[OPTIONS]\nenable: 1\npolicy_in: ACCEPT\n\n[RULES]\nIN ACCEPT -source 192.0.2.90/32 -p tcp -dport 9 -log nolog # osr-monitoring-probe\n' > "$pve/firewall/310.fw"
printf '{"nodename": "pve1", "nodelist": {"pve1": {"id": 1, "online": 1, "ip": "192.0.2.1"}, "pve2": {"id": 2, "online": 1, "ip": "192.0.2.2"}}}\n' > "$pve/.members"
printf '[OPTIONS]\nenable: 1\n' > "$pve/firewall/cluster.fw"

# --- 1. Discovery ----------------------------------------------------------------------
python3 "$discover" probes --monitor-ip 192.0.2.90 --self-ct 290 --nodes-dir "$pve/nodes" --firewall-dir "$pve/firewall" \
  --listening 282=8642,22 --listening 286=1883 --extra 'nas=http://192.0.2.200:5000/' --extra 'printer=tcp://192.0.2.201:631' \
  --out "$tmp/probes.json" --summary "$tmp/summary.json" || fail 'discovery failed'
out=$(python3 - "$tmp/probes.json" "$tmp/summary.json" <<'PY'
import json, sys
probes, summary = json.load(open(sys.argv[1])), json.load(open(sys.argv[2]))
for p in probes:
    l = p["labels"]
    print(f'{l["service"]}|{l["__param_module"]}|{p["targets"][0]}|{l.get("ct", "")}|{l.get("node", "")}|{l["osr_target"]}')
print("found=" + ",".join(c["ct"] for c in summary["found"]))
print("skipped=" + ",".join(f'{c["ct"]}:{c["reason"]}' for c in summary["skipped"]))
print("firewall=" + json.dumps(summary["firewall"], sort_keys=True))
PY
)
has 'router|http_2xx|http://192.0.2.80:8000/healthz|280|pve1|router'
has 'open-webui|http_2xx|http://192.0.2.80:8080/health|280|pve1|router'
lacks 'router-grafana'
has 'strata|http_alive|http://192.0.2.101:8080/health|301|pve1|strata'
has 'strata-avx|http_alive|http://192.0.2.102:8080/health|302|pve1|strata-avx'
has 'basalt-ada|http_alive|http://192.0.2.103:8080/health|303|pve1|basalt-ada'
has 'ollama|http_2xx|http://192.0.2.110:11434/api/version|310|pve2|ollama'
has 'hermes-api|http_alive|http://192.0.2.82:8642/health|282'; lacks 'hermes-dashboard'; lacks 'hermes-direct'
has 'mqtt|tcp_connect|192.0.2.86:1883|286'; lacks 'mqtts'
has 'nas|http_2xx|http://192.0.2.200:5000/||'; has 'printer|tcp_connect|192.0.2.201:631||'
has 'found=280,282,286,301,302,303,310'
has '275:no static IPv4 address in net0 (DHCP?)'; has '299:no known target tag'
lacks '|298|'; lacks '|297|'; lacks '|290|'
has 'firewall={"282": [8642], "286": [1883], "310": []}'
pass 'discovery probes the router and every tagged target, optional endpoints only where they listen'

python3 "$discover" probes --monitor-ip 192.0.2.90 --nodes-dir "$pve/nodes" --firewall-dir "$pve/firewall" \
  --out "$tmp/probes2.json" --summary "$tmp/summary2.json" || fail 'discovery without listening data failed'
out=$(cat "$tmp/probes2.json" "$tmp/summary2.json")
lacks 'hermes-api'; lacks '"service": "mqtt"'; has '"310": []'; lacks '"ct": "290"'
pass 'CTs that could not be asked get primary endpoints only; a stale probe rule is scheduled for removal'

for bad in 'NAS=http://x:1/' 'nas=ftp://x:21' 'nas=http://x' 'nas=tcp://x:1/path' 'nas=http://x:99999/'; do
  if out=$(python3 "$discover" probes --monitor-ip 192.0.2.90 --nodes-dir "$pve/nodes" --extra "$bad" --out "$tmp/x.json" 2>&1); then
    fail "extra probe accepted: $bad"
  fi
done
pass 'malformed extra probes are refused'

printf '[OPTIONS]\npolicy_in: DROP\n\n[RULES]\nIN ACCEPT -source 192.0.2.90/32 -p tcp -dport 9 -log nolog # osr-monitoring-probe\nIN ACCEPT -p tcp -dport 22 -log nolog\n' > "$tmp/in.fw"
python3 "$discover" firewall "$tmp/in.fw" "$tmp/out.fw" --source 192.0.2.90 --port 8080 --port 22 --port 8080
out=$(cat "$tmp/out.fw")
[[ $out == $'[OPTIONS]\npolicy_in: DROP\n\n[RULES]\nIN ACCEPT -source 192.0.2.90/32 -p tcp -dport 22 -log nolog # osr-monitoring-probe\nIN ACCEPT -source 192.0.2.90/32 -p tcp -dport 8080 -log nolog # osr-monitoring-probe\nIN ACCEPT -p tcp -dport 22 -log nolog' ]] ||
  fail 'firewall rewrite'
python3 "$discover" firewall "$tmp/out.fw" "$tmp/out2.fw" --source 192.0.2.90
out=$(cat "$tmp/out2.fw"); lacks 'osr-monitoring-probe'; has 'IN ACCEPT -p tcp -dport 22 -log nolog'
printf '[OPTIONS]\npolicy_in: DROP\n' > "$tmp/norules.fw"
python3 "$discover" firewall "$tmp/norules.fw" "$tmp/out3.fw" --source 192.0.2.90 --port 3000
out=$(cat "$tmp/out3.fw"); has $'[RULES]\nIN ACCEPT -source 192.0.2.90/32 -p tcp -dport 3000'
pass 'the probe firewall rewrite replaces only its own marked rules'

# --- 1b. Provisioner dry runs ------------------------------------------------------------
common=(CT_ID=290 TEMPLATE=local:vztmpl/debian-13-standard_13.1-1_amd64.tar.zst STORAGE=local-lvm
        IP_CIDR=192.0.2.90/24 GATEWAY=192.0.2.1 PVE_API_HOST=192.0.2.1 "PVE_ETC=$pve" "PVE_LXC_DIR=$pve/nodes/pve1/lxc")
plan() { out=$(env -i "PATH=$PATH" "${common[@]}" "$@" "$bash_bin" "$tool" --dry-run 2>&1) || fail "plan failed: $*"; }
refuse() {
  local expect=$1; shift
  if out=$(env -i "PATH=$PATH" "${common[@]}" "$@" "$bash_bin" "$tool" --dry-run 2>&1); then fail "accepted: $*"; fi
  has "$expect"
}
plan
has '+ create monitoring CT 290 at 192.0.2.90/24'; has 'tags ai;ai-tools;osr-target;monitoring'
has 'Grafana and ntfy from      192.0.2.0/24'; has 'drop inbound except TCP 3000 and 80 from 192.0.2.0/24'
has 'Router metrics             CT 280 (ct280) on node pve1'; has 'read the router API key from CT 280'
has 'osr-monitoring@pve!prometheus with role PVEAuditor'
has 'Found 7 CTs to watch:'; has 'CT 310 ct310 (ollama, 192.0.2.110): ollama'; has 'skipped CT 275'
has 'CT 310 firewall needs probe rules for TCP (none: remove ours)'
has 'scrape: service probes (6 endpoints)'
has 'install Prometheus 3.17.0'
pass 'a dry run shows the plan, the discovered CTs and the guest steps'

plan ROUTER_CT_ID=none PVE_EXPORTER=false TEMPERATURE=false MONITORING_PROBE_FIREWALL=false NTFY_PORT=8090 MONITORING_ACCESS_CIDR=10.0.0.0/8
has 'Router metrics             (none)'; lacks 'router API key'; lacks 'PVEAuditor'; lacks 'temperature'
lacks 'osr-monitoring-probe'; has 'TCP 3000 and 8090 from 10.0.0.0/8'
pass 'every source can be switched off'

refuse 'Use a Debian 13 amd64 template' TEMPLATE=local:vztmpl/debian-12-standard_12.7-1_amd64.tar.zst
refuse 'MEMORY_MB must be at least 1024' MEMORY_MB=512
refuse 'ROOTFS_GB must be at least 8' ROOTFS_GB=4
refuse 'Invalid IP_CIDR' IP_CIDR=192.0.2.900/24
refuse 'PVE_EXPORTER must be true or false' PVE_EXPORTER=maybe
refuse 'MONITORING_EXTRA_PROBES takes' 'MONITORING_EXTRA_PROBES=nas=ftp://x:21'
refuse 'Invalid ROUTER_CT_ID' ROUTER_CT_ID=12
refuse 'Invalid NTFY_TOPIC' 'NTFY_TOPIC=bad topic'
refuse 'Set PVE_API_HOST' PVE_API_HOST=
if out=$("$bash_bin" "$tool" --reconfigure --refresh-targets 2>&1); then fail 'accepted two modes'; fi
has 'Use one of --reconfigure and --refresh-targets'
refuse 'MONITORING_ALLOW_UNFIREWALLED must be true or false' MONITORING_ALLOW_UNFIREWALLED=maybe
pass 'invalid settings are refused'

# Without the datacenter firewall no CT rule applies: warn, or refuse when asked to.
printf '[OPTIONS]\nenable: 0\n' > "$pve/firewall/cluster.fw"
refuse "The Proxmox datacenter firewall is off" MONITORING_ALLOW_UNFIREWALLED=false
plan
has 'Warning: The Proxmox datacenter firewall is off: Grafana and ntfy will be reachable from everywhere, not only 192.0.2.0/24.'
has '+ create monitoring CT 290'
rm "$pve/firewall/cluster.fw"
refuse "has no 'enable: 1'" MONITORING_ALLOW_UNFIREWALLED=false
out=$(env -i "PATH=$PATH" "${common[@]}" "$bash_bin" "$tool" --refresh-targets --dry-run 2>&1) || fail 'refresh needs no datacenter firewall'
printf '[OPTIONS]\nenable: 1\n' > "$pve/firewall/cluster.fw"
pass 'a datacenter firewall that is off is a warning, or a refusal with MONITORING_ALLOW_UNFIREWALLED=false; refresh does not care'

out=$(printf '\n\n' | env -i "PATH=$PATH" "${common[@]}" PVE_INTERACTIVE=true PVE_CONFIRM=false ROUTER_CT_ID=280 \
  PVE_EXPORTER=true MONITORING_PROBE_FIREWALL=true NTFY_PORT=80 NTFY_TOPIC=osr-alerts "$bash_bin" "$tool" --dry-run 2>&1) ||
  fail 'interactive plan failed'
has '== Who can open Grafana and ntfy =='; has 'Range allowed to open Grafana and ntfy on 192.0.2.90 (a.b.c.d/nn) [192.0.2.0/24]'
has 'Grafana and ntfy from      192.0.2.0/24'; lacks 'NOT ENFORCED'
pass "Enter takes the CT's own subnet as the access range"

# Every question names the CT, node or address it is about.
ask_all() {
  out=$(printf '\n\n\n\n\n\n\n\n' | env -i "PATH=$PATH" "${common[@]}" PVE_API_HOST= BRIDGE=lo PVE_INTERACTIVE=true \
    PVE_CONFIRM=false "$bash_bin" "$tool" --dry-run "$@" 2>&1) || fail "asking everything failed: $*"
}
sed -i 's/"ip": "192.0.2.2"/"ip": "127.0.0.1"/' "$pve/.members"  # what BRIDGE=lo suggests
printf '[OPTIONS]\nenable: 0\n' > "$pve/firewall/cluster.fw"
ask_all
has 'NOT ENFORCED NOW'; has '192.0.2.0/24 (not enforced: the datacenter firewall is off)'
has 'Suggested router: CT 280 (ct280) on node pve1.'; has 'CT ID of the router to collect metrics from, or none [280]'
has 'osr-monitoring@pve!prometheus (role PVEAuditor'; has '127.0.0.1 is node pve2.'
has 'IPv4 address of that Proxmox node [127.0.0.1]'; has 'cluster data from 127.0.0.1 (node pve2)'
has 'Add rules for 192.0.2.90 to the monitored CTs whose firewall would block it? [Y/n]'
has 'TCP port of the ntfy server on 192.0.2.90'; has 'ntfy at http://192.0.2.90, topic osr-alerts'
lacks 'Values in [brackets]'
ask_all --reconfigure
has 'what CT 290 uses now'; has 'every phone has to subscribe again'; has 'alert thresholds edited in Grafana are reset'
ask_all --refresh-targets
has 'Add rules for 192.0.2.90'; has 'Nothing else changes in CT 290.'; lacks 'topic the alerts'; lacks 'Who can open'
printf '[OPTIONS]\nenable: 1\n' > "$pve/firewall/cluster.fw"
sed -i 's/"ip": "127.0.0.1"/"ip": "192.0.2.2"/' "$pve/.members"
pass 'the questions name the CTs, nodes and addresses they are about, and say what an answer does'

# --- 1c. tools/install-monitoring.sh: the LXC template finder ------------------------
wrapper=$here/../../tools/install-monitoring.sh
fbin=$tmp/finder-bin flog=$tmp/finder.log
mkdir -p "$fbin" "$tmp/tpl"
# Storages local (dir, 80 GiB free) and nas (nfs, 200 GiB free) hold templates.
cat > "$fbin/pvesm" <<'EOF'
#!/usr/bin/env bash
printf 'Name  Type  Status  Total  Used  Available  %%\n'
printf 'local dir active 100000000 16000000 83886080 16%%\n'
printf 'nas   nfs active 300000000 90000000 209715200 30%%\n'
EOF
cat > "$fbin/pveam" <<EOF
#!/usr/bin/env bash
echo "pveam \$*" >> '$flog'
case \$1 in
  list) printf 'NAME SIZE\n'; cat '$tmp/tpl/'"\$2" 2>/dev/null ;;
  available) printf 'system  debian-12-standard_12.7-1_amd64.tar.zst\nsystem  debian-13-standard_13.1-2_amd64.tar.zst\n'
             printf 'system  debian-13-standard_13.2-1_amd64.tar.zst\nsystem  debian-13-standard_13.9-1_arm64.tar.zst\n'
             [[ -z \${FAKE_NO_DEBIAN13:-} ]] || exit 0 ;;
  update) ;;
  download) [[ -z \${FAKE_DOWNLOAD_FAIL:-} ]] || exit 1
            printf '%s:vztmpl/%s 120MB\n' "\$2" "\$3" >> '$tmp/tpl/'"\$2" ;;
esac
EOF
chmod +x "$fbin/pvesm" "$fbin/pveam"
finder() {  # finder ENV=... -- ARGS: the wrapper, unattended
  local -a envs=()
  while [[ $1 != -- ]]; do envs+=("$1"); shift; done
  shift
  : > "$flog"
  out=$(env -i "PATH=$fbin:$PATH" NONINTERACTIVE=true "${envs[@]}" "$bash_bin" "$wrapper" "$@" 2>&1)
}
wcommon=(CT_ID=290 STORAGE=local-lvm IP_CIDR=192.0.2.90/24 GATEWAY=192.0.2.1 PVE_API_HOST=192.0.2.1 "PVE_ETC=$pve"
         "PVE_LXC_DIR=$pve/nodes/pve1/lxc")

printf 'local:vztmpl/debian-12-standard_12.7-1_amd64.tar.zst 120MB\nlocal:vztmpl/debian-13-standard_13.1-2_amd64.tar.zst 123MB\n' > "$tmp/tpl/local"
printf 'nas:vztmpl/debian-13-standard_13.2-1_amd64.tar.zst 124MB\nnas:vztmpl/ubuntu-24.04-standard_24.04-2_amd64.tar.zst 140MB\n' > "$tmp/tpl/nas"
finder "${wcommon[@]}" -- --dry-run || fail 'wrapper dry run with downloaded templates failed'
has 'Template: nas:vztmpl/debian-13-standard_13.2-1_amd64.tar.zst (already downloaded)'
has '+ create monitoring CT 290 at 192.0.2.90/24'
! grep -qE 'pveam (update|download|available)' "$flog" || fail 'the finder went past the downloaded templates'
finder "${wcommon[@]}" -- --template-only || fail '--template-only failed'
[[ ${out##*$'\n'} == nas:vztmpl/debian-13-standard_13.2-1_amd64.tar.zst ]] || fail "--template-only printed: $out"
pass 'the finder takes the newest downloaded Debian 13 amd64 template from any template storage'

finder "${wcommon[@]}" TEMPLATE=local:vztmpl/debian-13-standard_13.1-2_amd64.tar.zst -- --dry-run || fail 'preset TEMPLATE failed'
lacks 'Template:'; [[ ! -s $flog ]] || fail 'pveam was asked although TEMPLATE was set'
finder "${wcommon[@]}" FIND_TEMPLATE=false TEMPLATE=local:vztmpl/debian-13-standard_13.1-2_amd64.tar.zst -- --dry-run || fail 'FIND_TEMPLATE=false failed'
[[ ! -s $flog ]] || fail 'pveam was asked with FIND_TEMPLATE=false'
finder "${wcommon[@]}" -- --reconfigure --dry-run || fail 'wrapper reconfigure dry run failed'
lacks 'Template:'; has '+ reconfigure monitoring CT 290'; [[ ! -s $flog ]] || fail 'the finder ran for --reconfigure'
finder "${wcommon[@]}" -- --help || fail 'help failed'
has 'Usage: bash targets/monitoring/provision-lxc.sh'
pass 'a preset TEMPLATE, FIND_TEMPLATE=false, --reconfigure and --help skip the finder'

rm -f "$tmp/tpl/local" "$tmp/tpl/nas"
finder "${wcommon[@]}" -- --dry-run || fail 'dry run without templates failed'
has 'Template: nas:vztmpl/debian-13-standard_13.2-1_amd64.tar.zst (not downloaded yet; a real run downloads it)'
! grep -qE 'pveam (update|download)' "$flog" || fail 'a dry run updated or downloaded'
finder "${wcommon[@]}" TEMPLATE_STORAGE=local -- --template-only || fail 'download failed'
has 'Downloading debian-13-standard_13.2-1_amd64.tar.zst to local.'; has 'Template: local:vztmpl/debian-13-standard_13.2-1_amd64.tar.zst (downloaded)'
grep -q 'pveam update' "$flog" && grep -q 'pveam download local debian-13-standard_13.2-1_amd64.tar.zst' "$flog" || fail 'not updated and downloaded'
finder "${wcommon[@]}" -- --template-only || fail 'second run failed'
has '(already downloaded)'; ! grep -q 'pveam download' "$flog" || fail 'downloaded twice'
pass 'with none downloaded, the newest one pveam offers is downloaded to the storage with the most free space or TEMPLATE_STORAGE'

rm -f "$tmp/tpl/local"
if finder "${wcommon[@]}" TEMPLATE_STORAGE=local-lvm -- --template-only; then fail 'a storage without vztmpl was accepted'; fi
has 'TEMPLATE_STORAGE=local-lvm is not an active storage for LXC templates. Candidates: local nas.'
if finder "${wcommon[@]}" FAKE_DOWNLOAD_FAIL=1 -- --template-only; then fail 'a failed download was accepted'; fi
has 'pveam download nas debian-13-standard_13.2-1_amd64.tar.zst failed.'
cat > "$fbin/pveam-none" <<'EOF'
#!/usr/bin/env bash
case $1 in list) printf 'NAME SIZE\n' ;; available) printf 'system  debian-12-standard_12.7-1_amd64.tar.zst\n' ;; esac
EOF
chmod +x "$fbin/pveam-none"; cp "$fbin/pveam" "$fbin/pveam.real"; cp "$fbin/pveam-none" "$fbin/pveam"
if finder "${wcommon[@]}" -- --template-only; then fail 'no Debian 13 template was accepted'; fi
has 'pveam offers no debian-13-standard amd64 template'
cp "$fbin/pveam.real" "$fbin/pveam"
if finder "${wcommon[@]}" FIND_TEMPLATE=maybe -- --dry-run; then fail 'FIND_TEMPLATE=maybe accepted'; fi
pass 'a storage without templates, a failed download and a missing Debian 13 template are refused'

# TrashCanAI: named in the plan, without its key.
conf pve1 284 'ai;ai-model;osr-target;trashcanai' 'ip=192.0.2.84/24,gw=192.0.2.1'
plan
has 'TrashCanAI at 284@pve1=192.0.2.84:8080'
rm -f "$pve/nodes/pve1/lxc/284.conf"
pass 'the plan names the TrashCanAI CTs whose metrics are scraped'

# --- 2. Whole runs (root) ----------------------------------------------------------------
if (( EUID != 0 )); then
  printf 'SKIP monitoring provisioner runs (they need root for the fixture /etc/pve permissions)\n'
  printf '%d monitoring provision checks passed\n' "$passed"
  exit 0
fi
bin=$tmp/bin log=$tmp/calls.log pushed=$tmp/pushed
mkdir -p "$bin" "$pushed"
cat > "$bin/pct" <<EOF
#!/usr/bin/env bash
echo "pct \$*" >> '$log'
cmd=\$1 id=\${2:-}; shift 2 || true
case \$cmd in
  config)
    [[ -e '$tmp/exists-'\$id ]] || exit 2
    printf 'description: OSR monitoring: Prometheus, Grafana and ntfy for Open Smart Router\ntags: %s\n' "\$(cat '$tmp/tags-'\$id 2>/dev/null)"
    grep '^net0:' '$pve/nodes/pve1/lxc/'\$id'.conf' 2>/dev/null || true ;;
  status) echo 'status: running' ;;
  create) touch '$tmp/exists-'\$id; echo 'ai;ai-tools;osr-target;monitoring' > '$tmp/tags-'\$id ;;
  start|set) ;;
  push) mkdir -p "$pushed/\$id\$(dirname "\$2")"; cp "\$1" "$pushed/\$id\$2" ;;
  exec)
    [[ \$1 == -- ]] && shift
    case "\$*" in
      true) ;;
      'ss -ltnH') case \$id in 282) printf 'LISTEN 0 4096 0.0.0.0:8642 0.0.0.0:*\nLISTEN 0 4096 127.0.0.1:8765 0.0.0.0:*\n' ;;
                               286) printf 'LISTEN 0 100 192.0.2.86:1883 0.0.0.0:*\n' ;; esac ;;
      *ROUTER_API_KEY*) echo 'router-secret' ;;
      *ROUTER_PORT*) ;;
      *trashcanai-target/api-key*) [[ \$id == 284 ]] || exit 1; echo trash-secret ;;
      *token_value*) cat '$tmp/ct-pve-token' 2>/dev/null || true ;;
      *settings*provision.env*) cat '$tmp/ct-recorded' 2>/dev/null || true ;;
      *install-target.sh*) printf '%s\n' "\$@" > '$tmp/guest-args'; exit \${FAKE_GUEST_STATUS:-0} ;;
      *) ;;
    esac ;;
esac
exit 0
EOF
chmod +x "$bin/pct"
cat > "$bin/pveum" <<EOF
#!/usr/bin/env bash
echo "pveum \$*" >> '$log'
case "\$1 \$2 \$3" in
  'user list '*) echo '[]' ;;
  'user token add') echo '{"full-tokenid": "osr-monitoring@pve!prometheus", "value": "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"}' ;;
esac
EOF
chmod +x "$bin/pveum"
printf '#!/usr/bin/env bash\necho "systemctl $*" >> %q\n[[ "$*" != "is-active --quiet osr-temperature-exporter.service" ]] || [[ -e %q ]]\n' "$log" "$tmp/temp-active" > "$bin/systemctl"
printf '#!/usr/bin/env bash\necho pve1\n' > "$bin/hostname"
printf '#!/usr/bin/env bash\nexit 2\n' > "$bin/qm"
printf '#!/usr/bin/env bash\nshift; exec "$@"\n' > "$bin/timeout"
chmod +x "$bin"/*
mkdir -p "$tmp/temp-etc"
printf 'temperature-token\n' > "$tmp/temp-etc/token"
printf '[Service]\nExecStart=/usr/bin/python3 /usr/local/libexec/osr-temperature-exporter.py --bind 192.0.2.1 --allow 192.0.2.80\n' > "$tmp/temp.service"
touch "$tmp/temp-active"
prov() {
  out=$(env -i "PATH=$bin:$PATH" "${common[@]}" PVE_CONFIRM=false NONINTERACTIVE=true \
        TEMP_EXPORTER_UNIT="$tmp/temp.service" TEMP_EXPORTER_DIR="$tmp/temp-etc" TEMP_EXPORTER_BIN="$tmp/exporter.py" \
        "$@" "$bash_bin" "$tool" "${PROV_ARGS[@]}" 2>&1)
}
PROV_ARGS=()
prov || fail 'create failed'
fw=$(cat "$pve/firewall/290.fw")
[[ $fw == *'policy_in: DROP'* && $fw == *'IN ACCEPT -source 192.0.2.0/24 -p tcp -dport 3000 -log nolog # osr-monitoring-web'* &&
   $fw == *'IN DROP -p tcp -dport 3000 -log nolog # osr-monitoring-web'* &&
   $fw == *'IN DROP -p tcp -dport 80 -log nolog # osr-monitoring-web'* ]] || fail "monitoring CT firewall: $fw"
grep -q 'IN ACCEPT -source 192.0.2.90/32 -p tcp -dport 1883 -log nolog # osr-monitoring-probe' "$pve/firewall/286.fw" || fail 'no probe rule for the broker'
grep -q '# osr-hcom-mqtt' "$pve/firewall/286.fw" || fail "the broker's own rule was lost"
grep -q -- '-dport 8642 -log nolog # osr-monitoring-probe' "$pve/firewall/282.fw" || fail 'no probe rule for Hermes'
! grep -q 'osr-monitoring-probe' "$pve/firewall/310.fw" || fail 'the stale probe rule stayed'
args=$(cat "$tmp/guest-args")
for want in MONITORING_IP=192.0.2.90 ROUTER_TARGET=192.0.2.80:8000 ROUTER_CT=280 TEMPERATURE_TARGET=192.0.2.1:9408 \
            TEMPERATURE_NODE=pve1 PVE_API_HOST=192.0.2.1 PVE_NODE_HOSTS=pve1=192.0.2.1,pve2=192.0.2.2; do
  [[ $args == *"$want"* ]] || fail "guest not given $want: $args"
done
setup=$pushed/290/root/osr-monitoring-setup
[[ $(<"$setup/secrets/router-key") == router-secret ]] || fail 'router key not handed over'
[[ $(<"$setup/secrets/pve-token") == aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee ]] || fail 'Proxmox token not handed over'
[[ $(<"$setup/secrets/temperature-token") == temperature-token ]] || fail 'sensor token not handed over'
grep -q '"service": "hermes-api"' "$setup/probes.json" || fail 'probe list not handed over'
for f in install-target.sh install-state.sh alert-rules.yml dashboard-overview.json monitoring-ntfy.service requirements.lock; do
  [[ -s $setup/$f ]] || fail "$f not pushed"
done
grep -q 'pveum acl modify / --tokens osr-monitoring@pve!prometheus --roles PVEAuditor' "$log" || fail 'token not given PVEAuditor'
grep -q 'pveum user token add osr-monitoring@pve prometheus --privsep 1' "$log" || fail 'token not created with privilege separation'
grep -qx '192.0.2.90' "$tmp/temp-etc/allow" || fail 'the temperature exporter does not allow this CT'
grep -q -- '--allow-file' "$tmp/temp.service" || fail 'the temperature exporter unit does not read the allow file'
grep -q 'ROUTER_CT_ID=280' "$pushed/290/etc/monitoring-target/provision.env" || fail 'provisioner choices not recorded'
has 'Found 7 CTs to watch:'; has 'CT 286 firewall: probe rules for TCP 1883'
pass 'a create run sets the firewalls, hands over the router key, a read-only Proxmox token and the sensor token'

# TrashCanAI: CT 284 gives its key, CT 311 (another node) cannot.
[[ $args == *'TRASHCANAI_TARGETS='$'\n'* ]] || fail "TrashCanAI targets without such a CT: $args"
conf pve1 284 'ai;ai-model;osr-target;trashcanai' 'ip=192.0.2.84/24,gw=192.0.2.1'
conf pve2 311 'ai;ai-model;osr-target;trashcanai' 'ip=192.0.2.111/24,gw=192.0.2.1'
PROV_ARGS=(--reconfigure)
prov CT_ID=290 TEMPLATE= STORAGE= || fail 'reconfigure with TrashCanAI failed'
args=$(cat "$tmp/guest-args")
[[ $args == *'TRASHCANAI_TARGETS=284@pve1=192.0.2.84:8080'$'\n'* ]] || fail "TrashCanAI CT not handed over: $args"
[[ $args == *'TRASHCANAI_PRESETS='*'trash-qwen35-9b'*'trash-heavy'* && $args != *trash-secret* ]] || fail "TrashCanAI presets: $args"
[[ $(<"$setup/secrets/trashcanai-284-key") == trash-secret && ! -e $setup/secrets/trashcanai-311-key ]] || fail 'TrashCanAI key not handed over'
[[ -s $setup/dashboard-trashcanai.json ]] || fail 'TrashCanAI dashboard not pushed'
has 'Cannot read the TrashCanAI key in CT 311'
rm -f "$pve/nodes/pve1/lxc/284.conf" "$pve/nodes/pve2/lxc/311.conf"
pass 'the TrashCanAI key is read from its CT; one that cannot be read is skipped with a warning'

# Reconfigure: recorded settings are kept, the token is reused, and the access range can change.
printf 'MONITORING_IP=192.0.2.90\nNTFY_PORT=8090\nNTFY_TOPIC=lab\nGRAFANA_VERSION=12.4.0\n' > "$tmp/ct-recorded"
printf 'MONITORING_ACCESS_CIDR=192.0.2.0/24\nROUTER_CT_ID=\nPVE_EXPORTER=true\nTEMPERATURE=false\nMONITORING_PROBE_FIREWALL=true\nMONITORING_EXTRA_PROBES=nas=http://192.0.2.200:5000/\n' >> "$tmp/ct-recorded"
printf 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee\n' > "$tmp/ct-pve-token"
: > "$log"
PROV_ARGS=(--reconfigure)
prov CT_ID=290 TEMPLATE= STORAGE= IP_CIDR= GATEWAY= MONITORING_ACCESS_CIDR=10.0.0.0/8 || fail 'reconfigure failed'
args=$(cat "$tmp/guest-args")
[[ $args == *NTFY_PORT=8090* && $args == *NTFY_TOPIC=lab* && $args == *GRAFANA_VERSION=12.4.0* ]] || fail "recorded settings not kept: $args"
[[ $args == *'ROUTER_TARGET='$'\n'* && $args == *'TEMPERATURE_TARGET='$'\n'* ]] || fail "switched-off sources came back: $args"
! grep -q 'token add' "$log" || fail 'the token was recreated instead of reused'
grep -q '"service": "nas"' "$setup/probes.json" || fail 'recorded extra probe lost'
grep -q 'IN ACCEPT -source 10.0.0.0/8 -p tcp -dport 8090 -log nolog # osr-monitoring-web' "$pve/firewall/290.fw" || fail 'access range not changed'
! grep -q '192.0.2.0/24 -p tcp -dport 3000' "$pve/firewall/290.fw" || fail 'old access rule kept'
pass 'a reconfigure keeps the recorded settings and token, and replaces only its own firewall rules'

# The false that earlier installs recorded was their default, not a choice.
cp "$tmp/ct-recorded" "$tmp/ct-recorded.keep"
echo MONITORING_ALLOW_UNFIREWALLED=false >> "$tmp/ct-recorded"
printf '[OPTIONS]\nenable: 0\n' > "$pve/firewall/cluster.fw"
prov CT_ID=290 TEMPLATE= STORAGE= IP_CIDR= GATEWAY= MONITORING_ACCESS_CIDR=10.0.0.0/8 ||
  fail 'a recorded false refused a reconfigure with the datacenter firewall off'
if prov CT_ID=290 TEMPLATE= STORAGE= IP_CIDR= GATEWAY= MONITORING_ALLOW_UNFIREWALLED=false; then
  fail 'false did not refuse a reconfigure'
fi
printf '[OPTIONS]\nenable: 1\n' > "$pve/firewall/cluster.fw"
mv "$tmp/ct-recorded.keep" "$tmp/ct-recorded"
pass 'a reconfigure ignores a recorded false while the datacenter firewall is off, but not a given one'

: > "$log"
before=$(cat "$pve/firewall/290.fw")
prov CT_ID=290 TEMPLATE= STORAGE= IP_CIDR= GATEWAY= MONITORING_ACCESS_CIDR=172.16.0.0/12 FAKE_GUEST_STATUS=1 && fail 'a failed guest install succeeded'
[[ $(cat "$pve/firewall/290.fw") == "$before" ]] || fail 'the firewall changed although the install failed'
pass 'a failed reconfigure leaves the CT firewall as it was'

# An existing CT may have permissive options and a broad rule. Our two web
# ports must be denied outside the requested range before that rule is read;
# its policy for other ports is left alone, and said.
printf '[OPTIONS]\nenable: 0\npolicy_in: ACCEPT\n\n[RULES]\nIN ACCEPT -source 0.0.0.0/0 -p tcp -dport 3000\n' > "$pve/firewall/290.fw"
prov CT_ID=290 TEMPLATE= STORAGE= IP_CIDR= GATEWAY= MONITORING_ACCESS_CIDR=10.0.0.0/8 || fail 'permissive firewall reconfigure failed'
python3 - "$pve/firewall/290.fw" <<'PY' || fail 'the web ports are not restricted before existing rules'
from pathlib import Path
import sys
lines = Path(sys.argv[1]).read_text().splitlines()
assert 'enable: 1' in lines and 'policy_in: ACCEPT' in lines and 'policy_in: DROP' not in lines
for port in (3000, 8090):
    allow = next(i for i, line in enumerate(lines) if f'IN ACCEPT -source 10.0.0.0/8 -p tcp -dport {port} ' in line)
    deny = next(i for i, line in enumerate(lines) if f'IN DROP -p tcp -dport {port} ' in line)
    assert allow < deny < lines.index('IN ACCEPT -source 0.0.0.0/0 -p tcp -dport 3000')
PY
has "CT 290's firewall lets other inbound traffic in (policy_in is not DROP)"
pass 'reconfigure enforces the web access range over permissive rules and leaves the policy for other ports alone'

sed -i 's/,firewall=1,/,firewall=0,/' "$pve/nodes/pve1/lxc/290.conf"
if prov CT_ID=290 TEMPLATE= STORAGE= IP_CIDR= GATEWAY=; then fail 'a CT with its network firewall disabled was accepted'; fi
has 'must have net0 firewall=1'
sed -i 's/,firewall=0,/,firewall=1,/' "$pve/nodes/pve1/lxc/290.conf"
pass 'reconfigure refuses a CT whose network firewall is disabled'

: > "$log"
if prov CT_ID=290 TEMPLATE= STORAGE= IP_CIDR= GATEWAY= PVE_ROTATE_TOKEN=true FAKE_GUEST_STATUS=1; then
  fail 'a failed token rotation succeeded'
fi
grep -q 'pveum user token add osr-monitoring@pve prometheus-alt ' "$log" || fail 'replacement token not created'
grep -q 'pveum user token remove osr-monitoring@pve prometheus-alt' "$log" || fail 'unused replacement token not removed'
! grep -q '^pveum user token remove osr-monitoring@pve prometheus$' "$log" || fail 'old token revoked before guest install succeeded'
pass 'failed token rotation retains the previous credential'

: > "$log"
prov CT_ID=290 TEMPLATE= STORAGE= IP_CIDR= GATEWAY= PVE_ROTATE_TOKEN=true || fail 'token rotation failed'
grep -q 'PVE_TOKEN_NAME=prometheus-alt' "$tmp/guest-args" || fail 'guest did not receive the replacement token name'
grep -q '^pveum user token remove osr-monitoring@pve prometheus$' "$log" || fail 'old token not revoked after guest install'
pass 'successful token rotation switches the guest before revoking the old token'

printf 'PVE_TOKEN_NAME=prometheus-alt\n' >> "$tmp/ct-recorded"
: > "$log"
prov CT_ID=290 TEMPLATE= STORAGE= IP_CIDR= GATEWAY= PVE_ROTATE_TOKEN=true || fail 'second token rotation failed'
grep -q 'PVE_TOKEN_NAME=prometheus' "$tmp/guest-args" || fail 'guest did not switch back to the first token name'
grep -q '^pveum user token remove osr-monitoring@pve prometheus-alt$' "$log" || fail 'previous alternate token not revoked'
pass 'the next rotation switches back to the first token name'

# A new token name, without rotation: the CT's secret belongs to the recorded
# name, so a token with the new name is made and the old one revoked after.
: > "$log"
prov CT_ID=290 TEMPLATE= STORAGE= IP_CIDR= GATEWAY= PVE_TOKEN_NAME=lab-token || fail 'token rename failed'
grep -q 'pveum user token add osr-monitoring@pve lab-token ' "$log" || fail 'no token made for the new name'
grep -q 'PVE_TOKEN_NAME=lab-token' "$tmp/guest-args" || fail 'guest not given the new name'
[[ $(<"$setup/secrets/pve-token") == aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee ]] || fail 'the new token value was not handed over'
grep -q '^pveum user token remove osr-monitoring@pve prometheus-alt$' "$log" || fail 'the recorded token was not revoked'
: > "$log"
prov CT_ID=290 TEMPLATE= STORAGE= IP_CIDR= GATEWAY= || fail 'reconfigure with the recorded name failed'
! grep -q 'token add' "$log" || fail 'a token was made although the name did not change'
pass 'a changed token name gets its own token instead of reusing the old secret'

PROV_ARGS=(--refresh-targets)
rm -f "$setup/probes.json"
prov CT_ID=290 TEMPLATE= STORAGE= IP_CIDR= GATEWAY= || fail 'refresh failed'
[[ $(cat "$tmp/guest-args") == *--refresh-probes* ]] || fail 'refresh did not run --refresh-probes'
[[ -s $setup/probes.json && ! -e $setup/secrets/pve-token.new ]] || fail 'probe list not pushed'
pass '--refresh-targets pushes a new probe list only'

printf '%d monitoring provision checks passed\n' "$passed"
