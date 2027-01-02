# RAG MCP target

Searches your documents from Open WebUI and the agent CTs. It keeps an index of
uploaded files, Git/Gitea repositories, a directory and web pages in its own
CPU-only Debian 13 CT, and offers it as a REST API and as MCP tools. The tools
only read, except that a signed-in Open WebUI user can save text and attached
files to their own collection. An agent adds documents through the REST API,
with [a second key](#documents-added-by-an-agent).
It is outside the chat path: when it is down, chat goes on without it.

Choose RAG for a knowledge base of documents, not for remembering conversations.
[Compare it with Memora, Mem0, Agentic Memora and Honcho](../../AGENT_MEMORY.md).

The design, field definitions and contracts are in
[RAG_ARCHITECTURE.md](../../RAG_ARCHITECTURE.md); the application is
[`services/rag`](../../services/rag/).

## Install

Select `rag-mcp` in the OSR installer, or run this on the Proxmox host from a
full checkout:

```bash
bash targets/rag-mcp/provision-lxc.sh --dry-run   # the plan
bash targets/rag-mcp/provision-lxc.sh
```

It asks for the CT ID, address, gateway and router CT, and for an Open WebUI
admin API key. Defaults: 4 cores, 8 GiB RAM, 64 GiB disk. The first install
compiles llama.cpp and downloads a 639 MB embedding model. It finishes only
after a check through the real ports: a document is ingested, found and cited,
an MCP session opens, and the Open WebUI key is refused a collection it has no
grant for. `--help` lists every setting.

| Port | What | Admitted by the CT firewall |
|---|---|---|
| 8090 | REST API | The router, `RAG_ADMIN_CIDRS` and agent CTs with an upload key |
| 8091 | Gateway: MCP at `/mcp`, users' own files | The router and `RAG_CLIENT_IPS` (agent CTs) |
| 8092, 8766, 5432 | MCP server, embedding model, PostgreSQL | Loopback only |

The provisioner finds agent CTs (tagged `hermes`, `openclaw`,
`deepseek-harness`, `opencode`, `pithagoras` or `vibe`) on every node of the cluster and offers their
addresses for `RAG_CLIENT_IPS`. A `--reconfigure` at a terminal asks when one is
not admitted yet. Unattended runs and upgrades change the list only when told:
`RAG_CLIENT_IPS=auto` adds every agent CT found. An address alone gives no
access; each agent also needs its key (see below).

A new CT admits the network of its own `IP_CIDR` to the REST API (the OSR
installer passes `API_ALLOW_CIDR` instead when it is set). Set
`RAG_ADMIN_CIDRS` to choose other networks, or set it empty (`none` at the
prompt) for the router only. The API still needs a key. A `--reconfigure` keeps
the networks already admitted.

The rules apply only while the Proxmox datacenter firewall is on; the
provisioner says so when it is off.

## Who sees what

- Every agent has its own key and principal. It reads only collections granted
  to it. The CT stores only hashes of the keys.
- Every agent also gets an upload key, a separate client named
  `<agent>-<CT>-upload` that may write to the first collection. The MCP gateway
  refuses it, and the REST API refuses the agent's MCP key.
- Open WebUI holds one transport key, but sends its signed-in user's ID with
  each request. The gateway derives a separate principal and private collection
  for each user. MCP sessions are bound to that user. The transport key must
  stay in Open WebUI; its holder can assert any user ID.
- Every Open WebUI user may use the tools (`RAG Memory`) on a new install.
  `RAG_WEBUI_ACCESS=keep` leaves a new connection admin-only until you grant it
  in Admin Settings > External Tools, and leaves an existing one as it is. The
  choice is recorded for later upgrades. To open an existing admin-only install,
  run `--reconfigure` once with `RAG_WEBUI_ACCESS=all`.
- The tools are also switched on, for new chats, with the models that support
  tool calling (see
  [Open WebUI tools per model](../../INFERENCE_TARGETS.md#open-webui-tools-per-model)).
  In any chat, **+** > **Tools** switches them on or off.
- The first collection, `shared`, is readable by the `openwebui-users` group.
  Grant other shared collections to this group through the collection API.
  Upgrading a former shared `openwebui` client moves the first collection's
  direct grant to this group. Other old grants and document group memberships
  need administrator review before being assigned to individual users.
- A user's private collection is made by the first call that needs it: the
  user's first use of the tools, an administrator's upload to it, or
  `rag-clients user-collection`. Its owner and administrators can read and
  write it; no other user can.

## Users' own documents

### Files

A user attaches PDF, `.docx`, text, Markdown, HTML, CSV or source files in Open
WebUI, sends the message, and clicks **Save to my documents** (the document
icon under the reply). The files attached to the latest message that has any are
added to that user's collection, and a notice lists what was saved and what was
not. No model is involved.

- The button follows the access of the RAG Memory tools. Open WebUI shows it
  under every reply; a user without access is told to ask an administrator.
- If a file is still indexing, or its status cannot be read, click the button
  again to check. That adds no second copy.
- It only adds. A changed file of the same name is kept as another document, and
  only an administrator can delete one.
- It works in the user's own saved chats, not temporary ones, and sends only
  files that user uploaded.
- Old `.doc` files, ODF and scanned PDFs cannot be read. A file is at most
  `RAG_MAX_DOCUMENT_MB` (50).

The provisioner adds the button ([`webui-save-action.py`](webui-save-action.py),
an Open WebUI Action) and switches it on for every chat. An upgrade replaces its
code and keeps it switched off if an administrator turned it off under Admin
Settings > Functions. It reads Open WebUI's internal models, so try it after the
pinned Open WebUI release changes. If Open WebUI cannot register the button,
the run still succeeds, because the service and tools work without it, and its
last line warns you. Fix the cause and rerun with `--reconfigure`, which also
finishes a setup that stopped part way.

It sends each file to the gateway with the Open WebUI key and `X-User-Id`:
`POST /osr/v1/documents?filename=NAME` with the file as the body, then
`GET /osr/v1/jobs/<job_id>`. Other clients are refused these routes.

### Text

In a chat, a user with the tools can also ask to have something saved:
`knowledge_add_document` adds it, as Markdown, to that user's collection. It
takes text, not files, and only adds: it cannot replace or delete a document,
or write to any other collection. A model that obeys an instruction hidden in a
page or document could still add a note there.

### By an administrator

An administrator can upload files for a user. The user need not have used RAG yet:

```bash
collection=$(rag-clients user-collection '<Open WebUI user ID>')
curl -H @$HOME/rag-auth --data-binary @handbook.pdf \
  "$api/documents?collection_id=$collection&filename=handbook.pdf"
```

(`$api` and `~/rag-auth` are set up in [Add documents](#add-documents).) To
shut a user out, in the CT:

```bash
rag-clients user-revoke '<Open WebUI user ID>'   # refused; documents kept
rag-clients user-restore '<Open WebUI user ID>'
rag-clients user-remove '<Open WebUI user ID>'   # refused; their collection is deleted
```

The revocation holds even for a user who never used RAG. There is no size quota
per user.

In the CT, as root:

```bash
rag-clients list
rag-clients issue hermes-282                       # prints the key once
rag-clients grant hermes-282 shared                # read; or write, admin; --if-none keeps one
rag-clients groups hermes-282 developers           # for documents limited to groups
rag-clients user-groups '<Open WebUI user ID>' developers  # one user's document groups
rag-clients issue ci --surface api                 # a REST key, e.g. for uploads
rag-clients revoke hermes-282
```

## Add documents

From the CT, or from a network in `RAG_ADMIN_CIDRS`. Put the header in a file, so
the key is not on a command line:

```bash
umask 077; printf 'Authorization: Bearer %s\n' "$(cat /etc/osr-rag/admin-api-key)" > ~/rag-auth
api=http://127.0.0.1:8090/v1

# A file: Markdown, text, HTML, PDF, DOCX or source code, up to 50 MB.
curl -H @$HOME/rag-auth --data-binary @handbook.pdf "$api/documents?collection_id=shared&filename=handbook.pdf"
curl -H @$HOME/rag-auth "$api/jobs/<job_id>"

# A new collection that an agent may read.
curl -H @$HOME/rag-auth "$api/collections" -d '{"collection_id": "osr-docs",
  "acl": [{"grantee_type": "principal", "grantee": "hermes-282", "permission": "read"}]}'
```

Uploading the same file name again makes a new version. A scan without a text
layer is refused: it needs OCR first.

### Sources

A source is synchronized on request, and every `sync_interval_seconds` when
that is set. Changed files are indexed again and deleted ones leave the index.

```bash
curl -H @$HOME/rag-auth "$api/sources" -d '{"collection_id": "osr-docs", "name": "osr", "kind": "gitea",
  "uri": "http://192.168.1.81:3000/me/osr.git", "branch": "main", "credential": "gitea",
  "include_globs": ["*.md"], "sync_interval_seconds": 3600}'
curl -H @$HOME/rag-auth -X POST "$api/sources/<source_id>/sync"
```

| `kind` | `uri` | Notes |
|---|---|---|
| `gitea`, `git` | An http(s) clone URL | Read without a checkout; nothing is executed. Dates come from the history |
| `filesystem` | A directory below `/srv/osr-rag/import` | Files must be readable by the group `osr-rag`; links and hidden files are skipped |
| `url` | One public page | Ports 80 and 443. Private addresses are refused, on redirects too. `RAG_URL_ALLOWLIST` limits the hosts |

A private repository needs a credential file in the CT. The token is sent only
to the server it names:

```bash
printf '%s\n' '{"origin": "http://192.168.1.81:3000", "username": "rag", "token": "..."}' > /etc/osr-rag/credentials/gitea
chown root:osr-rag /etc/osr-rag/credentials/gitea; chmod 0640 /etc/osr-rag/credentials/gitea
```

Posting a source with an existing name changes it. `"access_groups": ["ops"]`
on a source or upload limits its documents to clients in that group.

## Connect an agent

On any Proxmox node, as root, from a full checkout:

```bash
bash targets/rag-mcp/connect-agent.sh                # finds the CTs, asks which agents
bash targets/rag-mcp/connect-agent.sh --all          # every running agent not connected yet
bash targets/rag-mcp/connect-agent.sh --disconnect   # asks which to disconnect
```

It finds the RAG CT (tagged `rag-mcp`) and the agent CTs (tagged `hermes`,
`openclaw`, `deepseek-harness`, `opencode`, `pithagoras` or `vibe`) on every node, and shows whether
each agent is connected, including one whose key this RAG CT does not know, as
after a reinstall. Enter takes every running agent that is not connected. With
several RAG CTs it asks which, or takes the ID as an argument. A stopped agent
is listed but has to be started first. `--dry-run` shows the plan. The first
entry is Open WebUI in the router CT, for information: the provisioner connects
it, so `--all` and `--disconnect` leave it alone.

A new RAG CT installed at a terminal runs this at the end. The OSR installer
runs it once all targets of its run are installed.

CTs on other nodes are reached over the cluster's root SSH
(`tools/pct-cluster.sh`; `tools/setup-cluster-ssh.sh` checks it). To name the
agent yourself, without questions:

```bash
bash targets/rag-mcp/connect-agent.sh <rag CT> hermes <agent CT>
bash targets/rag-mcp/connect-agent.sh --disconnect <rag CT> hermes <agent CT>
```

The agent provisioners (Hermes, OpenClaw, OpenCode, Pithagoras, Vibe, DeepSeek Harness) also take
`RAG_CT_ID`, and offer a RAG CT on their node when they run interactively. The
OSR installer sets it for agents installed in a run that includes `rag-mcp`. A
plain `--reconfigure`, and so `tools/upgrade-all.sh`, keeps the connection;
`RAG_CT_ID=none` revokes the key and removes it.

Connecting issues the agent a key of its own, lets a new key read the first collection,
adds the egress rule to the agent CT and the admission to the RAG CT, sets the
agent's MCP server, checks `/osr/v1/whoami` and restarts the agent. A later run
keeps the key and whatever it has been granted. The key lives in the agent CT's
`/etc/osr-rag-client/key` and environment file, not in its MCP configuration.

### Documents added by an agent

Connecting also issues the agent's upload key, opens port 8090 between the two
CTs and checks that the API accepts the key. The key is in `.osr-rag-upload-auth`
in the home directory of the agent's account, as a header file only that account
can read. An agent connected by an earlier release gets its key at the next
`--reconfigure` of the agent, so also from `tools/upgrade-all.sh`, or from
`connect-agent.sh`, which lists it as unable to add documents.

| Agent | Header file |
|---|---|
| Hermes, OpenClaw, OpenCode, Pithagoras, Vibe | `/home/<agent>/.osr-rag-upload-auth` |
| DeepSeek Harness | `/var/lib/deepseek-harness/.osr-rag-upload-auth` |

The agent uses it through a command that connecting installs in its CT:

```bash
osr-rag-upload guide.md notes/*.md      # adds files, waits, prints the result of each
osr-rag-upload --as docs/guide.md guide.md
osr-rag-upload --job <job_id>           # one that was still being indexed
```

Connecting also writes a block between `osr-rag-upload` markers into the
agent's `AGENTS.md`, where hcom puts its own, so just ask the agent to add a
document. Chats that were already open may not know yet. The block says to upload
only when the user asks, and no credentials or private data. The other text of the file
is kept, and disconnecting removes the block, the command and the key.

A file is known by the agent's name and its path in the CT, or by `--as`: the
same one again replaces that document, and a common file name does not replace
another agent's. The command refuses hidden files and cannot delete. The key can also replace and delete documents of the collection, which
every Open WebUI user may read, and an agent may be talked into using it by text
it reads. To limit that:

```bash
RAG_AGENT_UPLOAD=false bash targets/rag-mcp/connect-agent.sh <rag CT> hermes <agent CT>   # search only
rag-clients grant hermes-282-upload tool-docs write      # in the RAG CT: another collection
rag-clients ungrant hermes-282-upload shared             # instead of the first
```

After changing grants, connect the agent again so that its instructions match.
`RAG_AGENT_UPLOAD=false` revokes the key and is recorded in the agent CT, so
upgrades keep it; `true` undoes it. The agent provisioners take it too. Grants
changed by hand are kept. `rag-clients list` shows them all.

## Upgrade, keys and settings

```bash
CT_ID=<rag> bash targets/rag-mcp/provision-lxc.sh --reconfigure                 # upgrade to this checkout
CT_ID=<rag> bash targets/rag-mcp/provision-lxc.sh --reconfigure --rotate-keys   # and new keys
```

`tools/upgrade-all.sh` does the first. With the same files and settings there is
nothing to do. Otherwise the new release is built beside the running one, the
database is dumped, migrations run, and the same check as at install decides.
Any failure restores the previous release, database, keys and units.
`--rotate-keys` replaces the administrator, Open WebUI and internal keys; agents
keep theirs (`rag-clients issue` replaces one).

| In the CT | |
|---|---|
| `/etc/osr-rag/rag.env`, `site.env` | Defaults (replaced on upgrade), this CT's choices |
| `/etc/osr-rag/secrets.env`, `embedding.secrets.env`, `admin-api-key`, `openwebui-key` | Root only |
| `/etc/osr-rag/clients.json` | Client names and key hashes |
| `/opt/osr-rag/current` | The running release; the one before is kept |
| `journalctl -u 'osr-rag-*'` | Request IDs, clients, routes and status. No queries, keys or document text |

The services log in to PostgreSQL over its socket as their own account, so there
is no database password. `GET /readyz` checks the database, pgvector and the
embedding endpoint. `GET /metrics` takes a key from
`rag-clients issue prometheus --surface metrics`.

### Another embedding endpoint

`RAG_EMBEDDING_URL=http://host:port/v1` with `RAG_EMBEDDING_MODEL` (and
`RAG_EMBEDDING_API_KEY`) replaces the CT's own model, for example to index on a
GPU. It must return 1024 values. On the CT's CPU a large first import is
slow, and a search during it waits for the batch in progress.

### Changing the embedding model

A collection keeps the model it was indexed with, and the installer refuses
another while such collections exist. There is no migration yet: delete the
collections through the API, reconfigure, then add the documents again. The same
model at another address needs none of this.

### When a rollback does not complete

The run says so and keeps `/var/lib/osr-rag-target/rollback` with the previous
configuration, keys and units and, when the database was already dumped,
`osr_rag.dump`; later runs stop there. Look at `journalctl -u 'osr-rag-*'`. To
restore the database by hand, with the services stopped:

```bash
cd / && runuser -u postgres -- dropdb --if-exists --force osr_rag
runuser -u postgres -- createdb --encoding=UTF8 --template=template0 osr_rag
runuser -u postgres -- pg_restore -d osr_rag < /var/lib/osr-rag-target/rollback/osr_rag.dump
```

Copy the configuration files back to `/etc/osr-rag`, start the services, and
remove the directory once `/readyz` answers 200.

## Not built yet

- File uploads from a chat, or deleting one's own documents there.
- A storage quota per user.
- The optional reranking step of the design.
- Moving a collection to another embedding model.

## Tests

`rag-mcp-provision`, `rag-mcp-install`, `rag-mcp-integration`,
`rag-mcp-connector` and `rag-mcp-agent-connection` run with the others. The service's own tests need PostgreSQL with pgvector 0.8 or newer:

```bash
python3 -m venv .venv-rag
.venv-rag/bin/pip install --require-hashes -r services/rag/requirements.lock
.venv-rag/bin/pip install -r tests/rag/requirements.txt
RAG_PYTHON=$PWD/.venv-rag/bin/python bash tests/run-tests.sh rag-service
```
