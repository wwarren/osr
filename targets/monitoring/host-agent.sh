#!/usr/bin/env bash
# Run on a host the monitoring target should watch (a Proxmox node, a GPU box,
# a NAS, any Linux machine with systemd), as root. Usually started by
# add-host.sh on the Proxmox host, which passes the settings below; it also
# runs on its own:
#
#   NODE_EXPORTER_PASSWORD_HASH='$2a$10$...' MONITORING_IP=192.0.2.90 bash host-agent.sh [--dry-run]
#   bash host-agent.sh --uninstall
#
# Installs the pinned node_exporter release (SHA-256 checked) as
# osr-node-exporter.service: listening on BIND_IP:NODE_EXPORTER_PORT, behind
# HTTP basic authentication (user prometheus; only the bcrypt hash is stored
# here), with a textfile directory for GPU metrics. Where nvidia-smi or an AMD
# GPU is present, osr-gpu-metrics.timer writes GPU temperature, utilisation,
# memory and power every 15 seconds, under the same metric names as the OSR
# temperature exporter. Opens the port to MONITORING_IP only, in whichever of
# ufw, firewalld or the Proxmox host firewall is active. A failed change is
# rolled back; an unchanged rerun does nothing.
set -Eeuo pipefail
umask 077
die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
note() { printf '%s\n' "$*" >&2; }

readonly NODE_EXPORTER_DEFAULT_VERSION=1.13.1
readonly NODE_EXPORTER_SHA256_AMD64=5c00c5234f1ee45900b25539a5a0ab82146a098c15c16a4ec3bc855b597a6477
readonly NODE_EXPORTER_SHA256_ARM64=96d82b3b261803f89815b325601cbbc58f49cd8265617bfde1527211934bdd48

mode=install dry_run=0
for arg in "$@"; do
  case $arg in
    --dry-run) dry_run=1 ;;
    --uninstall) mode=uninstall ;;
    -h|--help) sed -n '2,20p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "Unknown argument: $arg" ;;
  esac
done

# Tests only: a directory standing in for / for every file read or written.
R=${OSR_HOST_TEST_ROOT:-}
OPT=/opt/osr-node-exporter
ETC=/etc/osr-node-exporter
VAR=/var/lib/osr-node-exporter
UNIT_DIR=/etc/systemd/system
GPU_SCRIPT=/usr/local/libexec/osr-gpu-metrics
PVE_ETC=${PVE_ETC:-/etc/pve}
FW_MARK=osr-monitoring-node

NODE_EXPORTER_PASSWORD_HASH=${NODE_EXPORTER_PASSWORD_HASH:-}
MONITORING_IP=${MONITORING_IP:-}
BIND_IP=${BIND_IP:-auto}
NODE_EXPORTER_PORT=${NODE_EXPORTER_PORT:-9100}
GPU_METRICS=${GPU_METRICS:-auto}
HOST_FIREWALL=${HOST_FIREWALL:-auto}
NODE_EXPORTER_VERSION=${NODE_EXPORTER_VERSION:-$NODE_EXPORTER_DEFAULT_VERSION}
NODE_EXPORTER_SHA256=${NODE_EXPORTER_SHA256:-}

valid_ipv4() {
  local octet
  [[ $1 =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
  for octet in ${1//./ }; do (( 10#$octet <= 255 )) || return 1; done
}

# The address the monitoring CT reaches this host at: the source address of
# the route towards it.
route_ip() {
  { ip -4 route get "$1" 2>/dev/null || true; } | sed -nE 's/.* src ([0-9.]+).*/\1/p' | head -n 1
}

arch_suffix() {
  case $(uname -m) in
    x86_64|amd64) echo amd64 ;;
    aarch64|arm64) echo arm64 ;;
    *) return 1 ;;
  esac
}

units=(osr-node-exporter)
managed=("$UNIT_DIR/osr-node-exporter.service" "$ETC/web.yml" "$ETC/settings" "$OPT/current"
         "$UNIT_DIR/osr-gpu-metrics.service" "$UNIT_DIR/osr-gpu-metrics.timer" "$GPU_SCRIPT")

