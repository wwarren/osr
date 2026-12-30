#!/usr/bin/env bash
# targets/monitoring/install-target.sh without a CT:
#   1. dry runs, validation and the rendered configuration (--render);
#   2. whole-script runs against a temporary root (MONITORING_TEST_ROOT) with
#      stubbed apt-get, systemctl, curl and account tools, and fake release
#      tarballs: install, unchanged rerun, rollback that succeeds, rollback
#      that fails too, a failed first install, --refresh-probes and login.
# Nothing is downloaded or started. Part 2 needs root, or a user namespace.
set -Eeuo pipefail
exec </dev/null
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
repo=$(cd -- "$here/../.." && pwd)
passed=0
out=''
pass() { passed=$((passed + 1)); printf 'PASS %s\n' "$1"; }
fail() { printf 'FAIL %s\n%s\n' "$1" "$out" >&2; exit 1; }
has() { [[ $out == *"$1"* ]] || fail "output lacks: $1"; }
lacks() { [[ $out != *"$1"* ]] || fail "output contains: $1"; }
tmp=$(mktemp -d "${TMPDIR:-/tmp}/monitoring-test.XXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
target=$here/install-target.sh

# --- 1. Dry runs, validation, rendering ------------------------------------------------
out=$(MONITORING_IP=192.0.2.90 bash "$target" --dry-run 2>&1) || fail 'dry run failed'
has 'Prometheus 3.17.0, blackbox exporter 0.30.0 and ntfy 2.38.4'
has 'ntfy at http://192.0.2.90, topic osr-alerts, anonymous access denied'
lacks 'Proxmox VE exporter'
out=$(MONITORING_IP=192.0.2.90 NTFY_PORT=8090 PVE_API_HOST=192.0.2.1 ROUTER_TARGET=192.0.2.80:8000 bash "$target" --dry-run 2>&1) ||
  fail 'dry run with every source failed'
has 'router metrics at 192.0.2.80:8000'; has 'Proxmox VE API at 192.0.2.1'; has 'http://192.0.2.90:8090'
has 'install the Proxmox VE exporter'
pass 'dry runs describe the plan'

refuse() {
  local expect=$1; shift
  if out=$(env "$@" bash "$target" --dry-run 2>&1); then fail "accepted: $*"; fi
  has "$expect"
}
refuse 'Set MONITORING_IP' MONITORING_IP=
refuse 'Invalid MONITORING_IP' MONITORING_IP=192.0.2.300
refuse 'Invalid NTFY_PORT' MONITORING_IP=192.0.2.90 NTFY_PORT=70000
refuse 'taken by another service' MONITORING_IP=192.0.2.90 NTFY_PORT=3000
refuse 'Invalid NTFY_TOPIC' MONITORING_IP=192.0.2.90 'NTFY_TOPIC=a b'
refuse 'NTFY_UPSTREAM_BASE_URL must be an https://' MONITORING_IP=192.0.2.90 NTFY_UPSTREAM_BASE_URL=http://ntfy.sh
refuse 'Invalid PROMETHEUS_RETENTION' MONITORING_IP=192.0.2.90 PROMETHEUS_RETENTION=forever
refuse 'Invalid PROMETHEUS_RETENTION_SIZE' MONITORING_IP=192.0.2.90 PROMETHEUS_RETENTION_SIZE=8G
refuse 'Invalid SCRAPE_INTERVAL' MONITORING_IP=192.0.2.90 SCRAPE_INTERVAL=5s
refuse 'is not the pinned release' MONITORING_IP=192.0.2.90 PROMETHEUS_VERSION=0.0.0
refuse 'Invalid ROUTER_TARGET' MONITORING_IP=192.0.2.90 ROUTER_TARGET=router:8000
refuse 'Invalid PVE_NODE_HOSTS' MONITORING_IP=192.0.2.90 PVE_API_HOST=192.0.2.1 PVE_NODE_HOSTS=pve1
refuse 'GRAFANA_KEY_FINGERPRINT must be 40 hex digits' MONITORING_IP=192.0.2.90 GRAFANA_KEY_FINGERPRINT=abc
if out=$(MONITORING_IP=192.0.2.90 bash "$target" --bogus 2>&1); then fail 'accepted --bogus'; fi
has 'Unknown argument'
pass 'invalid settings are refused before anything changes'

# Secrets a real install generates with ntfy (hashes) and keeps.
sec=$tmp/render-secrets; mkdir -p "$sec" "$tmp/in/secrets"
for name in admin alerts grafana; do
  printf 'pw-%s\n' "$name" > "$sec/ntfy-$name-password"
  printf '$2a$10$%s\n' "$(printf '%053d' 7 | tr 0 A)" > "$sec/ntfy-$name.hash"
done
printf 'tk_%s\n' "$(printf '%029d' 0 | tr 0 a)" > "$sec/ntfy-grafana-token"
printf 'node-scrape-password\n' > "$sec/node-exporter-password"
printf 'router-key-1\n' > "$tmp/in/secrets/router-key"
printf 'temperature-token-1\n' > "$tmp/in/secrets/temperature-token"
printf '11111111-2222-3333-4444-555555555555\n' > "$tmp/in/secrets/pve-token"
printf '[{"targets": ["http://192.0.2.10:8080/health"], "labels": {"__param_module": "http_alive", "service": "strata"}}]\n' > "$tmp/in/probes.json"
render() {
  rm -rf "$tmp/out"
  env MONITORING_IP=192.0.2.90 MONITORING_SECRETS_IN="$tmp/in/secrets" MONITORING_PROBES_IN="$tmp/in/probes.json" \
    MONITORING_RENDER_SECRETS="$sec" "$@" bash "$target" --render "$tmp/out" || fail "render failed: $*"
}
render ROUTER_TARGET=192.0.2.80:8000 ROUTER_CT=280 TEMPERATURE_TARGET=192.0.2.1:9408 TEMPERATURE_NODE=pve1 \
  PVE_API_HOST=192.0.2.1 PVE_NODE_HOSTS=pve1=192.0.2.1,pve2=192.0.2.2 NTFY_UPSTREAM_BASE_URL=https://ntfy.sh/
out=$(cat "$tmp/out/prometheus/prometheus.yml")
for job in prometheus grafana ntfy blackbox osr-probe node osr-router osr-temperature pve pve-node; do has "job_name: $job"; done
has 'password_file: /etc/monitoring-target/prometheus/node-password'; has "files: ['/etc/monitoring-target/prometheus/hosts.json']"
[[ $(<"$tmp/out/prometheus/node-password") == node-scrape-password ]] || fail 'host scrape password not rendered'
grep -q '^prometheus/node-password /etc/monitoring-target/prometheus/node-password 0640 root:prometheus$' "$tmp/out/file-map" ||
  fail 'the host scrape password must not be world-readable'
! grep -q 'prometheus/hosts.json' "$tmp/out/file-map" || fail 'hosts.json must not be managed by the install (add-host.sh owns it)'
has "targets: ['192.0.2.80:8000']"; has 'credentials_file: /etc/monitoring-target/prometheus/router-key'
has "targets: ['192.0.2.2']"; has "pve_node: 'pve2'"; has 'replacement: 127.0.0.1:9221'; has 'replacement: 127.0.0.1:9115'
has "files: ['/etc/monitoring-target/prometheus/probes.json']"
[[ $(<"$tmp/out/prometheus/router-key") == router-key-1 ]] || fail 'router key not handed to Prometheus'
[[ $(<"$tmp/out/prometheus/temperature-token") == temperature-token-1 ]] || fail 'sensor token not handed to Prometheus'
[[ $(<"$tmp/out/prometheus/probes.json") == *'"service": "strata"'* ]] || fail 'probe list not rendered'
out=$(cat "$tmp/out/pve.yml"); has 'user: "osr-monitoring@pve"'; has 'token_name: "prometheus"'
has 'token_value: "11111111-2222-3333-4444-555555555555"'; has 'verify_ssl: false'
pass 'Prometheus scrapes probes, router, temperatures and the Proxmox VE API (cluster once, then each node)'

render
out=$(cat "$tmp/out/prometheus/prometheus.yml")
lacks 'osr-router'; lacks 'osr-temperature'; lacks 'job_name: pve'
has "scrape_config_files: ['/etc/monitoring-target/prometheus/trashcanai.yml']"
grep -qx 'scrape_configs: \[\]' "$tmp/out/prometheus/trashcanai.yml" || fail 'TrashCanAI jobs without a TrashCanAI CT'
[[ ! -s $tmp/out/prometheus/router-key && ! -s $tmp/out/prometheus/temperature-token ]] || fail 'secrets of unscraped sources were handed over'
grep -q 'token_value: ""' "$tmp/out/pve.yml" || fail 'a Proxmox token was written without PVE_API_HOST'
pass 'without a router, sensors or Proxmox token only the probes and the local services are scraped'

printf 'trash-key-284\n' > "$tmp/in/secrets/trashcanai-284-key"
printf 'trash-key-311\n' > "$tmp/in/secrets/trashcanai-311-key"
render TRASHCANAI_TARGETS='284@pve1=192.0.2.84:8080 311@pve2=192.0.2.111:8080' TRASHCANAI_PRESETS='trash-qwen35-9b trash-heavy' SCRAPE_INTERVAL=1m
out=$(cat "$tmp/out/prometheus/trashcanai.yml")
has 'job_name: trashcanai-284'; has 'job_name: trashcanai-311'; has "autoload: ['false']"; has 'replacement: trashcanai'
has "credentials: 'trash-key-284'"; has "credentials: 'trash-key-311'"; has 'scrape_timeout: 1m'
has "- targets: ['192.0.2.84:8080']"$'\n'"        labels: {__param_model: 'trash-heavy', ct: '284', node: 'pve1'}"
[[ $(grep -c '__param_model: ' <<< "$out") == 4 ]] || fail 'not one target for each CT and preset'
grep -q '^prometheus/trashcanai.yml /etc/monitoring-target/prometheus/trashcanai.yml 0640 root:prometheus$' "$tmp/out/file-map" ||
  fail 'the TrashCanAI jobs (they hold keys) must not be world-readable'
python3 - "$tmp/out/prometheus" <<'PY' || fail 'the TrashCanAI jobs are not valid YAML'
import sys
try:
    import yaml
except ImportError:
    sys.exit(0)
jobs = yaml.safe_load(open(sys.argv[1] + "/trashcanai.yml"))["scrape_configs"]
assert [j["job_name"] for j in jobs] == ["trashcanai-284", "trashcanai-311"]
assert jobs[0]["params"] == {"autoload": ["false"]} and len(jobs[0]["static_configs"]) == 2
yaml.safe_load(open(sys.argv[1] + "/prometheus.yml"))
PY
grep -q 'up{job!~.*trashcanai' "$tmp/out/grafana/alert-rules.yml" || fail 'presets that are not loaded would raise an alert'
refuse 'Invalid TRASHCANAI_TARGETS' MONITORING_IP=192.0.2.90 'TRASHCANAI_TARGETS=284=192.0.2.84:8080'
refuse 'Invalid TRASHCANAI_PRESETS' MONITORING_IP=192.0.2.90 "TRASHCANAI_PRESETS=x'y"
pass 'each TrashCanAI CT is scraped with its own key, for the loaded preset only'

render NTFY_UPSTREAM_BASE_URL=https://ntfy.sh/ NTFY_TOPIC=lab-alerts
out=$(cat "$tmp/out/ntfy/server.yml")
has 'base-url: "http://192.0.2.90"'; has 'listen-http: ":80"'; has 'auth-default-access: "deny-all"'
has '"alerts:lab-alerts:read-only"'; has '"grafana:lab-alerts:write-only"'; has "\"grafana:$(<"$sec/ntfy-grafana-token"):grafana alerts\""
has "\"admin:$(<"$sec/ntfy-admin.hash"):admin\""; has 'upstream-base-url: "https://ntfy.sh"'
has 'enable-signup: false'; has 'metrics-listen-http: "127.0.0.1:9095"'; lacks 'pw-'
cmp -s "$tmp/out/ntfy/templates/osr-grafana.yml" "$here/ntfy-osr-grafana.yml" || fail 'ntfy template not installed'
out=$(cat "$tmp/out/grafana/contact-points.yml")
has 'url: http://127.0.0.1:80/lab-alerts?template=osr-grafana'; has "authorization_credentials: $(<"$sec/ntfy-grafana-token")"
has 'authorization_scheme: Bearer'; has 'receiver: osr-ntfy'
grep -q '^grafana/contact-points.yml /etc/grafana/provisioning/alerting/osr-ntfy.yml 0640 root:grafana$' "$tmp/out/file-map" ||
  fail 'the contact point (it holds a token) must not be world-readable'
grep -q '^pve.yml /etc/monitoring-target/pve.yml 0600 root:root$' "$tmp/out/file-map" || fail 'pve.yml must be root-only'
grep -q '^ntfy/server.yml /etc/monitoring-target/ntfy/server.yml 0640 root:ntfy$' "$tmp/out/file-map" || fail 'server.yml mode'
pass 'ntfy denies anonymous access; Grafana publishes with a write-only token, phones read as alerts'

out=$(cat "$tmp/out/grafana/osr.conf")
has 'GF_SERVER_ROOT_URL=http://192.0.2.90:3000/'; has 'GF_AUTH_ANONYMOUS_ENABLED=false'; has 'GF_USERS_ALLOW_SIGN_UP=false'
python3 - "$here" "$tmp/out" <<'PY' || fail 'Grafana provisioning check failed'
import json, re, sys
from pathlib import Path
here, out = Path(sys.argv[1]), Path(sys.argv[2])
try:
    import yaml
except ImportError:
    yaml = None
text = (out / "grafana/alert-rules.yml").read_text()
assert "$labels" not in text.split("apiVersion", 1)[1] and "$values" not in text, "Grafana would expand $NAME as an environment variable"
uids = re.findall(r"^      - uid: (\S+)$", text, re.M)
assert len(uids) == len(set(uids)) >= 15, uids
if yaml:
    rules = yaml.safe_load(text)
    for group in rules["groups"]:
        assert group["folder"] == "Open Smart Router"
        for rule in group["rules"]:
            assert rule["condition"] == "C" and rule["data"][0]["datasourceUid"] == "osr-prometheus", rule["uid"]
            assert rule["data"][1]["model"]["type"] == "threshold", rule["uid"]
            assert rule["labels"]["severity"] in ("critical", "warning"), rule["uid"]
            assert rule["noDataState"] == "OK", rule["uid"]
    yaml.safe_load((out / "grafana/contact-points.yml").read_text())
    yaml.safe_load((out / "grafana/datasource.yml").read_text())
    assert "uid: osr-prometheus" in (out / "grafana/datasource.yml").read_text()
for path in (out / "grafana/dashboards").glob("*.json"):
    board = json.loads(path.read_text())
    assert board["uid"].startswith("osr-"), path
    for panel in board["panels"]:
        assert panel["datasource"]["uid"] == "osr-prometheus", (path, panel["title"])
        assert panel["targets"] and all(t.get("expr") for t in panel["targets"]), (path, panel["title"])
assert {p.name for p in (out / "grafana/dashboards").glob("*.json")} == \
       {"dashboard-overview.json", "dashboard-router.json", "dashboard-proxmox.json", "dashboard-hosts.json",
        "dashboard-trashcanai.json"}
PY
pass 'alert rules, contact point, data source and five dashboards are provisioned'

# The router dashboard is the router CT's own (setup-metrics.sh), scraped here as job osr-router.
expected=$(sed -n "/osr-dashboards\/router.json\" <<'EOF'/,/^EOF\$/p" "$repo/install/setup-metrics.sh" | sed '1d;$d' |
           sed 's/up{job=\\"osr\\"}/up{job=\\"osr-router\\"}/')
[[ -n $expected && $expected == "$(<"$here/dashboard-router.json")" ]] ||
  fail 'dashboard-router.json drifted from install/setup-metrics.sh (only the job label differs)'
pass "the router dashboard matches the router CT's"

# The blackbox modules are the ones discover.py hands out.
modules=$(python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import discover; print(" ".join(sorted(discover.MODULES)))' "$here")
for module in $modules; do grep -q "^  $module:" "$here/blackbox.yml" || fail "blackbox.yml lacks module $module"; done
grep -q '^prometheus-pve-exporter==[0-9.]* \\$' "$here/requirements.lock" || fail 'requirements.lock does not pin the exporter'
grep -q -- '--hash=sha256:' "$here/requirements.lock" || fail 'requirements.lock has no hashes'
pass 'blackbox modules cover the discovered probes; the Proxmox VE exporter is hash-locked'

# Rollback helpers (shared with the MQTT and hcom installers).
source "$repo/targets/hcom/install-state.sh"
mkdir -p "$tmp/snap"
printf 'old\n' > "$tmp/snap/settings"
snapshot_save "$tmp/snap/rollback" "$tmp/snap/settings" "$tmp/snap/new-file"
printf 'new\n' > "$tmp/snap/settings"; printf 'x\n' > "$tmp/snap/new-file"
snapshot_restore "$tmp/snap/rollback"
[[ $(<"$tmp/snap/settings") == old && ! -e $tmp/snap/new-file ]] || fail 'snapshot did not restore'
pass 'file snapshots restore changed files and remove new ones'

# --- 2. Whole-script runs ---------------------------------------------------------------
if (( EUID != 0 )); then
  if command -v unshare >/dev/null 2>&1 && unshare -Ur true >/dev/null 2>&1; then
    exec unshare -Ur bash "${BASH_SOURCE[0]}"
  fi
  printf 'SKIP monitoring whole-script runs (install-target.sh needs root, no user namespace available)\n'
  printf '%d monitoring install checks passed\n' "$passed"
  exit 0
fi
run_part2() {
deploy=$tmp/deploy; mkdir -p "$deploy"
cp "$here"/install-target.sh "$here"/blackbox.yml "$here"/ntfy-osr-grafana.yml "$here"/alert-rules.yml \
   "$here"/requirements.lock "$here"/dashboard-*.json "$here"/monitoring-*.service "$deploy/"
cp "$repo/targets/hcom/install-state.sh" "$deploy/install-state.sh"
mkdir -p "$deploy/secrets"
cp "$tmp/in/secrets/router-key" "$deploy/secrets/"
cp "$tmp/in/probes.json" "$deploy/probes.json"

bin=$tmp/bin state=$tmp/state log=$tmp/calls.log rel=$tmp/releases
mkdir -p "$bin" "$state" "$rel"
stub() { printf '#!/usr/bin/env bash\n%s\n' "$2" > "$bin/$1"; chmod +x "$bin/$1"; }
for name in apt-get useradd journalctl sleep gpg; do stub "$name" "echo \"$name \$*\" >> '$log'; exit 0"; done
stub dpkg-query 'echo 12.4.0'
stub uname 'echo x86_64'
# The accounts do not exist here: drop install's owner flags.
stub install 'a=(); while (( $# )); do case $1 in -o|-g) shift 2;; *) a+=("$1"); shift;; esac; done; exec /usr/bin/install "${a[@]}"'
cat > "$bin/systemctl" <<EOF
#!/usr/bin/env bash
echo "systemctl \$*" >> '$log'
args=(); for a in "\$@"; do case \$a in --quiet|--now) ;; *) args+=("\${a%.service}") ;; esac; done
case \${args[0]} in
  is-active) [[ -e '$state'/\${args[1]} ]] ;;
  is-failed) exit 1 ;;
  restart|start)
    if [[ -n \${FAKE_RESTART_FAIL:-} && \${args[1]} == "\$FAKE_RESTART_FAIL" ]]; then exit 1; fi
    touch '$state'/\${args[1]} ;;
  stop) rm -f '$state'/\${args[1]} ;;
  disable) [[ " \$* " != *' --now '* ]] || rm -f '$state'/\${args[1]} ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$bin/systemctl"
