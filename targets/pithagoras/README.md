# Pithagoras companion

[Pithagoras](https://github.com/thecodacus/pithagoras) is a self-hosted web
portal around the [pi](https://github.com/earendil-works/pi) coding agent: chats,
files, a terminal and extensions in the browser. Like
[Hermes](../hermes/README.md) and [OpenCode](../opencode/README.md) it is an
**agent client** of the router, not a model-pool host. This target creates an
unprivileged Debian 12/13 LXC and runs the portal there. pi's provider `osr`
points at `127.0.0.1:8765/v1`: the Hermes dispatcher
(`targets/hermes/direct-dispatch.py`), which reads the router's inventory and
ranking and sends chat straight to the chosen model server.

```
browser ---------------------> Pithagoras portal :4100 -> dispatcher :8765 -> model server
Open WebUI -> chat endpoint :4101 -/                   \-> router :8000 (inventory and ranking only)
```

| Account | Runs | Can read |
|---|---|---|
| `pithagoras` | The portal, pi and the agent's tools | Its home, its own MCP keys |
| `pithagoras-direct` | The dispatcher | The router and backend keys (nobody else but root can) |
| `pithagoras-api` | The chat endpoint for Open WebUI | The endpoint's key and the portal password |
| `pithagoras-build` | `npm ci` and the build, during an install only | The source it builds |

## How Pithagoras is installed

Pithagoras is not on npm, so the target builds it from its GitHub source.

- The release is pinned to `0.3.0`, commit
  `fd4678692c209de5e736255e240350fe9d3132d4`. The tag must name that commit or
  nothing is installed. For another `PITHAGORAS_VERSION` the commit is the one
  the tag names at that moment; it is recorded, not checked against a known one.
- Node.js comes from NodeSource's signed repository when the CT has none that is
  new enough.
- `npm ci` installs what the source's lock file names, under the build account.
  The result is then handed to root, so the agent cannot change it.
- `uv` and `uvx` 0.12.1 come from uv's GitHub release, checked against the
  recorded SHA-256, and the GitHub CLI (`gh`) from Debian. See
  [Tools for the agent](#tools-for-the-agent).
- The running release is `/opt/pithagoras/app`; the one before it is kept in
  `/opt/pithagoras/releases`. The portal's own updater is off.

A run that fails puts back the previous release, the portal's database, the
configuration and the units, and starts the old portal again. An unchanged rerun
says "nothing to do".

## Before you start

The router and model-host firewall requirements are
[Hermes's](../hermes/README.md#before-you-start), including an Open WebUI admin
API key (asked for, or `OPENWEBUI_ADMIN_TOKEN`) unless `OPENWEBUI=false`. Models
need tool support and at least 32768 tokens of context. The router port must
admit this CT (`API_ALLOW_CIDR`).

## Provision on the Proxmox host

Select `pithagoras` in the main installer, or after OSR is running:

```bash
bash targets/pithagoras/provision-lxc.sh                    # new CT
bash targets/pithagoras/provision-lxc.sh --reconfigure      # existing Pithagoras CT
bash targets/pithagoras/provision-lxc.sh --integrate-only   # register it in Open WebUI again
```

`--dry-run` prints the plan. Use `--reconfigure` after a key rotation, after
adding a model server, or to change a setting or the release. A first install
that fails keeps its CT for `--reconfigure`.

| Setting | Default | Meaning |
|---|---|---|
| `PITHAGORAS_MODEL` | `auto` | Default model `osr/<this>`: `auto`, a tier or a router model |
| `PITHAGORAS_SUBAGENT_MODEL` | `subagent` | The model of sub-tasks. `subagent`: OSR sends each to the least busy capable server ([how](../../ROUTING.md#sub-tasks-of-agents)). `inherit`: the parent's model. Or a model ID. One you set in the portal is kept |
| `PITHAGORAS_CONTEXT_LENGTH` | `auto` | Each model's window as its server serves it (65536 where unreported), read at each install or reconfigure. A number (≥ 32768) pins every model's |
| `PITHAGORAS_MAX_TOKENS` | `8192` | Output tokens per reply |
| `PITHAGORAS_VERSION` | `0.3.0` | Exact release, or `latest` |
| `PITHAGORAS_PORT` | `4100` | Portal port |
| `PITHAGORAS_ACCESS_CIDR` | The CT's network | Range admitted to the portal; `--reconfigure` keeps the one in the firewall |
| `PITHAGORAS_EXTENSIONS` | `terminal,files,themes,git,subagent` | The extensions a new portal starts with. Read on the first start only; later ones are switched in the portal's Settings |
| `OPENWEBUI` | `true` (`--reconfigure`: the recorded choice) | Run the chat endpoint and register it in Open WebUI as `pithagoras` |
| `PITHAGORAS_API_PORT` | `4101` | Chat endpoint port, admitted from the router's address only |
| `PITHAGORAS_API_PERMISSIONS` | `reject` | The endpoint's answer when Pithagoras asks to confirm something: `reject` or `allow` |
| `OPENWEBUI_PORT`, `TASK_MODEL` | Read from the router; `small` | Open WebUI's port; the router model for its titles and tags (blank leaves it alone) |
| `HONCHO_URL`, `HONCHO_CT_ID` | The CT tagged `honcho` in the cluster | Honcho memory |
| `OPEN_TERMINAL_URL`, `OPEN_TERMINAL_CT_ID` | The CT tagged `open-terminal` in the cluster | Open Terminal workspace |
| `RAG_CT_ID`, `MEMORA_CT_ID`, `MEM0_CT_ID`, `AGENTIC_MEMORA_CT_ID` | The CT with that target's tag in the cluster | [Memory and document targets](../../AGENT_MEMORY.md); `none` disconnects |
| `MQTT_CT_ID` | The CT tagged `mqtt` in the cluster | The broker [hcom](../hcom/README.md) is installed with |
| `PITHAGORAS_AUTO_CONNECT` | `true` for a new CT | [Which services are connected by themselves](#services-it-finds) |
| `EGRESS` | `restricted` | See [Network](#network) |
| `CT_HOSTNAME`, `CORES`, `MEMORY_MB`, `SWAP_MB`, `ROOTFS_GB` | `pithagoras`, 2, 4096, 1024, 32 | CT settings; `--help` lists the rest |

### Services it finds

The provisioner does not ask for the other OSR services. It takes the router from
the CT tagged `osr-router`, and connects Honcho, Open Terminal, RAG, Memora, Mem0,
Agentic Memora and hcom when exactly one running CT has their tag. They can be on
any node of the Proxmox cluster, and so can a Pithagoras CT you reconfigure; a new
one is made on the node you run this on. The plan lists what was found before
anything is made.

- **Leave one out** by setting it to `none`, for example `HONCHO_URL=none` or
  `MQTT_CT_ID=none`. The CT remembers that; naming the service turns it on again.
  `PITHAGORAS_AUTO_CONNECT=false` connects only what you name.
- **hcom lets agents message each other**, and any agent on the bus can send
  Pithagoras work. Leave it out if you do not want that.
- **On `--reconfigure`**, a run at a terminal also connects services added since.
  An unattended one, such as an upgrade, keeps what the CT has unless
  `PITHAGORAS_AUTO_CONNECT=true`. `--dry-run --reconfigure` does not look for any.
- **Other nodes** are reached with root's SSH between the nodes, as Proxmox itself
  does; `bash tools/setup-cluster-ssh.sh` checks and repairs it.
- **Several CTs with one tag**, a stopped CT, or a node that does not answer: the
  run says so and goes on without that service. Of several routers it takes the
  one on this node, or asks.
- **A service that was found but cannot be connected** is reported at the end, and
  the install still counts. One you named yourself stops the run.

The provisioner admits the CT in the firewalls of the services, except the MQTT
broker's: that one must already admit it (`MQTT_CLIENT_CIDR`).

## The portal

Open `http://<CT-IP>:4100/` and sign in with the password:

```bash
pct exec 288 -- cat /etc/pithagoras-target/password
```

The portal keeps only a hash of it. If you change the password in the portal,
write the new one to that file: the installer and the chat endpoint sign in with
it, and a rerun stops before changing anything when it is wrong.

Everyone who can sign in runs commands as `pithagoras` and shares its chats,
files and memory. pi does not ask before it runs a command. The portal speaks
plain HTTP: use a trusted LAN or VPN and keep `PITHAGORAS_ACCESS_CIDR` narrow.
Pithagoras can sandbox each agent only when it runs as root, so that is off
here; the systemd unit limits the portal and its tools to `/home/pithagoras` and
a private `/tmp`.

| Provider | Goes to |
|---|---|
| `osr` | The router-ranked dispatcher (default): `auto`, tiers, every usable router model |
| `<target>` | One model server directly; no ranking or failover, works while the router is down |

The installer writes both lists. New models are reachable at once through
`osr/auto` and the tiers; to pick one by name, run `--reconfigure`. Providers and
settings you add yourself are kept.

## Open WebUI

Choose `pithagoras` in Open WebUI's model list. Whoever can chat with it runs
commands in this CT, so check its visibility under Admin Settings > Models
before sharing it.

Pithagoras has no OpenAI-compatible API, so `openai-proxy.py`
(`pithagoras-api.service`) turns each chat request into a prompt in a Pithagoras
session and streams the answer back.

- **Sessions.** A chat keeps its session, which also appears in the portal. A
  regenerated or edited reply starts a new session with the earlier turns as
  context, because Open WebUI sends no chat ID.
- **Reasoning and tool activity** appear in Open WebUI's collapsible block.
  `PITHAGORAS_API_ACTIVITY=false` in `/etc/pithagoras-target/api.env` leaves the
  tool lines out.
- **Confirmations.** Pithagoras asks for one when its guard suspects a prompt
  injection. Nobody is there to answer, so the endpoint rejects it unless
  `PITHAGORAS_API_PERMISSIONS=allow`. Questions are cancelled.
- **Limits.** Stopping the chat stops the turn. One turn at a time per chat
  (409), four in all (429), an hour each.

`OPENWEBUI=false` on a `--reconfigure` removes the endpoint; remove the
connection in Open WebUI by hand.

## Memory and tools

All of these are MCP servers in `/home/pithagoras/.pi/agent/mcp.json`. The file
names the variables that hold the keys; the keys are in
`/etc/pithagoras-target/pithagoras.env`, and the agent can read them from its
environment. Each key belongs to this CT alone.

| Target | What it gives | Remove with |
|---|---|---|
| [Honcho](../honcho/README.md) | Memory in a workspace of Pithagoras's own, with instructions in pi's `AGENTS.md`. There is no Honcho plugin for pi, so what is stored depends on the model calling the tools | `HONCHO_URL=` |
| [Open Terminal](../open-terminal/README.md) | A workspace in the terminal CT | `OPEN_TERMINAL_URL=` |
| [RAG](../rag-mcp/README.md) | Document search, and `osr-rag-upload` to add documents (`RAG_AGENT_UPLOAD=false`: search only) | `RAG_CT_ID=none` |
| [Memora](../memora/README.md), [Mem0](../mem0/README.md), [Agentic Memora](../agentic-memora/README.md) | Long-term memory of the agent's own | `<NAME>_CT_ID=none` |
| [hcom](../hcom/README.md) | `osr-bus` and instructions in pi's `AGENTS.md` | See its README; `MQTT_CT_ID=none` keeps it from being installed |

## Tools for the agent

The CT has git, `rg`, `fd` (as `fdfind`), Python 3, Node.js, a C compiler, and:

- **`uv` and `uvx`**: Python packages and Python MCP servers. Debian's own `pip`
  and `venv` are not installed. What uv downloads stays in the agent's home.
- **`gh`**: the pull requests of the git extension. Sign in once with
  `gh auth login` in the portal's terminal. The agent, and everyone who can sign
  in to the portal, can then use that GitHub account, so give it a token limited
  to the repositories it needs.

Some features that are off by default need more, which this target does not install:

| Feature | Needs |
|---|---|
| Extension `browser` | Chrome or Chromium in the CT, or Docker |
| Extension `media` | `ffmpeg`, for video thumbnails and playable copies only |
| Extensions `docker` and `understory`, the speech services of `voice`, add-ons such as Blender | Docker, which would give the agent root's control of the CT. `voice-servers` uses speech servers you already run |
| Signal channel | A `signal-cli` daemon you run |

Install a Debian package as root in the CT, for example
`pct exec 288 -- apt-get install ffmpeg`.

## Network

The CT firewall admits the portal port from `PITHAGORAS_ACCESS_CIDR` and the chat
endpoint from the router. There is no inbound SSH (use `pct enter`).
`EGRESS=restricted` allows the router API, the registered model servers, the
connected memory and tool targets, DNS and internet HTTP(S), and drops other
private addresses; `EGRESS=open` allows all. `--reconfigure` replaces only the
rules this target owns.

## Use and maintain

```bash
journalctl -u pithagoras -f           # in the CT: the portal
journalctl -u pithagoras-direct -f    # in the CT: dispatch decisions
journalctl -u pithagoras-api -f       # in the CT: Open WebUI chat turns
```

`tools/upgrade-all.sh` moves a CT pinned to an older release to this target's
pin, and offers the newest GitHub release.

| Path | Holds |
|---|---|
| `/home/pithagoras/portal` | The portal's database, sessions and extension data |
| `/home/pithagoras/.pi/agent` | pi's `models.json`, `settings.json`, `mcp.json` and `AGENTS.md` |
| `/home/pithagoras/workspaces` | Project folders |
| `/etc/pithagoras-target` | Settings and keys |

| Symptom | Cause / fix |
|---|---|
| "rejected the API key … --reconfigure" | The router key was rotated: `provision-lxc.sh --reconfigure` |
| "does not accept the password in …" | The password was changed in the portal: write it to `/etc/pithagoras-target/password` |
| "refuses logins for now" | Too many failed logins: wait 15 minutes, then rerun |
| A model is missing | Its server reports less than 32768 tokens or no tool support: check `/routing/inventory` |
| Open WebUI cannot reach `pithagoras` | `journalctl -u pithagoras-api`, or `--reconfigure` with `OPENWEBUI=true` |
| The build or uv's download fails | It needs GitHub and `registry.npmjs.org`; the previous release keeps running. If the build was killed, raise `MEMORY_MB` |

## Verified, and not yet

On 2026-12-27 the pinned 0.3.0 portal was built and run on Windows with a
configuration written by this installer's own functions and a stand-in model
server. Through the chat endpoint, models, plain and streamed replies, a
continued chat, a tool call, a model error and a stopped chat all worked, and
the Honcho instructions reached the model. The installer and provisioner are
tested against stand-ins.

Not yet seen: a build and run on Linux, the units' sandbox in an unprivileged
LXC, a real Proxmox install, sub-tasks on the model `subagent`, and the memory
targets with a real model.
