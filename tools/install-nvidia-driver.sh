#!/usr/bin/env bash
set -euo pipefail

# The release a first install uses. Keep this a plain line: tools/setup-host-gpu.sh
# reads it. tools/update-gpu-drivers.sh moves an installed host to newer ones.
DEFAULT_DRIVER_VERSION="580.173.02"
REQUESTED_DRIVER_VERSION="${DRIVER_VERSION:-}"
DRIVER_VERSION="${DRIVER_VERSION:-$DEFAULT_DRIVER_VERSION}"
if ! [[ "$DRIVER_VERSION" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
  printf 'ERROR: DRIVER_VERSION must be a numeric NVIDIA driver version.\n' >&2
  exit 1
fi
DRIVER_FILE="NVIDIA-Linux-x86_64-${DRIVER_VERSION}.run"
DRIVER_URL="https://download.nvidia.com/XFree86/Linux-x86_64/${DRIVER_VERSION}/${DRIVER_FILE}"
DOWNLOAD_DIR="${DOWNLOAD_DIR:-/root}"
GLVND_EGL_CONFIG_PATH="/usr/share/glvnd/egl_vendor.d"
# Optional: pin the installer's SHA-256 (from a copy you have verified). The
# .run file's own embedded checksum is always checked as well.
DRIVER_SHA256="${DRIVER_SHA256:-}"
# lxc mode refuses to install user-space libraries that do not match the
# host's kernel driver (the classic "Failed to initialize NVML: Driver/library
# version mismatch"). FORCE=true overrides.
FORCE="${FORCE:-false}"
PROC_DRIVER_VERSION="${PROC_DRIVER_VERSION:-/proc/driver/nvidia/version}"
PROC_MODULES="${PROC_MODULES:-/proc/modules}"
# host mode: the kernel module flavour, "open" or "proprietary". Empty keeps
# the installer's own default. RTX 50 (Blackwell) cards need "open"; Turing
# (RTX 20) and newer work with it.
KERNEL_MODULE_TYPE="${KERNEL_MODULE_TYPE:-}"
# host mode: load the modules and create the /dev/nvidia* nodes at every boot,
# before Proxmox starts its guests, so containers that pass them through start.
MODULES_LOAD_CONF="${MODULES_LOAD_CONF:-/etc/modules-load.d/nvidia-lxc.conf}"
DEVICES_UNIT_DIR="${DEVICES_UNIT_DIR:-/etc/systemd/system}"
DEVICES_UNIT="nvidia-lxc-devices.service"
APT_UPDATED=false

usage() {
  cat <<EOF
Usage:
  sudo bash tools/install-nvidia-driver.sh host [--no-reboot] [--node <node>]
  sudo bash tools/install-nvidia-driver.sh lxc --ct <id>   (on any Proxmox node)
  sudo bash install-nvidia-driver.sh lxc                   (inside the container)

  --node <node>  run host mode on that node of the Proxmox cluster
  --ct <id>      lxc mode: install in that container, on whichever node holds it;
                 the release is its host's unless DRIVER_VERSION is set
  Both reach the other node as root over the cluster's SSH, and need the full
  repository checkout (tools/cluster-lib.sh).

Modes:
  host  Install NVIDIA ${DRIVER_VERSION} kernel driver and dependencies on Proxmox/Debian host.
  lxc   Install NVIDIA ${DRIVER_VERSION} user-space libraries only inside an LXC container.

Environment:
  DRIVER_VERSION=<version>  NVIDIA release to install (default ${DEFAULT_DRIVER_VERSION}).
  DRIVER_SHA256=<hex>  Also require this SHA-256 for the downloaded installer.
  DOWNLOAD_DIR=<dir>   Where the installer is kept (default /root).
  FORCE=true           lxc mode: install even if the host driver version differs.
  KERNEL_MODULE_TYPE=open|proprietary
                       host mode: the kernel module flavour (default: the
                       installer's). RTX 50 (Blackwell) needs open.

Notes:
  - For Proxmox LXC GPU passthrough, run host mode on the Proxmox host first.
  - Run lxc mode inside the container after /dev/nvidia* devices are passed through.
  - Do not run host mode inside an LXC container.
  - Host mode also loads nvidia and nvidia_uvm at boot and creates the
    /dev/nvidia* nodes before Proxmox starts its guests (${DEVICES_UNIT}).
  - With --no-reboot, host mode loads the new driver at once unless nouveau
    holds the GPU; then a reboot is needed.
  - Re-running with the same version already installed is a no-op.
EOF
}

log() {
  printf '\n==> %s\n' "$*"
}

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

need_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    die "Run this script as root, for example: sudo $0 $*"
  fi
}

detect_lxc() {
  [[ -f /.dockerenv ]] && return 1
  if command -v systemd-detect-virt >/dev/null 2>&1; then
    systemd-detect-virt --container --quiet && return 0
  fi
  grep -qaE 'lxc|liblxc' /proc/1/environ 2>/dev/null
}

# apt-get update once per run, not before every install.
apt_install() {
  export DEBIAN_FRONTEND=noninteractive
  if [[ "$APT_UPDATED" != "true" ]]; then
    apt-get update
    APT_UPDATED=true
  fi
  apt-get install -y "$@"
}

# The version of the NVIDIA kernel module that is loaded, from /proc (visible
# inside an LXC too). Empty when no driver is loaded.
host_driver_version() {
  [[ -r "$PROC_DRIVER_VERSION" ]] || return 0
  sed -nE 's/.*Kernel Module( for x86_64)?[[:space:]]+([0-9]+\.[0-9]+(\.[0-9]+)?).*/\2/p' \
    "$PROC_DRIVER_VERSION" | head -n1
}

# The user-space driver version currently installed (empty when none).
installed_driver_version() {
  command -v nvidia-smi >/dev/null 2>&1 || return 0
  nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>/dev/null | head -n1 | tr -d '[:space:]'
}

# The real CUDA library filename carries its userspace release. A matching
# nvidia-smi is insufficient when libcuda is missing or from another release.
installed_cuda_version() {
  local library resolved
  library="$(ldconfig -p 2>/dev/null | awk '$1 == "libcuda.so.1" && $2 ~ /x86-64/ { print $NF; exit }')" || return 0
  [[ -n "$library" && -r "$library" ]] || return 0
  resolved="$(readlink -f "$library" 2>/dev/null)" || return 0
  if [[ "$resolved" =~ /libcuda[.]so[.]([0-9]+[.][0-9]+([.][0-9]+)?)$ ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}"
  fi
}

# Check the installer: its own embedded checksum (makeself --check), plus the
# pinned SHA-256 when DRIVER_SHA256 is set.
verify_driver() {
  local file="$1" actual
  sh "$file" --check >/dev/null 2>&1 || return 1
  if [[ -n "$DRIVER_SHA256" ]]; then
    actual="$(sha256sum "$file" | cut -d' ' -f1)"
    [[ "${actual,,}" == "${DRIVER_SHA256,,}" ]] || return 1
  fi
  return 0
}

# Download to a .part file and only rename it once complete and verified, so
# an interrupted download is never mistaken for a finished one on the next run.
download_driver() {
  mkdir -p "${DOWNLOAD_DIR}"
  cd "${DOWNLOAD_DIR}"

  if [[ -f "${DRIVER_FILE}" ]]; then
    if verify_driver "${DRIVER_FILE}"; then
      log "Using existing ${DOWNLOAD_DIR}/${DRIVER_FILE}"
      chmod +x "${DRIVER_FILE}"
      return 0
    fi
    log "Existing ${DRIVER_FILE} failed verification; downloading it again"
    mv -f "${DRIVER_FILE}" "${DRIVER_FILE}.bad"
  fi

  log "Downloading ${DRIVER_FILE}"
  rm -f "${DRIVER_FILE}.part"
  if command -v curl >/dev/null 2>&1; then
    curl -fL --retry 3 -o "${DRIVER_FILE}.part" "${DRIVER_URL}"
  elif command -v wget >/dev/null 2>&1; then
    wget -O "${DRIVER_FILE}.part" "${DRIVER_URL}"
  else
    die "Neither curl nor wget is installed."
  fi
  verify_driver "${DRIVER_FILE}.part" || die "Downloaded ${DRIVER_FILE} failed verification (corrupt or wrong DRIVER_SHA256)."
  mv -f "${DRIVER_FILE}.part" "${DRIVER_FILE}"
  chmod +x "${DRIVER_FILE}"
}

# Kernel headers package for the running kernel. Proxmox VE 8+ renamed
# pve-headers-* to proxmox-headers-* (the old name is a transitional package
# that may not exist for newer kernels).
headers_package() {
  local kernel="${1:-$(uname -r)}"
  if command -v pveversion >/dev/null 2>&1; then
    if apt-cache show "proxmox-headers-${kernel}" >/dev/null 2>&1; then
      printf 'proxmox-headers-%s\n' "$kernel"
    else
      printf 'pve-headers-%s\n' "$kernel"
    fi
  else
    printf 'linux-headers-%s\n' "$kernel"
  fi
}

install_host_deps() {
  log "Installing host build dependencies"
  apt_install ca-certificates curl wget gnupg build-essential dkms pkg-config libglvnd-dev
  local headers
  headers="$(headers_package)"
  log "Installing kernel headers: ${headers}"
  apt_install "$headers"
}

blacklist_nouveau() {
  log "Blacklisting nouveau"
  cat >/etc/modprobe.d/blacklist-nouveau.conf <<'EOF'
blacklist nouveau
options nouveau modeset=0
EOF
  update-initramfs -u
}

# Is the nouveau driver loaded (holding the GPU until the next boot)?
nouveau_loaded() {
  grep -q '^nouveau ' "$PROC_MODULES" 2>/dev/null
}

# The arguments for the .run installer in host mode, one per line.
host_installer_args() {
  printf '%s\n' --silent --dkms --no-questions --ui=none \
    "--glvnd-egl-config-path=${GLVND_EGL_CONFIG_PATH}"
  if [[ -n "$KERNEL_MODULE_TYPE" ]]; then
    printf '%s\n' "--kernel-module-type=${KERNEL_MODULE_TYPE}"
  fi
  # nouveau stays loaded until the reboot that its blacklist takes effect on;
  # build and install the NVIDIA module now so that reboot is the only one.
  if nouveau_loaded; then
    printf '%s\n' --no-nouveau-check
  fi
}

# Load nvidia and nvidia_uvm at every boot, and create the /dev/nvidia* nodes
# (nvidia-uvm included, which nothing else creates) before pve-guests.service
# starts the containers that pass them through. Idempotent.
setup_lxc_device_nodes() {
  local unit="${DEVICES_UNIT_DIR}/${DEVICES_UNIT}"
  log "Loading the NVIDIA modules and creating /dev/nvidia* at boot (${DEVICES_UNIT})"
  mkdir -p "$(dirname "$MODULES_LOAD_CONF")" "$DEVICES_UNIT_DIR"
  printf '# Written by %s: the GPU nodes LXC containers pass through.\nnvidia\nnvidia_uvm\n' \
    "$(basename "$0")" > "$MODULES_LOAD_CONF"
  cat > "$unit" <<EOF
[Unit]
Description=Create the NVIDIA device nodes for LXC GPU passthrough
After=systemd-modules-load.service
Before=pve-guests.service

[Service]
Type=oneshot
RemainAfterExit=yes
# /dev/nvidiactl and /dev/nvidia0..N
ExecStart=/usr/bin/nvidia-smi -L
# /dev/nvidia-uvm and /dev/nvidia-uvm-tools
ExecStart=/usr/bin/nvidia-modprobe -c0 -u

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable "$DEVICES_UNIT"
}

# Load the driver that was just installed, without a reboot. Fails while
# nouveau holds the GPU, or when the module does not load.
activate_host_driver() {
  nouveau_loaded && return 1
  modprobe nvidia && modprobe nvidia_uvm && systemctl restart "$DEVICES_UNIT"
}

validate_kernel_module_type() {
  case "$KERNEL_MODULE_TYPE" in
    ""|open|proprietary) ;;
    *) die "KERNEL_MODULE_TYPE must be open or proprietary, not '${KERNEL_MODULE_TYPE}'." ;;
  esac
}

install_host_driver() {
  local no_reboot="${1:-false}"
  local -a args

  if detect_lxc; then
    die "This looks like a container. Use lxc mode inside LXC, not host mode."
  fi
  validate_kernel_module_type
  if [[ "$(host_driver_version)" == "$DRIVER_VERSION" ]]; then
    log "NVIDIA ${DRIVER_VERSION} is already loaded on this host; nothing to do."
    setup_lxc_device_nodes
    return 0
  fi

  install_host_deps
  blacklist_nouveau
  download_driver

  log "Installing NVIDIA ${DRIVER_VERSION} host driver with DKMS${KERNEL_MODULE_TYPE:+ (${KERNEL_MODULE_TYPE} kernel modules)}"
  mapfile -t args < <(host_installer_args)
  "./${DRIVER_FILE}" "${args[@]}"

  log "NVIDIA installer completed"
  setup_lxc_device_nodes

  if [[ "${no_reboot}" == "true" ]]; then
    if nouveau_loaded; then
      log "nouveau still holds the GPU: reboot the host to switch to NVIDIA ${DRIVER_VERSION}."
    elif activate_host_driver; then
      log "NVIDIA ${DRIVER_VERSION} is loaded."
      nvidia-smi || true
    else
      log "The NVIDIA module did not load now; reboot the host before validating GPU passthrough."
    fi
  else
    log "Rebooting in 10 seconds. Press Ctrl+C to cancel."
    sleep 10
    reboot
  fi
}

install_lxc_deps() {
  log "Installing LXC user-space dependencies"
  apt_install \
    ca-certificates \
    curl \
    wget \
    kmod \
    binutils \
    pkg-config \
    libglvnd0 \
    libglvnd-dev \
    libegl-dev \
    libgles-dev \
    libgl1 \
    libgl1-mesa-dev
}

check_lxc_devices() {
  log "Checking NVIDIA device passthrough"
  if compgen -G "/dev/nvidia*" >/dev/null; then
    ls -l /dev/nvidia* || true
  else
    cat <<EOF
WARNING: No /dev/nvidia* devices are visible in this container.
The user-space install can continue, but nvidia-smi will fail until the
Proxmox host passes /dev/nvidia* into the LXC config.
EOF
  fi
}

# User-space libraries must match the host's kernel module exactly.
check_host_version_match() {
  local host
  host="$(host_driver_version)"
  if [[ -z "$host" ]]; then
    if [[ "$FORCE" == "true" ]]; then
      log "WARNING: host driver version not visible (${PROC_DRIVER_VERSION}); installing ${DRIVER_VERSION} anyway (FORCE=true)."
      return 0
    fi
    die "Host driver version not visible (${PROC_DRIVER_VERSION}); cannot verify it matches ${DRIVER_VERSION}."
  fi
  if [[ "$host" != "$DRIVER_VERSION" ]]; then
    if [[ "$FORCE" == "true" ]]; then
      log "WARNING: host driver is ${host}, installing ${DRIVER_VERSION} anyway (FORCE=true)."
      return 0
    fi
    die "The host runs NVIDIA ${host}, but this script installs ${DRIVER_VERSION}. The versions must match; use the matching installer, or set FORCE=true."
  fi
  log "Host driver ${host} matches."
}

install_lxc_userspace() {
  if ! detect_lxc; then
    cat <<EOF
WARNING: This does not look like an LXC/container environment.
Continuing with user-space-only install because lxc mode was requested.
EOF
  fi

  check_host_version_match
  if [[ "$(installed_driver_version)" == "$DRIVER_VERSION" &&
        "$(installed_cuda_version)" == "$DRIVER_VERSION" ]]; then
    log "NVIDIA ${DRIVER_VERSION} user-space libraries are already installed; nothing to do."
    return 0
  fi

  install_lxc_deps
  check_lxc_devices
  mkdir -p "${GLVND_EGL_CONFIG_PATH}"
  download_driver

  log "Installing NVIDIA ${DRIVER_VERSION} user-space libraries only"
  "./${DRIVER_FILE}" \
    --silent \
    --no-kernel-modules \
    --no-drm \
    --no-nouveau-check \
    --no-x-check \
    --no-questions \
    --ui=none \
    --glvnd-egl-config-path="${GLVND_EGL_CONFIG_PATH}"

  ldconfig

  log "NVIDIA user-space install completed"
  if command -v nvidia-smi >/dev/null 2>&1; then
    nvidia-smi || true
  else
    log "nvidia-smi is not on PATH; check /usr/bin/nvidia-smi or reinstall if needed."
  fi
}

# Source tools/cluster-lib.sh for --node and --ct. The copy of this script in a
# container has none, and needs none.
load_cluster() {
  local lib
  lib="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/cluster-lib.sh"
  [[ -r "$lib" ]] || die "$1 needs the full repository checkout (missing ${lib})."
  # shellcheck source=cluster-lib.sh
  source "$lib"
  cluster_present || die "$1 needs a Proxmox node: run this on one."
  trap cluster_cleanup EXIT
}

# install_in_ct ID: lxc mode in container ID, wherever it is in the cluster.
install_in_ct() {
  local id="$1" version="" stage status=0
  load_cluster --ct
  cluster_env
  [[ -n "${CT_NODE[$id]:-}" ]] || die "CT ${id} is not on any node of this cluster."
  cluster_ct_ready "$id"
  [[ "$(pct status "$id")" == "status: running" ]] || die "CT ${id} is not running."
  version="$REQUESTED_DRIVER_VERSION"
  if [[ -z "$version" ]]; then
    version="$(pct exec "$id" -- cat /proc/driver/nvidia/version </dev/null 2>/dev/null |
      sed -nE 's/.*Kernel Module( for x86_64)?[[:space:]]+([0-9]+\.[0-9]+(\.[0-9]+)?).*/\2/p' | head -n1)" || version=""
    [[ -n "$version" ]] || die "CT ${id} sees no NVIDIA driver on node ${CT_NODE[$id]}; set the host up first (host --node ${CT_NODE[$id]})."
  fi
  stage="$(pct exec "$id" -- mktemp -d /root/nvidia-driver.XXXXXX </dev/null)"
  [[ "$stage" =~ ^/root/nvidia-driver\.[A-Za-z0-9]{6}$ ]] || die "Unexpected staging path in CT ${id}: ${stage}"
  log "Installing NVIDIA ${version} user-space libraries in CT ${id} on node ${CT_NODE[$id]}"
  pct push "$id" "${BASH_SOURCE[0]}" "${stage}/install-nvidia-driver.sh" --perms 0700 || status=$?
  if (( status == 0 )); then
    pct exec "$id" -- env "DRIVER_VERSION=${version}" "DRIVER_SHA256=${DRIVER_SHA256}" "DOWNLOAD_DIR=${DOWNLOAD_DIR}" \
      "FORCE=${FORCE}" bash "${stage}/install-nvidia-driver.sh" lxc </dev/null || status=$?
  fi
  pct exec "$id" -- rm -rf -- "$stage" </dev/null || true
  return "$status"
}