cat > "$bin/curl" <<EOF
#!/usr/bin/env bash
echo "curl \$*" >> '$log'
url=\${*: -1} output='' code=false stdin=false all="\$*"
while (( \$# )); do
  case \$1 in -o) output=\$2; shift ;; -w) code=true; shift ;; -K) stdin=true; shift ;; esac
  shift
done
case "\$all" in
  *api/v1/query*)
    host=\$(sed -n 's/.*host="\([^"]*\)".*/\1/p' <<< "\$all")
    if [[ \${FAKE_UP:-1} == none ]]; then echo '{"data":{"result":[]}}'
    elif [[ -n \$host ]]; then echo "{\"data\":{\"result\":[{\"metric\":{\"host\":\"\$host\"},\"value\":[0,\"\${FAKE_UP:-1}\"]}]}}"
    else echo "{\"data\":{\"result\":[{\"metric\":{\"host\":\"gpu1\"},\"value\":[0,\"\${FAKE_UP:-1}\"]}]}}"; fi
    exit 0 ;;
  *api/v1/targets*)
    echo '{"data":{"activeTargets":[{"labels":{"job":"node","host":"gpu1"},"health":"down","lastError":"server returned HTTP status 401 Unauthorized"}]}}'
    exit 0 ;;
esac
case \$url in
  https://github.com/*) cp '$rel'/"\${url##*/}" "\$output" ;;
  https://apt.grafana.com/*) echo 'key' > "\$output" ;;
  */-/ready|*/-/healthy|*/v1/health|*/api/health|*:9221/)
    [[ -z \${FAKE_UNHEALTHY:-} || \$url != *"\$FAKE_UNHEALTHY"* ]] || exit 7 ;;
  *:9221/pve\?*)
    echo "\$url" >> '$tmp/pve-checks'
    [[ -z \$output ]] || printf 'pve exporter says %s\n' "\${FAKE_PVE_CODE:-200}" > "\$output"
    printf '%s' "\${FAKE_PVE_CODE:-200}" ;;
  *)
    if \$code; then printf '%s' "\${FAKE_ANON_CODE:-403}"; exit 0; fi
    if \$stdin; then cat >> '$tmp/published'; echo "url=\$url" >> '$tmp/published'; fi ;;
