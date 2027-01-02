# Agentic Memora memory target

[agentic-box/memora](https://github.com/agentic-box/memora) (MIT) gives Open
WebUI users and the agent CTs a long-term memory of notes: tagged and typed,
linked to each other, with to-dos, issues and whole documents, found again by
word and by meaning. It runs in its own CPU-only Debian 13 CT, outside the chat
path: when it is down, chat goes on without it.

**This is not [Microsoft Memora](https://github.com/microsoft/Memora)**, which is
the [`memora`](../memora/README.md) target. The two projects only share a name.
Here everything is called `agentic-memora`, and both targets can be installed.

Memories are saved only when a model or a client asks for it. Choose Agentic
Memora for a working notebook of an agent: decisions, open to-dos and issues,
and documents to return to.
[Compare it with RAG, Memora, Mem0 and Honcho](../../AGENT_MEMORY.md).

The CT runs the pinned release v0.5.7.21, with one SQLite database per user and
agent. Of the project's other parts, its graph page, administration API, cloud
storage, file import and export, and background maintenance are not offered.

## Install

Select `agentic-memora` in the OSR installer, or run this on the Proxmox host
from a full checkout:

```bash
bash targets/agentic-memora/provision-lxc.sh --dry-run   # the plan
bash targets/agentic-memora/provision-lxc.sh
```

It asks for the CT ID, address, gateway and router CT, the chat model, and an
Open WebUI admin API key. Defaults: 4 cores, 8 GiB RAM, 32 GiB disk. The first
install compiles llama.cpp and downloads a 639 MB embedding model. It finishes
only after a memory was stored, found and deleted through the real services.
`--help` lists every setting.

| Port | What | Admitted |
|---|---|---|
| 8096 | Gateway: MCP at `/mcp`, REST, `/health` | The router and `AGENTIC_MEMORA_CLIENT_IPS` (agent CTs) |
| 8010, 8765, 8766 | Memora's server, chat proxy, embedding model | Loopback only |

The CT firewall rules apply only while the Proxmox datacenter firewall is on;
the provisioner says so when it is off.

### Settings

Set them as environment variables. A `--reconfigure` keeps what is not set; set
and empty returns to the default.

| Variable | Default | |
|---|---|---|
| `AGENTIC_MEMORA_MODEL` | `small` | The chat model that compares new facts with the known ones: a router tier or a model name. It must produce JSON (tested during install) and needs a context window of 16384 tokens; tool support is not needed |
| `AGENTIC_MEMORA_CLIENT_IPS` | none | Agent CT addresses admitted to the gateway; `auto` adds every agent CT in the cluster. An address alone gives no access: each agent also needs a key |
| `AGENTIC_MEMORA_WEBUI_ACCESS` | `all` | `keep`: a new Open WebUI connection is admin-only until you grant it there, and an existing one is left as it is |
| `AGENTIC_MEMORA_SKIP_CHAT_PROBE` | `false` | `true`: do not test the model |
| `AGENTIC_MEMORA_ROUTER_FIREWALL` | `true` | `false`: do not admit this CT in the router CT's firewall |

A tier is resolved to a model during install and `--reconfigure`. The chat
proxy asks the router's inventory for that model and sends requests directly to
its host, as Honcho's does. Run `--reconfigure` after changing the tiers, or
after a router or model server key was replaced.

The proxy rejects a reported served window below 16384 tokens. If the router
does not know the served window, it accepts a model whose reported maximum is
large enough. This includes Ollama models without `num_ctx` and unloaded LM
Studio models; their actual served window may be smaller. Set the server's
context window explicitly to make this check reliable.

The embedding model is fixed: vectors of another model could not be compared
with the stored ones. It is Qwen3-Embedding-0.6B, like the other memory
targets'. Memora's own similarity limits were tuned for bge-m3, so what it calls
similar or a duplicate may differ from its documentation.

## Whose memory it is

- Each agent has its own key and a database of its own. Agents share one only
  when an administrator gives them the same scope.
- Every Open WebUI user has a database of their own. Open WebUI holds one key
  and sends the signed-in user's ID with each request. Whoever has that key can
  name any user, so it must stay in Open WebUI.
- The gateway picks the database from the key. No tool argument names another
  one.
- Memora can copy an image file named in a memory's metadata into the memory.
  In a CT with many users' databases that would read any of them, so image files
  are refused here; web addresses of images are kept as addresses.
- The CT keeps only SHA-256 hashes of the agents' keys.

An administrator of the CT can read everything; memories are not encrypted.

## Open WebUI

The tools appear as **Agentic Memora** for all users and are switched on for new
chats with models that support tool calling
([Open WebUI tools per model](../../INFERENCE_TARGETS.md#open-webui-tools-per-model)).
The 18 tool descriptions take about 7000 tokens of every chat that has them on,
so models served with less than 32768 tokens of context are left alone. In any
chat, **+** > **Tools** switches the tools on or off.

A model decides when to use them; "remember that …" and "what do you know
about …" make it do so.

## Agents

At the end of an install at a terminal, the provisioner lists the agent CTs in
the cluster and asks which to connect. Later, on any Proxmox node:

```bash
bash targets/agentic-memora/connect-agent.sh                # pick from a list
bash targets/agentic-memora/connect-agent.sh --all          # every running agent not connected yet
bash targets/agentic-memora/connect-agent.sh --disconnect   # pick which to disconnect
```

It admits the agent's address, issues its key, adds the `osr_agentic_memora` MCP
server (`osr-agentic-memora` in OpenClaw) to its configuration and checks the
connection from inside the agent CT. The provisioners of Hermes, OpenClaw,
OpenCode, Pithagoras, Vibe and DeepSeek Harness do the same when given `AGENTIC_MEMORA_CT_ID`.
Disconnecting revokes the key and keeps the memories.

## Tools and REST API

| Tool | |
|---|---|
| `memory_absorb` | Stores facts, and merges each with what is known: new, a duplicate, or newer than an old memory. The only tool that needs the chat model |
| `memory_create` | One note, word for word, with tags and metadata |
| `memory_create_todo`, `memory_create_issue`, `memory_create_section` | A to-do, an issue, a heading to file notes under |
| `memory_update`, `memory_delete` | Corrects or deletes one memory |
| `memory_hybrid_search`, `memory_semantic_search` | Finds by word and meaning, or by meaning |
| `memory_context` | Gathers what matters for a task |
| `memory_get`, `memory_list_compact`, `memory_stats` | Reads one memory, lists them, counts them |
| `memory_link`, `memory_related` | Links two memories, follows links |
| `memory_store_document`, `memory_get_document`, `memory_delete_document` | A long text, stored in searchable parts |

If the chat model fails, `memory_absorb` still stores the facts, without
comparing them. It takes at most 24000 bytes of facts at once; keep longer texts
as a document. When `memory_absorb` or `memory_store_document` is not done after
45 seconds, it answers that it is still being worked on and finishes in the
background. A failure after that is only in the gateway's journal.

For your own scripts, issue a key in the Agentic Memora CT and use it from an
admitted address. `GET /tools` lists the tools and their arguments; `POST
/tools/NAME` calls one:

```bash
umask 077
printf 'Authorization: Bearer %s\n' "$(agentic-memora-clients issue my-script)" > ~/memora-auth
curl -H @$HOME/memora-auth http://127.0.0.1:8096/tools
curl -H @$HOME/memora-auth http://127.0.0.1:8096/tools/memory_create \
  -d '{"content": "The backup runs at 02:00.", "tags": ["ops"]}'
curl -H @$HOME/memora-auth http://127.0.0.1:8096/tools/memory_hybrid_search -d '{"query": "When is the backup?"}'
curl -H @$HOME/memora-auth http://127.0.0.1:8096/osr/v1/whoami
```

A request takes at most 1 MiB. Requests from web pages are refused.

## Keys and scopes

In the CT, as root:

```bash
agentic-memora-clients list
agentic-memora-clients users                             # Open WebUI users: scope, user ID
agentic-memora-clients issue hermes-282                  # a new key, printed once
agentic-memora-clients issue hermes-282 --scope team     # a database several clients can share
agentic-memora-clients revoke hermes-282                 # its memories stay
```

A scope is one database, `/var/lib/agentic-memora/stores/SCOPE.db`. To delete
everything of one, for example of a user who left, delete its files:

```bash
systemctl stop agentic-memora-server
rm -f /var/lib/agentic-memora/stores/SCOPE.db /var/lib/agentic-memora/stores/SCOPE.db-wal /var/lib/agentic-memora/stores/SCOPE.db-shm
systemctl start agentic-memora-server
```

After `memory_delete`, Memora keeps a hash of the text, not the text, so that
`memory_absorb` does not bring the same fact back. A fact that
`memory_absorb` replaced by a newer one stays as an older version.

## Upgrade, rollback and backup

`tools/upgrade-all.sh` includes the target. By hand:

```bash
CT_ID=290 bash targets/agentic-memora/provision-lxc.sh --reconfigure
CT_ID=290 bash targets/agentic-memora/provision-lxc.sh --reconfigure --rotate-keys   # also the internal and Open WebUI's keys
```

The new release is built while the old one runs. Then the services stop and the
databases are copied. If a step or the final check fails, all of it is put back.
The copy needs as much free space as the databases take. With nothing to change,
the installer says so and leaves the services alone.

Back up the CT, or `/etc/agentic-memora-target`,
`/var/lib/agentic-memora/stores` and `/var/lib/agentic-memora-gateway/users`
while the services are stopped.

### When a rollback does not complete

The run says so and keeps `/var/lib/agentic-memora-target/rollback` with the
previous configuration, keys and units and, when they were already copied, the
databases in `stores`; later runs stop there. Look at
`journalctl -u 'agentic-memora-*'`. To restore the databases by hand, only if
`rollback/stores` exists:

```bash
systemctl stop agentic-memora-gateway agentic-memora-server agentic-memora-proxy agentic-memora-embedding
mv /var/lib/agentic-memora/stores /var/lib/agentic-memora/stores.failed
cp -a /var/lib/agentic-memora-target/rollback/stores /var/lib/agentic-memora/stores
```

Copy the configuration files back to `/etc/agentic-memora-target` and the units
to `/etc/systemd/system`. `/opt/agentic-memora/current` must point to the
previous release in `/opt/agentic-memora/releases`. Run `systemctl
daemon-reload`, start the services, and remove the rollback directory once
`curl http://127.0.0.1:8096/health` answers `ok`.

## Troubleshooting

| Sign | Look at |
|---|---|
| Open WebUI shows no Agentic Memora tools | `bash tools/webui-model-tools.sh --dry-run`; the connection under Admin Settings > External Tools. A model served with less than 32768 tokens is skipped |
| Facts are stored but never merged | `journalctl -u agentic-memora-server -u agentic-memora-proxy`: the chat model is down, or its answers are not JSON. Try another `AGENTIC_MEMORA_MODEL` |
| A deleted fact is not stored again | `memory_absorb` skips it on purpose; use `memory_create` |
| 401 | The key was revoked or replaced: run `connect-agent.sh` again, or `--reconfigure` for Open WebUI |
| Connection times out | The address is not in `AGENTIC_MEMORA_CLIENT_IPS` |
| `/health` answers 503 | `systemctl status 'agentic-memora-*'` |

## Tests

`agentic-memora-provision`, `agentic-memora-install`,
`agentic-memora-integration`, `agentic-memora-gateway`, `agentic-memora-proxy`,
`agentic-memora-connector` and `agentic-memora-agent-connection` run with the
others. CI also runs the pinned release with fake models. To do that yourself,
use a Python 3.13 venv with this target's packages and a checkout of the pinned
commit:

```bash
python3.13 -m venv .venv-agentic-memora
.venv-agentic-memora/bin/pip install --require-hashes --no-deps -r targets/agentic-memora/requirements.lock
.venv-agentic-memora/bin/python targets/agentic-memora/test-pinned-upstream.py /path/to/agentic-box-memora
```

To move the pin, change `memora_ref` and `memora_commit` in `install-target.sh`,
compare `requirements.in` with the dependencies in its `pyproject.toml`, make
`requirements.lock` again with the command at its top, and run that test.
