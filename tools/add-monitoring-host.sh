#!/usr/bin/env bash
# Put a host (Proxmox node, GPU box, NAS, any Linux machine) under the monitoring target's watch.
set -Eeuo pipefail
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
exec bash "$here/../targets/monitoring/add-host.sh" "$@"