esac
EOF
chmod +x "$bin/curl"

# Fake upstream releases: the checksums are handed to the installer, the way
# a release other than the pinned one is installed.
fake_release() {  # fake_release DIR TARBALL FILE...
  local dir=$1 tarball=$2; shift 2
  mkdir -p "$tmp/build/$dir"
  for file in "$@"; do cp "$tmp/build/fake-$file" "$tmp/build/$dir/$file"; chmod +x "$tmp/build/$dir/$file"; done
  tar -czf "$rel/$tarball" -C "$tmp/build" "$dir"
  sha256sum "$rel/$tarball" | cut -d' ' -f1
}
mkdir -p "$tmp/build"
printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/build/fake-prometheus"
printf '#!/usr/bin/env bash\n[[ ${FAKE_PROMTOOL_FAIL:-0} == 0 ]]\n' > "$tmp/build/fake-promtool"
printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/build/fake-blackbox_exporter"
cat > "$tmp/build/fake-ntfy" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
  "user hash") read -r p; read -r _; printf 'password: confirm: $2a$10$%s\n' "$(printf '%s' "$p" | sha256sum | cut -c1-53)" ;;
  "token generate") printf 'tk_%s\n' "$(head -c 64 /dev/urandom | sha256sum | tr -d -c 'a-z0-9' | head -c 29)" ;;
