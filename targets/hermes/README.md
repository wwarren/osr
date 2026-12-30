# Hermes Agent companion

Hermes is an **agent client** of the router, not a model-pool host. This
target creates an unprivileged Debian 12/13 LXC with nesting and installs
[Hermes Agent](https://hermes-agent.nousresearch.com/) with the
[official POSIX installer](https://hermes-agent.nousresearch.com/install.sh).
Hermes's custom provider points at a local dispatcher on `127.0.0.1:8765/v1`,
which reads the router's inventory and ranking with `ROUTER_API_KEY` and sends
chat straight to the chosen model server.

By default Hermes's **API server** (`hermes-gateway.service`, TCP 8642) is
registered in the router's Open WebUI as a second OpenAI connection, so
`hermes-agent` appears beside the router's models:

```
browser -> Open WebUI :8080 -> Hermes API server :8642 -> dispatcher :8765 -> model server
                                                       \-> router :8000 (inventory and ranking only)
```

The agent's tools (terminal, files, web) run as the unprivileged `hermes`
account in this CT. The web UI listens on `0.0.0.0:9119` with a generated
login (user `admin`, random password in `~/.hermes/.env`): the gateway's
Webapp, served by `hermes-gateway.service`. Hermes 1.0 deprecated the
separate web dashboard for it; a Hermes without `hermes webapp` (a pinned older
release) keeps `hermes-dashboard.service` on the same port and login. A
signed-in user can manage settings and secrets and run commands as `hermes`,
so reach it only over a trusted LAN or VPN.

**Moving from the dashboard to the Webapp.** The notice "The Web Dashboard is
deprecated" on port 9119 means the CT's Hermes now has the Webapp. Run
`provision-lxc.sh --reconfigure` (or `tools/upgrade-all.sh`): it builds the
Webapp bundle, sets `webapp.enabled`, `webapp.host 0.0.0.0` and `webapp.port
9119`, removes `hermes-dashboard.service` and serves the Webapp from the
gateway, keeping the address and the login. Upstream's `hermes gateway
migrate --backends --apply` does not move a system unit, and the next
reconfigure would bring an old dashboard back, so leave the move to the
installer. A Webapp that does not come up is rolled back to the dashboard.

**Integrations.** With the [Honcho target](../honcho/README.md) the installer
adds Hermes's Honcho memory plugin with this CT's own Honcho key and workspace
(client and workspace `hermes-<CT>`, issued by the Honcho CT, which other
agents and Open WebUI users cannot reach); for a
separately installed Honcho set `HONCHO_URL` and `HONCHO_CT_ID`.
`--reconfigure` keeps the URL, key (while Honcho accepts it) and egress rule;
`HONCHO_URL=` turns it off and revokes the key.
The [hcom target](../hcom/README.md) adds `osr-bus` and a managed block in
`/home/hermes/AGENTS.md` and opens this CT's egress to the broker; its native
plugin (`HCOM_HERMES_NATIVE=true`) gives Hermes the group key and works only in
messaging-platform chats, not Open WebUI. With the
[Open Terminal target](../open-terminal/README.md), `OPEN_TERMINAL_URL` gives
Hermes its own workspace there as MCP server `open_terminal` (see
[Open Terminal workspace](#open-terminal-workspace)).

## Before you start

- **Router reachable.** Port 8000 must accept the Proxmox host and the new CT
  (with the router firewall on, `API_ALLOW_CIDR` must include the Hermes CT).
- **Model hosts admit the Hermes CT.** Its own firewall allows the discovered
  servers, but a model host's firewall may allow only the router.
- **Open WebUI admin API key** (Settings → Account; enable API keys in
  Admin Settings → Authentication; 0.14 no longer shows a JWT), prompted without echo or from
  `OPENWEBUI_ADMIN_TOKEN` (removed from the environment at once; temporary
  copies deleted). Not needed with `OPENWEBUI=false`.
- **Tool-capable models with at least 64000 tokens of context.** Every model
  the dispatcher may pick needs it. Model targets default to 65536 (the OSR
  installer flags smaller windows); llama.cpp needs 65536 × `PARALLEL_SLOTS` in
  `CONTEXT_SIZE` (tool support is detected). On older hosts raise
  `OLLAMA_CONTEXT_LENGTH` in `/etc/ollama-target/ollama.env` or llama.cpp's
  `CONTEXT_SIZE`, otherwise Ollama silently drops the start of the prompt (the
  tool definitions) and llama.cpp rejects it.

### Context window: `auto` follows what each server serves

With `HERMES_CONTEXT_LENGTH=auto` (the default for new CTs) Hermes pins no
window. It reads each model's window from the dispatcher's `/v1/models`, which
reports, from the router's polled inventory, the context the model's server
serves right now (`served_context_length`):

| Server | Served context the router sees |
|---|---|
| LM Studio | the loaded instance's context length (a model loaded with 262144 tokens gives 262144) |
| Ollama | a `num_ctx` in the model's Modelfile; without one, nothing (it serves `OLLAMA_CONTEXT_LENGTH`, which Ollama does not report) |
| llama.cpp bridge, AirLLM | the active per-slot window |
| Strata, Basalt, Maya, Xolotl, Avalon, Kindi, Colibri | the window the server reports in `/v1/models` |

A model whose server reports nothing counts as 65536, the window every OSR
model target defaults to (or the model's own limit, when that is smaller). A
model reported to serve less than 64000 is not used. `auto` and
the tier aliases get the smallest window among the models they may land on,
and a model on several servers the smallest of its replicas. Hermes checks an
endpoint's window when a session starts and keeps it for about five minutes,
so a change in LM Studio reaches new sessions within that time.

A direct target (`custom:<name>`, `/t/<name>/v1/models`) reads the same values
from its own server, so they are right even when the router is down or was
never asked. The exception is LM Studio with Max Concurrent Predictions above
1: whether its slots share one cache is the router's `lmstudio_unified_kv`
setting, so the dispatcher asks the router (2 s at most) and otherwise counts
one slot's share.

A number (64000 or more) pins that window for every model instead, as before
this setting took `auto`; the host must then really serve it. An existing CT
keeps its recorded number until you reconfigure it with
`HERMES_CONTEXT_LENGTH=auto`.

## Provision on the Proxmox host

```bash
bash targets/hermes/provision-lxc.sh                 # new CT
bash targets/hermes/provision-lxc.sh --reconfigure   # existing Hermes CT
```

A new install asks for the router (a CT ID here, or the IP/hostname of a router
LXC/VM reachable as root over SSH, as for Open Terminal), then the new Hermes
CT's ID (default: the cluster's next free ID, which an unattended run takes;
preset `CT_ID` to choose another), template and storage menus, static IP/CIDR
and gateway (no address is chosen automatically), then Hermes settings; see the root README's
[Provisioner questions](../../INFERENCE_TARGETS.md#provisioner-questions). Before creating
anything, the provisioner:

1. Copies `ROUTER_API_KEY` and the backend keys from the router's
   `/app/router/secrets.env` into 0600 files (never into argv).
2. Detects the address the router uses to reach the CT; `ROUTER_URL` defaults
   to `http://<that address>:<router port>`.
3. Checks `ROUTER_URL/v1/models` with the key and reads `/routing/inventory` to
   admit each model server's IP and port (no port: 80 for http, 443 for https).
4. Checks Open WebUI's health and asks for the admin token.

It then creates the CT and firewall, resolves model-server host names inside
the CT (with the dispatcher's resolver) and admits every IPv4 address, and
pushes the installer, dispatcher, units and keys. The guest installer installs
Hermes as `hermes`; configures provider `custom` (`model.base_url` at the
dispatcher, `model.default`, `model.context_length` unless it is `auto`, a placeholder key);
starts `hermes-direct.service` and sends one tool-using chat through it;
generates the API server key (`/etc/hermes-target/api-key`, 0600) and
`API_SERVER_*` settings; starts `hermes-gateway.service` and waits for
`/health` and `/v1/models`; and turns on the web UI, checking that
`/api/status` on 9119 requires login: on a Hermes with `hermes webapp` it
builds the Webapp bundle, sets `webapp.*`, runs the gateway (also without the
API server) and checks that `hermes webapp --status` says it is serving;
otherwise it enables `hermes-dashboard.service`. Finally `integrate-webui.py` in the router CT
checks the Hermes key, has Open WebUI's backend verify the connection (which
also proves the firewall admits the router), and adds or updates the
connection by URL, keeping all others.

| Setting | Default | Meaning |
|---|---|---|
| `HERMES_MODEL` | `auto` | `auto` is recommended, also over a recorded model on `--reconfigure`. Default model of provider `custom:osr`. `auto` uses `/routing/explain`, prefers loaded models and pins an agent task to one model while a server for it works; if all its servers fail, the router ranks afresh. Name a model for a fixed choice |
| `HERMES_SUBAGENT_MODEL` | `subagent` | The model of sub-tasks. `subagent`: OSR sends each to the least busy capable server ([how](../../ROUTING.md#sub-tasks-of-agents)). `inherit`: the parent's model. Or a model ID. Sets `delegation.model`, and `delegation.max_concurrent_children` to the servers' slots (2 to 8); values you set in Hermes yourself are kept |
| `HERMES_CONTEXT_LENGTH` | `auto` | `auto`: each model's window as its server serves it ([above](#context-window-auto-follows-what-each-server-serves)); the floor is 64000. A number (≥ 64000) pins that window for every model. The dispatcher never uses a model the inventory reports with less than the floor, or without tool support; AirLLM is excluded |
| `HERMES_CHANNEL` | `stable` | Upstream channel (`stable` or `main`) |
| `HERMES_COMMIT` | — | Pin the checkout; a changed pin applies on the next run (the installer reports the installed commit). Kept by `--reconfigure`; `HERMES_COMMIT=` clears it |
| `HERMES_INSTALLER_SHA256` | — | Refuse another `install.sh`; every run prints its checksum |
| `OPENWEBUI` | `true` | `false`: no Open WebUI connection or API server, no admin token |
| `HERMES_DASHBOARD` | `true` | The web UI on TCP 9119 (the gateway's Webapp, or the older dashboard). `false` turns it off (`webapp.enabled false`, no dashboard unit, no gateway unless the API server needs it) and closes the port |
| `TASK_MODEL` | `small` | Open WebUI's external System Model (Task Model before 0.14) for titles, tags, follow-ups; set only when unset or pointing at Hermes; blank leaves it alone |
| `HERMES_API_PORT` / `HERMES_API_MODEL_NAME` | `8642` / `hermes-agent` | API port (8644–8646 are reserved by Hermes) and model name in Open WebUI. Kept by `--reconfigure` and `--integrate-only`, like `HERMES_CHANNEL` |
| `OPEN_TERMINAL_URL` | — | Open Terminal gateway (`http://IP:port`); offered when a CT tagged `open-terminal` is on this host. Kept by `--reconfigure`; `OPEN_TERMINAL_URL=` disconnects and revokes. `OPEN_TERMINAL_CT_ID` (detected from the address) or `OPEN_TERMINAL_KEY_FILE` |
| `EGRESS` | `restricted` | See [Network](#network) |
| `ROUTER_URL`, `ROUTER_IP`, `OPENWEBUI_PORT` | Detected | Overrides |
| `BRIDGE`, `CT_HOSTNAME`, `CORES`, `MEMORY_MB`, `SWAP_MB`, `ROOTFS_GB`, `ONBOOT`, `NAMESERVER`, `VLAN_TAG` | 2 cores, 4096 MB, 1024 MB swap, 32 GB | CT settings |

| Run | Does |
|---|---|
| default | Creates a CT. A failed run keeps it; fix the cause and use `--reconfigure` |
| `--reconfigure` | Pushes the router's current and backend keys, installer, dispatcher and units, updates the Hermes firewall rules from the current inventory and re-registers. Use after key rotation, a new model server, or changing model, context, port, `OPENWEBUI` or router address. Works even if the guest never wrote its settings, as long as the CT description and firewall file remain |
| `--integrate-only` | Re-registers the API server in Open WebUI (e.g. after resetting `webui.db`) |

`--reconfigure` does not change CT features: for a CT made before nesting was
enabled, turn on **Options → Features → Nesting** and restart it. Running
`install-target.sh` inside the CT asks for `ROUTER_URL` if unset (set it for
unattended runs); after key changes use the host's `--reconfigure` so current
keys are supplied. An unchanged guest rerun says "nothing to do" (the settings
record includes key hashes, so a rotated key is a change). A failed configure
restores the previous `config.yaml`, `.env` and units and reports whether the
old API server is "running again" or "did not become healthy either".

## Open WebUI

Choose **hermes-agent** in the model picker (Chat Completions API; Hermes
streams tool progress and keep-alives, so long runs do not time out).

- **Access.** Check its visibility under Admin Settings → Models. Everyone who
  can chat with it runs tools as `hermes` and shares one profile: memory,
  skills and the router and backend keys. For separation, run one Hermes
  profile per user or group with its own `API_SERVER_PORT`, key and connection.
- **Task model.** Titles, tags and follow-ups go to `TASK_MODEL`; pointing it
  at Hermes would start an agent run (and a memory entry) for every title.
- **One agent at a time.** Don't attach Open WebUI tools, Open WebUI's Open
  Terminal connection or web search to `hermes-agent`; Hermes has its own (and
  its own Open Terminal workspace, below).
- **Files.** Document retrieval works; raw attachments (`input_file`) are
  refused; inline images work.

## Open Terminal workspace

With `OPEN_TERMINAL_URL`, the provisioner has the terminal CT (found by its
address, or `OPEN_TERMINAL_CT_ID`) issue a client key for `hermes-<CT>`, admit
this CT in the terminal's firewall, and push the key here; the guest checks it
against the gateway (`/osr/v1/whoami`) before changing anything. Hermes gets
`mcp_servers.open_terminal` (`<URL>/mcp`, header
`Authorization: Bearer ${OSR_OPEN_TERMINAL_KEY}`, expanded from
`~/.hermes/.env`, so `config.yaml` holds no key) and tools such as
`mcp_open_terminal_run_command` and `mcp_open_terminal_read_file`. They act in
Hermes's own workspace in the terminal CT, separate from every Open WebUI user
and every other agent; Hermes's built-in terminal and file tools still run in
this CT. Everyone who chats with `hermes-agent` shares that workspace, as they
share its memory.

A plain `--reconfigure` keeps the connection and the key while the terminal
accepts it (a rebuilt terminal gets a new one). `OPEN_TERMINAL_URL=` removes
the MCP server, revokes the key and drops the terminal firewall rule; the
workspace's files stay in the terminal CT. For a terminal on another host,
issue a key there (`open-terminal-clients issue hermes-<CT> --default-user
default`), pass it as `OPEN_TERMINAL_KEY_FILE` and admit this CT in that
terminal's firewall yourself.

## Network

With the datacenter firewall enabled, `/etc/pve/firewall/<id>.fw` admits the
API port only from the router and TCP 9119 when the web UI is on. Inbound
SSH is not admitted; use `pct enter`.

`EGRESS=restricted` (default) allows outbound, in order: the router's API (from
`ROUTER_URL`); the model server IPs and ports from the inventory at the last
provision or reconfigure, and Honcho's and the Open Terminal gateway's address
when set (names resolved in the CT; unresolvable ones are
reported and skipped); DNS; internet HTTP(S) for packages, `hermes update` and
web tools. Everything else, including RFC 1918, CGNAT and link-local, is
dropped. `EGRESS=open` allows all (e.g. for a LAN proxy). A new model server or
a changed address needs `--reconfigure`; new models on an admitted host are
discovered automatically. Meanwhile the dispatcher skips a server it cannot
connect to within 5 s, or that drops a stream, for 60 s (unless all are
skipped). A backend that breaks off a response reaches Hermes as an incomplete
chunked response; for close-delimited backends the dispatcher requires
complete JSON or an SSE `[DONE]` first.

**What `--reconfigure` changes.** The rules carrying the comments
`open-smart-router hermes-api`, `hermes-dashboard`, `hermes-router` and
`hermes-model` (Proxmox's GUI keeps comments) belong to this target, as do the
same comments, and `# BEGIN/END` lines, with the pre-rename name
`ollama-smart-router` (rewritten with the new one). Only those are replaced, placed first in `[RULES]`; every other line stays. Each write
goes through `targets/pve-firewall-swap.pl` under the CT's firewall lock and
only if the file is unchanged since read, so a concurrent edit stops the run
and is kept.

- New rules are added beside the old ones before the guest changes (so a moved
  router stays reachable) and the old ones removed after success; a failed run
  leaves the CT reachable, and rerunning finishes it.
- The egress mode is read from `policy_out` and never changed; edit it and the
  rules yourself, or recreate the CT.
- Uncommented rules from older versions are recognized by their layout (API
  rule first, then the router rule); an unmarked inbound rule is adopted only
  if prior settings show the API server on that port. If ownership is unclear
  the run stops before changing anything.
- A missing firewall file produces a warning and is not created.

## Use and maintain

```bash
pct exec 282 -- runuser -u hermes -- env -C /home/hermes HOME=/home/hermes /home/hermes/.local/bin/hermes          # CLI
pct exec 282 -- grep -E '^HERMES_DASHBOARD_BASIC_AUTH_(USERNAME|PASSWORD)=' /home/hermes/.hermes/.env
pct exec 282 -- runuser -u hermes -- env -C /home/hermes HOME=/home/hermes /home/hermes/.local/bin/hermes update --no-gateway-restart
pct exec 282 -- systemctl try-restart hermes-gateway.service    # also hermes-dashboard.service on an older Hermes
pct exec 282 -- runuser -u hermes -- env -C /home/hermes HOME=/home/hermes /home/hermes/.local/bin/hermes webapp --status
journalctl -u hermes-direct -f     # in the CT: "direct dispatch MODEL -> SERVER"
```

`hermes update` runs as the hermes account, which cannot restart the system
units: without `--no-gateway-restart` it drains the gateway, cannot restart the
dashboard and reports "Update incomplete". With the flag (an older Hermes
without it: leave it out and ignore those warnings) it only updates the code,
and rebuilds the Webapp bundle while `webapp.enabled` is on; the `systemctl
try-restart` as root loads it. Building the bundle needs Node.js, which
Hermes's installer provides, and internet HTTPS for its packages. The gateway unit sets
`RestartPreventExitStatus=78`, so a configuration Hermes refuses for good
leaves the unit failed instead of restarting every 5 s.

The install is non-interactive and skips browser and computer-use downloads.
Code and profile live under `/home/hermes/.hermes`; the hardened gateway can
write only `/home/hermes` and a private `/tmp`. The web UI password, session
secret and any OAuth sign-in credentials (`HERMES_DASHBOARD_*`, which the
Webapp reads as the dashboard did) are kept on reconfigure. A
recorded `HERMES_COMMIT` pin is kept too, and a rerun moves the checkout back
to it: change the pin, or clear it with `HERMES_COMMIT=`, to upgrade. `tools/upgrade-all.sh` upgrades the integration and
leaves Hermes at its version; with `--update-hermes` it also runs `hermes
update` and restarts the gateway (and an older dashboard), unless `HERMES_COMMIT` is set.

**Choosing a model.** Hermes's `/model` switcher offers:

| Provider | Goes to | Example |
|---|---|---|
| `custom:osr` | The router-ranked dispatcher (default); `auto`, tier names or any router model | `/model custom:osr:xlarge` |
| `custom:<target>` | One model server directly, with its backend key; models from its own `/api/tags` or `/v1/models`. No ranking or failover, so it works while the router is down | `/model custom:strata-192-168-11-154-8080:qwen3.8-flash-next-iq3_xxs` |

Plain-HTTP IPv4 targets are named `<kind>-<ip>-<port>`; other endpoints get a
stable URL-derived suffix. Names come from the inventory at the last provision
or reconfigure and are kept in `/etc/hermes-target/targets`; after adding or
removing a model server, `--reconfigure` adds or removes providers (and
firewall rules). A direct pick skips the tool and context checks, so choose a
tool-capable model with enough context.

| Symptom | Cause / fix |
|---|---|
| "rejected the API key … --reconfigure" | The router key was rotated: `provision-lxc.sh --reconfigure` |
| `model server … is unreachable; skipping it` in `journalctl -u hermes-direct` | Not yet admitted (`--reconfigure` after adding a server or changing its DNS), down, or blocked by the model host's firewall |
| 503 "No available chat model with tool support and at least … tokens of context" | Check `tools` and `context_length` per model in `/routing/inventory`; raise the host's context, or upgrade a llama.cpp target from before `MODEL_CAPABILITIES=auto` |
| "Direct model-server chat probe failed" | Check `/routing/inventory`, backend keys and direct access from this CT to the model host |
| Agent forgets instructions or tools mid-task | The host serves less than Hermes assumes: with a pinned `HERMES_CONTEXT_LENGTH`, raise it on the host or use `auto`; with `auto`, check `served_context_length` in `/routing/inventory` |
| Hermes still uses 65536 after LM Studio was raised | The CT has a pinned number recorded: `provision-lxc.sh --reconfigure` with `HERMES_CONTEXT_LENGTH=auto`. With `auto`, the model must be loaded in LM Studio (a cold one reports no served window) |
| Open WebUI lists no `hermes-agent` | `systemctl status hermes-gateway` in the CT, then `--integrate-only`; the router needs TCP 8642 through the firewall |
| Chats are slow to get a title | The external System Model (Task Model before 0.14) must be a router model, not `hermes-agent` |
