# DeepSeek Harness target

Runs [DeepSeek Harness](https://github.com/deepseek-ai/deepseek-harness)
(`dsh`) as a separate CPU-only agent in its own unprivileged Debian 12/13 LXC,
with its Web UI, sessions, shell tools and workspace there. DeepSeek uses the
router as a custom OpenAI-compatible provider (no direct dispatcher); it is
not a model in OSR's pool. With Open WebUI on (the default for a new CT), the
CT also runs an OpenAI-compatible chat endpoint in front of DeepSeek, added to
Open WebUI as the model `deepseek-harness` ([Open WebUI](#open-webui)); that
needs an Open WebUI admin API key. The provisioner reads the router key from the router CT
into a root-only systemd environment file; the generated DeepSeek patch names
only the variable. With Honcho, DeepSeek gets the shared long-term memory
([Honcho memory](#honcho-memory)). The [hcom target](../hcom/README.md) adds
`osr-bus` and its own instruction block (DeepSeek polls through its shell
tools; the relay key stays in an account DeepSeek cannot read). With the
[Open Terminal target](../open-terminal/README.md), DeepSeek gets its own
workspace there as MCP tools ([Open Terminal workspace](#open-terminal-workspace)).

**Trust.** DeepSeek's shell tools inherit the service environment, so the agent
and anything it runs can read the router key and, with Honcho, this CT's
Honcho key (which reaches only DeepSeek's own Honcho workspace, never another
agent's or an Open WebUI user's memory). Limit Web UI access to people trusted to operate OSR.
Whoever can chat with `deepseek-harness` in Open WebUI runs tools as the same
account, in the same workspace and memory.

## Requirements

- Proxmox VE with a downloaded Debian 12/13 amd64 template, `rootdir` storage,
  a free CT ID and a static IPv4 address with DNS and internet access.
- The router running as a CT **on the same PVE host** (address and key are read
  with `pct exec`).
- An OSR model with tool calls and enough context (check `tools`,
  `context_length` and `served_context_length` in `/routing/inventory`).
  DeepSeek's 29 tools take ~6,000 tokens per request; Honcho's MCP
  tools add several thousand more.

**Context window.** With `DSH_CONTEXT_WINDOW=auto` (the default for a new CT)
the guest reads, on every run, the window `DSH_MODEL` is served with from the
router's inventory and writes it into DeepSeek's overlay: an LM Studio model
loaded with 262144 tokens gets 262144, Strata started with 131072 gets 131072.
A server that reports nothing counts as 65536 (or the model's limit if
smaller). For an alias (`auto`, a tier) it is the smallest window among the
tool-capable models the router may send DeepSeek to, so a concrete model gets
the most. The resolved window is recorded, so a server that now serves another
window makes the next `--reconfigure` (or `tools/upgrade-all.sh`) rewrite the
overlay. The run stops, keeping the last overlay, when that window is not above
`DSH_MAX_TOKENS`, or below 32768 with Honcho. A number pins the window instead.
An existing CT keeps its recorded number until reconfigured with
`DSH_CONTEXT_WINDOW=auto`.
- The router port must accept the CT. When the router has a firewall file, the
  provisioner keeps one rule there (`# osr-deepseek-harness-router`);
  `DSH_ROUTER_FIREWALL=false` leaves it to you.

The guest installs Node.js 24.24.0+ (NodeSource's signed Node 24 repository if
missing), then the official `@deepseek-ai/dsh` npm package as the unprivileged
`deepseek-harness` account. No DeepSeek API subscription is needed.

**Pinned release.** DeepSeek is a developer preview with breaking changes, so
the target installs `0.3.0-rc.4` (npm `latest` on 2026-12-21) unless
`DSH_VERSION` is set. It was checked against the generated patch (`dsh
--dump-config`), a headless chat through the OSR provider (system role,
`max_tokens`, bearer key), the Web UI's start, the Honcho and Open Terminal
MCP connections, and a chat with a tool call through the OpenAI-compatible
endpoint, all with stand-in servers. It needs Node.js 24.24.0 or newer, which
the installer brings. Move the pin only after testing. `DSH_VERSION=latest` resolves npm `latest` on each run and records the
exact version.

## Provision

Select `deepseek-harness` in the main installer, or after OSR is running:

```bash
ROUTER_CT_ID=280 CT_ID=281 \
TEMPLATE=local:vztmpl/debian-13-standard_13.1-1_amd64.tar.zst \
STORAGE=local-lvm IP_CIDR=192.0.2.81/24 GATEWAY=192.0.2.1 \
DSH_MODEL=auto DSH_ACCESS_CIDR=192.0.2.0/24 \
bash targets/deepseek-harness/provision-lxc.sh --dry-run     # then without --dry-run
```

Interactive runs prompt for missing values; `--dry-run` touches nothing; no CT
is ever deleted.

| Setting | Default | Meaning |
|---|---|---|
| `DSH_MODEL` | `auto` | The default model: an OSR model ID or tier. `auto` is recommended; a model name pins one tool-capable model, and a reconfigure or upgrade stops once OSR no longer lists it. The Web UI lists the other models too ([below](#use-and-recovery)) |
| `DSH_CONTEXT_WINDOW` | `auto` | `auto`: what the model's servers serve ([above](#requirements)). A number: the context the model serves; an exact model is checked against every reporting host. At least 32768 with Honcho |
| `DSH_SUBAGENT_MODEL` | `subagent` | The model of sub-tasks. `subagent`: OSR sends each to the least busy capable server ([how](../../ROUTING.md#sub-tasks-of-agents)), as many at once as the servers have slots (2 to 8). `inherit`: the parent's model. Or a model ID. A default set in the Web UI's settings wins; `subagent_fork` always keeps the parent's model and prompt cache |
| `DSH_MAX_TOKENS` | `8192` | Max reply tokens, below the context window |
| `DSH_VERSION` | `0.3.0-rc.4` | Exact npm release or `latest` |
| `DSH_PORT` | `3080` | Web UI port |
| `DSH_ACCESS_CIDR` | The CT's network | Source range admitted to the Web UI (a host address like `192.0.2.81/24` becomes `192.0.2.0/24`) |
| `DSH_ROUTER_FIREWALL` | `true` | Keep this CT's rule in the router's firewall file |
| `HONCHO_URL`, `HONCHO_CT_ID` | Unset | Honcho memory |
| `OPEN_TERMINAL_URL`, `OPEN_TERMINAL_CT_ID` | Unset | Open Terminal workspace (`OPEN_TERMINAL_KEY_FILE` for a key issued by hand) |
| `OPENWEBUI` | `true` for a new CT; a reconfigure keeps the recorded choice (`false` for a CT made before the endpoint) | Run the chat endpoint and register it in Open WebUI; needs `OPENWEBUI_ADMIN_TOKEN` unattended |
| `DSH_API_PORT` | `3081` | Chat endpoint port, other than `DSH_PORT`; admitted from the router only |
| `DSH_API_PERMISSIONS` | `allow` | What the endpoint answers DeepSeek's permission requests with (`allow` once, or `reject`) |
| `OPENWEBUI_PORT`, `TASK_MODEL` | Read from the router; `small` | Open WebUI's port; the router model Open WebUI uses for titles and tags (blank leaves that setting alone) |
| `CORES`, `MEMORY_MB`, `ROOTFS_GB` | 2, 4096, 32 | Each release takes ~860 MB in `/opt/deepseek-harness/releases/`; an upgrade briefly holds two |

The main installer accepts `DEEPSEEK_HARNESS_*` equivalents (`_MODEL`,
`_CONTEXT_WINDOW`, `_VERSION`, `_PORT`, `_ACCESS_CIDR`, `_API_PORT`,
`_API_PERMISSIONS`), prompts for model and context (`auto`, or at least 16384), and uses
its `API_ALLOW_CIDR` as the Web UI range when none is given. It passes the
Open WebUI admin key it asks for once; without one DeepSeek is installed with
`OPENWEBUI=false`.

## Open WebUI

DeepSeek has no OpenAI-compatible endpoint of its own, so the target adds one,
the counterpart of [OpenCode's](../opencode/README.md#open-webui):
`openai-proxy.py` (standard library only) as `deepseek-harness-api.service` on
`DSH_API_PORT`, under its own account `deepseek-harness-api` with a generated
bearer key (`/etc/deepseek-harness/api-key`, 0600; `api.env`, root-only, read
by systemd). The endpoint drives DeepSeek through its documented
[Agent Client Protocol](https://agentclientprotocol.com/) server (`dsh
--profile acp`, JSON-RPC over stdio), not the Web UI's private API:

- `deepseek-harness-acp.socket` listens on `/run/deepseek-harness-acp/acp.sock`
  (0660, group `deepseek-harness-api`) and starts one
  `deepseek-harness-acp@.service` per connection, as the `deepseek-harness`
  account with the service environment, the OSR overlay and
  `/etc/deepseek-harness/acp.patch.yml` (the OSR provider and `DSH_MODEL` for
  ACP sessions). The endpoint's key never reaches the agent's account, and
  the agent's keys never reach the endpoint's. Sessions are stored with the
  Web UI's in `/var/lib/deepseek-harness/home` and work in the same
  workspace.
- Each chat request becomes an ACP `session/prompt`. Committed messages stream
  as the reply; thoughts and tool activity (`[tool: …]`) stream as
  `reasoning_content`, which Open WebUI shows as a collapsible block
  (`Environment=DSH_API_ACTIVITY=false` in a `systemctl edit
  deepseek-harness-api` drop-in hides them; `api.env` is rewritten by each
  run). DeepSeek's permission
  requests are answered with `DSH_API_PERMISSIONS`, since nobody is there to
  ask; the reply notes each one.
- Open WebUI sends no chat ID, so sessions are keyed by a hash of the
  normalised conversation: a request that continues a session's last state
  reuses it (after an endpoint restart through `session/resume`), anything
  else (a regenerated or edited reply) starts a new session seeded with the
  transcript. One ACP connection serves every session; sessions idle for 30
  minutes are closed in the ACP server (they stay in DeepSeek's store and
  resume when their chat continues). At most four turns run at once (`DSH_API_MAX_TURNS`, HTTP 429 beyond it) and a second request
  for a busy session gets HTTP 409. A closed browser tab cancels its turn.

The provisioner admits only the router to the endpoint
(`# osr-deepseek-harness-api` in the CT firewall), then registers it in Open
WebUI with the [OpenCode target's](../opencode/README.md) method:
`integrate-webui.py`, run in the router CT from a private staging directory,
checks the key against the endpoint, has Open WebUI's backend verify it (which
also proves the firewall admits the router), adds or updates one OpenAI
connection that shows only `deepseek-harness`, and points Open WebUI's
external task model at `TASK_MODEL` unless an admin already chose one. The
admin token and endpoint key reach the router only as 0600 files that are
removed when the run ends.

```bash
# Turn it on for an existing CT (the token is read from the terminal when unset).
CT_ID=281 ROUTER_CT_ID=280 OPENWEBUI=true bash targets/deepseek-harness/provision-lxc.sh --reconfigure
# Register it again, e.g. after reinstalling Open WebUI.
CT_ID=281 ROUTER_CT_ID=280 bash targets/deepseek-harness/provision-lxc.sh --integrate-only
# Turn it off (the key stays, so turning it on again keeps the connection valid).
CT_ID=281 ROUTER_CT_ID=280 OPENWEBUI=false bash targets/deepseek-harness/provision-lxc.sh --reconfigure
```

Turning it off stops and removes the units, program, environment file and ACP
patch, and closes its firewall rule; remove the connection in Open WebUI's
Admin Settings > Connections if it is no longer wanted. Before sharing the
model, check its visibility under Admin Settings > Models.

| What you see | Cause | Fix |
|---|---|---|
| `deepseek-harness` missing from the model list | Not registered, or Open WebUI was reinstalled | `--integrate-only` (above) |
| "DeepSeek Harness error: … turn failed" in a reply | The router or model failed the turn | `pct exec <CT> -- journalctl -u 'deepseek-harness-acp@*' -n 60` |
| HTTP 429 or 409 | Four turns already running, or the same conversation busy | Wait for the running turn, or raise `DSH_API_MAX_TURNS` in a `systemctl edit deepseek-harness-api` drop-in |
| Open WebUI cannot reach the connection | The endpoint is down or the firewall changed | `pct exec <CT> -- systemctl status deepseek-harness-api deepseek-harness-acp.socket`; `--reconfigure` repairs both |

## Honcho memory

Hermes and OpenClaw use native Honcho plugins that record every turn and
inject memory without the model acting. DeepSeek has no plugin; it uses
Honcho's MCP server through `@deepseek-ai/dsh-mcp-client` (DeepSeek's route
for third-party memory), so the tools appear as `mcp__honcho__*` and the
model decides when to call them:

- **Its own memory.** A Honcho workspace of DeepSeek's own
  (`deepseek-harness-<CT>`, named by the Honcho gateway for its key), as its
  Open Terminal workspace is: the `user` peer there is what DeepSeek learned;
  Hermes, OpenClaw and Open WebUI users have workspaces of their own. DeepSeek
  writes as peer `deepseek-harness`.
- **Model-driven.** Honcho's MCP instructions and a managed block (between
  `osr-honcho` markers) in the user-global
  `/var/lib/deepseek-harness/home/AGENTS.md` tell the model to look up context,
  open a session and record each exchange; weak tool callers forget.
- **Cost.** Recording adds tool calls every turn and tool definitions to every
  request: give DeepSeek 32768 tokens or more.

With the main installer, select `honcho` with `deepseek-harness`. On an
existing install:

```bash
# Admit DeepSeek in the Honcho firewall (list every agent's IP).
CT_ID=285 ROUTER_CT_ID=280 HONCHO_CLIENT_IPS='192.0.2.82 192.0.2.83 192.0.2.81' \
  bash targets/honcho/provision-lxc.sh --reconfigure
# Turn Honcho on for DeepSeek; CT 285 issues its own key (client deepseek-harness-281).
CT_ID=281 ROUTER_CT_ID=280 HONCHO_URL=http://192.0.2.85:8000 HONCHO_CT_ID=285 \
  bash targets/deepseek-harness/provision-lxc.sh --reconfigure
```

The MCP endpoint `http://<honcho-ip>:3000/mcp` is derived from `HONCHO_URL`
(`HONCHO_MCP_URL` and `HONCHO_API_KEY_FILE` for another Honcho). The
provisioner refuses, before changing anything, if Honcho's firewall does not
admit this CT (and prints the Honcho command); the guest checks the key with an
MCP `initialize` before writing the overlay. The key lives only in
`/etc/deepseek-harness/service.env` (root-only) and the service environment,
read by the overlay with a `!!js` expression. The key is this CT's own client
key for the Honcho gateway, pinned to DeepSeek's own workspace; it is
issued once the run is confirmed and kept by later reconfigures while Honcho
accepts it (a Honcho `--rotate-keys` does not change it). Reconfigures keep
Honcho on; `HONCHO_URL=` removes the MCP entry, key and `AGENTS.md` block and
revokes the key in the Honcho CT.

To verify: ask DeepSeek to remember something unique, watch for an
`mcp__honcho__add_messages_to_session` or `create_conclusions` call, then ask
for it in a new session; Hermes or OpenClaw can recall it once the deriver has
processed it (`journalctl -u honcho-deriver` in the Honcho CT).

## Open Terminal workspace

`OPEN_TERMINAL_URL=http://<terminal-ip>:8000` (offered when a CT tagged
`open-terminal` is on this host) adds an MCP entry `tools-open-terminal`
(`serverName: open_terminal`, so the tools appear as `mcp__open_terminal__*`)
pointing at the gateway's `/mcp`. The provisioner has the terminal CT (found
by its address, or `OPEN_TERMINAL_CT_ID`) issue a client key for
`deepseek-harness-<CT>` and admit this CT in its firewall; the key lives in
`/etc/deepseek-harness/open-terminal-key` and the service environment
(`OSR_OPEN_TERMINAL_KEY`, read by the overlay with a `!!js` expression), and
the guest checks it with an MCP `initialize` before writing the overlay. The
tools act in DeepSeek's own workspace in the terminal CT, separate from every
Open WebUI user and every other agent; DeepSeek's shell tools still run here.
As with the router key, anything DeepSeek runs can read this key; it reaches
only that workspace.

Reconfigures keep the connection, and the key while the terminal accepts it;
`OPEN_TERMINAL_URL=` removes the MCP entry and the key, revokes it in the
terminal and drops the terminal firewall rule (the workspace's files stay).

## Use and recovery

The service binds to the CT's IPv4 address and accepts only that host name (no
`--trusted-host` is set). Each start prints a login URL with a one-time token;
read the newest after every restart or reboot:

```bash
pct exec <CT> -- journalctl -u deepseek-harness.service -b --no-pager | grep 'dsh web:' | tail -n1
```

| What you see | Cause | Fix |
|---|---|---|
| Browser times out | Your address is outside `DSH_ACCESS_CIDR` (`policy_in: DROP`; see `grep dport /etc/pve/firewall/<CT>.fw`), or the service is down (`pct exec <CT> -- systemctl is-active deepseek-harness.service`) | `DSH_ACCESS_CIDR=<your subnet> bash targets/deepseek-harness/provision-lxc.sh --reconfigure` (other settings keep their recorded values); for a stopped service read `journalctl -u deepseek-harness.service -b -n 40` |
| `dsh web authentication required; reopen the URL printed by dsh web.` | Opened without its token, or with one from before a restart | Open the newest URL above |
| Refused when using a host name | Only the CT's IP is trusted | Use `http://<CT IP>:<DSH_PORT>/…` as printed |
| Service `inactive`, empty journal, no `/etc/deepseek-harness/service.env` | The guest install never finished | `CT_ID=<CT> bash targets/deepseek-harness/provision-lxc.sh --reconfigure` and read the failing step |

The Web UI is plain HTTP (the token crosses the LAN). Workspace:
`/var/lib/deepseek-harness/workspace`; profile home:
`/var/lib/deepseek-harness/home`. Tools run as `deepseek-harness` under
DeepSeek's permission preset; releases are root-owned, so the agent cannot
change its own code. Outbound traffic is allowed (npm, agent tools), subject to
DeepSeek's policy.

**Models in the Web UI.** The model picker lists `DSH_MODEL` first (the
default for new sessions), then every other model OSR's `/v1/models`
advertises that its inventory does not report without tool support: `auto`,
the tiers, cloud and FreeLLMAPI models, and discovered models whose tool
support is reported or unknown. Each comes with the window it is served with
(a discovered model: what its servers serve; an alias: the smallest over
every tool-capable model, as for `DSH_MODEL=auto`; a cloud or FreeLLMAPI
model: 65536), and replies are capped at `DSH_MAX_TOKENS` or half that window.
A model served with less than 16384 tokens (32768 with Honcho) is left out,
and the run names it.

The list is fixed when the overlay is written. After OSR gains or loses a
model, run `--reconfigure`: the settings record holds the list's hash, so a
changed list is not "nothing to do". Models added in Settings > Models edit the
profile's own `cordis.patch.yml`, but this target's overlay is applied after it
and replaces whole entries, so such edits do not stick; change the default
with `DSH_MODEL` and a reconfigure. The Open WebUI endpoint (`deepseek-harness`)
always runs `DSH_MODEL`.

**Reconfigure** after a router key rotation, model change or package upgrade,
with the **existing** CT ID:

```bash
ROUTER_CT_ID=280 CT_ID=281 DSH_MODEL=code-model bash targets/deepseek-harness/provision-lxc.sh --reconfigure
```

It refreshes the key and guest files, regenerates the overlay and restarts the
service, touching only a CT with this target's description and firewall rule
(other rules are kept). Settings not given (`DSH_MODEL`,
`DSH_CONTEXT_WINDOW`, `DSH_MAX_TOKENS`, `DSH_VERSION`, `DSH_PORT`, Honcho,
`OPENWEBUI`, `DSH_API_PORT`, `DSH_API_PERMISSIONS`) keep
the values in `/etc/deepseek-harness/settings` from the last completed run (the
run says which); a recorded release is kept too, so set `DSH_VERSION` to move
to the pin. An unchanged rerun with a healthy service does nothing.

**Firewall during reconfigure.** A port change (the Web UI's or the chat
endpoint's) admits both old and new ports until the guest is healthy, then
only the new one. A failed guest run restores
the DeepSeek and router firewall files once the previous service is back; if the
new service is running the new rule stays (the run still fails); if rollback is
incomplete or unreadable, or the run was interrupted (Ctrl-C, closed SSH), both
rules stay. Writes use Proxmox's per-CT lock and a staged replacement; a file
edited during the run is not restored (the run prints where its old content
is).

### Upgrades and rollback

Each release goes into its own `/opt/deepseek-harness/releases/<version>_<time>_<pid>`
beside the running one, with `/opt/deepseek-harness/current` pointing at the
active one, so an npm failure changes nothing. Before an installed CT changes,
the overlay, service env, settings record, keys, unit, `AGENTS.md`,
profiles (`home/profiles/`) and the chat endpoint's files are copied to the root-only
`/var/lib/deepseek-harness-target/rollback/`. If the router or Honcho check
fails or the new release rejects the patch (`--dump-config`), the files are
restored and the service is never restarted. If the new release does not answer
within 90 seconds of the restart, the previous release and files are restored,
restarted and health-checked, and the run says whether it runs again; the
chat endpoint runs again only if it ran before the run (it is checked with
`/healthz` and `/v1/models`, and a failed endpoint rolls back the same way). After
success, the copies and previous release are deleted. Session logs are not
snapshotted: a newer DeepSeek may upgrade sessions it opened beyond what an
older release can read.

**When the rollback does not complete**, the snapshot stays and the next run
refuses to start. In the CT, check `systemctl status deepseek-harness` and its
journal, then restore from `/var/lib/deepseek-harness-target/rollback/`:
`release` names the previous release (point `current` at it); `file.<n>` go
back, in order, to `/etc/deepseek-harness/osr.patch.yml`, `service.env`,
`settings`, `router-api-key`, `honcho-api-key`,
`/etc/systemd/system/deepseek-harness.service`,
`/var/lib/deepseek-harness/home/AGENTS.md`,
`/etc/deepseek-harness/open-terminal-key`, then the chat endpoint's
`acp.patch.yml`, `api.env`, `api-key`, `/usr/local/lib/deepseek-harness-api.py`
and its three units in `/etc/systemd/system/` (an `absent.<n>` marker means it
did not exist); `profiles.tar` unpacks into `/var/lib/deepseek-harness/home`. Run
`systemctl daemon-reload`, restart, and once healthy remove the directory and
reconfigure.

A failed first install keeps its CT and release; reconfigure after fixing the
DNS, model or npm error. A CT from the first version of this target (DeepSeek
directly in `/opt/deepseek-harness`, no settings record) moves to the release
layout on its first reconfigure; pass `DSH_MODEL` and the other settings then.

## Local checks

```bash
bash tests/run-tests.sh deepseek-harness-provision   # helpers, plans, guest dry run, unit, configure.test.mjs (Node 20+)
bash tests/run-tests.sh deepseek-harness-install     # end to end against a fake router and Honcho MCP
bash tests/run-tests.sh deepseek-harness-openai-proxy  # the chat endpoint against a scripted ACP server
bash tests/run-tests.sh deepseek-harness-integration   # registration against a mock Open WebUI
```

The install suite covers fresh install, unchanged rerun, reconfigure, both
rollback paths, npm and patch failures, `latest`, Honcho on and off, the chat
endpoint on, off and rolled back, and the first layout. The proxy suite runs
`openai-proxy.py` against itself as a fake ACP server (`--fake-acp`): new,
continued, regenerated and resumed sessions, streaming, permissions, failures,
cancellation and limits. None needs root or Proxmox.