esac
EOF
P_SUM=$(fake_release prometheus-9.9.9.linux-amd64 prometheus-9.9.9.linux-amd64.tar.gz prometheus promtool)
B_SUM=$(fake_release blackbox_exporter-9.9.9.linux-amd64 blackbox_exporter-9.9.9.linux-amd64.tar.gz blackbox_exporter)
N_SUM=$(fake_release ntfy_9.9.9_linux_amd64 ntfy_9.9.9_linux_amd64.tar.gz ntfy)

root=$tmp/root
# rt [ENV=VAL ...] [ARG ...]: one run of the deployed installer as root of $root.
rt() {
  local -a envs=() args=()
  local arg
  for arg in "$@"; do if [[ $arg == *=* && $arg != -* ]]; then envs+=("$arg"); else args+=("$arg"); fi; done
  env -i "PATH=$bin:$PATH" HOME="$tmp" MONITORING_TEST_ROOT="$root" READY_TIMEOUT=3 MONITORING_IP=192.0.2.90 \
    ROUTER_TARGET=192.0.2.80:8000 ROUTER_CT=280 \
    PROMETHEUS_VERSION=9.9.9 PROMETHEUS_SHA256="$P_SUM" BLACKBOX_VERSION=9.9.9 BLACKBOX_SHA256="$B_SUM" \
    NTFY_VERSION=9.9.9 NTFY_SHA256="$N_SUM" "${envs[@]}" bash "$deploy/install-target.sh" "${args[@]}"
}
E=$root/etc/monitoring-target