# --- Firewall ---------------------------------------------------------------------------
# firewall_kind: which host firewall is in charge here (or none).
firewall_kind() {
  [[ $HOST_FIREWALL != false ]] || { echo none; return; }
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then echo ufw
  elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then echo firewalld
  elif [[ -f $R$PVE_ETC/firewall/cluster.fw ]] && grep -qE '^enable:[[:space:]]*1' "$R$PVE_ETC/firewall/cluster.fw"; then echo pve
  else echo none; fi
}

# pve_host_rules FILE SOURCE PORT: the node's host.fw with our one rule (an
# empty SOURCE removes it), the rest kept.
pve_host_rules() {
  python3 - "$@" "$FW_MARK" <<'PY'
from pathlib import Path
import sys
path, source, port, mark = sys.argv[1:]
p = Path(path)
text = p.read_text() if p.exists() else ""
lines = [l for l in text.splitlines() if not l.rstrip().endswith("# " + mark)]
if source:
    rule = f"IN ACCEPT -source {source}/32 -p tcp -dport {port} -log nolog # {mark}"
    for i, line in enumerate(lines):
        if line.strip().upper() == "[RULES]":
            lines.insert(i + 1, rule)
            break
    else:
        lines += ["", "[RULES]", rule]
out = "\n".join(lines).strip("\n")
print(out + "\n" if out else "", end="")
PY
}

open_firewall() {  # open_firewall KIND SOURCE PORT
  local node file tmp
  case $1 in
    ufw)
      ufw allow from "$2" to any port "$3" proto tcp comment "$FW_MARK" >/dev/null ;;
    firewalld)
      firewall-cmd --permanent --add-rich-rule="rule family=ipv4 source address=$2/32 port port=$3 protocol=tcp accept" >/dev/null
      firewall-cmd --reload >/dev/null ;;
    pve)
      node=$(hostname -s)
      file=$R$PVE_ETC/nodes/$node/host.fw
      [[ -d $(dirname -- "$file") ]] || die "Proxmox node directory $(dirname -- "$file") is missing."
      tmp=$(dirname -- "$file")/.host.fw.osr-new
      pve_host_rules "$file" "$2" "$3" > "$tmp"
      if [[ -f $file ]] && cmp -s "$tmp" "$file"; then rm -f -- "$tmp"; else mv -f -- "$tmp" "$file"; fi ;;
  esac
}

close_firewall() {  # close_firewall KIND SOURCE PORT
  local file tmp
  case $1 in
    ufw) ufw delete allow from "$2" to any port "$3" proto tcp >/dev/null 2>&1 || true ;;
    firewalld)
      firewall-cmd --permanent --remove-rich-rule="rule family=ipv4 source address=$2/32 port port=$3 protocol=tcp accept" >/dev/null 2>&1 || true
      firewall-cmd --reload >/dev/null 2>&1 || true ;;
    pve)
      file=$R$PVE_ETC/nodes/$(hostname -s)/host.fw
      [[ -f $file ]] || return 0
      tmp=$(dirname -- "$file")/.host.fw.osr-new
      pve_host_rules "$file" '' "$3" > "$tmp"
      mv -f -- "$tmp" "$file" ;;
  esac
}

# --- Uninstall --------------------------------------------------------------------------
if [[ $mode == uninstall ]]; then
  (( dry_run )) && { printf '+ stop and remove osr-node-exporter and osr-gpu-metrics, and their firewall rule\n'; exit 0; }
  [[ $EUID == 0 || -n $R ]] || die 'Run as root.'
  old_ip='' old_port='' old_fw=none
  if [[ -r $R$ETC/settings ]]; then
    old_ip=$(sed -n 's/^MONITORING_IP=//p' "$R$ETC/settings")
    old_port=$(sed -n 's/^NODE_EXPORTER_PORT=//p' "$R$ETC/settings")
    old_fw=$(sed -n 's/^FIREWALL=//p' "$R$ETC/settings")
  fi
  systemctl disable --now osr-gpu-metrics.timer osr-node-exporter.service >/dev/null 2>&1 || true
  [[ -z $old_ip || $old_fw == none ]] || close_firewall "$old_fw" "$old_ip" "$old_port"
  rm -rf -- "$R$UNIT_DIR/osr-node-exporter.service" "$R$UNIT_DIR/osr-gpu-metrics.service" \
    "$R$UNIT_DIR/osr-gpu-metrics.timer" "$R$GPU_SCRIPT" "$R$ETC" "$R$OPT" "$R$VAR"
  systemctl daemon-reload || true
  id -u node-exporter >/dev/null 2>&1 && userdel node-exporter 2>/dev/null || true
  echo 'osr-node-exporter removed. Remove the host from Prometheus with add-host.sh --remove.'
  exit 0
