# Inference targets

Each target has a host-side `provision-lxc.sh` (with `--dry-run`), a guest-side
`install-target.sh` (also `--upgrade`) and a README with requirements,
settings and recovery steps.

## Inference engines

| Target | Register as | Port | Key requirement |
|---|---|---|---|
| [Ollama](targets/ollama/README.md) | Plain address | 11434 | NVIDIA, AMD, Intel or CPU |
| [llama.cpp](targets/llamacpp/README.md) | Plain address | 11434 (monitor dashboard on 8082) | One GGUF; CUDA, Vulkan or CPU |
| [AirLLM](targets/airllm/README.md) | Plain address | 11434 | Large disk; slow, give it its own tier |
| [Strata](targets/strata/README.md) | `strata://` | 8080 | NVIDIA |
| [strata-avx](targets/strata-avx/README.md) | `strata://` | 8080 | AVX CPU without AVX2; NVIDIA sm_75+; Qwen4-35B-A3B, built from source |
| [PolyStrata](targets/polystrata/README.md) | `polystrata://` | 8080 | NVIDIA; Qwen3.8-Flash-Next on the Strata engine or 14 experimental families (GLM 5.3 Flash, DeepSeek V4 Flash, Gemma 4, Qwen3.6, Ornith, ...) on its own, chosen from a family and size menu with setup's RAM estimates; 11 to 190 GB downloads |
| [Basalt](targets/basalt/README.md) | `basalt://` | 8080 | Blackwell (sm_120), CUDA 13 |
| [Basalt-Ada](targets/basalt-ada/README.md) | `basalt://` | 8080 | Ada Lovelace (sm_89: RTX 40, RTX Ada), CUDA 13; Qwen4-35B-A3B packs for 8 to 24 GB cards; shares the router's Basalt key |
| [Maya](targets/maya/README.md) | `maya://` | 8080 | NVIDIA; CUDA must suit CT and card |
| [Xolotl](targets/xolotl/README.md) | `xolotl://` | 8080 | NVIDIA 24 GB; ~372 GB of pinned weights |
| [Avalon](targets/avalon/README.md) | `avalon://` | 8080 | AMD RX 7000 (ROCm) or NVIDIA, experts in RAM; ~90 GiB of pinned weights |
| [Kindi](targets/kindi/README.md) | `kindi://` | 8093 | Old or small NVIDIA (from a 1 GB Kepler) or CPU; one request at a time |
| [Colibri](targets/colibri/README.md) | `colibri://` | 8080 | Large MoE models with experts across GPU, RAM and NVMe; CPU, NVIDIA (CUDA) or AMD/Intel Arc (Vulkan); a menu of colibri's 12 pinned models, grouped chat-from-RAM, chat-from-disk and images, with a suggestion per group from the CT's RAM, disk and GPU, changeable later with `provision-lxc.sh --reconfigure`; colibri's web dashboard at `http://<CT>:8080/` |
| [Magnitude](targets/magnitude/README.md) | `magnitude://` | 10100 (`/inference/v1`) | Open models from 1.7B to 594B with experts across GPU, RAM and NVMe; CPU, NVIDIA (CUDA from Ampere, else Vulkan) or AMD/Intel Arc (Vulkan); picks the quant for the CT; any Hugging Face GGUF of a supported family |

ComfyUI generates images for Open WebUI, and FreeLLMAPI exposes named cloud
models. Both are inference engines, though neither joins the local model pool:

| Target | Role and operational note |
|---|---|
| [ComfyUI](targets/comfyui/README.md) | Open WebUI image engine on :8188; FLUX.2 Klein 9B needs an accepted Hugging Face license and token |
| [FreeLLMAPI](targets/freellmapi/README.md) | Free cloud tiers behind one key on :3001, offered as `freellmapi/<id>` and used only when named ([below](CLOUD_MODELS.md#freellmapi-free-cloud-tiers)); its CT is made from the container image (Proxmox VE 9.1) |

## Agent harnesses

Agent harnesses use OSR models and run in separate CTs:

| Target | Role and operational note |
|---|---|
| [Hermes](targets/hermes/README.md) | Open WebUI agent `hermes-agent`; direct dispatch needs tools and 64K context. Reconfigure after key rotation or host changes |
| [OpenClaw](targets/openclaw/README.md) | Open WebUI agent `openclaw` and Control UI on :18789; same dispatcher. Reconfigure after key rotation or host changes |
| [DeepSeek Harness](targets/deepseek-harness/README.md) | Agent Web UI on :3080 using OSR as provider, also offered in Open WebUI as `deepseek-harness` through an OpenAI-compatible chat endpoint (:3081) over Harness's ACP server; installed without Open WebUI when no admin key is given |
| [OpenCode](targets/opencode/README.md) | Coding agent with its own web UI on :4096 (password-protected), also offered in Open WebUI as `opencode` through an OpenAI-compatible chat endpoint (:4097); Hermes's dispatcher, needs tools and 32K context. Reconfigure after key rotation or host changes |

## Accessories

Accessories provide configuration, alerts, memory, tools, and agent coordination.
They run outside the model pool. Monitoring, Circuit Breaker, MQTT, and hcom
are installed separately from the main OSR installer.

| Target | Role and operational note |
|---|---|
| [Gitea](targets/gitea/README.md) | Configuration history; optional |
| [Mattermost](targets/mattermost/README.md) | Health alerts and, with hcom, a separate handoff channel; optional |
| [Honcho](targets/honcho/README.md) | CPU-only agent memory and Open WebUI MCP tools, enabled for all Open WebUI users (`HONCHO_WEBUI_ACCESS=keep`: admin-only; a private memory per Open WebUI user and per agent, each client with its own key), with its own embedding model. Needs a router model with tools and structured output; its proxy dispatches directly to model hosts. Reconfigure after key rotation |
| [RAG](targets/rag-mcp/README.md) | Document search for Open WebUI and the agents (MCP tools and a REST API) in a CPU-only CT with its own PostgreSQL, pgvector and embedding model. A new install gives every Open WebUI user the tools and a private collection (`RAG_WEBUI_ACCESS=keep`: admin-only until granted). A "Save to my documents" button adds attached files to that collection. Agents need a key each |
| [Memora](targets/memora/README.md) | Long-term memory (Microsoft Memora) for Open WebUI and the agents (MCP tools and a REST API) in a CPU-only CT: facts extracted by an OSR chat model, its own embedding model, a separate memory per Open WebUI user and per agent (`MEMORA_WEBUI_ACCESS=keep`: admin-only). Memories are saved only when a model or a client asks for it |
| [Mem0](targets/mem0/README.md) | Long-term memory of separate facts for Open WebUI and the agents (MCP tools and a REST API) in a CPU-only CT with its own PostgreSQL, pgvector and embedding model. A new install gives every Open WebUI user the tools and a memory of their own (`MEM0_WEBUI_ACCESS=keep`: admin-only until granted). Needs a router model that produces JSON; its proxy dispatches directly to model hosts. Reconfigure after key rotation. Agents need a key each |
| [Open Terminal](targets/open-terminal/README.md) | Open WebUI terminal connection, enabled for all users with an isolated workspace each (`OPEN_TERMINAL_WEBUI_ACCESS=keep`: admin-only); agents get their own through `OPEN_TERMINAL_URL` (MCP) |
| [Monitoring](targets/monitoring/README.md) | Prometheus, Grafana (:3000) and ntfy (:80) in a CPU-only CT: probes every service of the router and of each CT tagged `osr-target`, scrapes the router's metrics and the Proxmox VE API (read-only token), and sends 22 Grafana alert rules to an ntfy topic. Run `--refresh-targets` after adding or removing a target; `tools/add-monitoring-host.sh` adds hosts outside the CTs (Proxmox nodes, GPU boxes, a NAS) through node_exporter |
| [Circuit Breaker](targets/circuitbreaker/README.md) | Infrastructure inventory, topology and native ICMP/TCP/HTTP/DNS checks in a separate CPU-only CT. HTTPS on :443; provision with `tools/install-circuitbreaker.sh`. The OSR monitoring target also probes its HTTPS port after `--refresh-targets` |
| [MQTT](targets/mqtt/README.md) | Authenticated broker for agent coordination; see the [coordination guide](AGENT_COORDINATION.md#agent-coordination-targets) |
| [hcom](targets/hcom/README.md) | Encrypted agent event relay installed into existing agent CTs; see the [coordination guide](AGENT_COORDINATION.md#agent-coordination-targets) |

Honcho reaches Hermes, OpenClaw and OpenCode through their memory plugins and
DeepSeek Harness through MCP tools.

### Choosing a memory or knowledge target

RAG searches documents you give it. Memora, Mem0 and Honcho remember what comes
up in conversations. All four run in their own CPU-only CT with a local
embedding model.

| Choose | When you want | Keep in mind |
|---|---|---|
| [RAG](targets/rag-mcp/README.md) | A knowledge base of documentation, code repositories, PDFs or web pages, not conversational memory | PostgreSQL with pgvector, and no chat model: indexing and search use no LLM tokens. It does not learn from chats |
| [Memora](targets/memora/README.md) | Lightweight memory across sessions for MCP agents: project facts, TODOs and architectural decisions | One service with an embedded database, and no tool calling needed from its chat model. Newer facts are merged into older ones, which stay as history. Saves only when a model or client asks |
| [Mem0](targets/mem0/README.md) | Simple fact recall across sessions, or a plain add and search API for your own Python or TypeScript agent pipelines (LangGraph, CrewAI, AutoGen, Vercel AI SDK) | PostgreSQL with pgvector. Facts can be read, corrected and deleted one by one. Saves only when a model or client asks; adding uses the chat model unless `infer` is `false` |
| [Honcho](targets/honcho/README.md) | Memory for several agents or harnesses that infers unstated preferences, resolves contradictions over long periods and supplies compact, already summarized context | The heaviest on your model servers: its deriver and dreams keep using a chat model in the background, and that model needs tool calling and structured output |

**Sharing between agents.** Each agent has a memory of its own by default, in
Honcho too. To share one, issue the agents' keys for the same Honcho workspace
([Memory per user and client keys](targets/honcho/README.md#memory-per-user-and-client-keys))
or Mem0 scope ([Keys and scopes](targets/mem0/README.md#keys-and-scopes)).

**Combining them.** RAG goes well with any one memory target. Several memory
targets can run together, but a model then has several sets of memory tools to
choose from.

"Memora" here is [Microsoft Memora](https://github.com/microsoft/Memora), not
the unrelated [agentic-box/memora](https://github.com/agentic-box/memora), whose
features (such as its graph UI) this target does not have.

## Proxmox tags

Each installer tags the CT it creates. `osr-target` marks every CT installed
alongside the router; the last tag is the target's directory name under
`targets/`.

| CT | Tags |
|---|---|
| Router | `ai`, `ai-tools`, `osr-router`, `openwebui` |
| Ollama, llama.cpp, AirLLM, Strata, strata-avx, PolyStrata, Basalt, Basalt-Ada, Maya, Xolotl, Avalon, Kindi, Colibri, Magnitude, ComfyUI, FreeLLMAPI | `ai`, `ai-model`, `osr-target`, `<target>` |
| Gitea, Mattermost, Honcho, RAG (`rag-mcp`), Memora, Mem0, Open Terminal, Hermes, OpenClaw, DeepSeek Harness, OpenCode, MQTT, Monitoring | `ai`, `ai-tools`, `osr-target`, `<target>` |

`tools/upgrade-all.sh` finds CTs only by these tags (`osr-router`, and
`osr-target` plus the target's name), so every provisioner makes sure they are
there:

- A CT made with `pct create` gets them at creation.
- Community-script CTs (Ollama, ComfyUI, Gitea, Mattermost) also get
  `community-script`. Because the script's menus can change or drop the tags it
  was given, the provisioner adds any that are missing once the script is done.
- `--reconfigure` (Gitea, Mattermost, Honcho, RAG, Memora, Mem0, Hermes, OpenClaw, DeepSeek Harness,
  OpenCode, MQTT, Monitoring, llama.cpp) adds any missing tags to the existing CT, so a CT made by hand or by an
  older version becomes visible to the upgrade.

Missing tags are added and the CT's other tags are kept (`pve_ensure_tags` in
`targets/pve-select.sh`). `--integrate-only` leaves the CT as it is. For any
other CT, add the tags yourself: `pct set <id> --tags 'ai;ai-model;osr-target;ollama'`.
hcom creates no CT. The lists live in each `provision-lxc.sh` and the router
installer; `tests/test-repo.sh` checks that they match `upgrade-all.sh`'s
targets. Keep this table in step with them.

## DFlash2 drafting

[DFlash2](https://github.com/z-lab/dflash) is a small drafter that proposes a
block of tokens in one pass for the model to check. Each drafter is trained for
one model. Checked in December 2026 against the source of each target's tested
version (Maya, Basalt and Basalt-Ada: their current release or branch):

| Target | DFlash2 | Turn it on | Models |
| --- | --- | --- | --- |
| [Strata](targets/strata/README.md) | Yes | `STRATA_DRAFTER=dflash2` | qwen, coder, unsloth, gyro, qwen4-35b-a3b; inkling-2-mini (its only drafter) |
| [strata-avx](targets/strata-avx/README.md) | Yes | `STRATA_AVX_DRAFTER=dflash2` | Qwen4-35B-A3B; same Strata engine, built with an AVX CPU floor |
| [PolyStrata](targets/polystrata/README.md) | Yes | `POLYSTRATA_DRAFTER=dflash2` | qwen, coder, unsloth, gyro, qwen4, qwen4-gsq, qwen4-gsq-swift |
| [Maya](targets/maya/README.md) | Yes | `MAYA_DRAFT=dflash2` | GLM-5.3-Flash (drafter is non-commercial) |
| [Basalt](targets/basalt/README.md), [Basalt-Ada](targets/basalt-ada/README.md) | Yes | On when the pack holds one; Qwen4 packs with several: `BASALT_DRAFTER` / `BASALT_ADA_DRAFTER=dflash2` | Packs with a DFlash2 section |
| [Colibri](targets/colibri/README.md#dflash2) | Yes, CUDA only | `COLIBRI_DRAFTER=dflash2` | Qwen3.8-27B, Qwen4-35B-A3B, Qwen3.8-Flash-Next |
| [llama.cpp](targets/llamacpp/README.md#dflash2) | Yes | `LLAMA_DRAFTER=dflash2` and a drafter GGUF | Any with a drafter GGUF |
| [Avalon](targets/avalon/README.md#dflash2) | Experimental | `AVALON_DRAFTER=dflash2` | Qwen3.8-Flash-Next |
| [Ollama](targets/ollama/README.md#dflash2-drafting) | Yes, per model | `DRAFT` in a Modelfile | Any GGUF model with a drafter GGUF |
| Kindi | Not for its models | | Kindi has it for Inkling 2 Mini only, which this target does not offer |
| Xolotl | No, for its model | | DeepSeek-V4.1-Flash drafts with DSpark (`XOLOTL_DSPARK`) |
| AirLLM | No | | |

## Provisioner questions

On a terminal, the provisioners used by the main installer ask in sections and
confirm a summary before changing anything:

```
== Router ==
  Router CT ID or address [280]:
== Hermes container ==
  New Hermes CT ID (unused) [282]:
  (numbered template and storage menus)
  Hermes IP/CIDR: 192.0.2.82/24
  Hermes gateway [192.0.2.1]:
== Hermes settings ==
  OSR model or tier [auto]:
  Context window the model serves (tokens) [65536]:
  Offer Hermes in Open WebUI (as hermes-agent)? [Y/n]:
  Run the Hermes web UI (Webapp, port 9119)? [Y/n]:
== Honcho memory ==
  Honcho API URL (none to skip) [http://192.0.2.85:8000]:
== Hermes: create ==
  Router                     CT 280, http://192.0.2.80:8000
  Hermes CT                  282 (hermes-target), ...
Create Hermes CT 282? [Y/n]:
```

- **Router first, then the target.** The router is offered from the CT tagged
  `osr-router`; the new CT's ID, template, storage, address and gateway follow
  (the gateway offered from the router's network), then the target's settings.
- **Enter takes the value in brackets.** A new CT's ID defaults to the
  cluster's next free ID (`pvesh get /cluster/nextid`): Enter takes it, typing
  another or presetting `CT_ID` overrides it, and an unattended run uses it
  and says so (dry runs query nothing, so they need `CT_ID`). An existing CT
  or gateway is only offered to a person, and addresses are always typed.
  Optional settings accept `none`.
- **Agent addresses come from the cluster.** The RAG, Memora, Mem0, Honcho and MQTT
  provisioners read every node's CT configurations for CTs tagged `hermes`,
  `openclaw`, `deepseek-harness` or `opencode` (a DHCP address is asked of the
  running CT's node). A person is shown each one; RAG, Memora, Mem0 and Honcho offer their
  addresses, and on `--reconfigure` add the new ones to the current list, so
  Enter admits them. Unattended runs and upgrades admit none by themselves:
  `RAG_CLIENT_IPS=auto`, `MEMORA_CLIENT_IPS=auto`, `MEM0_CLIENT_IPS=auto` or
  `HONCHO_CLIENT_IPS=auto` adds them all.
- **`--reconfigure` starts from what is installed.** It asks for the CT
  (offering the one with the target's tag), then the router it uses, and every
  setting shows the running CT's recorded value, so Enter keeps it.
- **Environment variables win.** Preset variables are not asked. Without a
  terminal (or with `NONINTERACTIVE=true`), missing required settings stop the
  run naming the variable, and `--reconfigure` keeps recorded settings.
  `PVE_CONFIRM=false` skips the confirmation; the router installer runs
  provisioners with `PVE_ACCEPT_DEFAULTS=true PVE_CONFIRM=false`.

The llama.cpp provisioner also supports `--reconfigure` for an installed
target's model and runtime settings. Set `CT_ID` and pass only the settings to
change as environment variables; it keeps omitted settings. See
[llama.cpp reconfiguration](targets/llamacpp/README.md#upgrading).

The shared helpers are `targets/pve-select.sh`; each provisioner using them
keeps an identical copy (checked by `targets/test-pve-select.sh`). llama.cpp
and AirLLM keep their own container prompts in the same order; MQTT prompts
for missing values without the confirmation flow; hcom asks for its target and
CT IDs (offered by tag; a reconfigure defaults to the CT's recorded settings). Review `--dry-run` output first.

## Open WebUI tools per model

Registering a tool server makes its tools available; a chat starts only with
those its model lists. So the Honcho, RAG, Memora and Mem0 provisioners (and with them
`tools/upgrade-all.sh`, when it reconfigures them) run
`tools/webui-model-tools.py` in the router CT, which adds the tools to:

- models the router's inventory reports as tool-capable, and configured cloud models;
- `auto` and the tiers, while the router has a tool-capable model;
- Open WebUI presets based on any of these.

Left alone: agents (they have connections of their own), models whose server
does not say whether they take tools (named in the output), and models served
with a context under 32768 tokens (Honcho, over 40 tools) or 16384 (RAG, Memora, Mem0). `auto`
gets them all even when a smaller model may answer.

Each tool is offered to a model once, so one you switch off in **Settings >
Models** stays off. Who may see a model does not change. After adding models, run
on any Proxmox node:

```bash
bash tools/webui-model-tools.sh --dry-run   # what would change
bash tools/webui-model-tools.sh
```
