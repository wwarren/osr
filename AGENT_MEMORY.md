# Agent memory and knowledge

Five optional targets give Open WebUI users and the agents (Hermes, OpenClaw,
OpenCode, Pithagoras, Vibe and DeepSeek Harness) something to look things up in:

- **[RAG](targets/rag-mcp/README.md)** searches documents you give it.
- **[Memora](targets/memora/README.md)**, **[Agentic Memora](targets/agentic-memora/README.md)**,
  **[Mem0](targets/mem0/README.md)** and **[Honcho](targets/honcho/README.md)**
  remember what comes up in conversations.

Each runs in its own CPU-only Debian 13 CT, with its own embedding model, outside
the chat path: when one is down, chat goes on without it. This page helps you
choose and connect them. Each target's guide has its settings, commands and
recovery steps.

## Which one to choose

| Choose | When you want | Keep in mind |
|---|---|---|
| RAG | A knowledge base of documentation, code repositories, PDFs or web pages, not conversational memory | Needs no chat model: indexing and search use no LLM tokens. It does not learn from chats |
| Memora | Lightweight memory across sessions for MCP agents: project facts, TODOs and architectural decisions | One service with an embedded database. Newer facts are merged into older ones, which stay as history |
| Agentic Memora | An agent's working notebook: tagged notes that link to each other, to-dos, issues and long documents | One database per user or agent. Notes are kept word for word; only `memory_absorb` uses the chat model. Its 18 tools take about 7000 tokens of context |
| Mem0 | Simple fact recall across sessions, or a plain add and search API for your own Python or TypeScript agent pipelines (LangGraph, CrewAI, AutoGen, Vercel AI SDK) | Facts can be read, corrected and deleted one by one. Adding uses the chat model unless `infer` is `false` |
| Honcho | Memory for several agents or harnesses that infers unstated preferences, resolves contradictions over long periods and supplies compact, already summarized context | The heaviest on your model servers: it keeps using a chat model in the background |

RAG goes well with any one memory target. Several memory targets can run
together, but a model then has several sets of memory tools to choose from.