fi

# --- Settings ---------------------------------------------------------------------------
[[ $NODE_EXPORTER_PASSWORD_HASH =~ ^\$2[aby]\$[0-9]{2}\$[./A-Za-z0-9]{53}$ ]] ||
  die 'Set NODE_EXPORTER_PASSWORD_HASH to the bcrypt hash add-host.sh prints (pct exec <monitoring CT> -- osr-monitoring-login shows how).'
valid_ipv4 "$MONITORING_IP" || die "Set MONITORING_IP to the monitoring CT's IPv4 address (not '$MONITORING_IP')."
[[ $NODE_EXPORTER_PORT =~ ^[1-9][0-9]{0,4}$ ]] && (( NODE_EXPORTER_PORT <= 65535 )) || die "Invalid NODE_EXPORTER_PORT: $NODE_EXPORTER_PORT"
[[ $GPU_METRICS == auto || $GPU_METRICS == true || $GPU_METRICS == false ]] || die 'GPU_METRICS must be auto, true or false.'
[[ $HOST_FIREWALL == auto || $HOST_FIREWALL == false ]] || die 'HOST_FIREWALL must be auto or false.'
[[ $NODE_EXPORTER_VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "Invalid NODE_EXPORTER_VERSION: $NODE_EXPORTER_VERSION"
arch=$(arch_suffix) || die "No node_exporter release for $(uname -m) is pinned here (amd64 and arm64 are)."
if [[ -z $NODE_EXPORTER_SHA256 ]]; then
  [[ $NODE_EXPORTER_VERSION == "$NODE_EXPORTER_DEFAULT_VERSION" ]] ||
    die "NODE_EXPORTER_VERSION=$NODE_EXPORTER_VERSION is not the pinned release: set NODE_EXPORTER_SHA256 to its linux-$arch tarball's SHA-256."
  if [[ $arch == amd64 ]]; then NODE_EXPORTER_SHA256=$NODE_EXPORTER_SHA256_AMD64; else NODE_EXPORTER_SHA256=$NODE_EXPORTER_SHA256_ARM64; fi
fi
[[ $NODE_EXPORTER_SHA256 =~ ^[0-9a-f]{64}$ ]] || die 'NODE_EXPORTER_SHA256 must be 64 hex digits.'
if [[ $BIND_IP == auto ]]; then
  BIND_IP=$(route_ip "$MONITORING_IP")
  [[ -n $BIND_IP ]] || die "Cannot tell which address reaches $MONITORING_IP; set BIND_IP."
fi
valid_ipv4 "$BIND_IP" || die "Invalid BIND_IP: $BIND_IP"
gpu=false
if [[ $GPU_METRICS == true ]] ||
   { [[ $GPU_METRICS == auto ]] && { command -v nvidia-smi >/dev/null 2>&1 || compgen -G "$R/sys/class/drm/card*/device/mem_info_vram_total" >/dev/null; }; }; then
  gpu=true
  units+=(osr-gpu-metrics)
fi
fw=$(firewall_kind)

if (( dry_run )); then
  printf '+ install node_exporter %s (linux-%s, SHA-256 checked) as osr-node-exporter.service on %s:%s\n' \
    "$NODE_EXPORTER_VERSION" "$arch" "$BIND_IP" "$NODE_EXPORTER_PORT"
  printf '+ require HTTP basic authentication (user prometheus) for every scrape\n'
  $gpu && printf '+ write GPU metrics (nvidia-smi or amdgpu sysfs) every 15 s through osr-gpu-metrics.timer\n'
  case $fw in
    none) printf '+ no active host firewall found: nothing to open (TCP %s must be reachable from %s)\n' "$NODE_EXPORTER_PORT" "$MONITORING_IP" ;;
    *) printf '+ %s: allow TCP %s from %s only\n' "$fw" "$NODE_EXPORTER_PORT" "$MONITORING_IP" ;;
  esac
  printf 'bind=%s:%s\n' "$BIND_IP" "$NODE_EXPORTER_PORT"
  exit 0
