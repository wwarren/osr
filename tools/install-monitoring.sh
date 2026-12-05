#!/usr/bin/env bash
# Provision the monitoring target (Prometheus, Grafana, ntfy) from the Proxmox host.
set -Eeuo pipefail
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
exec bash "$here/../targets/monitoring/provision-lxc.sh" "$@"