Two unrelated projects are called Memora. "Memora" here is always
[Microsoft Memora](https://github.com/microsoft/Memora) (`memora`), and "Agentic
Memora" is [agentic-box/memora](https://github.com/agentic-box/memora)
(`agentic-memora`), without its graph page.

## Comparison

| | RAG | Memora | Agentic Memora | Mem0 | Honcho |
|---|---|---|---|---|---|
| Installer name | `rag-mcp` | `memora` | `agentic-memora` | `mem0` | `honcho` |
| Stores | Documents, in searchable parts | Facts, with their history | Linked notes, to-dos, issues and documents | Separate facts | Conversations, and what it concludes from them |
| Saved by | Uploads, synchronized sources, and users saving their own files or text | A model or client that asks | A model or client that asks | A model or client that asks | The agents' memory plugins, or a model or client that asks |
| Chat model | None | JSON output, 16384 tokens of context | JSON output, 16384 tokens of context | JSON output, 32768 tokens of context | Tool calling, JSON output, 32768 tokens of context by default |
| Chat model is used | Never | To extract and merge facts, and for `deep` recall | To compare new facts with the known ones (`memory_absorb`) | To extract facts | For every batch of new messages, for answers, and for consolidation in the background ("dreams") |
| Database | PostgreSQL with pgvector | Chroma and SQLite | SQLite, one file per user or agent | PostgreSQL with pgvector | PostgreSQL with pgvector |
| Default size | 4 cores, 8 GiB RAM, 64 GiB disk | 4 cores, 8 GiB RAM, 32 GiB disk | 4 cores, 8 GiB RAM, 32 GiB disk | 4 cores, 8 GiB RAM, 32 GiB disk | 4 cores, 8 GiB RAM, 48 GiB disk |
| Ports for clients | 8091 (MCP), 8090 (REST, administrators) | 8095 (MCP and REST) | 8096 (MCP and REST) | 8888 (MCP and REST) | 3000 (MCP), 8000 (API) |
| In Open WebUI | RAG Memory | Memora Memory | Agentic Memora | Mem0 Memory | Honcho Memory |

**The context must really be served.** A memory target refuses a model whose
server reports a smaller window in use than the target needs, even when the model
supports more. If the server does not report it (Ollama models without `num_ctx`,
unloaded LM Studio models), the model's maximum counts, and the real window may be
too small. Set the context window on the server explicitly. With
`HONCHO_CONTEXT_TOKENS=auto`, Honcho needs a model that supports 32768 tokens but
fits its budgets to the window served, down to 8192
([details](targets/honcho/README.md#auto-budgets-follow-the-served-window)).

## Install

Select the targets in the [OSR installer](INSTALLATION.md#install), or run a
provisioner on the Proxmox host from a full checkout. For Mem0, for example (the
others are in `targets/rag-mcp`, `targets/memora`, `targets/agentic-memora` and
`targets/honcho`):

```bash
bash targets/mem0/provision-lxc.sh --dry-run   # the plan
bash targets/mem0/provision-lxc.sh
```

You need an Open WebUI admin API key, and for the four memory targets a chat
model that meets the needs above. The default model, the `small` tier, is
resolved to a suitable model at install and on every reconfigure.

## Open WebUI

A new install gives every Open WebUI user the tools, and each user a memory (or
private RAG collection) of their own. Set `RAG_WEBUI_ACCESS`,
`MEMORA_WEBUI_ACCESS`, `AGENTIC_MEMORA_WEBUI_ACCESS`, `MEM0_WEBUI_ACCESS` or
`HONCHO_WEBUI_ACCESS` to `keep` to leave a new connection to administrators until you grant it.

The tools are switched on for new chats with models that support tool calling
([Open WebUI tools per model](INFERENCE_TARGETS.md#open-webui-tools-per-model)).
A model decides when to use them; none of the targets records every Open WebUI
chat by itself. "Remember that …" makes a model save something.

## Connect agents

The OSR installer connects the agents selected in the same run. Later, on any
Proxmox node, as root, use the target's `connect-agent.sh`. For Mem0:

```bash
bash targets/mem0/connect-agent.sh                # choose from a list
bash targets/mem0/connect-agent.sh --all          # every running agent not connected yet
bash targets/mem0/connect-agent.sh --disconnect   # what is stored stays
```

The agent provisioners also take `RAG_CT_ID`, `MEMORA_CT_ID`,
`AGENTIC_MEMORA_CT_ID`, `MEM0_CT_ID`, and `HONCHO_URL` with `HONCHO_CT_ID`.
Pithagoras's and Vibe's find these targets by their tags and connect them without
asking ([Pithagoras](targets/pithagoras/README.md#services-it-finds),
[Vibe](targets/vibe/README.md#services-it-finds)).

RAG, Memora, Agentic Memora and Mem0 reach every agent as MCP tools. Honcho reaches Hermes,
OpenClaw and OpenCode through their memory plugins, which capture conversations,
and DeepSeek Harness, Pithagoras and Vibe through MCP tools.

## Who sees what

- **Each agent has its own key** and, in the memory targets, a memory of its own.
  In RAG it reads only the collections granted to it, and adds documents to the
  shared one with a second key (`RAG_AGENT_UPLOAD=false`: none).
- **Open WebUI holds one key per target** and names the signed-in user with each
  request. Whoever has that key can name any user, so it must stay in Open WebUI.
- **An administrator of the CT can read everything** in it.
- **The chat model sees the text** it extracts or compares facts from, so choose one you
  trust with it.

### Share between agents

Agents share nothing by default, in Honcho too. To share on purpose:

| Target | How |
|---|---|
| RAG | Grant several agents the same collection ([Who sees what](targets/rag-mcp/README.md#who-sees-what)) |
| Mem0 | Issue their keys for one scope ([Keys and scopes](targets/mem0/README.md#keys-and-scopes)) |
| Agentic Memora | Issue their keys for one scope ([Keys and scopes](targets/agentic-memora/README.md#keys-and-scopes)) |
| Honcho | Issue their keys for one workspace ([Memory per user and client keys](targets/honcho/README.md#memory-per-user-and-client-keys)) |
| Memora | Not offered: every agent keeps a memory of its own |

For messages between agents rather than memory, see
[agent coordination](AGENT_COORDINATION.md).

## Manage and upgrade

Each CT has a command for its clients and their keys: `rag-clients`,
`memora-clients`, `agentic-memora-clients`, `mem0-clients` and `honcho-clients`. Revoking a key keeps what
was stored; the target guides say how to delete it.

`tools/upgrade-all.sh` upgrades all five, as does a provisioner's
`--reconfigure`. A failed upgrade puts the previous release and data back. See
[Updating](UPDATING.md).

The embedding model is part of the stored data. Memora, Agentic Memora, Mem0
and Honcho keep theirs; RAG can use another, but its documents must then be added again.

## More detail

| Target | Guide | Design |
|---|---|---|
| RAG | [Guide](targets/rag-mcp/README.md) | [RAG architecture](RAG_ARCHITECTURE.md), [§17.11](ARCHITECTURE.md#1711-rag-document-retrieval-targetsrag-mcp) |
| Memora | [Guide](targets/memora/README.md) | [§17.12](ARCHITECTURE.md#1712-memora-memory-targetsmemora) |
| Mem0 | [Guide](targets/mem0/README.md) | [§17.13](ARCHITECTURE.md#1713-mem0-memory-targetsmem0) |
| Agentic Memora | [Guide](targets/agentic-memora/README.md) | [§17.14](ARCHITECTURE.md#1714-agentic-memora-memory-targetsagentic-memora) |
| Honcho | [Guide](targets/honcho/README.md) | [§17.5](ARCHITECTURE.md#175-honcho-memory-targetshoncho) |