main() {
  local mode="${1:-}"
  local no_reboot="false" node="" ct=""
  shift || true

  # Help needs no privileges.
  case "${mode}" in
    -h|--help|"") usage; exit 0 ;;
  esac

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --no-reboot)
        [[ "${mode}" == "host" ]] || die "--no-reboot only applies to host mode"
        no_reboot="true"
        ;;
      --node)
        [[ "${mode}" == "host" ]] || die "--node only applies to host mode"
        [[ "${2:-}" =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ ]] || die "--node needs the name of a cluster node"
        node="$2"; shift
        ;;
      --ct)
        [[ "${mode}" == "lxc" ]] || die "--ct only applies to lxc mode"
        [[ "${2:-}" =~ ^[1-9][0-9]{2,8}$ ]] || die "--ct needs a container ID"
        ct="$2"; shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        die "Unknown option: $1"
        ;;
    esac
    shift
  done

  case "${mode}" in
    host)
      need_root "${mode}"
      if [[ -n "$node" ]]; then
        load_cluster --node
        cluster_load
        if [[ "$node" != "$LOCAL_NODE" ]]; then
          local -a args=(host)
          [[ "$no_reboot" != "true" ]] || args+=(--no-reboot)
          cluster_relay "$node" tools/install-nvidia-driver.sh \
            'DRIVER_VERSION DRIVER_SHA256 DOWNLOAD_DIR KERNEL_MODULE_TYPE' "${args[@]}"
          return
        fi
      fi
      install_host_driver "${no_reboot}"
      ;;
    lxc)
      need_root "${mode}"
      if [[ -n "$ct" ]]; then install_in_ct "$ct"; return; fi
      install_lxc_userspace
      ;;
    *)
      die "Unknown mode: ${mode}"
      ;;
  esac
}

# Allow the functions to be sourced by tests without running anything.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