out=$(rt 2>&1) || fail 'first install failed'
has 'Monitoring ready'; has 'user alerts, password'; has 'Grafana:   http://192.0.2.90:3000'
for f in prometheus/prometheus.yml prometheus/probes.json prometheus/router-key ntfy/server.yml settings release \
         managed.sha256 secrets/ntfy-grafana-token secrets/ntfy-alerts-password; do
  [[ -s $E/$f ]] || fail "missing $f"
done
[[ -s $root/etc/grafana/provisioning/alerting/osr-rules.yml && -s $root/etc/grafana/provisioning/alerting/osr-ntfy.yml ]] ||
  fail 'Grafana alerting not provisioned'
[[ -s $root/etc/systemd/system/monitoring-prometheus.service && -s $root/etc/grafana/osr-dashboards/dashboard-overview.json ]] ||
  fail 'units or dashboards missing'
[[ $(readlink "$root/opt/monitoring-target/prometheus") == releases/prometheus-9.9.9.linux-amd64 ]] || fail 'release link'
grep -q '^GF_SECURITY_ADMIN_PASSWORD=.\{20,\}' "$root/etc/grafana/osr.env" || fail 'no Grafana admin password'
token=$(<"$E/secrets/ntfy-grafana-token")
grep -q "$token" "$root/etc/grafana/provisioning/alerting/osr-ntfy.yml" || fail 'contact point lacks the token'
grep -q "Authorization: Bearer $token" "$tmp/published" || fail 'the test notification was not sent with the token'
grep -q 'url=http://127.0.0.1:80/osr-alerts' "$tmp/published" || fail 'test notification went elsewhere'
for unit in monitoring-prometheus monitoring-blackbox monitoring-ntfy grafana-server; do
  [[ -e $state/$unit ]] || fail "$unit not started"
