# Mistral Vibe companion

[Mistral Vibe](https://github.com/mistralai/mistral-vibe) is Mistral's coding
agent for the terminal. Like [Hermes](../hermes/README.md) and
[OpenCode](../opencode/README.md) it is an **agent client** of the router, not a
model-pool host. This target creates an unprivileged Debian 12/13 LXC and installs
Vibe there. Its provider `osr` points at `127.0.0.1:8765/v1`: the Hermes
dispatcher (`targets/hermes/direct-dispatch.py`), which reads the router's
inventory and ranking and sends chat straight to the chosen model server.

```
pct exec <CT> -- vibe ----------------------> Vibe -> dispatcher :8765 -> model server
Open WebUI -> chat endpoint :4111 -> vibe-acp -/              \-> router :8000 (inventory and ranking only)
```

Vibe has **no web UI**, unlike the other agents here. You use it in a terminal in
its CT, or as the model `vibe` in Open WebUI.

| Account | Runs | Can read |
|---|---|---|
| `vibe` | Vibe and the agent's tools | Its home, its own MCP keys |
| `vibe-direct` | The dispatcher | The router and backend keys (nobody else but root can) |
| `vibe-api` | The chat endpoint for Open WebUI | The endpoint's key |

## How Vibe is installed

- The release is pinned to `3.2.10` of `mistral-vibe` on PyPI. Every package it
  installs must match a SHA-256 in `requirements.lock`. For another
  `VIBE_VERSION` the packages are the ones PyPI resolves at that moment; they are
  not checked against a known list.
- Only ready-built wheels are used, so no package runs code as root during the
  install. Root owns the result; the agent cannot change it.
- `uv` and `uvx` 0.12.1 come from uv's GitHub release, checked against the
  recorded SHA-256. Vibe needs Python 3.12 or newer: Debian 13 has it, and on
  Debian 12 uv downloads Python 3.13.
- Each release has its own directory in `/opt/vibe/releases`, and
  `/opt/vibe/current` names the running one. The one before it is kept.

A run that fails puts back the previous release, the configuration and the units.
An unchanged rerun says "nothing to do".

## Before you start

The router and model-host firewall requirements are
[Hermes's](../hermes/README.md#before-you-start), including an Open WebUI admin
API key (asked for, or `OPENWEBUI_ADMIN_TOKEN`) unless `OPENWEBUI=false`. Models
need tool support and at least 32768 tokens of context. The router port must
admit this CT (`API_ALLOW_CIDR`). No Mistral account or API key is needed.

## Provision on the Proxmox host

Select `vibe` in the main installer, or after OSR is running:

```bash
bash targets/vibe/provision-lxc.sh                    # new CT
bash targets/vibe/provision-lxc.sh --reconfigure      # existing Vibe CT
bash targets/vibe/provision-lxc.sh --integrate-only   # register it in Open WebUI again
```

`--dry-run` prints the plan. Use `--reconfigure` after a key rotation, after
adding a model server, or to change a setting or the release. A first install
that fails keeps its CT for `--reconfigure`.

| Setting | Default | Meaning |
|---|---|---|
| `VIBE_MODEL` | `auto` | Default model `osr/<this>`: `auto`, a tier or a router model |
| `VIBE_SUBAGENT_MODEL` | `subagent` | The model of sub-tasks. `subagent`: OSR sends each to the least busy capable server ([how](../../ROUTING.md#sub-tasks-of-agents)). `inherit`: the parent's model. Or a model ID |
| `VIBE_CONTEXT_LENGTH` | `auto` | Each model's window as its server serves it (65536 where unreported), read at each install or reconfigure. A number (≥ 32768) pins every model's |
| `VIBE_MAX_TOKENS` | `8192` | Output tokens per reply |
| `VIBE_VERSION` | `3.2.10` | Exact release, or `latest` |
| `OPENWEBUI` | `true` (`--reconfigure`: the recorded choice) | Run the chat endpoint and register it in Open WebUI as `vibe` |
| `VIBE_API_PORT` | `4111` | Chat endpoint port, admitted from the router's address only |
| `VIBE_API_PERMISSIONS` | `allow` | The endpoint's answer when Vibe asks before it runs a command: `allow` or `reject` (which also refuses edits) |
| `OPENWEBUI_PORT`, `TASK_MODEL` | Read from the router; `small` | Open WebUI's port; the router model for its titles and tags (blank leaves it alone) |
| `HONCHO_URL`, `HONCHO_CT_ID` | The CT tagged `honcho` in the cluster | Honcho memory |
| `OPEN_TERMINAL_URL`, `OPEN_TERMINAL_CT_ID` | The CT tagged `open-terminal` in the cluster | Open Terminal workspace |
| `RAG_CT_ID`, `MEMORA_CT_ID`, `MEM0_CT_ID`, `AGENTIC_MEMORA_CT_ID` | The CT with that target's tag in the cluster | [Memory and document targets](../../AGENT_MEMORY.md); `none` disconnects |
| `MQTT_CT_ID` | The CT tagged `mqtt` in the cluster | The broker [hcom](../hcom/README.md) is installed with |
| `VIBE_AUTO_CONNECT` | `true` for a new CT | [Which services are connected by themselves](#services-it-finds) |
| `EGRESS` | `restricted` | See [Network](#network) |
| `CT_HOSTNAME`, `CORES`, `MEMORY_MB`, `SWAP_MB`, `ROOTFS_GB` | `vibe`, 2, 4096, 1024, 32 | CT settings; `--help` lists the rest |

### Services it finds

The provisioner does not ask for the other OSR services. It takes the router from
the CT tagged `osr-router`, and connects Honcho, Open Terminal, RAG, Memora, Mem0,
Agentic Memora and hcom when exactly one running CT has their tag, on any node of
the Proxmox cluster. The plan lists what was found before anything is made.

- **Leave one out** by setting it to `none`, for example `HONCHO_URL=none` or
  `MQTT_CT_ID=none`. The CT remembers that; naming the service turns it on again.
  `VIBE_AUTO_CONNECT=false` connects only what you name.
- **hcom lets agents message each other**, and any agent on the bus can send Vibe
  work. Leave it out if you do not want that.
- **On `--reconfigure`**, a run at a terminal also connects services added since.
  An unattended one, such as an upgrade, keeps what the CT has unless
  `VIBE_AUTO_CONNECT=true`.

Everything else is [as for Pithagoras](../pithagoras/README.md#services-it-finds):
other nodes, several CTs with one tag, and services that cannot be connected.

## Use it in the terminal

On the Proxmox host (`pct enter <CT ID>` and then `vibe` does the same):

```bash
pct exec <CT ID> -- vibe
```

Started by root, `vibe` switches to the account `vibe` and the folder
`/home/vibe/workspace`. It starts in Vibe's own default mode, "accept edits": Vibe
edits files in the workspace without asking and asks before it runs a command.

| Provider | Goes to |
|---|---|
| `osr` | The router-ranked dispatcher (default): `auto`, tiers, every usable router model |
| `<target>` | One model server directly; no ranking or failover, works while the router is down |

The installer writes both lists. New models are reachable at once through
`osr/auto` and the tiers; to pick one by name, run `--reconfigure`.

**Your own settings are kept.** The target writes `~/.vibe/config.d/osr.toml` and
never `~/.vibe/config.toml`, where Vibe saves what you choose. Yours wins: after
you pick a model in Vibe, `VIBE_MODEL` has no effect until you remove
`active_model` from that file. The installer says so when that is the case.

**A project's own `AGENTS.md`** in the workspace is read only once you have
trusted the folder, which Vibe asks in the terminal. `~/.vibe/AGENTS.md` is always
read.

## Open WebUI

Choose `vibe` in Open WebUI's model list. Whoever can chat with it runs commands
in this CT, so check its visibility under Admin Settings > Models before sharing
it.

Vibe has no OpenAI-compatible API, so `openai-proxy.py` (`vibe-api.service`) turns
each chat request into a prompt for Vibe's ACP server (`vibe-acp`) and streams the
answer back. systemd starts that server as the account `vibe` when it is needed.

- **Sessions.** A chat keeps its session, also over a restart. A regenerated or
  edited reply starts a new session with the earlier turns as context, because
  Open WebUI sends no chat ID. `vibe --resume` lists the sessions in the terminal.
- **Reasoning and tool activity** appear in Open WebUI's collapsible block.
  `VIBE_API_ACTIVITY=false` in `/etc/vibe-target/api.env` leaves the tool lines
  out.
- **Permissions.** Nobody is there to answer, so the endpoint allows each request
  once. `VIBE_API_PERMISSIONS=reject` refuses commands and edits, which leaves an
  agent that only reads.
- **Commands.** A message that starts with `/` or `$` is sent as text; Vibe's own
  commands work in the terminal only.
- **Sandbox.** In these chats the agent can write only to `/home/vibe` and a private
  `/tmp`. In the terminal only the account's own rights limit it.
- **Limits.** Stopping the chat stops the turn. One turn at a time per chat (409),
  four in all (429), an hour each.

`OPENWEBUI=false` on a `--reconfigure` removes the endpoint; remove the connection
in Open WebUI by hand.

## Memory and tools

All of these are MCP servers in `/home/vibe/.vibe/config.d`. Those files name the
variables that hold the keys; the keys are in `/home/vibe/.vibe/.env`, which the
agent can read. Each key belongs to this CT alone.

| Target | What it gives | Remove with |
|---|---|---|
| [Honcho](../honcho/README.md) | Memory in a workspace of Vibe's own, with instructions in `~/.vibe/AGENTS.md`. There is no Honcho plugin for Vibe, so what is stored depends on the model calling the tools | `HONCHO_URL=` |
| [Open Terminal](../open-terminal/README.md) | A workspace in the terminal CT | `OPEN_TERMINAL_URL=` |
| [RAG](../rag-mcp/README.md) | Document search, and `osr-rag-upload` to add documents (`RAG_AGENT_UPLOAD=false`: search only) | `RAG_CT_ID=none` |
| [Memora](../memora/README.md), [Mem0](../mem0/README.md), [Agentic Memora](../agentic-memora/README.md) | Long-term memory of the agent's own | `<NAME>_CT_ID=none` |
| [hcom](../hcom/README.md) | `osr-bus` and instructions in `~/.vibe/AGENTS.md` | See its README; `MQTT_CT_ID=none` keeps it from being installed |

Connecting or disconnecting a memory target ends a Vibe turn that Open WebUI is
waiting for. A `vibe` already open in a terminal keeps its old tools until you
start it again.

The CT also has git, `gh`, `rg`, `fd` (as `fdfind`), Python 3, a C compiler, `uv`
and `uvx`. Install a Debian package as root in the CT, for example
`pct exec <CT ID> -- apt-get install ffmpeg`.

## Network

The CT firewall admits only the chat endpoint, from the router. There is no
inbound SSH (use `pct enter`). `EGRESS=restricted` allows the router API, the
registered model servers, the connected memory and tool targets, DNS and internet
HTTP(S), and drops other private addresses; `EGRESS=open` allows all.
`--reconfigure` replaces only the rules this target owns.

## Use and maintain

```bash
journalctl -u vibe-direct -f       # in the CT: dispatch decisions
journalctl -u vibe-api -f          # in the CT: Open WebUI chat turns
journalctl -u 'vibe-acp@*' -f      # in the CT: Vibe, when Open WebUI uses it
```

`tools/upgrade-all.sh` moves a CT pinned to an older release to this target's pin,
and offers the newest PyPI release.

| Path | Holds |
|---|---|
| `/home/vibe/.vibe` | Vibe's configuration, sessions, `AGENTS.md` and MCP keys |
| `/home/vibe/workspace` | The agent's files |
| `/etc/vibe-target` | Settings and keys |

| Symptom | Cause / fix |
|---|---|
| "rejected the API key … --reconfigure" | The router key was rotated: `provision-lxc.sh --reconfigure` |
| "Vibe does not start with this configuration" | Often a mistake in your own `~/.vibe/config.toml`; the message has Vibe's reason |
| A model is missing | Its server reports less than 32768 tokens or no tool support: check `/routing/inventory` |
| Open WebUI cannot reach `vibe` | `journalctl -u vibe-api -u 'vibe-acp@*'`, or `--reconfigure` with `OPENWEBUI=true` |
| The install fails while downloading | It needs `pypi.org`, `files.pythonhosted.org` and GitHub; the previous release keeps running |

## Verified, and not yet

On 2027-01-01 the pinned 3.2.10 ran on Ubuntu 24.04 (WSL) with a configuration
written by this installer's own functions, a stand-in model server and stand-in
MCP servers. Through the chat endpoint, plain and streamed replies, a continued
chat, a tool call, a refused one, a model error, a stopped chat and a chat resumed
after a restart all worked. So did a chat in the terminal interface, and the
installer's own hash-checked install from PyPI. Otherwise the installer and
provisioner are tested against stand-ins.

Not yet seen: the units and their sandbox in an unprivileged LXC, Debian 12, a real
Proxmox install, and a real model, also with the memory targets.