fi

[[ $EUID == 0 || -n $R ]] || die 'Run as root.'
command -v systemctl >/dev/null 2>&1 || die 'systemd is required.'

# --- Dependencies -----------------------------------------------------------------------
need=()
for tool in curl tar sha256sum python3; do command -v "$tool" >/dev/null 2>&1 || need+=("$tool"); done
if (( ${#need[@]} )); then
  note "Installing: ${need[*]}"
  pkgs=()
  for tool in "${need[@]}"; do
    case $tool in sha256sum) pkgs+=(coreutils) ;; *) pkgs+=("$tool") ;; esac
  done
  if command -v apt-get >/dev/null 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get update -q
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends ca-certificates "${pkgs[@]}"
  elif command -v dnf >/dev/null 2>&1; then dnf install -y ca-certificates "${pkgs[@]}"
  elif command -v yum >/dev/null 2>&1; then yum install -y ca-certificates "${pkgs[@]}"
  elif command -v zypper >/dev/null 2>&1; then zypper --non-interactive install ca-certificates "${pkgs[@]}"
  elif command -v pacman >/dev/null 2>&1; then pacman -Sy --noconfirm --needed ca-certificates "${pkgs[@]}"
  elif command -v apk >/dev/null 2>&1; then apk add ca-certificates "${pkgs[@]}"
  else die "Install ${need[*]} first: no known package manager here."; fi
fi

settings_text() {
  printf '%s\n' "NODE_EXPORTER_VERSION=$NODE_EXPORTER_VERSION" "NODE_EXPORTER_SHA256=$NODE_EXPORTER_SHA256" \
    "MONITORING_IP=$MONITORING_IP" "BIND_IP=$BIND_IP" "NODE_EXPORTER_PORT=$NODE_EXPORTER_PORT" \
    "GPU=$gpu" "FIREWALL=$fw" "HASH=$(printf '%s' "$NODE_EXPORTER_PASSWORD_HASH" | sha256sum | cut -c1-16)"
}
all_active() {
  systemctl is-active --quiet osr-node-exporter.service || return 1
  ! $gpu || systemctl is-active --quiet osr-gpu-metrics.timer
}
install -d -m 0755 "$R$ETC" "$R$OPT" "$R$OPT/releases"
exec {lock_fd}>"$R$ETC/install.lock"
flock -n "$lock_fd" || die 'Another host-agent.sh is running.'
snap=$R$ETC/rollback
[[ ! -d $snap ]] || die "Failed rollback retained in $snap; repair it before rerunning."
if [[ -r $R$ETC/settings && $(<"$R$ETC/settings") == "$(settings_text)" ]] && all_active; then
  echo 'osr-node-exporter is configured and running: nothing to do.'
  printf 'bind=%s:%s\n' "$BIND_IP" "$NODE_EXPORTER_PORT"
  exit 0
fi

# --- Snapshot and rollback ----------------------------------------------------------------
previous=false
[[ -s $R$ETC/settings ]] && previous=true
old_ip='' old_port='' old_fw=none
if $previous; then
  old_ip=$(sed -n 's/^MONITORING_IP=//p' "$R$ETC/settings")
  old_port=$(sed -n 's/^NODE_EXPORTER_PORT=//p' "$R$ETC/settings")
  old_fw=$(sed -n 's/^FIREWALL=//p' "$R$ETC/settings")
fi
install -d -m 0700 "$snap"
for path in "${managed[@]}"; do
  if [[ -e $R$path || -L $R$path ]]; then
    install -d -m 0700 "$snap$(dirname -- "$path")"
    cp -a -- "$R$path" "$snap$path"
  else
    printf '%s\n' "$path" >> "$snap/absent"
  fi
done
active_before=()
for unit in osr-node-exporter.service osr-gpu-metrics.timer; do
  systemctl is-active --quiet "$unit" 2>/dev/null && active_before+=("$unit")
done
fw_transition=false
rollback() {
  local status=$? ok=true path line unit
  trap - EXIT
  if (( status != 0 )); then
    for path in "${managed[@]}"; do
      if [[ -e $snap$path || -L $snap$path ]]; then
        rm -rf -- "$R$path" 2>/dev/null || true
        cp -a -- "$snap$path" "$R$path" || ok=false
      fi
    done
    if [[ -f $snap/absent ]]; then
      while IFS= read -r line; do [[ -z $line ]] || rm -rf -- "$R$line" || ok=false; done < "$snap/absent"
    fi
    if $fw_transition; then
      [[ $fw == none ]] || close_firewall "$fw" "$MONITORING_IP" "$NODE_EXPORTER_PORT" || ok=false
      [[ -z $old_ip || $old_fw == none ]] || open_firewall "$old_fw" "$old_ip" "$old_port" || ok=false
    fi
    systemctl daemon-reload || ok=false
    if $previous; then
      for unit in "${active_before[@]}"; do systemctl restart "$unit" && systemctl is-active --quiet "$unit" || ok=false; done
      if $ok; then note 'Previous osr-node-exporter running again.'
      else note "osr-node-exporter rollback failed too; snapshot retained in $snap."; fi
    else
      systemctl disable --now osr-node-exporter.service osr-gpu-metrics.timer >/dev/null 2>&1 || true
      $ok && note 'Nothing was running before: the partial install is stopped and its files removed.' ||
        note "Removing the partial install failed too; snapshot retained in $snap."
    fi
  fi
  if (( status == 0 )) || $ok; then rm -rf -- "$snap"; fi
  rm -rf -- "${tmp:-}"
  exit "$status"
}
trap rollback EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# --- node_exporter ----------------------------------------------------------------------
id -u node-exporter >/dev/null 2>&1 ||
  useradd --system --no-create-home --home-dir "$VAR" --shell /usr/sbin/nologin node-exporter 2>/dev/null ||
  useradd --system --no-create-home --home-dir "$VAR" --shell /sbin/nologin node-exporter
dir=node_exporter-$NODE_EXPORTER_VERSION.linux-$arch
if [[ ! -x $R$OPT/releases/$dir/node_exporter ]]; then
  tmp=$(mktemp -d "$R$OPT/releases/.fetch.XXXXXX")
  url=https://github.com/prometheus/node_exporter/releases/download/v$NODE_EXPORTER_VERSION/$dir.tar.gz
  note "Downloading node_exporter $NODE_EXPORTER_VERSION"
  curl -fsSL --proto '=https' --retry 3 -o "$tmp/release.tar.gz" "$url" || die "Could not download $url"
  printf '%s  %s\n' "$NODE_EXPORTER_SHA256" "$tmp/release.tar.gz" | sha256sum --check --status ||
    die "node_exporter $NODE_EXPORTER_VERSION does not have the pinned SHA-256 $NODE_EXPORTER_SHA256; nothing was installed from it."
  tar -xzf "$tmp/release.tar.gz" -C "$tmp" --no-same-owner
  [[ -x $tmp/$dir/node_exporter ]] || die "$url did not unpack to $dir/node_exporter."
  # This script runs under umask 077; node_exporter runs as its own user.
  chmod -R u+rwX,go+rX,go-w -- "$tmp/$dir"
  mv -- "$tmp/$dir" "$R$OPT/releases/$dir"
  rm -rf -- "$tmp"
fi
ln -sfn -- "releases/$dir" "$R$OPT/current.new"
mv -Tf -- "$R$OPT/current.new" "$R$OPT/current"

install -d -m 0755 "$R$VAR" "$R$UNIT_DIR"
install -d -m 0755 -o node-exporter -g node-exporter "$R$VAR/textfile"
printf 'basic_auth_users:\n  prometheus: %s\n' "$NODE_EXPORTER_PASSWORD_HASH" > "$R$ETC/web.yml.new"
install -m 0640 -o root -g node-exporter "$R$ETC/web.yml.new" "$R$ETC/web.yml"
rm -f -- "$R$ETC/web.yml.new"

cat > "$R$UNIT_DIR/osr-node-exporter.service.new" <<EOF
[Unit]
Description=OSR monitoring: node_exporter (scraped by the monitoring CT ${MONITORING_IP})
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=node-exporter
Group=node-exporter
ExecStart=${OPT}/current/node_exporter \\
    --web.listen-address=${BIND_IP}:${NODE_EXPORTER_PORT} \\
    --web.config.file=${ETC}/web.yml \\
    --collector.textfile.directory=${VAR}/textfile
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=read-only
ProtectSystem=strict
ProtectControlGroups=true
ProtectKernelModules=true
ProtectKernelTunables=true
CapabilityBoundingSet=
RestrictSUIDSGID=true
LockPersonality=true
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6 AF_NETLINK
SystemCallArchitectures=native

[Install]
WantedBy=multi-user.target
EOF
install -m 0644 "$R$UNIT_DIR/osr-node-exporter.service.new" "$R$UNIT_DIR/osr-node-exporter.service"
rm -f -- "$R$UNIT_DIR/osr-node-exporter.service.new"

# --- GPU metrics --------------------------------------------------------------------------
if $gpu; then
  install -d -m 0755 "$(dirname -- "$R$GPU_SCRIPT")"
  cat > "$R$GPU_SCRIPT" <<'GPU'
#!/usr/bin/env python3
"""Write GPU metrics for node_exporter's textfile collector (osr-gpu-metrics.timer).
NVIDIA through nvidia-smi, AMD through amdgpu's sysfs files. The temperature
uses the OSR temperature exporter's metric name, so its alerts apply here too."""
import glob, os, shutil, subprocess, sys
from pathlib import Path

OUT = Path(sys.argv[1] if len(sys.argv) > 1 else "/var/lib/osr-node-exporter/textfile") / "osr_gpu.prom"
HELP = {
    "osr_gpu_temperature_celsius": ("gauge", "GPU temperature in Celsius."),
    "osr_gpu_utilization_ratio": ("gauge", "GPU busy share, 0 to 1."),
    "osr_gpu_memory_used_bytes": ("gauge", "GPU memory in use."),
    "osr_gpu_memory_total_bytes": ("gauge", "GPU memory in total."),
    "osr_gpu_power_watts": ("gauge", "GPU power draw."),
}
samples = {name: [] for name in HELP}

def label(value):
    return '"' + str(value).replace("\\", "\\\\").replace('"', '\\"').replace("\n", " ") + '"'

def add(name, vendor, device, model, value):
    try:
        value = float(value)
    except (TypeError, ValueError):
        return
    labels = f"vendor={label(vendor)},device={label(device)},model={label(model)}"
    if name == "osr_gpu_temperature_celsius":
        labels += ',sensor="gpu"'
    samples[name].append(f"{name}{{{labels}}} {value:g}")

smi = shutil.which("nvidia-smi")
if smi:
    try:
        out = subprocess.run([smi, "--query-gpu=index,name,temperature.gpu,utilization.gpu,memory.used,memory.total,power.draw",
                              "--format=csv,noheader,nounits"], capture_output=True, text=True, timeout=10).stdout
    except (OSError, subprocess.SubprocessError):
        out = ""
    for line in out.splitlines():
        parts = [p.strip() for p in line.split(",")]
        if len(parts) != 7:
            continue
        index, model, temp, util, used, total, power = parts
        add("osr_gpu_temperature_celsius", "nvidia", index, model, temp)
        try:
            add("osr_gpu_utilization_ratio", "nvidia", index, model, float(util) / 100)
            add("osr_gpu_memory_used_bytes", "nvidia", index, model, float(used) * 1048576)
            add("osr_gpu_memory_total_bytes", "nvidia", index, model, float(total) * 1048576)
        except ValueError:
            pass
        add("osr_gpu_power_watts", "nvidia", index, model, power)

def read(path):
    try:
        return Path(path).read_text().strip()
    except OSError:
        return None

# Not by gpu_busy_percent: old cards (GCN 1.0) may not have it.
for vram in sorted(glob.glob("/sys/class/drm/card*/device/mem_info_vram_total")):
    device_dir = os.path.dirname(vram)
    card = device_dir.split("/")[-2]
    model = read(f"{device_dir}/product_name") or "amdgpu"
    value = read(f"{device_dir}/gpu_busy_percent")
    if value and value.isdigit():
        add("osr_gpu_utilization_ratio", "amd", card, model, float(value) / 100)
    add("osr_gpu_memory_used_bytes", "amd", card, model, read(f"{device_dir}/mem_info_vram_used"))
    add("osr_gpu_memory_total_bytes", "amd", card, model, read(f"{device_dir}/mem_info_vram_total"))
    for temp in sorted(glob.glob(f"{device_dir}/hwmon/hwmon*/temp1_input"))[:1]:
        raw = read(temp)
        if raw and raw.lstrip("-").isdigit():
            add("osr_gpu_temperature_celsius", "amd", card, model, int(raw) / 1000)
    for power in sorted(glob.glob(f"{device_dir}/hwmon/hwmon*/power1_average"))[:1]:
        raw = read(power)
        if raw and raw.isdigit():
            add("osr_gpu_power_watts", "amd", card, model, int(raw) / 1e6)

lines = []
for name, (kind, text) in HELP.items():
    lines += [f"# HELP {name} {text}", f"# TYPE {name} {kind}"] + samples[name]
tmp = OUT.with_suffix(".prom.tmp")
tmp.write_text("\n".join(lines) + "\n")
os.chmod(tmp, 0o644)
tmp.replace(OUT)
GPU
  chmod 0755 "$R$GPU_SCRIPT"
  cat > "$R$UNIT_DIR/osr-gpu-metrics.service" <<EOF
[Unit]
Description=OSR monitoring: GPU metrics for node_exporter

[Service]
Type=oneshot
ExecStart=/usr/bin/python3 ${GPU_SCRIPT} ${VAR}/textfile
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ReadWritePaths=${VAR}/textfile
CapabilityBoundingSet=
RestrictAddressFamilies=AF_UNIX
EOF
  cat > "$R$UNIT_DIR/osr-gpu-metrics.timer" <<'EOF'
[Unit]
Description=OSR monitoring: GPU metrics every 15 seconds

[Timer]
OnBootSec=15s
OnUnitActiveSec=15s
AccuracySec=1s

[Install]
WantedBy=timers.target
EOF
  chmod 0644 "$R$UNIT_DIR/osr-gpu-metrics.service" "$R$UNIT_DIR/osr-gpu-metrics.timer"
else
  systemctl disable --now osr-gpu-metrics.timer >/dev/null 2>&1 || true
  rm -f -- "$R$UNIT_DIR/osr-gpu-metrics.service" "$R$UNIT_DIR/osr-gpu-metrics.timer" "$R$GPU_SCRIPT" "$R$VAR/textfile/osr_gpu.prom"
fi

# --- Firewall, start, check ------------------------------------------------------------
if [[ $old_fw != "$fw" || $old_ip != "$MONITORING_IP" || $old_port != "$NODE_EXPORTER_PORT" ]]; then
  fw_transition=true
  [[ $old_fw == none || -z $old_ip ]] || close_firewall "$old_fw" "$old_ip" "$old_port"
fi
# Every run (re)opens the rule, so one deleted by hand comes back; all three
# backends take an existing rule as it is. Only a transition is undone by a
# rollback, so a rule that was already there stays.
[[ $fw == none ]] || open_firewall "$fw" "$MONITORING_IP" "$NODE_EXPORTER_PORT"

systemctl daemon-reload
systemctl enable osr-node-exporter.service >/dev/null
systemctl restart osr-node-exporter.service
if $gpu; then
  systemctl enable osr-gpu-metrics.timer >/dev/null
  systemctl restart osr-gpu-metrics.timer
  systemctl start osr-gpu-metrics.service || note 'The first GPU reading failed; the timer retries every 15 seconds.'
fi

# It answers, and only with the password: a request without one gets 401.
url=http://$BIND_IP:$NODE_EXPORTER_PORT/metrics
code=''
for (( waited = 0; waited < ${READY_TIMEOUT:-30}; waited++ )); do
  systemctl is-failed --quiet osr-node-exporter.service && break
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "$url" 2>/dev/null) || code=''
  [[ $code == 401 ]] && break
  sleep 1
done
if [[ $code != 401 ]]; then
  journalctl -u osr-node-exporter.service -n 20 --no-pager >&2 2>/dev/null || true
  [[ $code == 200 ]] && die "node_exporter answers $url without a password."
  die "node_exporter does not answer on $url."
fi

settings_text > "$R$ETC/settings"
chmod 0644 "$R$ETC/settings"
printf 'osr-node-exporter %s on %s:%s (basic auth)%s; firewall: %s.\n' "$NODE_EXPORTER_VERSION" "$BIND_IP" \
  "$NODE_EXPORTER_PORT" "$($gpu && echo ', GPU metrics on')" "$fw"
printf 'bind=%s:%s\n' "$BIND_IP" "$NODE_EXPORTER_PORT"