done
[[ ! -e $state/monitoring-pve-exporter ]] || fail 'the Proxmox VE exporter started without a token'
grep -q '^ROUTER_TARGET=192.0.2.80:8000$' "$E/settings" || fail 'settings not recorded'
pass 'a first install sets up every service, records it and proves the alert path with a test notification'

out=$(rt 2>&1) || fail 'unchanged rerun failed'
has 'Monitoring is configured and running: nothing to do.'
pass 'an unchanged rerun has nothing to do'

before_rules=$(sha256sum "$root/etc/grafana/provisioning/alerting/osr-ntfy.yml")
if out=$(rt NTFY_TOPIC=lab-alerts FAKE_UNHEALTHY=:3000/api/health 2>&1); then fail 'an unhealthy Grafana was accepted'; fi
has 'Grafana did not become healthy.'
has 'Previous monitoring configuration running again.'
grep -q '^NTFY_TOPIC=osr-alerts$' "$E/settings" || fail 'settings changed despite the rollback'
[[ $(sha256sum "$root/etc/grafana/provisioning/alerting/osr-ntfy.yml") == "$before_rules" ]] || fail 'contact point not restored'
[[ ! -d $E/rollback ]] || fail 'rollback snapshot left behind after a good rollback'
out=$(rt 2>&1) || fail 'rerun after rollback failed'
has 'nothing to do'
pass 'a failed reconfigure restores the previous files and services'

if out=$(rt NTFY_TOPIC=lab-alerts FAKE_UNHEALTHY=:3000/api/health FAKE_RESTART_FAIL=grafana-server 2>&1); then
  fail 'a failing restart was accepted'
fi
has 'Monitoring rollback failed too; snapshot retained in'
[[ -d $E/rollback ]] || fail 'the failed rollback did not keep its snapshot'
if out=$(rt 2>&1); then fail 'ran over a retained rollback'; fi
has 'Failed rollback retained'
rm -rf "$E/rollback"
pass 'a rollback that fails too keeps its snapshot and blocks the next run'

out=$(rt 2>&1) || fail 'repair run failed'
has 'Monitoring ready'
if out=$(rt NTFY_TOPIC=other FAKE_PROMTOOL_FAIL=1 2>&1); then fail 'a rejected Prometheus configuration was accepted'; fi
has 'promtool rejects'; has 'running again'
if out=$(rt NTFY_TOPIC=other FAKE_ANON_CODE=200 2>&1); then fail 'anonymous publishing was accepted'; fi
has 'ntfy accepts anonymous messages'
pass 'a rejected configuration or an open topic is rolled back'

printf '[{"targets": ["http://192.0.2.11:8000/health"], "labels": {"__param_module": "http_alive"}}, {"targets": ["192.0.2.12:1883"], "labels": {"__param_module": "tcp_connect"}}]\n' > "$deploy/probes.json"
out=$(rt --refresh-probes 2>&1) || fail 'refresh failed'
has 'Probe list replaced: 2 endpoints.'
out=$(rt --refresh-probes 2>&1) || fail 'second refresh failed'
has 'The probe list is unchanged: nothing to do.'
(cd / && sha256sum --check --status "$E/managed.sha256") || fail 'managed digests not updated after a refresh'
pass '--refresh-probes swaps the probe list alone'

out=$(rt login 2>&1) || fail 'login failed'
has "password $(<"$E/secrets/ntfy-alerts-password")"; has 'topic osr-alerts'
[[ -x $root/usr/local/sbin/osr-monitoring-login ]] || fail 'no login helper'
pass 'login prints the addresses and passwords'

