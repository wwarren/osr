# Memora memory target

A long-term memory for Open WebUI users and the agent CTs, built on
[Microsoft Memora](https://github.com/microsoft/Memora) (MIT) in its own
CPU-only Debian 13 CT. It extracts facts from text, merges those that update an
older memory, and finds them again by meaning, by word and through cue phrases.
It is outside the chat path: when it is down, chat goes on without it.

**Memories are saved only when a model calls the tool** (or a client uses the
REST API). Nothing records conversations by itself. Honcho does capture agent
conversations; both can run, but then a model has two sets of memory tools.

Choose Memora for lightweight memory across sessions: project facts, TODOs and
architectural decisions. [Compare it with RAG, Mem0, Agentic Memora and Honcho](../../AGENT_MEMORY.md).

The unrelated agentic-box/memora is the [`agentic-memora`](../agentic-memora/README.md) target.

The service is [`services/memora`](../../services/memora/). Memora has no
releases, so `install-target.sh` pins one commit and uses it as a library.

## Install

Select `memora` in the OSR installer, or run this on the Proxmox host from a
full checkout:

```bash
bash targets/memora/provision-lxc.sh --dry-run   # the plan
bash targets/memora/provision-lxc.sh
```

It asks for the CT ID, address, gateway, router CT and chat model, and for an
Open WebUI admin API key. Defaults: 4 cores, 8 GiB RAM, 32 GiB disk. The first
install compiles llama.cpp and downloads a 639 MB embedding model. `--help`
lists every setting.

The chat model comes from OSR. A tier (`MEMORA_MODEL=small`, the default) is
recommended: a usable model is picked at each upgrade or reconfigure. It needs
16384 tokens of context and must answer in JSON, but no tool calling. If the
check fails, try `MEMORA_STRUCTURED_OUTPUT_MODE=json_object`.

The proxy rejects a reported served window below 16384 tokens. If the router
does not know the served window, it accepts a model whose reported maximum is
large enough. This includes Ollama models without `num_ctx` and unloaded LM
Studio models; their actual served window may be smaller. Set the server's
context window explicitly to make this check reliable.

| Port | What | Reached by |
|---|---|---|
| 8095 | MCP at `/mcp`, REST at `/osr/v1`, `/health` | The router and `MEMORA_CLIENT_IPS` (agent CTs) |
| 8765 | Proxy to the router's chat models | Loopback only |
| 8766 | Embedding model (Qwen3-Embedding-0.6B) | Loopback only |

The firewall rules apply only while the Proxmox datacenter firewall is on. If
the router CT has a firewall file, one rule there admits this CT to the router
API (`MEMORA_ROUTER_FIREWALL=false` leaves it alone).

## Who sees what

- Every agent has its own key and its own memory. The CT stores only hashes of
  the keys.
- Open WebUI holds one key and names its signed-in user with each request; each
  user has a separate memory. Whoever holds that key can name any user, so it
  must stay in Open WebUI.
- Every Open WebUI user may use the tools (`Memora Memory`) on a new install.
  `MEMORA_WEBUI_ACCESS=keep` leaves a new connection admin-only until you grant
  it in Admin Settings > External Tools.
- The chat model that extracts facts sees the text. With a cloud model as
  `MEMORA_MODEL`, that text leaves your network.

## Connect agents

```bash
bash targets/memora/connect-agent.sh               # choose from the cluster's agents
bash targets/memora/connect-agent.sh --all
bash targets/memora/connect-agent.sh --disconnect  # memories stay
```

The agent provisioners take `MEMORA_CT_ID=<id>` (`none` disconnects) and keep it
on `--reconfigure`.

## Tools and REST

| MCP tool | REST | |
|---|---|---|
| `memora_remember` | `POST /osr/v1/memories` `{"content"}` | Queues a text; facts appear after the chat model has read it |
| `memora_recall` | `POST /osr/v1/recall` `{"query","limit","deep"}` | `deep` follows related memories with the chat model's help (up to 90 s) |
| `memora_list` | `GET /osr/v1/memories?limit=&offset=` | Newest first |
| `memora_forget` | `DELETE /osr/v1/memories/<id>` | One memory |
| | `GET /osr/v1/jobs/<id>` | What became of a queued text |

A text waits while its model server is down: 10 tries over a few hours, then
the job fails and the text is dropped.

## Manage clients and memories

In the CT (`pct exec <CT> -- memora-clients ...`):

```text
list | workspaces
issue NAME | import-key NAME FILE | revoke NAME
forget NAME                  delete all memories of an agent
forget-user WEBUI_USER_ID    delete those of an Open WebUI user
```

A revoked agent's memories stay until `forget`. Deleting removes them from
search and listing at once, but traces can remain in free database pages and in
Proxmox backups. A merged memory keeps the earlier facts as its history until it
is deleted.

## Upgrade and rollback

`--reconfigure`, or `tools/upgrade-all.sh`, builds the new release beside the
running one, stops the service, copies its data and switches. Everything is put
back unless the models and a round trip through the MCP server pass.

### When a rollback does not complete

`/var/lib/osr-memora-target/rollback` then keeps the previous configuration,
keys and units, and the memories in `data`. Look at
`journalctl -u 'osr-memora*'`; to restore by hand, stop the services, copy
`data` to `/var/lib/osr-memora` and the other files to `/etc/osr-memora` and
`/etc/systemd/system`, then start them. Remove the directory when the service is
healthy.

## Limits

- The similarity thresholds (`MEMORA_QUERY_THRESHOLD`, 0.4, and
  `MEMORA_UPDATE_THRESHOLD`, 0.8) are Memora's own and are not calibrated for
  Qwen3 embeddings. Lower the first if memories are not found.
- 10000 memories per agent or user, 60000 characters per text.
- What is remembered depends on the chat model; a small one misses more.

## Tests

`targets/memora/test-*` need nothing else. The service tests run against the
pinned Memora source and a real Chroma, with fake models:

```bash
python3 -m venv ~/memora-venv
~/memora-venv/bin/pip install --require-hashes --no-deps -r services/memora/requirements.lock
git clone https://github.com/microsoft/Memora.git ~/memora   # check out memora_commit from install-target.sh
MEMORA_PYTHON=~/memora-venv/bin/python MEMORA_SOURCE=~/memora/src bash tests/run-tests.sh memora-service
```
