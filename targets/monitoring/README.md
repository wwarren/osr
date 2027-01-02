# Monitoring target (Prometheus, Grafana, ntfy)

A dedicated unprivileged Debian 13 LXC that watches the router, every OSR
target CT and the Proxmox cluster. It shows what it collects in Grafana and
sends an alert through [ntfy](https://ntfy.sh) to your phone or browser when
something is wrong. Defaults: 2 cores, 2 GB RAM, 32 GB disk. Like MQTT, it is
a standalone follow-up target. It is not in the main installer's menu.

From a full checkout on the Proxmox host, as root, after the router and the
targets you want watched:

```bash
STORAGE=local-lvm IP_CIDR=192.0.2.90/24 GATEWAY=192.0.2.1 \
bash tools/install-monitoring.sh --dry-run      # then without --dry-run
```

`tools/install-monitoring.sh` finds the LXC template first, in this order:

1. `TEMPLATE`, if you set it.
2. The newest Debian 13 amd64 standard template already downloaded on any
   active template storage. On a terminal with several downloaded, you pick
   one from a menu.
3. Otherwise the newest `debian-13-standard` amd64 template that
   `pveam available` offers. The script refreshes the index with
   `pveam update` and downloads it with `pveam download` to `TEMPLATE_STORAGE`
   (default: the template storage with the most free space). A terminal asks
   before downloading.

`--reconfigure` and `--refresh-targets` need no template. They work from any
node of the cluster: the CT is found by its tag and the script runs on the node
that holds it, over the cluster's root SSH. A new CT is created on this node.

A dry run downloads nothing: it names the template it would download.
`--template-only` finds or downloads the template, prints its reference and
stops. `FIND_TEMPLATE=false` turns the finder off.

On a terminal it then asks for anything missing: the CT ID, storage and
address, the range allowed to open Grafana and ntfy, the router CT, the
Proxmox API, the firewall rules in other CTs, and ntfy's port and topic. Each
question says what it affects. On `--reconfigure`, the values in brackets are
the CT's current ones and Enter keeps them. It then confirms a summary. At the
end it prints the logins. To see them again:

```bash
pct exec <CT> -- osr-monitoring-login
```

## What it collects

| Source | How | What you get |
|---|---|---|
| Every service of the router CT (tag `osr-router`) and of each CT tagged `osr-target` | Blackbox exporter probes (HTTP or TCP) from the list `discover.py` builds out of the cluster's CT configurations | Up or down, latency and HTTP status per endpoint: router, Open WebUI, every model server, Gitea, Mattermost, Honcho, RAG, Open Terminal, ComfyUI, FreeLLMAPI, the agents' web UIs and the MQTT broker |
| The router's `/metrics` | Prometheus, with the router's API key read from the router CT | Requests by route and status, upstream failures, response latency per model, model servers up, inventory age, conversations in flight |
| Each TrashCanAI CT's `/metrics` (llama.cpp) | Prometheus, with the CT's API key read from the CT; only the loaded preset answers, and asking never loads one | Generation and prompt speed, tokens, requests running and waiting, which preset is loaded |
| Proxmox VE API | [prometheus-pve-exporter](https://github.com/prometheus-pve/prometheus-pve-exporter) 3.12.0 (hash-locked), with a read-only API token | CPU, memory, disk, network and disk I/O of every node, CT and VM; storage use; whether CTs set to start at boot are running |
| Host temperatures | The OSR temperature exporter on this host (`tools/setup-temperature-exporter.sh`), when it runs | CPU and GPU temperatures |
| Hosts you add (Proxmox nodes, GPU boxes, a NAS, any Linux machine) | node_exporter 1.13.1 on the host, installed by `add-host.sh` ([below](#watching-hosts)) | CPU, memory, load, every filesystem, disk and network I/O, hardware sensors, uptime; GPU temperature, load, memory and power |
| Itself | Prometheus, Grafana, ntfy and the blackbox exporter | Their own health, and how many notifications were sent |
| Circuit Breaker target (when installed) | Blackbox TCP probe of its HTTPS listener on port 443 | Up or down and connection latency; Circuit Breaker's own monitors and topology remain in its UI |

The endpoint table is `CATALOG` in [discover.py](discover.py). Each endpoint
is one of two kinds:

- **Primary** endpoints are always probed: the router, Open WebUI, each model
  server's API, Gitea and others.
- **Optional** endpoints are probed only when the CT was seen listening on
  that port on a non-loopback address. Examples: an agent's dashboard, the
  router CT's own Grafana, MQTT's TLS port.

`http_alive` probes count any answer below 500 as up, so a service that wants
a key (401) is still up. CTs on another node cannot be asked which ports they
listen on, so they get their primary endpoints only. CTs without a static
IPv4 address (DHCP) are skipped and listed. Add anything else with
`MONITORING_EXTRA_PROBES`.

## Dashboards

Five dashboards are provisioned in the Grafana folder *Open Smart Router* of
**this CT's** Grafana: `http://<monitoring CT>:3000`.

The router CT runs its own Grafana, also on port 3000 and with its own login.
It has only the *Open Smart Router* dashboard, because its Prometheus sees
only the router. Opening one of the others there says *Dashboard not found*.

- **OSR Overview:** services down and answering, model servers, running CTs,
  firing alerts, router traffic, a table and timeline of every probe, CT
  memory and disk, storage, temperatures and notifications sent.
- **Open Smart Router:** the router dashboard of the router CT's own metrics
  stack (`install/setup-metrics.sh`), fed here by job `osr-router`.
- **OSR Proxmox:** node CPU and memory, storage, every guest with its tags,
  and guest CPU, memory, network and disk I/O.
- **OSR Hosts:** every host added with `add-host.sh`: state, uptime, CPU,
  memory, load, filesystems, network and disk I/O, sensors and GPUs.
- **OSR TrashCanAI:** each [TrashCanAI](../trashcanai/README.md) CT: the loaded
  preset and its history, tokens per second, tokens, requests and CT memory.
  Its GPU panels need the CT's node added with
  `tools/add-monitoring-host.sh --pve-nodes`; load stays empty for a card
  whose driver does not report it.

The dashboards are read-only in Grafana. To change one, save a copy.

## Alerts

Grafana evaluates 22 rules every minute and sends them to ntfy topic
`NTFY_TOPIC` (default `osr-alerts`). Firing alerts arrive with high priority
(urgent for critical). The resolved message follows with normal priority.
Alerts are grouped per rule and repeat every 4 hours while they last.

| Rule | Severity | Fires when |
|---|---|---|
| Service not answering | critical | A probed endpoint fails for 3 minutes |
| Router metrics unreachable | critical | The router's `/metrics` cannot be scraped for 3 minutes (router down, or its key rotated) |
| No model server up | critical | The router marks every model server down for 2 minutes |
| Model server down | warning | The router marks one model server down for 5 minutes |
| Container stopped | critical | A CT or VM set to start at boot is not running for 2 minutes |
| Proxmox node offline | critical | A cluster node is down for 2 minutes |
| Exporter not answering | warning | Any other scrape (Proxmox API, temperatures, Grafana, ntfy) fails for 5 minutes |
| Container memory high | warning | A guest uses more than 90% of its memory for 15 minutes |
| Container disk almost full | warning | A CT's root disk is more than 90% full for 10 minutes |
| Storage almost full | warning | A Proxmox storage is more than 85% full for 10 minutes |
| Node CPU busy / Node memory high | warning | Above 90% for 15 minutes |
| Router error rate high | warning | More than 5% of router answers are 5xx for 10 minutes (with traffic) |
| Router responses slow | warning | The 95th percentile of response start passes 60 s for 15 minutes |
| Router inventory stale | warning | The router has not refreshed its model inventory for 15 minutes |
| Host down | critical | An added host's node_exporter cannot be scraped for 3 minutes |
| Host disk almost full | warning | A host filesystem is more than 90% full for 10 minutes |
| Host filesystem read-only | critical | A host filesystem that was writable within the last day turns read-only (often a failing disk) |
| Host memory high / Host CPU busy | warning | Above 90% for 15 minutes |
| CPU hot / GPU hot | warning | Above 90 °C (CPU) or 85 °C (GPU) for 5 minutes. Host GPUs count too |

If Prometheus itself stops answering, Grafana sends a `DatasourceError`
alert. If ntfy or the monitoring CT is down, nothing can be delivered: the
OSR Overview dashboard is then the place to look. The rules are in [alert-rules.yml](alert-rules.yml). Edit them there and rerun
`--reconfigure`. Thresholds changed in Grafana's UI are lost on the next
reconfigure.

## Watching hosts

The CTs are found by their tags. Anything else, such as the Proxmox nodes
themselves, a GPU workstation, a NAS or another Linux server, is added with
`tools/add-monitoring-host.sh`. Run it as root on any node of the cluster: it
finds the monitoring CT by its tag. (It runs [add-host.sh](add-host.sh), which
by itself needs the node that holds that CT.) A cluster node needs only its
name; `--remove` also uninstalls the agent there unless `--keep-agent` is given:

```bash
bash tools/add-monitoring-host.sh --pve-nodes                                  # every node of this cluster
bash tools/add-monitoring-host.sh --name pve2                                  # one node of this cluster
bash tools/add-monitoring-host.sh --name gpu1 --ssh root@192.0.2.50 --labels role=gpu
bash tools/add-monitoring-host.sh --name nas --ssh admin@nas.lan --sudo --dry-run
bash tools/add-monitoring-host.sh --list
bash tools/add-monitoring-host.sh --remove gpu1 --ssh root@192.0.2.50          # unregister and uninstall
```

For each host, it does three things:

1. It asks the monitoring CT for the hosts' scrape credential. This is the
   bcrypt hash of one password that only Prometheus knows.
2. It runs [host-agent.sh](host-agent.sh) on the host, over SSH or (with
   `--local`) right there.
3. It registers the host in `/etc/monitoring-target/prometheus/hosts.json` in
   the CT, then waits until Prometheus has scraped it. If the scrape fails,
   it prints Prometheus's error.

`--pve-nodes` runs the agent locally on this node and over `root@<node>` SSH
on the others (Proxmox nodes already trust each other's root key). Offline
nodes are skipped and named.

The agent works on any systemd Linux on amd64 or arm64:

- **Dependencies.** It installs whichever of curl, tar and python3 are
  missing, with apt, dnf, yum, zypper, pacman or apk.
- **node_exporter.** It installs node_exporter 1.13.1 from the release
  tarball, pinned by SHA-256, as `osr-node-exporter.service`. The service
  runs as an unprivileged user, hardened with `ProtectSystem=strict`.
- **Address and password.** node_exporter listens only on the host's address
  towards the monitoring CT (`BIND_IP`), port 9100 (`--port`). Every request
  needs the password: the host stores only its hash, in
  `/etc/osr-node-exporter/web.yml`. The agent checks that an unauthenticated
  request gets 401.
- **GPU metrics.** When `nvidia-smi` or an amdgpu card is present (`--gpu
  auto`), `osr-gpu-metrics.timer` writes GPU temperature, load, memory and
  power every 15 seconds. It uses node_exporter's textfile collector, under
  the same metric names as the OSR temperature exporter.
- **Firewall.** It opens the port to the monitoring CT's address only, in an
  active ufw, firewalld or Proxmox host firewall (`host.fw`, rule marked
  `# osr-monitoring-node`). With `--no-firewall` it touches none of them.
- **Rollback.** A failed change is rolled back, and a failed rollback keeps
  `/etc/osr-node-exporter/rollback`. An unchanged rerun does nothing.

To update a host's agent, run `add-host.sh` for it again. To use the agent
without `add-host.sh`, copy it to the host, then run
`NODE_EXPORTER_PASSWORD_HASH='<hash>' MONITORING_IP=<CT address> bash host-agent.sh`.
Get the hash with
`pct exec <CT> -- bash /opt/monitoring-target/install-target.sh --host-credential`.
Then register the host with `add-host.sh --name <name> --local --address <host>`
run from a node, or with `install-target.sh --add-host` in the CT.

A monitoring CT installed before host support first needs
`provision-lxc.sh --reconfigure`. `add-host.sh` says so if it is missing.

## Receiving alerts

ntfy runs in the CT at `http://<CT>` (port `NTFY_PORT`, default 80). Anonymous
clients can neither read nor publish. Three accounts are created:

| User | Can | Used by |
|---|---|---|
| `alerts` | Read `NTFY_TOPIC` | You: phones and browsers |
| `admin` | Everything | Administration and test messages |
| `grafana` | Write `NTFY_TOPIC` only, with a token | Grafana's contact point |

In the ntfy app (Android or iOS), add the server `http://<CT address>`, sign
in as `alerts` with the printed password, and subscribe to `osr-alerts`. The
web app at the same address works too. The phone must reach the CT, so it
must be on the LAN or a VPN inside `MONITORING_ACCESS_CIDR`.

The iOS app is woken through ntfy.sh's push relay. Set
`NTFY_UPSTREAM_BASE_URL=https://ntfy.sh` for instant delivery on iOS. Only a
poll request with a message ID crosses the relay, never the text. Android
needs nothing extra.

A low-priority *OSR monitoring installed* message is sent at the end of each
install. It proves the path Grafana uses.

## Settings

| Setting | Default | Meaning |
|---|---|---|
| `CT_ID` | Cluster's next free ID | New CT's ID |
| `TEMPLATE` | Found or downloaded by `tools/install-monitoring.sh` | A Debian 13 amd64 template (`storage:vztmpl/name`). `provision-lxc.sh` run directly needs a downloaded one |
| `TEMPLATE_STORAGE` | The template storage with the most free space | Where a missing template is downloaded |
| `STORAGE`, `IP_CIDR`, `GATEWAY` | Required to create | Root disk storage and a static address |
| `CORES`, `MEMORY_MB`, `ROOTFS_GB` | 2, 2048, 32 | Resources (at least 1024 MB and 8 GB) |
| `BRIDGE`, `CT_HOSTNAME` | `vmbr0`, `monitoring` | Network and hostname |
| `MONITORING_ACCESS_CIDR` | The CT's subnet | The one range allowed to reach Grafana (3000) and ntfy |
| `ROUTER_CT_ID` | The CT tagged `osr-router` | `none`: no router metrics (its endpoints are still probed) |
| `PVE_EXPORTER` | `true` | Collect metrics through the Proxmox VE API |
| `PVE_API_HOST` | This host's address on `BRIDGE` | A node's address. Every node is scraped for its own guests (from `/etc/pve/.members`) |
| `PVE_ROTATE_TOKEN` | `false` | `true`: switch to a new API token after the guest accepts it, then revoke the old one |
| `PVE_TOKEN_NAME` | `prometheus` (then as recorded) | The API token's name; a new name gets a new token, and the old one is revoked after the switch |
| `MONITORING_ALLOW_UNFIREWALLED` | `true` | While the datacenter firewall is off, install with a warning (Grafana and ntfy then answer everyone). `false`: refuse instead; it is not recorded, so set it on each run |
| `TEMPERATURE` | `auto` | `false`: do not scrape this host's temperature exporter |
| `MONITORING_PROBE_FIREWALL` | `true` | Add probe rules to target CT firewalls that drop inbound traffic (see Firewall) |
| `MONITORING_EXTRA_PROBES` | Empty | `name=http://host:port/path` (2xx expected) or `name=tcp://host:port`, space-separated |
| `NTFY_PORT`, `NTFY_TOPIC` | `80`, `osr-alerts` | ntfy's port and the alert topic |
| `NTFY_UPSTREAM_BASE_URL` | Empty | `https://ntfy.sh` for instant iOS delivery |
| `PROMETHEUS_RETENTION`, `PROMETHEUS_RETENTION_SIZE` | `30d`, `8GB` | Whichever is reached first |
| `SCRAPE_INTERVAL` | `30s` | 10 s or more. The Proxmox API is scraped every 60 s |
| `GRAFANA_VERSION`, `GRAFANA_KEY_FINGERPRINT` | Newest, unchecked | Pin Grafana's apt package, check its signing key |

## Security

- **Firewall.** Grafana and ntfy accept connections from
  `MONITORING_ACCESS_CIDR` only. The rules, marked `# osr-monitoring-web`,
  allow that range and drop everyone else on those two ports, ahead of any
  other rule in the CT's firewall. The provisioner also switches the CT's
  firewall on.
  - A new CT drops all other inbound traffic too. On an existing CT, the
    policy for other ports (`policy_in`) is left as it is, and the
    provisioner warns when it is not `DROP`.
  - CT rules only apply while the Proxmox **datacenter** firewall is on
    (`enable: 1` in `/etc/pve/firewall/cluster.fw`). While it is off, create
    and reconfigure warn that Grafana and ntfy answer everyone, and continue.
    Set `MONITORING_ALLOW_UNFIREWALLED=false` to make that run refuse instead.
  - Turning the datacenter firewall on activates the saved rules of every CT,
    and can lock you out of the Proxmox web UI. First add your computer's
    address or subnet to an IPSet named `management` (Datacenter > Firewall >
    IPSet).
  - Reconfiguring an existing CT also requires `firewall=1` on its `net0`.
  - Prometheus, the exporters and ntfy's metrics listen on loopback only.
- **Probe rules in other CTs.** Hermes, OpenClaw, OpenCode, Pithagoras, Vibe, Honcho, MQTT and
  others drop inbound traffic by default. With
  `MONITORING_PROBE_FIREWALL=true`, the provisioner adds one rule per probed
  port to each such CT's firewall:
  `IN ACCEPT -source <monitoring IP>/32 -p tcp -dport <port> # osr-monitoring-probe`.
  The rule admits this CT only. The file is replaced under the Proxmox lock
  after a content check, and the CT's own rules are kept. The targets'
  reconfigures keep these rules too. Each refresh replaces them, including
  the removal of stale ones.
- **Proxmox token.** `osr-monitoring@pve!prometheus` is initially created with
  privilege separation and the `PVEAuditor` role on `/`, both for the user and
  the token. It can read but not change anything. The secret lives only in
  the CT, in `/etc/monitoring-target/pve.yml` (0600 root). The exporter gets
  it as a systemd credential. Rotation alternates between `prometheus` and
  `prometheus-alt`, and setting another `PVE_TOKEN_NAME` makes a token under
  that name. Either way, the old token remains valid until the guest install
  succeeds. The install only succeeds once the exporter has read the
  Proxmox VE API with the new token. To revoke the active token, read `token_name` from the CT's
  `pve.yml` and run `pveum user token remove osr-monitoring@pve <token_name>`.
- **Other secrets.** The router key, the TrashCanAI keys (in `trashcanai.yml`)
  and the temperature token are in
  `/etc/monitoring-target/prometheus/` (0640 root:prometheus). The ntfy and
  Grafana passwords are in `/etc/monitoring-target/secrets/` and
  `/etc/grafana/osr.env`. ntfy's configuration holds bcrypt hashes and
  Grafana's write-only token, and the contact point file also holds that
  token (0640 root:grafana).
- **Temperature exporter.** The provisioner installs this checkout's exporter
  on the host. It adds this CT to `/etc/osr-temperature-exporter/allow` and
  adds `--allow-file` to the exporter's unit. The exporter still requires its
  token.
- **Hosts.** One scrape password serves every added host. It lives in the
  CT (`/etc/monitoring-target/secrets/node-exporter-password`, and Prometheus's
  copy at 0640 root:prometheus); the hosts keep only its bcrypt hash.
  node_exporter listens on one address, and its port is opened for the
  monitoring CT only.
- **Plain HTTP.** Grafana and ntfy use HTTP. Keep `MONITORING_ACCESS_CIDR` to
  a trusted network, or put a TLS reverse proxy in front.

## Keeping it current

- **After adding or removing a target**, refresh the probe list. Only the
  list and the probe firewall rules change, and Prometheus rereads the list
  within a minute:
  ```bash
  bash tools/install-monitoring.sh --refresh-targets
  ```
- **After rotating the router key or a TrashCanAI key**, after adding a
  TrashCanAI CT (for its dashboard), or to apply changed settings, run
  `--reconfigure`. It reads back the CT's recorded settings, and environment
  values win. `tools/upgrade-all.sh` runs it after the other targets, and it
  also rediscovers them.
- **Versions.** Prometheus 3.17.0, blackbox exporter 0.30.0 and ntfy 2.38.4
  are linux-amd64 release tarballs pinned by SHA-256 in `install-target.sh`.
  A different release needs its checksum: `PROMETHEUS_VERSION` with
  `PROMETHEUS_SHA256`, and so on. Each release is unpacked under
  `/opt/monitoring-target/releases/`, and a symlink switch makes it current,
  so a failed install falls back to the previous one. Grafana follows
  Grafana's apt repository unless `GRAFANA_VERSION` pins it.
- **Rollback.** Every managed file, link and secret is snapshotted before a
  change. If a service does not answer afterwards, the snapshot is restored
  and the previous services restart. A rollback that fails too keeps
  `/etc/monitoring-target/rollback` and blocks reruns until it is repaired.
  An unchanged rerun does nothing. Prometheus data (`/var/lib/monitoring-target`)
  is never rolled back. Neither is Grafana's first password
  (`/etc/grafana/osr.env`): Grafana may already have taken it, so it stays.
  If no password is on record, `osr-monitoring-login` prints the command that
  resets it.

## Troubleshooting

| Symptom | Check |
|---|---|
| A service shows down but works | Its CT firewall: `grep osr-monitoring-probe /etc/pve/firewall/<id>.fw`. Then rerun `--refresh-targets`, or check that the datacenter firewall lets the monitoring CT through |
| *Router metrics unreachable* after a key rotation | `--reconfigure` |
| `The Proxmox datacenter firewall is off` | As a warning, nothing more is needed: Grafana and ntfy answer everyone. As an error, the run had `MONITORING_ALLOW_UNFIREWALLED=false`. To limit access, turn the firewall on (see Security first: it affects every CT and can lock you out) |
| `The Proxmox VE API token does not work from this CT` | The install checked the token against `PVE_API_HOST:8006` and was rolled back, so the previous token stays in use. Check port 8006 from the CT, and `pveum user token permissions osr-monitoring@pve <token_name>` |
| No Proxmox metrics (`up{job="pve"} == 0`) | Port 8006 from the CT to `PVE_API_HOST`: `pct exec <CT> -- curl -k https://<host>:8006`. The token: `pveum user token list osr-monitoring@pve` |
| The TrashCanAI dashboard is empty | It needs the CT to have a static address and to run on this node when `--reconfigure` reads its key; that run warns otherwise. In Prometheus, `up{job="trashcanai"}` is 1 for the loaded preset and 0 for the others, which is normal |
| No notifications | `pct exec <CT> -- journalctl -u monitoring-ntfy -u grafana-server`. In Grafana: Alerting > Contact points > osr-ntfy > Test |
| Phone gets nothing | The phone must reach `http://<CT>` (`MONITORING_ACCESS_CIDR`). Sign in as `alerts`. On iOS, set `NTFY_UPSTREAM_BASE_URL` |
| A host shows down | On the host: `systemctl status osr-node-exporter`. Check the port from the monitoring CT: `pct exec <CT> -- curl -s -o /dev/null -w '%{http_code}' http://<host>:9100/metrics` should print 401. A different host firewall needs TCP 9100 opened for the CT's address |
| Services | `systemctl status monitoring-prometheus monitoring-blackbox monitoring-ntfy monitoring-pve-exporter grafana-server` |
