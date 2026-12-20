# Circuit Breaker target

[Circuit Breaker](https://github.com/BlkLeg/CircuitBreaker) provides an
infrastructure inventory, topology map, discovery, and ICMP/TCP/HTTP/DNS
monitoring. This target installs the upstream native release in its own
unprivileged Debian 13 (or Debian 12) LXC. It is separate from the OSR Prometheus, Grafana
and ntfy [monitoring target](../monitoring/README.md).

From a full checkout on the Proxmox host, run as root:

```bash
CT_ID=295 TEMPLATE=local:vztmpl/debian-13-standard_13.1-2_amd64.tar.zst \
STORAGE=local-lvm IP_CIDR=192.0.2.95/24 GATEWAY=192.0.2.1 \
bash tools/install-circuitbreaker.sh --dry-run

# Review the plan, then repeat without --dry-run.
```

On a terminal, the shared Proxmox selector can offer a CT ID, a downloaded
Debian template (13 first, then 12) and root disk storage. Debian 13 is
preferred for its longer support; upstream installs PostgreSQL 15 there from
apt.postgresql.org. Debian 12 is the release upstream's own Proxmox script
uses and stays accepted. Other releases and distributions are refused. Set `TEMPLATE`, `STORAGE`,
`IP_CIDR`, and `GATEWAY` for an unattended run. Defaults are 2 cores, 4 GB
RAM, 20 GB disk, 512 MB swap and a static IPv4 address. Set `CB_ACCESS_CIDR`
to the LAN or VPN range allowed to open HTTPS; by default it is the CT's
subnet. The CT firewall drops other inbound traffic. Port 443 presents a
self-signed certificate by default. The Proxmox datacenter firewall must be
enabled for the CT rule to apply. Set `CB_ALLOW_UNFIREWALLED=true` only when
you intentionally accept unrestricted access to the UI.

The target pins the upstream stable `0.4.7` release by default. Set
`CB_VERSION` to another published stable version to choose it. The wrapper
fetches `install.sh` from that release tag, and the upstream installer
verifies the release bundle signature. The CT needs outbound HTTPS access to
GitHub and package mirrors. No Circuit Breaker data is stored on the PVE
host; back up the CT and use `cb backup` inside it.

Open `https://<CT-IP>/` to complete the first-run wizard. Save the vault key
shown there. Afterward, add Proxmox discovery in Circuit Breaker's UI with a
read-only API token. Its [Proxmox guide](https://blkleg.github.io/CircuitBreaker/installation/proxmox-lxc/)
lists the needed `VM.Audit`, `Sys.Audit` and `Datastore.Audit` permissions.
Create the monitors you want in Circuit Breaker's UI; this installer does not
create or import checks automatically.

To move to a later release, first take a backup, then run on the PVE host:

```bash
CT_ID=295 CB_VERSION=0.4.7 bash tools/install-circuitbreaker.sh --upgrade
```

Replace `0.4.7` with a published newer release when available. A rerun at
the installed release says `nothing to do` and changes nothing. The upstream
installer runs under umask 022, as it expects (its services run as the
`breaker` account), and performs an upgrade backup and health check.

**Recovery.** This target has no OSR rollback of its own. Upstream puts the
previous runtime back when a new one fails its self-test. A failed database
migration is restored by hand from the pre-upgrade backup the installer
prints (`/opt/circuitbreaker/deploy/scripts/restore.sh <backup>`).
`tools/upgrade-all.sh` also takes a Proxmox snapshot of the CT first, where
its storage allows, and checks the Circuit Breaker services and
`/api/v1/readyz` afterwards. Check
`pct exec 295 -- cb status` and `pct exec 295 -- cb doctor` afterward.
If the initial install fails after CT creation, fix network or package access
and run `pct exec 295 -- env CB_VERSION=0.4.7 bash /root/osr-circuitbreaker-install.sh`.
The provisioner never destroys or replaces an existing CT.

The CT carries `osr-target;circuitbreaker` tags. If the OSR monitoring target
is already installed, run its `--refresh-targets` mode; it will probe TCP 443
and show whether Circuit Breaker's HTTPS listener is reachable. Circuit
Breaker also runs its own checks, topology and alerting independently.
`tools/upgrade-all.sh` includes this target before refreshing monitoring;
it uses this repository's pinned Circuit Breaker release.