# Hosts (add-host.sh drives these modes).
[[ $(<"$E/prometheus/hosts.json") == '[]' ]] || fail 'the install did not create an empty host list'
out=$(rt --host-credential 2>&1) || fail 'host credential failed'
[[ $out == "$(<"$E/secrets/node-exporter.hash")" && $out == '$2a$10$'* ]] || fail "host credential is not the bcrypt hash: $out"
[[ $(<"$E/prometheus/node-password") == "$(<"$E/secrets/node-exporter-password")" ]] || fail 'Prometheus lacks the host password'
out=$(rt HOST_NAME=gpu1 HOST_TARGET=192.0.2.50:9100 HOST_LABELS=role=gpu,site=lab --add-host 2>&1) || fail 'add-host failed'
has 'Host gpu1 registered at 192.0.2.50:9100.'; has 'Prometheus scrapes gpu1'
python3 - "$E/prometheus/hosts.json" <<'PY' || fail 'host list entry'
import json, sys
hosts = json.load(open(sys.argv[1]))
assert hosts == [{"targets": ["192.0.2.50:9100"], "labels": {"host": "gpu1", "role": "gpu", "site": "lab"}}], hosts
PY
out=$(rt HOST_NAME=gpu1 HOST_TARGET=192.0.2.50:9100 HOST_LABELS=role=gpu,site=lab --add-host 2>&1) || fail 'second add-host failed'
has 'Host gpu1 is already registered at 192.0.2.50:9100.'
out=$(rt --list-hosts 2>&1) || fail 'list-hosts failed'
has 'gpu1'; has '192.0.2.50:9100'; has 'up'; has 'role=gpu,site=lab'
pass 'a host is registered once, scraped with the shared password, and listed'

if out=$(rt HOST_NAME=gpu1 HOST_TARGET=192.0.2.51:9100 HOST_WAIT=0 FAKE_UP=0 --add-host 2>&1); then fail 'an unscraped host was reported as fine'; fi
has 'Host gpu1 registered at 192.0.2.51:9100.'
has 'registered, but Prometheus cannot scrape it after 0s: server returned HTTP status 401 Unauthorized'
grep -q '192.0.2.51:9100' "$E/prometheus/hosts.json" || fail 'the moved host was not updated'
grep -q '192.0.2.50:9100' "$E/prometheus/hosts.json" && fail 'the old address stayed'
for bad in 'HOST_NAME=-x HOST_TARGET=192.0.2.5:9100' 'HOST_NAME=x HOST_TARGET=192.0.2.5' \
           'HOST_NAME=x HOST_TARGET=192.0.2.5:99999' 'HOST_NAME=x HOST_TARGET=192.0.2.5:9100 HOST_LABELS=host=y' \
           'HOST_NAME=x HOST_TARGET=192.0.2.5:9100 HOST_LABELS=Role=y' 'HOST_NAME=x HOST_TARGET=192.0.2.5:9100 HOST_LABELS=role=a/b'; do
  # shellcheck disable=SC2086
  if out=$(rt $bad --add-host 2>&1); then fail "accepted: $bad"; fi
done
pass 'a host that cannot be scraped is reported with the reason; bad names, addresses and labels are refused'

