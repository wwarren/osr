# Mem0 memory target

[Mem0](https://github.com/mem0ai/mem0) gives Open WebUI users and the agent CTs
a long-term memory. A chat model picks facts out of what it is told, an
embedding model makes them searchable by meaning, and they are offered as MCP
tools and a REST API. It runs in its own CPU-only Debian 13 CT, outside the chat
path: when it is down, chat goes on without it.

This is Mem0's self-hosted server at the pinned release v2.2.1, on PostgreSQL
with pgvector. Its dashboard is not installed and its usage reports are off.

[Honcho](../honcho/README.md) also keeps memories. Honcho builds a picture of a
person from whole conversations; Mem0 keeps a list of separate facts that can be
read, corrected and deleted one by one. Both can run, but a model then has two
sets of memory tools to choose from.

Choose Mem0 for simple fact recall across sessions, or for an add and search API
behind your own agent pipelines. [Compare it with RAG, Memora and Honcho](../../INFERENCE_TARGETS.md#choosing-a-memory-or-knowledge-target).

## Install

Select `mem0` in the OSR installer, or run this on the Proxmox host from a full
checkout:

```bash
bash targets/mem0/provision-lxc.sh --dry-run   # the plan
bash targets/mem0/provision-lxc.sh
```

It asks for the CT ID, address, gateway and router CT, the chat model, and an
Open WebUI admin API key. Defaults: 4 cores, 8 GiB RAM, 32 GiB disk. The first
install compiles llama.cpp and downloads a 639 MB embedding model. It finishes
only after a memory was stored, found and deleted through the real services.
`--help` lists every setting.

| Port | What | Admitted |
|---|---|---|
| 8888 | Gateway: MCP at `/mcp`, REST, `/health` | The router and `MEM0_CLIENT_IPS` (agent CTs) |
| 8010, 8765, 8766, 5432 | Mem0's server, chat proxy, embedding model, PostgreSQL | Loopback only |

The CT firewall rules apply only while the Proxmox datacenter firewall is on;
the provisioner says so when it is off.

### Settings

Set them as environment variables. A `--reconfigure` keeps what is not set; set
and empty returns to the default.

| Variable | Default | |
|---|---|---|
| `MEM0_MODEL` | `fast` | The chat model that picks out facts: a router tier or a model name. It must produce JSON (tested during install) and needs a context window of 32768 tokens; tool support is not needed |
| `MEM0_CLIENT_IPS` | none | Agent CT addresses admitted to the gateway; `auto` adds every agent CT in the cluster. An address alone gives no access: each agent also needs a key |
| `MEM0_WEBUI_ACCESS` | `all` | `keep`: a new Open WebUI connection is admin-only until you grant it there, and an existing one is left as it is |
| `MEM0_SKIP_CHAT_PROBE` | `false` | `true`: do not test the model |
| `MEM0_ROUTER_FIREWALL` | `true` | `false`: do not admit this CT in the router CT's firewall |

A tier is resolved to a model during install and `--reconfigure`. The chat
proxy asks the router's inventory for that model and sends requests directly to
its host, as Honcho's does. Run `--reconfigure` after changing the tiers, or
after a router or model server key was replaced.

The proxy rejects a reported served window below 32768 tokens. If the router
does not know the served window, it accepts a model whose reported maximum is
large enough. This includes Ollama models without `num_ctx` and unloaded LM
Studio models; their actual served window may be smaller. Set the server's
context window explicitly to make this check reliable.

The embedding model is fixed: vectors of another model could not be compared
with the stored ones.

## Whose memory it is

- Each agent has its own key and one memory of its own. Agents share a memory
  only when an administrator gives them the same scope.
- Every Open WebUI user has a memory of their own. Open WebUI holds one key and
  sends the signed-in user's ID with each request. Whoever has that key can name
  any user, so it must stay in Open WebUI.
- The gateway sets the scope from the key and refuses requests that name
  another one. A memory's ID from another scope is answered as not found.
- The CT keeps only SHA-256 hashes of the agents' keys.

An administrator of the CT can read everything; memories are not encrypted.

## Open WebUI

The tools appear as **Mem0 Memory** for all users and are switched on for new
chats with models that support tool calling
([Open WebUI tools per model](../../INFERENCE_TARGETS.md#open-webui-tools-per-model)).
In any chat, **+** > **Tools** switches them on or off. A model decides when to
use them; "remember that …" and "what do you know about …" make it do so.

## Agents

At the end of an install at a terminal, the provisioner lists the agent CTs in
the cluster and asks which to connect. Later, on any Proxmox node:

```bash
bash targets/mem0/connect-agent.sh                # pick from a list
bash targets/mem0/connect-agent.sh --all          # every running agent not connected yet
bash targets/mem0/connect-agent.sh --disconnect   # pick which to disconnect
```

It admits the agent's address, issues its key, adds the `osr_mem0` MCP server
(`osr-mem0` in OpenClaw) to its configuration and checks the connection from
inside the agent CT. The provisioners of Hermes, OpenClaw, OpenCode and DeepSeek
Harness do the same when given `MEM0_CT_ID`. Disconnecting revokes the key and
keeps the memories.

## Tools and REST API

| MCP tool | REST | |
|---|---|---|
| `add_memory` | `POST /memories` | Picks the facts out of a text; `infer: false` keeps it word for word |
| `search_memories` | `POST /search` | Closest memories first; `filters` match metadata |
| `get_memories` | `GET /memories?top_k=100` | |
| `get_memory` | `GET /memories/ID` | |
| | `GET /memories/ID/history` | Earlier texts of a memory |
| `update_memory` | `PUT /memories/ID` | |
| `delete_memory` | `DELETE /memories/ID` | |
| `delete_all_memories` | `DELETE /memories` | The tool needs `confirm: true` |

Picking out facts takes one chat model request. If `add_memory` has no result
after 45 seconds, it answers that the memory is still being stored and finishes
in the background. A failure after that is only in the gateway's journal. The
REST call waits for the result.

A request takes at most 40000 characters of text.

For your own scripts, issue a key in the Mem0 CT and use it from an admitted
address:

```bash
umask 077
printf 'Authorization: Bearer %s\n' "$(mem0-clients issue my-script)" > ~/mem0-auth
curl -H @$HOME/mem0-auth http://127.0.0.1:8888/memories \
  -d '{"messages": [{"role": "user", "content": "The backup runs at 02:00."}]}'
curl -H @$HOME/mem0-auth http://127.0.0.1:8888/search -d '{"query": "When is the backup?"}'
curl -H @$HOME/mem0-auth http://127.0.0.1:8888/osr/v1/whoami
```

These are the paths of Mem0's own server, but the gateway takes
no `agent_id` or `run_id`.

## Keys and scopes

In the CT, as root:

```bash
mem0-clients list
mem0-clients users                                  # Open WebUI users: scope, user ID
mem0-clients issue hermes-282                       # a new key, printed once
mem0-clients issue hermes-282 --scope team          # a memory several clients can share
mem0-clients revoke hermes-282                      # its memories stay
```

To delete everything of one scope, for example of a user who left, ask Mem0's
server directly. It takes any scope, with the administrator key:

```bash
umask 077; printf 'X-API-Key: %s\n' "$(cat /etc/mem0-target/admin-api-key)" > ~/mem0-admin
curl -H @$HOME/mem0-admin -X DELETE "http://127.0.0.1:8010/memories?user_id=SCOPE"
```

Mem0 also keeps a history of changes in `/var/lib/mem0/history.db`. Deleting
one memory leaves its text there. Deleting a whole scope removes the recent
messages Mem0 kept for it, but not the change history either.

## Upgrade, rollback and backup

`tools/upgrade-all.sh` includes the target. By hand:

```bash
CT_ID=289 bash targets/mem0/provision-lxc.sh --reconfigure
CT_ID=289 bash targets/mem0/provision-lxc.sh --reconfigure --rotate-keys   # also Mem0's internal and Open WebUI's keys
```

The new release is built while the old one runs. Then the services stop, the
database is dumped and `history.db` copied, and the migrations run. If a step
or the final check fails, all of it is put back. With nothing to change, the
installer says so and leaves the services alone.

Back up the CT, or in it `pg_dump -Fc mem0` (as `postgres`), `/etc/mem0-target`
and `/var/lib/mem0/history.db`.

### When a rollback does not complete

The run says so and keeps `/var/lib/mem0-target/rollback` with the previous
configuration, keys and units and, when the database was already dumped,
`mem0.dump` and `history.db`; later runs stop there. Look at
`journalctl -u 'mem0-*'`. To restore the data by hand:

```bash
systemctl stop mem0-gateway mem0-api mem0-proxy mem0-embedding
cd / && runuser -u postgres -- dropdb --if-exists --force mem0
runuser -u postgres -- createdb --encoding=UTF8 --template=template0 --owner=mem0 mem0
runuser -u postgres -- psql -c 'REVOKE ALL ON DATABASE mem0 FROM PUBLIC'
runuser -u postgres -- pg_restore -d mem0 < /var/lib/mem0-target/rollback/mem0.dump
cp -a /var/lib/mem0-target/rollback/history.db* /var/lib/mem0/
```

Copy the configuration files back to `/etc/mem0-target` and the units to
`/etc/systemd/system`, run `systemctl daemon-reload`, start the services, and
remove the directory once `curl http://127.0.0.1:8888/health` answers `ok`.

## Troubleshooting

| Sign | Look at |
|---|---|
| Open WebUI shows no Mem0 tools | `bash tools/webui-model-tools.sh --dry-run`; the connection under Admin Settings > External Tools |
| Nothing is remembered | `journalctl -u mem0-api -u mem0-proxy`: the chat model is down, or its answers are not JSON. Try another `MEM0_MODEL` |
| 401 | The key was revoked or replaced: run `connect-agent.sh` again, or `--reconfigure` for Open WebUI |
| Connection times out | The address is not in `MEM0_CLIENT_IPS` |
| `/health` answers 503 | `systemctl status 'mem0-*' postgresql` |

## Tests

`mem0-provision`, `mem0-install`, `mem0-integration`, `mem0-gateway`,
`mem0-proxy`, `mem0-connector` and `mem0-agent-connection` run with the others.
CI also runs the pinned Mem0 on a real PostgreSQL 17 with fake models. To do
that yourself, use a venv with this target's packages and a checkout of the
pinned commit:

```bash
python3 -m venv .venv-mem0
.venv-mem0/bin/pip install --require-hashes --no-deps -r targets/mem0/requirements.lock
MEM0_TEST_PG_BIN=/usr/lib/postgresql/17/bin .venv-mem0/bin/python targets/mem0/test-pinned-upstream.py /path/to/mem0
```

To move the pin, change `mem0_ref` and `mem0_commit` in `install-target.sh` and
`mem0ai` in `requirements.in`, make `requirements.lock` again with the command
at its top, and run that test.