out=$(rt NTFY_TOPIC=lab-alerts 2>&1) || fail 'reconfigure with a host failed'
grep -q '"host": "gpu1"' "$E/prometheus/hosts.json" || fail 'a reconfigure dropped the host list'
out=$(rt HOST_NAME=gpu1 --remove-host 2>&1) || fail 'remove failed'
has 'Host gpu1 removed'
out=$(rt HOST_NAME=gpu1 --remove-host 2>&1) || fail 'second remove failed'
has 'Host gpu1 is not registered: nothing to do.'
[[ $(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$E/prometheus/hosts.json") == 0 ]] || fail 'host not removed'
pass 'reconfigures keep the host list; hosts are removed by name'

# The Proxmox VE exporter runs as a DynamicUser: its venv, built while the
# installer's umask is 077, must still be readable and runnable by others.
real_python=$(command -v python3)
cat > "$tmp/fake-pip" <<'PIP'
#!/usr/bin/env bash
# Like pip: the script it installs gets the caller's umask.
d=$(dirname "$0")
printf '#!/bin/sh\nexit 0\n' > "$d/pve_exporter"
chmod "$(printf %o $((0777 & ~0$(umask))))" "$d/pve_exporter"
PIP
cat > "$bin/python3" <<'PY3'
#!/usr/bin/env bash
if [[ $1 == -m && $2 == venv ]]; then
  # Like venv: directories and files get the caller's umask.
  mkdir -p "$3/bin" "$3/lib/python3.13/site-packages/pve_exporter"
  printf 'x\n' > "$3/lib/python3.13/site-packages/pve_exporter/__init__.py"
  cp FAKE_PIP "$3/bin/pip"
  chmod "$(printf %o $((0777 & ~0$(umask))))" "$3/bin/pip"
  exit 0
fi
exec REAL_PYTHON "$@"
PY3
sed -i "s|FAKE_PIP|$tmp/fake-pip|; s|REAL_PYTHON|$real_python|" "$bin/python3"
chmod +x "$bin/python3"
root=$tmp/root-pve
printf '11111111-2222-3333-4444-555555555555\n' > "$deploy/secrets/pve-token"
out=$(rt PVE_API_HOST=192.0.2.1 2>&1) || fail 'install with the Proxmox VE exporter failed'
venv=$(readlink -f "$root/opt/monitoring-target/pve-exporter/venv")
[[ $(stat -c %a "$venv/bin/pve_exporter") == 755 && $(stat -c %a "$venv") == 755 &&
   $(stat -c %a "$venv/lib/python3.13/site-packages/pve_exporter/__init__.py") == 644 ]] ||
  fail "the exporter's venv is not readable by its DynamicUser: $(stat -c '%a %n' "$venv/bin/pve_exporter" "$venv")"
[[ -e $state/monitoring-pve-exporter ]] || fail 'the Proxmox VE exporter did not start'
grep -q 'http://127.0.0.1:9221/pve?target=192.0.2.1&module=default&cluster=1&node=0' "$tmp/pve-checks" ||
  fail 'the install did not check the token against the Proxmox VE API'
for f in prometheus blackbox_exporter; do
  bin_file=$(find "$root/opt/monitoring-target/releases" -name "$f" -type f | head -n 1)
  [[ $(stat -c %a "$bin_file") == 755 ]] || fail "$f is not runnable by its service user"
done
# A venv left root-only by an earlier version is repaired on the next run.
chmod -R go-rwx "$venv"
rm -f "$root/etc/monitoring-target/settings" "$root/etc/monitoring-target/input.sha256"
out=$(rt PVE_API_HOST=192.0.2.1 2>&1) || fail 'rerun over a root-only venv failed'
[[ $(stat -c %a "$venv/bin/pve_exporter") == 755 && $(stat -c %a "$venv") == 755 ]] || fail 'a root-only venv was not repaired'
pass "the Proxmox VE exporter's venv and the releases are readable and runnable by their service users"

# A token the Proxmox VE API refuses fails the install, which is rolled back:
# a rotation never revokes the old token for one that cannot read.
before_pve=$(<"$root/etc/monitoring-target/pve.yml")
printf '99999999-2222-3333-4444-555555555555\n' > "$deploy/secrets/pve-token"
if out=$(rt PVE_API_HOST=192.0.2.1 PVE_TOKEN_NAME=prometheus-alt FAKE_PVE_CODE=401 PVE_CHECK_TRIES=2 2>&1); then
  fail 'a refused Proxmox VE token was accepted'
fi
has 'cannot read the API at 192.0.2.1:8006 (HTTP 401)'; has 'pve exporter says 401'
has 'The Proxmox VE API token does not work from this CT'; has 'Previous monitoring configuration running again.'
[[ $(<"$root/etc/monitoring-target/pve.yml") == "$before_pve" ]] || fail 'the refused token replaced the working one'
rm -f "$bin/python3" "$deploy/secrets/pve-token"
pass 'a token the Proxmox VE API refuses fails the install and the previous token is restored'

root=$tmp/root-fresh
if out=$(rt FAKE_UNHEALTHY=:9090/-/ready 2>&1); then fail 'a first install with a dead Prometheus was accepted'; fi
has 'Nothing was running before: the partial install is stopped and its files removed.'
[[ ! -e $root/etc/monitoring-target/settings && ! -e $root/etc/systemd/system/monitoring-prometheus.service ]] ||
  fail 'the failed first install left files'
pass 'a failed first install removes what it wrote'
if out=$(rt --list-hosts 2>&1); then fail 'host modes ran without an install'; fi
has 'predates host monitoring: run provision-lxc.sh --reconfigure'
pass 'host modes ask for a reconfigure where the install has no host job'

# The failed run had already set Grafana's password (here: its database
# exists). The rollback keeps the password file, so the next run and the
# login still know the password Grafana has.
grep -q '^GF_SECURITY_ADMIN_PASSWORD=.\{20,\}' "$root/etc/grafana/osr.env" || fail 'the rollback removed the Grafana password file'
first_password=$(<"$root/etc/grafana/osr.env")
mkdir -p "$root/var/lib/grafana"; touch "$root/var/lib/grafana/grafana.db"
out=$(rt 2>&1) || fail 'rerun after a failed first install failed'
[[ $(<"$root/etc/grafana/osr.env") == "$first_password" ]] || fail 'the rerun changed the Grafana password file'
has "password ${first_password#GF_SECURITY_ADMIN_PASSWORD=}"; lacks 'No admin password is on record'
pass "a failed first install keeps Grafana's password file, and the next run reports that password"

root=$tmp/root-lost
mkdir -p "$root/var/lib/grafana"; touch "$root/var/lib/grafana/grafana.db"
out=$(rt 2>&1) || fail 'install over an existing Grafana database failed'
has 'Grafana already has a database; its admin login is kept'
has 'No admin password is on record'; has 'runuser -u grafana -- /usr/share/grafana/bin/grafana cli'
has "sh -c 'cd /usr/share/grafana && runuser -u grafana"
has '--configOverrides cfg:default.paths.data=/var/lib/grafana admin reset-admin-password NEW_PASSWORD'
pass 'where no password is on record, the login says how to reset it'

root=$tmp/root-badsum
if out=$(rt PROMETHEUS_SHA256="$(printf '%064d' 0)" 2>&1); then fail 'a wrong checksum was accepted'; fi
has 'does not have the pinned SHA-256'
[[ ! -e $root/opt/monitoring-target/releases/prometheus-9.9.9.linux-amd64 ]] || fail 'a tarball with the wrong checksum was unpacked'
pass 'a release with the wrong checksum is never unpacked'
}
if (( EUID == 0 )); then run_part2; fi
printf '%d monitoring install checks passed\n' "$passed"
