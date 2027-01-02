# Open Smart Router — Service Architecture

**System:** `open-smart-router`
**Platform:** Proxmox VE; an unprivileged Debian 13 router LXC and separate target LXCs
**Built by:** `open-smart-router-install.sh` and `targets/*/provision-lxc.sh`
**Last reviewed:** 2026-11-15

---

## 1. Purpose and scope

The router gives clients one OpenAI-compatible endpoint for 1–20 configured
model hosts. It inventories their models and picks a host per request by size,
capabilities and a load-spreading score. The router CT also runs Open WebUI,
a LiteLLM fallback, health monitoring, and local Prometheus and Grafana. Optional `targets/` LXCs provide model
servers, Gitea, Mattermost, Honcho memory, the Hermes, OpenClaw, OpenCode, Pithagoras, Vibe and DeepSeek
Harness agent frameworks, Open Terminal and ComfyUI. Standalone MQTT and hcom tool
targets coordinate the agent CTs, with optional Mattermost handoffs (§17.7), and a
standalone monitoring target watches all of them (§17.10).
The optional [RAG MCP target](RAG_ARCHITECTURE.md) adds document retrieval for
Open WebUI and the agents (§17.11), and the optional Memora, Mem0 and Agentic
Memora targets a memory of facts or notes (§17.12–§17.14). [Agent memory](AGENT_MEMORY.md) compares them
with Honcho.

GPU workloads stay out of the router CT, configuration lives in a Gitea
repository when available, and changes are applied with validation and
rollback. [README.md](README.md) links to installation and operation guides; the
[inference target guide](INFERENCE_TARGETS.md#inference-targets) links to each engine.

## 2. System context

```mermaid
flowchart LR
    subgraph clients[Clients]
        api["API clients"]
        browser["Browsers"]
    end
    subgraph ct["open-smart-router LXC"]
        router["Smart Router<br/>:8000"]
        webui["Open WebUI<br/>:8080"]
        litellm["LiteLLM<br/>127.0.0.1:4000"]
        monitor["Health Monitor"]
        prometheus["Prometheus<br/>127.0.0.1:9090"]
        grafana["Grafana<br/>:3000"]
    end
    subgraph pool["Model pool (1-20 hosts)"]
        o1["Ollama / llama.cpp bridge / AirLLM<br/>:11434"]
        o2["LM Studio<br/>:1234"]
        o3["Strata / PolyStrata / Basalt / Maya / Xolotl / Avalon / Colibri / TrashCanAI<br/>:8080"]
        o4["Kindi<br/>:8093"]
        o5["Magnitude<br/>:10100 /inference"]
    end
    term["Open Terminal LXC<br/>gateway :8000, a workspace per user"]
    hermes["Hermes Agent LXC<br/>API server :8642"]
    openclaw["OpenClaw LXC<br/>Gateway :18789"]
    deepseek["DeepSeek Harness LXC<br/>Web UI :3080, chat endpoint :3081"]
    opencode["OpenCode LXC<br/>web UI and API :4096, chat endpoint :4097"]
    pithagoras["Pithagoras LXC<br/>portal :4100, chat endpoint :4101"]
    vibe["Vibe LXC<br/>terminal agent, chat endpoint :4111"]
    honcho["Honcho LXC<br/>gateway :8000 API, :3000 MCP; a memory per user"]
    comfy["ComfyUI LXC<br/>:8188"]
    gitea["Gitea"]
    mqtt["MQTT LXC<br/>Mosquitto :1883 / TLS :8883"]
    observer["hcom observer<br/>may share MQTT LXC"]
    mm["Mattermost<br/>health and handoff channels"]

    api --> router
    browser --> webui
    browser --> grafana
    prometheus -->|"GET /metrics + router key"| router
    grafana -->|"queries"| prometheus
    webui -->|OpenAI API| router
    webui -->|terminal tool| term
    webui -->|"OpenAI API (hermes-agent)"| hermes
    webui -->|"OpenAI API (openclaw)"| openclaw
    webui -->|"OpenAI API (opencode)"| opencode
    webui -->|"OpenAI API (pithagoras)"| pithagoras
    webui -->|"OpenAI API (vibe)"| vibe
    webui -->|"OpenAI API (deepseek-harness)"| deepseek
    webui -->|"image generation (OpenAI images API)"| router
    router -->|"Klein workflow"| comfy
    hermes -.->|inventory and ranking :8000| router
    hermes -->|direct inference| pool
    openclaw -.->|inventory and ranking :8000| router
    openclaw -->|direct inference| pool
    browser -->|authenticated Web UI| deepseek
    deepseek -->|OpenAI API| router
    deepseek -.->|"MCP memory (optional)"| honcho
    browser -->|password-protected web UI| opencode
    opencode -.->|inventory and ranking :8000| router
    opencode -->|direct inference| pool
    opencode -.->|"memory plugin (optional)"| honcho
    browser -->|password-protected portal| pithagoras
    pithagoras -.->|inventory and ranking :8000| router
    pithagoras -->|direct inference| pool
    pithagoras -.->|"MCP memory (optional)"| honcho
    vibe -.->|inventory and ranking :8000| router
    vibe -->|direct inference| pool
    vibe -.->|"MCP memory (optional)"| honcho
    hermes -.->|"memory plugin (optional)"| honcho
    openclaw -.->|"memory plugin (optional)"| honcho
    webui -.->|"MCP tools (optional)"| honcho
    honcho -.->|"inventory; direct chat"| pool
    router -->|direct dispatch| pool
    router -.->|fallback| litellm
    litellm --> pool
    monitor -->|probes| pool
    monitor -->|health webhook: ollama-monitor| mm
    hermes <-->|hcom relay| mqtt
    openclaw <-->|hcom relay| mqtt
    deepseek <-->|hcom relay| mqtt
    opencode <-->|hcom relay| mqtt
    pithagoras <-->|hcom relay| mqtt
    vibe <-->|hcom relay| mqtt
    observer <-->|hcom relay| mqtt
    observer -->|handoff webhook: agent-handoffs| mm
    gitea -.->|clone at provisioning| ct
```

| Dependency | Criticality | If unavailable |
|---|---|---|
| Model hosts (`:11434`, `:1234`, `:8080`, `:8093`) | **Critical** | Fail forward to other hosts; all down → 502 |
| Gitea (HTTP(S)) | Provisioning only | Install falls back to local config; running system unaffected |
| Mattermost (webhook) | Optional | Alerts logged and retried |
| Open Terminal (`:8000`) | Optional | Terminal tool and agents' workspace tools unavailable; chat unaffected |
| Hermes API server (`:8642`) | Optional | `hermes-agent` unavailable in Open WebUI |
| OpenClaw Gateway (`:18789`) | Optional | `openclaw` unavailable in Open WebUI |
| DeepSeek Harness Web UI (`:3080`), chat endpoint (`:3081`) | Optional | Its agent UI, and `deepseek-harness` in Open WebUI, are unavailable |
| OpenCode server (`:4096`), chat endpoint (`:4097`) | Optional | Its web UI and API, and `opencode` in Open WebUI, are unavailable |
| Pithagoras portal (`:4100`), chat endpoint (`:4101`) | Optional | Its portal, and `pithagoras` in Open WebUI, are unavailable |
| Vibe chat endpoint (`:4111`) | Optional | `vibe` unavailable in Open WebUI; the `vibe` command in its CT still works |
| Honcho (`:8000`, `:3000`) | Optional | Agent memory and Open WebUI MCP tools unavailable; chat unaffected |
| ComfyUI (`:8188`) | Optional | The image alias fails forward to a Colibri image model, else 503; chat unaffected |
| Cloud provider APIs (HTTPS) | Optional | Only explicitly chosen cloud models fail |
| Subscription gateway (`SUBSCRIPTION_GATEWAY_BASE_URL`) | Optional | Requests with `x-router-subscription: 1` get 502 |
| MQTT broker (`:1883` or the TLS port) | Optional | Cross-CT hcom synchronization pauses; routing unaffected |
| hcom relay and Mattermost observer | Optional | Coordination or handoff posts pause; the observer retries from its saved cursor |
| Monitoring CT (Grafana `:3000`, ntfy `:80`) | Optional | No dashboards or phone alerts; nothing else changes |

---

## 3. Deployment view

The four core services run in one unprivileged LXC (default 2 vCPU, 4 GB,
32 GB) as the non-login account `osr-router`. Prometheus runs in the same
CT as `prometheus`, and Grafana runs there as `grafana`.
When metrics are enabled, a separate `osr-temperature-exporter.service` runs
on the Proxmox host. Prometheus in the router CT scrapes its protected port
9408 for host CPU and GPU temperature gauges. The router process itself does
not read host sensors.

```mermaid
flowchart TB
    subgraph ctr["LXC (unprivileged)"]
        A["open-webui.service<br/>0.0.0.0:8080"]
        B["osr-router.service<br/>0.0.0.0:8000"]
        C["litellm-proxy.service<br/>127.0.0.1:4000"]
        D["osr-monitor.service<br/>no listener"]
    end
    A -.->|Wants| B
    B -.->|Wants| C
    D -.->|Wants| C
```

* `open-webui` **Wants** the router, its only backend, and starts after it. It
  does not `Require` it: that would restart the UI, the slowest service to
  start, with every router restart, and each routing change restarts the
  router. The router and monitor only **Want** LiteLLM: a fallback must not
  cascade its restarts.
* All units are `Restart=always`; `open-webui` has `TimeoutStartSec=600`
  because its first start downloads an embedding model.
* Every unit reads `/app/router/secrets.env` as an optional second
  `EnvironmentFile=` (§9).

**Hardening applied to every unit:**

```
User=/Group= service account   NoNewPrivileges=true   PrivateTmp=true   PrivateDevices=true
ProtectSystem=strict           ProtectHome=true       UMask=0027        CapabilityBoundingSet=
RestrictSUIDSGID=true          LockPersonality=true   SystemCallArchitectures=native
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6
```

Writable exceptions: `open-webui` → `/app/openwebui`; `osr-monitor` →
`StateDirectory=osr-monitor`; the router and LiteLLM → nothing.
`tests/test-repo.sh` checks the hardening on every unit, and
`manage-model-servers apply` rolls back a unit that cannot start (§6.1).

---

## 4. Component view

### 4.1 Smart Router (`osr-router.service`)

FastAPI/uvicorn on `:8000`; the only component that makes routing decisions.

| Endpoint | Purpose |
|---|---|
| `POST /v1/chat/completions` | Classify, select, dispatch; a configured cloud ID goes to LiteLLM (§4.2), a `freellmapi/<id>` straight to FreeLLMAPI with the router's key (§17.9) |
| `GET /v1/models` | `auto`, tier aliases, configured cloud IDs (`owned_by` = provider; image models such as `openai/gpt-image-1` excepted), `freellmapi/<id>` when FreeLLMAPI is set (`owned_by` = `freellmapi`, cached five minutes), discovered chat models (`owned_by` = kind) |
| `POST /v1/images/generations` | Pictures (§5.4): the `image` alias or a named image model on a ComfyUI CT or a Colibri image server, fail-forward; a configured cloud image model or an unknown name goes to LiteLLM |
| `GET /v1/images/models` | The `image` alias (while an image server is up), the discovered image models (`owned_by` = `comfyui`/`colibri`) and the configured cloud image models |
| `GET /routing/inventory` / `POST /routing/refresh` | Live inventory with per-host state, the image models (`images`, never offered for chat), the router's requests in flight per server (`in_flight`) and `kindi_read_timeout_seconds` (which the agent and Honcho dispatchers follow when lower than theirs); force a re-poll, which also asks every Ollama model for its capabilities again unless `?probe=false` |
| `POST /routing/explain` | Decision and scored candidates, without executing |
| `GET /healthz` | Liveness (never needs the key) |
| `GET /metrics` | Prometheus text format: requests by route, mode, class, model, server and status; upstream failures by server and reason; response-start and duration histograms; per-server load and state (§12) |
| `ANY /v1/{path}` | Passthrough to LiteLLM (embeddings, etc.) |

With `ROUTER_API_KEY` set, every path except `/healthz` needs
`Authorization: Bearer <key>` (subscription requests send the bare key in
`x-router-api-key` instead and get 503 while no key is set, §4.2). Without a
key on a non-loopback address the router logs a warning.

* **Discovery** polls each host every `refresh_seconds` through its own API
  (§15) and swaps in a new inventory atomically. A host whose connection fails
  during dispatch is marked down until its next good poll.
* **Classifier**: size class (small/medium/large/xlarge), code, image, tools.
  Only the newest user message is judged (`[classification] scope =
  last_user`), so a system prompt cannot pin a conversation to one tier;
  images are looked for in every message. A request offering tools
  (non-empty `tools`/`functions`, `tool_choice` not `none`) is raised to at
  least `tools_min_class` (`large`).
* **Selector and dispatcher** score every `(host, model)` pair and fail forward
  through the ranking (§5).

The router is a streaming proxy on one event loop, so per-chunk and per-body
work is kept off the request path: upstream bytes are relayed undecoded; the
API-key check is plain ASGI middleware (`RouterKeyMiddleware`), not Starlette's
`BaseHTTPMiddleware`, which would relay every chunk through a second task; the
request body is encoded once per model name across fail-forward attempts and
sent as the client's own bytes when the client named the model; and `uvloop`
and `httptools` (pinned in `requirements.txt`, x86_64 and aarch64) replace
asyncio's loop and the h11 parser.

### 4.2 LiteLLM proxy (`litellm-proxy.service`)

On `127.0.0.1:4000` only, with a key of its own (`LITELLM_MASTER_KEY` in
`secrets.env`, made by the installer or the first `apply`; LiteLLM does not
start without one), which only the router sends. It runs in its own hash-locked venv because `litellm[proxy]` pins
fastapi/uvicorn versions that conflict with the router's. It is the fallback
dispatch path and serves the non-chat passthrough. `manage-model-servers`
generates `litellm_config.yaml` with one deployment per (tier, host, model), each
kind's provider (`ollama/`, `lm_studio/`, `openai/`) and token reference,
`latency-based-routing` and cross-tier fallbacks. `router_settings` is passed
to `litellm.Router` as keyword arguments (checked against the pinned
1.114.2).

**Cloud API models.** `openai/<id>`, `anthropic/<id>` and `gemini/<id>` are
served through LiteLLM when their IDs (`CLOUD_*_MODELS` in `env/router.env`)
and keys (`secrets.env`) are set; every regeneration rebuilds one deployment
per ID (`model_name` = `model` = `<provider>/<id>`, `api_key:
os.environ/<PROVIDER>_API_KEY`). They never join discovery, tier fallbacks or
`auto`, so cloud billing is always an explicit choice. The router checks the
name before local selection: a configured ID goes to LiteLLM with
`X-Router-Mode: cloud` and the client's `Authorization` dropped; an
unconfigured prefixed name is treated as local if a host lists it (LM Studio's
`openai/gpt-oss-20b`), else 404 `cloud_model_not_configured`.

**Subscription gateway.** `SUBSCRIPTION_GATEWAY_BASE_URL` points to a separate,
newer LiteLLM gateway for signed-in Codex and Claude Code clients. A request
with `x-router-subscription: 1` on any `/v1` path goes there unchanged
(`X-Router-Mode: subscription`), authenticating to OSR with the bare key in
`x-router-api-key`; the client's `Authorization` login and `x-litellm-api-key`
pass through and the router strips its own two headers. The URL must be an
HTTPS or loopback HTTP root URL (otherwise logged and ignored, and refused by
`validate_config`); without it such requests get 503
`subscription_gateway_not_configured`. The pinned LiteLLM, discovery and Open
WebUI's shared connection never see these credentials.

### 4.3 Open WebUI (`open-webui.service`)

Chat UI on `:8080`, pointed at the **router** (not LiteLLM) with
`ROUTER_API_KEY` as `OPENAI_API_KEYS`. Python 3.12 in its own venv (§7);
latest available release by default, or a version pinned in
`services/open-webui/requirements.txt`.

### 4.4 Health monitor (`osr-monitor.service`)

No listener. Every `interval_seconds` (15) it probes each distinct host in
`MODEL_SERVERS`/`BACKEND_*` once, labelling alerts with its tiers: Ollama on
`/api/tags`, other kinds on `/v1/models` with their token. Strata-style
servers (Strata, PolyStrata, Basalt, Maya, Xolotl, Avalon, Kindi, Colibri, Magnitude, TrashCanAI) count as down while that
list is empty (a Colibri parked without a model does not listen at all), and
any rejected token counts as down. It also probes LiteLLM,
the router's `/healthz` and Open WebUI's `/health`. A state change needs
`fail_threshold` (3) or `recover_threshold` (2) consecutive results; only
transitions are posted, and undelivered alerts are retried every cycle. A
startup notice, at most once per `notice_interval_seconds` (3600), doubles as a
webhook check without delaying host alerts.

The **keep-alive maintainer** exists because Ollama's OpenAI endpoint ignores
`keep_alive`. It runs in its own thread (a slow load never delays health
checks) and touches only Ollama hosts, all of them side by side, so one
host's cold load does not hold back the others. A host gets each model that a
tier deployment in `litellm_config.yaml` names on it, once, in file order (the
file is read on every pass; without it, each tier's `MODEL_<TIER>` list on the
tier's hosts). If loading one unloads another (`/api/ps` no
longer lists it), the host cannot hold its tiers together: from then on only
its resident tier models are refreshed (the first is loaded when none is),
instead of reloading each on every pass; see
[Keeping models loaded](MODEL_SERVERS.md#keeping-models-loaded).

---

## 5. Request routing

### 5.1 Decision flow

```mermaid
flowchart TD
    start["POST /v1/chat/completions"] --> disc{"Discovery on AND<br/>inventory non-empty?"}
    disc -->|No| lite["Classify -> tier -> LiteLLM<br/>X-Router-Mode: litellm"]
    disc -->|Yes| named{"Real model named?"}
    named -->|"Yes, on an up host"| hosts["Hosts serving it"]
    named -->|"Embedding-only"| e400["400 embedding_model_not_chat"]
    named -->|"No / auto / tier alias /<br/>its hosts down"| classify["Classify: size, code?, vision?, tools?<br/>(tier alias pins the size)"]
    classify --> rank["Score every (host, model)"]
    hosts --> dispatch
    rank --> dispatch["Dispatch to best candidate"]
    dispatch --> ok{"Connected, not 404/5xx, not a<br/>tool rejection (or last candidate)?"}
    ok -->|Yes| resp["Stream response<br/>X-Router-Mode: discovery"]
    ok -->|No| next{"More candidates?"}
    next -->|Yes| dispatch
    next -->|No| err["502 with last error"]
```

Two checks come first and skip classification: `x-router-subscription: 1`
goes to the subscription gateway, and a configured cloud ID to LiteLLM (§4.2).

A named model whose hosts are all down is routed by content with
`X-Router-Warning: model-unavailable`. An image request with no vision
candidate gets `X-Router-Warning: no-vision-model` (400 with `vision_strict =
true`); a tool request whose candidates all lack tools gets `no-tool-model`
(400 `no_tool_model` with `tools_strict = true`).

### 5.2 Scoring

| Signal | Effect |
|---|---|
| **Size-band fit** | Class → band `0:9`, `9:20`, `20:70`, `70:999` B (ceilings exclusive). In band scores 1.0, outside decays by `band_falloff`; if nothing is in band, candidates are ordered by distance to it |
| **Extremes within class** | Large requests bias larger, small requests smaller |
| **Code** | `+code_match` for code→code model; `−code_match × offtask_penalty` for a code model on prose |
| **Vision** | `+vision_match` for image→vision model; `−vision_match` otherwise; small penalty for a vision model on text |
| **Residency** | `+loaded_bonus` for models reported loaded (LM Studio, Strata-style); `lmstudio_loaded_only` excludes cold LM Studio models |
| **Unknown size** | `unknown_params` (0.3): usable, never preferred |
| **Embeddings** | Structurally excluded; naming one is a 400 |
| **Tools** | On a tool request, models known to lack tools are excluded (unless nothing else is left); `+tool_match` for reported support over unknown. Support comes from Ollama's `/api/show` capabilities (also AirLLM's and the llama.cpp bridge's, which reads them from the loaded GGUF's chat template unless `MODEL_CAPABILITIES` lists them), LM Studio's `trained_for_tool_use`, and `tool_kinds` in `router.ini` for the `/v1/models` kinds (all six Strata-style kinds by default; their text models count as capable, image generators not). Shown as `tools` in `/routing/inventory` |
| **Context length** | Recorded in `/routing/inventory`, not scored: Ollama the smaller of model limit and configured `num_ctx`; the llama.cpp bridge its per-slot context; AirLLM its window; the `/v1/models` kinds `context_length`, `max_model_len`, `context_window` or `meta.n_ctx`. Ollama's `/api/show` answer is cached per model digest for `show_cache_seconds` (3600; 60 s for a server that lists no digest, such as the llama.cpp bridge, whose settings can change unseen), keeping the last good answer. It can overstate served context; the agent and Honcho dispatchers use it (§17.1). Beside it, `served_context_length` is set only when the value is what the server serves now (LM Studio's loaded instance, per request: `context_length / parallel` unless `lmstudio_unified_kv = true`; a `num_ctx`, the bridge's slot, AirLLM's window, the `/v1/models` kinds), never a model's own limit; `/v1/models` advertises it as `context_length` for a name every server of which reports one |
| **Load** | `−busy_penalty` (0.03) × the share of the server's slots in use, at most one whole `busy_penalty` while `spill` is on. Counted: the router's own, and those the agents' dispatchers report ([sub-tasks](ROUTING.md#sub-tasks-of-agents)) (counted from sending it until its body is relayed, it fails or the client leaves; what other clients send a server directly is not seen). An equally good idle server therefore wins. `busy_penalty = 0` turns it off, spill included |
| **Spill** | `spread_load`, after the ranking: when the first candidate's server has no free slot, order by rounds of requests ahead (`load // slots`), then class (the requested one, bigger ones, smaller ones), then loaded before cold, then the ranking. Skips models whose context the prompt exceeds, blind ones for images, and for tools those below `tools_spill_min_class`; a named tier is a minimum. An agent's task under way moves only to its own class or a bigger one. `[balancing] spill`; see [ROUTING.md](ROUTING.md#when-a-class-is-busy) |
| **Tier models** | With `[balancing] tier_models = true` (default), a model that `litellm_config.yaml` assigns to the requested class's tier (one deployment per tier, host and model: `set-model`, `set-server-model`, `add-model`) fits that band whatever its size (fit 1.0, distance 0), takes no within-band size bias, and gets `+tier_member` (0.2, above `prefer_larger`). A tier's models therefore tie with each other and rank before models that are only the right size, so `auto` and the tier alias rotate a class's requests across all of them and their hosts. Names compare case-insensitively, with `:latest` the same as no tag. The file (`tier_config`, default beside `router.ini`) is read again when its mtime changes, checked on every discovery refresh; `/routing/inventory` reports `tier_models` and `/routing/explain` each candidate's `tiers` |
| **Tie order** | Candidates within `tie_epsilon` are tried least busy first, then the one the conversation used last (affinity), otherwise in rotation. For a tool request only the same model on several hosts takes part, so an agent loop keeps one model: the one its task has been using, while that is among the tied. When the tied models are all models of the requested tier and affinity is on, each new task takes the next of them in rotation and keeps it through its affinity |
| **Affinity** | A conversation prefers the server and model that answered it last, for `sticky_seconds` (1800) after that answer, so its prompt cache is reused and its model does not change between equal choices. It only orders tied candidates: a better score or a less busy server still wins, and the conversation then stays with that one. Conversations are told apart by a hash of how they began (through the first assistant reply once there is one, so two that open alike differ from their second turn); at most 4096 are remembered. A named model's hosts are ordered the same way. `sticky_seconds = 0` turns it off |

Sizes come from `details.parameter_size` (Ollama), `params_string` (LM Studio)
or `parameter_size` (OpenAI-style), else the tag (`qwen3:14b` → 14B), else
`[model_sizes]` for an exact ID (§15). All weights, bands and keywords live in
`router.ini`.

**Sub-tasks.** The alias `subagent` (`place_subagent`) is ordered by load
before fit: share of slots in use, then the server unused longest by a
conversation, then the score above. `POST /routing/place` ranks a dispatcher's
request and reserves its first server in one step (dropped when the client
confirms it, or after 15 s); `POST /routing/leases` replaces a client's list of
requests in flight (forgotten 90 s after its last report). Every report is the
whole list, so a lost one or a restarted router is put right by the next. The
inventory's `leases: true` tells a dispatcher that the router takes them, and
`spill: true` that it may ask, with `home`, whether a task should leave its full
server (a candidate marked `stopgap` is not kept for the task's next turn); with
an older router it ranks by `/routing/explain` as before. See
[ROUTING.md](ROUTING.md#sub-tasks-of-agents).

### 5.3 Dispatch and degradation

Chat goes to `<base>/v1/chat/completions` with the real model name and the
backend's own token from `secrets.env`; the client's `Authorization` is never
forwarded. Retries happen only **before** the first byte reaches the client. A
404/5xx from the *last* candidate is passed through.

| Layer | Trigger | Behaviour |
|---|---|---|
| 1. Best candidate | Normal | Direct dispatch |
| 2. Fail-forward | Connect error/timeout (host marked down), transport error, 404, 5xx; on a tool request a 400 rejecting tools (the model is skipped for tool requests until the next poll). Other 400s, including malformed `tools`, are returned and nothing is demoted | Next candidate |
| 3. LiteLLM | Discovery off or inventory empty | Static tiers with LiteLLM's fallbacks |

`[http] connect_timeout_seconds` (3) bounds how long a dead host delays
failover; `read_timeout_seconds` (300) bounds the gap between bytes
(`manage-model-servers set-read-timeout`; deploying TrashCanAI raises it to fit
that server's prompt speed and context).

**Kindi.** Kindi serves one request at a time and can read a long prompt for
minutes, so `kindi_read_timeout_seconds` (3600, never below the general read
timeout) applies to Kindi hosts, and to the LiteLLM hop when the tier contains
Kindi. Kindi deployments in `litellm_config.yaml` get that `timeout` (kept in
step by regeneration and `apply`; others keep 600) and Kindi tiers a
`model_group_retry_policy` (no retry after a timeout, one after a 429); because
that policy names no other error, the router sends
`x-litellm-num-retries: 1` for them. A Kindi tier is a fallback only for
another Kindi tier on other servers. A Kindi request sent but unanswered within
the budget is never replayed: the router and the Hermes, OpenClaw and Honcho
dispatchers answer 424 with `x-should-retry: false` (LiteLLM's 408 on a Kindi
tier becomes the same) and then send that Kindi nothing until its `/health`
shows it idle, answering a retryable 503 meanwhile. Details:
[Kindi README](targets/kindi/README.md#timeouts-and-retries).

### 5.4 Image generation

`POST /v1/images/generations` is the OpenAI images API, answered from the
router's own image servers:

* **Colibri** CTs serving an image model (Qwen-Image-2.1): their `/v1/models`
  entry declares `"capabilities": ["image_generation"]`, so discovery files it
  under `INVENTORY["images"]`, never with the chat models. The request goes to
  the CT's own `/v1/images/generations` with its key, `n` = 1 per call (the
  router loops for `n` > 1, up to `[images] max_n`), `response_format` =
  `b64_json` and the size rounded to colibri's multiple of 32 (256-2048).
  `stream: true` is relayed as colibri's SSE.
* **ComfyUI** CTs in `COMFYUI_SERVERS` (`manage-model-servers set-comfyui` /
  `add-comfyui`; the ComfyUI provisioner adds its CT). Discovery reads
  `/system_stats` and the three loaders' `/object_info` and offers
  `flux2-klein-4b-comfyui` / `flux2-klein-9b-comfyui` when ComfyUI lists that
  variant's diffusion model, text encoder and VAE. A request fills the
  variant's workflow (`targets/comfyui/flux2-klein-*-api.json`, copied into
  router.py and checked equal by the tests) with the prompt, size (multiple of
  16), steps, seed and `n` as the batch, queues it (`POST /prompt`), polls
  `/history/<id>` every `comfyui_poll_seconds`, fetches the pictures from
  `/view` and answers `b64_json`. A job past `read_timeout_seconds` is
  cancelled by its own ID, whether queued or running. The router also detects
  a disconnected client while polling and cancels that client's job.

The model name is the `[images] alias` (`image`, Open WebUI's) or an image
model's own name. The alias tries `[images] prefer` (`comfyui, colibri`)
first, then the least busy, and fails forward on a connect error (host marked
down), a transport error, a failed ComfyUI job or a 5xx (Colibri's full queue
is 503); a 400 is returned as is. `[images] read_timeout_seconds` (900) bounds
one picture. A configured cloud image model (`openai/gpt-image-1`,
`gemini/imagen-...`) goes to LiteLLM only when named, as cloud chat models do;
an unknown name also goes to LiteLLM, as before. `tools/webui-images.py` sets
Open WebUI up. On 0.13 (the pin) it writes one OpenAI image connection,
`osr-router`: base `http://127.0.0.1:8000/v1`, the router key, open to all
users, generation only, models the `image` alias plus the image models the
router lists at that moment, and the alias as the default model. Open WebUI
0.13 would list a connection's models live only from `/models` with
LiteLLM-style modes in `/model/info`, and the router keeps image models out of
`/v1/models` so they never show as chat models, so the list is written when
the helper runs. On 0.12.4 it sets the single engine the same way and patches
that version's image picker to read the router's live `/v1/images/models`; the
installer and manager reapply that patch after pip installs 0.12.4.

---

## 6. Configuration architecture

Configuration is **version controlled in Gitea and injected at provisioning**.

```
services/osr-router/     router.py  router.ini  requirements.txt  *.service
services/litellm-proxy/     litellm_config.yaml  requirements.txt/.lock  *.service
services/osr-monitor/    monitor.py monitor.ini requirements.txt  *.service
services/open-webui/        requirements.txt  *.service
env/router.env              shared env for router/LiteLLM/monitor (no secrets)
env/openwebui.env           Open WebUI environment
install/apply-config.sh     copies everything into its runtime location
install/manage-model-servers.sh   management tool (§6.1)
install/update-router.sh    in-container component updater
targets/<name>/             model targets, services, companions and coordination tools (§16, §17)
targets/*.sh, *.pl          shared helpers: pve-select, nvidia-lxc, signal-rollback, upgrade-guard, pve-firewall-swap
tools/                      sync-embedded.py, update-router-services.sh, upgrade-all.sh, pct-cluster.sh,
                            cluster-lib.sh, setup-cluster-ssh.sh, setup-host-gpu.sh,
                            install-nvidia-driver.sh, update-gpu-drivers.sh,
                            install-{gitea,mattermost}.sh (--create-only forwarders),
                            install-{mqtt,hcom}.sh (coordination provisioners, §17.7),
                            install-monitoring.sh, add-monitoring-host.sh (monitoring target, §17.10)
tests/, .gitea/workflows/   tests and CI (§18)
```

One directory per service lets each unit, code, tunables and pins version
independently. Secrets live outside git in `/app/router/secrets.env`. The
coordination targets keep their private configuration outside Gitea too
(§9, §17.7).

**Why pull at provisioning, not on start.** A `git pull` in `ExecStartPre`
would make Gitea a boot dependency and turn a bad commit into a failed boot.
Changes on a running CT are explicit: `git pull`, then `manage-model-servers
apply`.

### 6.1 `manage-model-servers`

Seeded at `install/manage-model-servers.sh` and symlinked to
`/usr/local/bin/manage-model-servers` (commands in the [model server guide](MODEL_SERVERS.md)). It rewrites
`MODEL_SERVERS` and `BACKEND_*` in `env/router.env` and regenerates
`litellm_config.yaml`.

* **Servers are keyed by URL, never by index.** Non-Ollama servers carry a kind
  prefix (`maya+http://host:8080`); a typed `host:port` resolves to the stored
  entry whatever its kind.
* **New hosts are identified before they are accepted** (§15.3) and must list
  models (`--no-probe` overrides). Model tags are checked on the affected
  servers before they are written.
* **Models are per (tier, server)**, as in LiteLLM's model list, and a pair
  may hold several (`set-model` / `set-server-model` take a comma list;
  `add-model` / `remove-model` change one), each its own deployment.
  Regeneration keeps each pair's tags and the whole `router_settings` block;
  fallbacks are rebuilt from existing tiers. A tier's models govern the
  LiteLLM path and keep-alive pinning, and lead that tier's discovery ranking
  (§5.2 Tier models).
* The env rewrite keeps `0640 root:osr-router`; secret keys are refused in
  `env/router.env` and written to `secrets.env`. Anything `router.ini` omits
  uses `router.py`'s defaults. `apply` and `commit` also remove settings older
  installers left in `router.env` that nothing reads or that only repeat
  another setting (`tidy_env`); a value that differs from what it would repeat
  is kept.
* **`apply` validates, snapshots, applies, health-checks and restores on
  failure**, restarting only services whose inputs changed and syncing the
  LiteLLM and Open WebUI venvs with their requirements (backing up `webui.db` and keeping
  the previous LiteLLM venv for the rollback). Validation needs PyYAML, from
  `python3` or the LiteLLM venv. With neither, `apply` builds that venv first,
  and refuses to apply if there is still no parser.
* `commit` pushes with the deploy token through a temporary 0600 credential
  file in the remote's URL scheme (git will not match `https://` credentials to
  `http://`), with prompting disabled so a bad token fails at once.
* Guard rails: server count limits, unknown tier, unconfigured server,
  duplicate address, `ollama/` prefix, empty-tier warning.

**Component updates.** `install/update-router.sh` (in the CT) replaces only the
files in `INSTALLER_OWNED_CODE`, checks LF endings and bash/Python syntax before
committing, and runs `apply --all` after a venv rebuild.
`tools/update-router-services.sh` drives it from the host or a second clone
([updating guide](UPDATING.md#router-components)).
`tools/upgrade-all.sh` upgrades the router and every target in a Proxmox
cluster in dependency order through their own update paths (§16), with a
before/after functional check and a Proxmox snapshot around each, then prompts
or follows `--on-failure` when one fails
([updating guide](UPDATING.md#everything-at-once)). Before the plan it shows, per CT, the
version installed there (one probe per CT, `INSTALLED_PROBE`) beside the pin and the newest upstream release (GitHub,
PyPI, npm) and whether the CT is up to date (`release_status`), and repeats that
above each question on which to install (`--latest`, `--pinned`); components
without a pin are compared with their newest upstream release (`UPSTREAM_FOLLOWED`);
a chosen latest reaches the installer through its own version variables. Snapshots are deleted after success
or a verified rollback; any other failure keeps its snapshot for recovery. A provisioner's
failure defaults to rolling back, because a
provisioner can stop after changing the CT. Hermes Agent's own code is not
pinned: it moves only with `--update-hermes` (`hermes update`), never past a
`HERMES_COMMIT` pin, and Hermes's API server, dispatcher and web UI (the gateway's
Webapp, which replaces the deprecated dashboard on 9119) are checked over HTTP. It runs on one node. Proxmox's `pct`
acts only on its own node's CTs, so the run puts `tools/pct-cluster.sh` first
on `PATH` as `pct` for itself and every provisioner. That wrapper runs the real
`pct` on the CT's node, over root SSH for another node with Proxmox VE 9's own
options (the node name as `HostKeyAlias`, the host key pinned in
`/etc/pve/nodes/<node>/ssh_known_hosts` when published, its address from `/etc/pve/.members`),
streaming `push`/`pull` files. Provisioners also get `PVE_LXC_DIR` pointing at a view of every node's
CT configurations, which their shared `pve-select.sh` helpers read for tags and
addresses. So they reach a router, Honcho, broker or Mattermost CT on any node
without node-specific code. Offline or unreachable nodes are reported and
their CTs are not run. On a terminal the run first offers
`tools/setup-cluster-ssh.sh` for unreachable nodes, then checks them again. A
lock in `/etc/pve/priv` allows one run per cluster.

`tools/cluster-lib.sh` holds that setup and gives it to the other tools
([updating guide](UPDATING.md#from-any-node)). A tool that works in a CT uses
`cluster_env` (the wrapper and the view). One that works on a host uses
`cluster_relay`: it copies `tools/`, `targets/`, `services/` and `install/` to a
private temporary directory on that node, runs the same tool there with
`OSR_CLUSTER_RELAY=1` (so it goes no further), and removes the copy. Settings
travel in a 0600 file, not on a command line. `setup-host-gpu.sh` searches other
nodes only on a terminal, because the installer and provisioners read its output
and mean their own node.

**Config lock.** Writers take an `flock` on
`/run/lock/open-smart-router-config.lock`. `update-router.sh` passes its held
descriptor to the `apply`/`commit` it runs (`CONFIG_LOCK_INHERITED_FD`), which
verifies it really holds the lock. The lock ends with its process;
`clear-lock [--force]` reports, or stops, a hung holder.

---

## 7. Provisioning architecture

The installer validates prompts, storage, network, GPU requirements and Gitea
credentials before creating the router CT. On a cluster it also runs
`tools/setup-cluster-ssh.sh` (`CLUSTER_SSH=fix|check|skip`). That tool checks
root SSH from this node to every node and between all nodes, against each
node's pinned host key. It repairs with `pvecm updatecerts` here and on the
nodes it reaches, and on a terminal can sign in once with a node's root
password; an unverifiable host key must be confirmed by fingerprint first.
Remote repairs need the same consent as local ones (`--yes`, or a terminal
answer). `pvecm updatecerts` imports keys from a regular
`/root/.ssh/authorized_keys` or an existing `authorized_keys.org` into the
shared cluster file. The tool lists entries that could change root SSH access
on every node and asks before proceeding; unattended, it leaves that node
alone. That only postpones the import, since pve-cluster runs
`pvecm updatecerts --silent` whenever it starts; the tool says so, and that
removing the entries (and any `authorized_keys.org`) is what keeps them local.
Upgrades from any node then reach every node; a leftover problem is a warning,
since the router itself does not need it. Selected Gitea and Mattermost CTs
are created on the node running the installer, as are all other new CTs. They
come first and supply their URL, token and webhook as prompt defaults. It then
seeds missing configuration in Gitea (or ships a local tree), creates the
router CT, clones and applies the configuration, starts the four core services,
then attempts the local Prometheus and Grafana setup and a host temperature
exporter with a second authenticated scrape;
a failed router build removes its half-built CT. Every new CT's ID defaults
to the cluster's next free ID (`pvesh get /cluster/nextid`); the installer
steps past IDs it has already given out in the run, since none of its CTs
exists until created, and each provisioner (through `pve_new_ct_id` in
`targets/pve-select.sh`) offers it to a person or takes it unattended. A preset
or typed ID overrides it; dry runs make no query and need an explicit ID.
Addresses are never chosen automatically.

Selected model targets become the first server entries and are provisioned
after the router starts; Strata-style keys are passed on stdin to
`set-<kind>-token`, followed by one `apply`. Honcho is provisioned before the
agents; companions that register with Open WebUI (OpenCode, Pithagoras, Vibe and DeepSeek
Harness included, for their chat endpoints) wait for its admin API key; without
one DeepSeek Harness is installed without its endpoint. Each target uses its own CT settings; a target
failure leaves the router running with a retry summary.
`NONINTERACTIVE=true` refuses selected targets (they need interactive steps).

MQTT and hcom are standalone follow-ups: `tools/install-mqtt.sh` provisions the
broker, then `tools/install-hcom.sh` attaches each existing agent CT
(`HCOM_TARGET` = `hermes`, `openclaw`, `deepseek-harness`, `opencode`, `pithagoras`, `vibe` or `observer`;
creates no CT). The observer can share the broker CT and needs a configured
Mattermost CT. All offer a dry run; the broker bundle moves through private
`pct` files; reruns keep credentials, repair drift and restore managed files on
failure (§17.7).

Committed configuration wins over installer defaults; installer-owned code is
updated when `CONFIG_UPDATE_CODE=true`, and `tools/sync-embedded.py` keeps the
installer's embedded copies in sync with their sources. When the default
repository `open-smart-router` does not exist but the pre-rename
`ollama-smart-router` does, the installer uses that one
(`GITEA_REPO_LEGACY_NAME`), so a rerun never seeds an empty repository beside
committed configuration. The router and monitor
use Debian 13's Python 3.13; LiteLLM has its own hash-locked venv; Open WebUI
needs Python 3.11–3.12, so 3.12 is found or provisioned and tested as the
service account before its venv is built.

## 8. Network and ports

| Port | Service | Binding | Exposure |
|---|---|---|---|
| 8000 | Smart Router | `0.0.0.0` | LAN API |
| 8080 | Open WebUI | `0.0.0.0` | LAN UI (port chosen at install) |
| 4000 | LiteLLM | `127.0.0.1` | CT-local only |
| 9090 | OSR Prometheus | `127.0.0.1` | CT-local scrape store and query API; 15-second authenticated scrape, 7-day/512-MB block retention |
| 9408 | Host temperature exporter | Proxmox bridge IPv4 | Router CT Prometheus → host CPU/GPU sensors; bearer token and router source IP required |
| 3000 | Grafana in router CT | `0.0.0.0` | Browser dashboard with login; installer adds a trusted-CIDR firewall rule when enabled |
| 443 | Cloud APIs; subscription gateway | Outbound | LiteLLM → providers; router → gateway (any HTTPS port, or loopback HTTP) |
| 11434 / 1234 / 8080 / 8093 | Model hosts | Outbound | Router, LiteLLM, monitor, agent and Honcho dispatchers → pool |
| 8000 / 20000-29999 | Open Terminal gateway / per-user workspaces | `0.0.0.0` / `127.0.0.1` in its CT | Open WebUI and connected agents → gateway → each user's workspace |
| 8642 / 8765 | Hermes API / local dispatcher | `0.0.0.0` / `127.0.0.1` in its CT | Open WebUI → Hermes; dispatcher → router metadata and model servers |
| 9119 | Hermes web UI: the gateway's Webapp (`hermes-dashboard` on a Hermes without it) | `0.0.0.0` in its CT, when enabled | Authenticated browser UI |
| 8082 | llama.cpp Monitor Dashboard | `0.0.0.0` in the llama.cpp CT (`DASHBOARD_HOST`/`DASHBOARD_PORT`) | Read-only browser page, no authentication; reads llama-server's `/metrics` and filtered `/slots` on loopback |
| 18789 / 8765 | OpenClaw Gateway (API, Control UI) / dispatcher | `0.0.0.0` (loopback without Open WebUI and Control UI) / `127.0.0.1` | Open WebUI and browsers → OpenClaw; dispatcher as for Hermes |
| 3080 / 3081 | DeepSeek Harness Web UI / chat endpoint | CT IPv4 address / CT IPv4 address when Open WebUI is on | Browser UI, inbound limited by `DSH_ACCESS_CIDR`; Open WebUI (bearer key) → chat endpoint → Harness's ACP server on a local socket, inbound from the router only |
| 4096 / 4097 / 8765 | OpenCode server (web UI, API) / chat endpoint / dispatcher | `0.0.0.0` (loopback with `OPENCODE_WEB=false`) / `0.0.0.0` when Open WebUI is on / `127.0.0.1` | Browsers (Basic auth) → OpenCode, inbound limited by `OPENCODE_ACCESS_CIDR`; Open WebUI (bearer key) → chat endpoint → OpenCode on loopback, inbound from the router only; dispatcher as for Hermes |
| 4100 / 4101 / 8765 | Pithagoras portal / chat endpoint / dispatcher | `0.0.0.0` / `0.0.0.0` when Open WebUI is on / `127.0.0.1` | Browsers (password) → portal, inbound limited by `PITHAGORAS_ACCESS_CIDR`; Open WebUI (bearer key) → chat endpoint → portal on loopback, inbound from the router only; dispatcher as for Hermes |
| 4111 / 8765 | Vibe chat endpoint / dispatcher | `0.0.0.0` when Open WebUI is on / `127.0.0.1` | Open WebUI (bearer key) → chat endpoint → Vibe's ACP server on a local socket, inbound from the router only; dispatcher as for Hermes. Vibe has no web UI |
| 8000 / 3000 / 8010, 3010 / 8765, 8766 | Honcho gateway (API / MCP) / Honcho API, MCP / proxy, embeddings | In its CT / in its CT / `127.0.0.1` / `127.0.0.1` | Open WebUI and selected agents → gateway (own keys; a workspace per Open WebUI user) → Honcho; source-restricted firewall |
| 8090 / 8091 / 8092, 8766, 5432 | RAG REST API / MCP gateway / MCP server, embeddings, PostgreSQL | In its CT / in its CT / `127.0.0.1` | Open WebUI and admitted agents (own keys) → gateway → MCP server; administrators (`RAG_ADMIN_CIDRS`) and agents with an upload key → API; source-restricted firewall. The url connector reads public hosts only |
| 8095 / 8765, 8766 | Memora service (MCP, REST) / chat proxy, embeddings | In its CT / `127.0.0.1` | Open WebUI and admitted agents (own keys; a memory per Open WebUI user) → Memora; its proxy → router inventory and model servers; source-restricted firewall |
| 8888 / 8010, 8765, 8766, 5432 | Mem0 gateway (MCP and REST) / Mem0 server, chat proxy, embeddings, PostgreSQL | In its CT / `127.0.0.1` | Open WebUI and admitted agents (own keys; a memory per Open WebUI user and per agent) → gateway → Mem0; source-restricted firewall |
| 8096 / 8010, 8765, 8766 | Agentic Memora gateway (MCP and REST) / agentic-box/memora server, chat proxy, embeddings | In its CT / `127.0.0.1` | Open WebUI and admitted agents (own keys; a database per Open WebUI user and per agent) → gateway → server; its proxy → router inventory and model servers; source-restricted firewall |
| 8188 | ComfyUI | `0.0.0.0` in its CT | Router → ComfyUI (`/prompt`, `/history`, `/view`); Open WebUI → ComfyUI (HTTP and WebSocket) only with its direct ComfyUI engine |
| 3001 | FreeLLMAPI dashboard and API | `0.0.0.0` in its CT | Router and `FREELLMAPI_ACCESS_CIDR` → FreeLLMAPI; FreeLLMAPI → cloud providers (outbound HTTPS) |
| 3000 / 8065 | Gitea / Mattermost | CT addresses | Configuration repository / alerts and handoffs |
| 1883, or 8883 for TLS | MQTT broker | `MQTT_BIND_IP` (CT IP; loopback for direct guest installs) | Relays → broker; inbound limited by `MQTT_CLIENT_CIDR` |
| 3000 / 80 / 9090, 9095, 9115, 9221 | Monitoring: Grafana / ntfy (`NTFY_PORT`) / Prometheus, ntfy metrics, blackbox and Proxmox VE exporters | `0.0.0.0` / `0.0.0.0` / `127.0.0.1` in the monitoring CT | Browsers and phones from `MONITORING_ACCESS_CIDR`; monitoring CT → every probed service (a `# osr-monitoring-probe` rule in CTs that drop inbound), router `/metrics`, PVE API `:8006`, host temperature exporter `:9408` |
| 9100 | node_exporter on hosts added with `add-host.sh` | The host's address towards the monitoring CT | Monitoring CT → host, basic authentication; opened for the CT only in ufw, firewalld or the Proxmox host firewall |

With the router CT's firewall enabled, the installer accepts TCP 22, 8000 and
the Open WebUI port from `API_ALLOW_CIDR` (SSH is included because enabling the
firewall sets the input policy to drop). Target CTs are created with
`firewall=1`. Open Terminal admits the router and each connected agent CT (one
`# osr-open-terminal-client <agent>-<ct>` rule each, kept by the agent's
provisioner); Hermes, OpenClaw and ComfyUI admit only the router's address (ComfyUI also `UI_ALLOW_CIDR`; Hermes's web UI on 9119 and
OpenClaw's Control UI anyone); Honcho admits the router and selected agents, as do Memora, Mem0 and Agentic Memora; RAG
the same, and administrators to its API;
DeepSeek Harness `DSH_ACCESS_CIDR`, OpenCode `OPENCODE_ACCESS_CIDR` and Pithagoras `PITHAGORAS_ACCESS_CIDR` (and
each the router to its chat endpoint); Vibe only the router, to its chat endpoint; FreeLLMAPI the router and
`FREELLMAPI_ACCESS_CIDR` to its one port; model
targets leave rules to the operator. Hermes, OpenClaw, OpenCode, Pithagoras and Vibe also restrict egress by default to the router API, the
registered model servers, Honcho and Open Terminal when set, DNS and internet
HTTP(S) (§17.1, §17.4, §17.8, §17.15, §17.16). Honcho, Memora, Mem0, Agentic Memora and
DeepSeek Harness keep one tagged rule each in the router CT's firewall file so
they can reach its API. hcom adds owned outbound rules to the broker (and, for
an observer, Mattermost) before an agent's private-address drops. The MQTT
target installs its own inbound allowlist, effective only with the host or
datacenter firewall enabled. Provisioners that rewrite an existing firewall
file (Hermes, OpenClaw, OpenCode, Pithagoras, Vibe, Honcho, RAG, Memora, Mem0, Agentic Memora, DeepSeek Harness, hcom, MQTT, and the agents'
rule in the Open Terminal CT's file) go through
`targets/pve-firewall-swap.pl`, under the CT's lock and only if the file is
unchanged. No agent coordination API is added to the router.

---

## 9. Security model

* Unprivileged LXCs; non-login service accounts (one per target, §16);
  hardened units (§3).
* The root password is set with `chpasswd` over stdin, never as an argument.
* Config files are **built on the host and pushed in**, never assembled by an
  inner shell, so `'`, `$` or backticks in a token cannot break quoting.
* The cloned repo is `root:root` and `go-rwx` (git writes 0644 by default).
* Tokens reach curl through a file descriptor or header file, never argv.

| Secret | At rest | Notes |
|---|---|---|
| Gitea deploy token, Mattermost webhook | `/app/router/secrets.env` (0640 root:osr-router) | Never committed; moved out of `env/router.env` by `commit`/`apply` |
| `LITELLM_MASTER_KEY` | `secrets.env` | Generated; the router's key for the local LiteLLM, never sent elsewhere |
| `ROUTER_API_KEY` (= Open WebUI `OPENAI_API_KEYS`) | `secrets.env` | Generated on new installs; `set-api-key` |
| `LMSTUDIO_API_TOKEN`, `STRATA_API_KEY`, `BASALT_API_KEY`, `MAYA_API_KEY`, `XOLOTL_API_KEY`, `AVALON_API_KEY`, `KINDI_API_KEY`, `COLIBRI_API_KEY`, `POLYSTRATA_API_KEY`, `MAGNITUDE_API_KEY`, `TRASHCANAI_API_KEY` | `secrets.env` | `set-<kind>-token`; sent only to that kind; LiteLLM reads `os.environ/...` |
| `OPENAI_API_KEY`, `ANTHROPIC_API_KEY`, `GEMINI_API_KEY` | `secrets.env` | `set-cloud-key`; never forwarded to clients |
| Codex/Claude Code logins, gateway virtual keys | Not kept by OSR | Sent per request and passed through to the subscription gateway |
| Target API keys | `/etc/<target>-target/api-key` (0600) in each target CT; also Xolotl's `/etc/xolotl/xolotl-ds41.json`, Avalon's `/etc/avalon/api-key`, Kindi's `/etc/kindi/kindi.conf` (0640, service group) and Colibri's `/etc/colibri-target/secrets.env` (0600, read by systemd as `COLI_API_KEY`) | Generated in the CT; never in a unit, log or the router's process list |
| Open Terminal client keys | Open WebUI's: `/etc/open-terminal/api-key` (0600) and the Open WebUI connection; each agent's: its CT (`~hermes/.hermes/.env`, `~openclaw/.openclaw/.env`, `/etc/deepseek-harness/` and service env, `/etc/opencode-target/opencode.env`, `/etc/pithagoras-target/pithagoras.env`, `~vibe/.vibe/.env`); the terminal keeps only SHA-256 hashes (`clients.json`, 0640 root:ot-gateway) | Open WebUI's generated by the terminal provisioner; agents' issued by `open-terminal-clients` and kept while valid |
| Open Terminal workspace keys | `/etc/open-terminal/ws/<id>.env` (0600 root) | One per workspace, generated by the spawner; reaches only that workspace |
| Hermes API server key | `/etc/hermes-target/api-key` (0600), `~hermes/.hermes/.env` (0600); Open WebUI connection | Generated in the Hermes CT |
| Router and backend keys in the Hermes CT | `~hermes/.hermes/.env` (router key); `/etc/hermes-target/backend-keys` (0640) | Pushed as 0600 files; `--reconfigure` after rotation |
| OpenClaw Gateway token | `/etc/openclaw-target/api-key` (0600), `~openclaw/.openclaw/.env` (`OPENCLAW_GATEWAY_TOKEN`; config holds an env SecretRef); Open WebUI connection | Also the Control UI login |
| Router and backend keys in the OpenClaw CT | `/etc/openclaw-target/router.env`, `backend-keys` (0640 root:openclaw-direct) | Readable only by the dispatcher's account |
| Honcho JWT secret, admin key | `/etc/honcho-target/` in the Honcho CT (the secret 0640 root:honcho-gateway) | Never leave the CT; the gateway signs a key per workspace with the secret; `--rotate-keys` |
| Honcho client keys | Open WebUI's: `/etc/honcho-target/openwebui-key` (0600) and the Open WebUI connection; each agent's: its CT (`honcho-api-key` in its deploy directory and Honcho settings); Honcho keeps only SHA-256 hashes (`clients.json`, 0640 root:honcho-gateway) | Open WebUI's generated by the Honcho installer (`--rotate-keys` replaces it); agents' issued by `honcho-clients` and kept while valid |
| RAG keys | `/etc/osr-rag/` in the RAG CT: `admin-api-key`, `openwebui-key`, `secrets.env` (gateway to MCP server) and `embedding.secrets.env` (0600 root); `clients.json` (hashes, 0640 root:osr-rag-keys); the Open WebUI connection; each agent's own CT (`/etc/osr-rag-client/key` for MCP, `upload-key` and `~/.osr-rag-upload-auth` for adding documents) | No database password (peer authentication); `--rotate-keys`; `rag-clients` issues and revokes the agents' |
| Memora keys | `/etc/osr-memora/` in the Memora CT: `openwebui-key` (0600 root), `clients.json` (hashes, 0640 root:osr-memora), `router-api-key` and `backend-keys` (0640 root:osr-memora-proxy); the Open WebUI connection; each agent's own CT | The memory service cannot read the router's and model servers' keys; `--rotate-keys`; `memora-clients` issues and revokes the agents' |
| Mem0 keys | `/etc/mem0-target/` in the Mem0 CT: `admin-api-key`, `openwebui-key`, `db-password`, `jwt-secret`, `mem0.env`, `gateway.env` (0600 root); `clients.json` (hashes, 0640 root:mem0-gateway); the Open WebUI connection; each agent's own CT | Mem0's administrator key never leaves the CT; `--rotate-keys` replaces it and Open WebUI's; `mem0-clients` issues and revokes the agents' |
| Agentic Memora keys | `/etc/agentic-memora-target/` in the Agentic Memora CT: `server-key` (gateway to server), `openwebui-key`, `server.env`, `gateway.env` (0600 root); `clients.json` (hashes, 0640 root:agentic-memora-gateway); `router-api-key` and `backend-keys` (0640 root:agentic-memora-proxy); the Open WebUI connection; each agent's own CT | The memory server cannot read the router's and model servers' keys; `--rotate-keys` replaces the internal key and Open WebUI's; `agentic-memora-clients` issues and revokes the agents' |
| Router key in the DeepSeek Harness CT | `/etc/deepseek-harness/service.env` (root-only), service environment | Readable by the agent's tools (§17.6) |
| DeepSeek Harness chat endpoint key | `/etc/deepseek-harness/api-key` (0600), `/etc/deepseek-harness/api.env` (root-only, read by systemd); Open WebUI connection | Generated once in the CT and kept while the endpoint is off; the endpoint runs as `deepseek-harness-api`, which the agent's account cannot read |
| OpenCode server password | `/etc/opencode-target/password` (0600), `/etc/opencode-target/opencode.env` (root-only, read by systemd; `OPENCODE_PASSWORD`) | Web UI login as `opencode`; in the server environment, so the agent's shell tool can read it |
| Router and backend keys in the OpenCode CT | `/etc/opencode-target/router.env`, `backend-keys` (0640 root:opencode-direct) | Readable only by the dispatcher's account |
| OpenCode chat endpoint key | `/etc/opencode-target/api-key` (0600), `/etc/opencode-target/api.env` (root-only, read by systemd, with the server password); Open WebUI connection | Generated once in the CT and kept while the endpoint is off; the endpoint runs as `opencode-api` |
| Pithagoras portal password | `/etc/pithagoras-target/password` (0600), `/etc/pithagoras-target/api.env` (root-only, read by systemd); the portal keeps a hash | Portal login; not in the agent's environment |
| Router and backend keys in the Pithagoras CT | `/etc/pithagoras-target/router.env`, `backend-keys` (0640 root:pithagoras-direct) | Readable only by the dispatcher's account |
| Pithagoras chat endpoint key | `/etc/pithagoras-target/api-key` (0600), `api.env`; Open WebUI connection | Generated once in the CT; the endpoint runs as `pithagoras-api` |
| Router and backend keys in the Vibe CT | `/etc/vibe-target/router.env`, `backend-keys` (0640 root:vibe-direct) | Readable only by the dispatcher's account |
| Vibe chat endpoint key | `/etc/vibe-target/api-key` (0600), `api.env` (root-only, read by systemd); Open WebUI connection | Generated once in the CT and kept while the endpoint is off; the endpoint runs as `vibe-api` |
| Hugging Face token (ComfyUI `klein-9b`) | Not kept: installer memory, a 0600 stage file and, during the guest step only, `/root/comfyui-target-deploy/hf-token` (0600) | Never in argv or the CT's environment; removed also on failure |
| MQTT password and hcom relay key/group | `/etc/mqtt-target/relay.json` (0600 root); each CT's `/var/lib/osr-hcom/.osr-hcom/config.toml` (0600 `osr-hcom`; `hermes` in native mode) | Per-group topic ACL; private `pct` transfer; never committed |
| Monitoring: Proxmox API token, router key, sensor token, ntfy and Grafana logins | `/etc/monitoring-target/pve.yml` (0600 root, `LoadCredential`), `/etc/monitoring-target/prometheus/` (0640 root:prometheus), `/etc/monitoring-target/secrets/` (0600), Grafana's contact point (0640 root:grafana) | Token `osr-monitoring@pve!prometheus` is `PVEAuditor` only, with privilege separation; ntfy denies anonymous access and Grafana's token may only publish to the alert topic |
| Mattermost handoff webhook | `/etc/mattermost-target/agent-handoffs-webhook-url`, observer `/etc/osr-hcom/mattermost-webhook` (0600 root) | Given only to the observer via systemd `LoadCredential` |

| Accepted risk | Mitigation |
|---|---|
| `GITEA_VERIFY_TLS=false` by default (TurnKey self-signed cert) | Install the appliance CA and run the installer with `GITEA_VERIFY_TLS=true` |
| Router API key optional | `set-api-key --generate`; firewall CIDR; TLS reverse proxy if exposed |
| Backend traffic is plain HTTP | Keep targets on a trusted segment; restrict their ports |
| A Strata-family key is also its admin key (Maya's dashboard) | Restrict the target port to the router CT |
| Gitea tokens cannot be limited to one repository | Dedicated non-admin account with access only to the config repository |
| LiteLLM listens without TLS | Loopback only, with a master key the router holds |
| Every router-key holder can spend cloud credit; Open WebUI lists cloud IDs | Opt-in per ID, never chosen by `auto`; restrict their visibility in Open WebUI |
| The gated 9B weights have no reviewed hash | Checked against Hugging Face's authenticated hash and the pinned size; `COMFYUI_KLEIN_9B_SHA256` pins it |
| ComfyUI has no authentication | Firewall allows only the router and `UI_ALLOW_CIDR`; unprivileged service that cannot write its code or venv (§17.3) |
| Hermes users can read router and backend keys and share one memory | Keep `hermes-agent` admin-only or one group; one Hermes profile per user or group |
| OpenClaw's chat token is full Gateway operator access; users share one agent | Token only in Open WebUI and root-only files; keep `openclaw` admin-only or one group; router and backend keys are out of the agent's reach |
| OpenClaw's installer chain is unpinned beyond nvm (Node, npm `latest`) | nvm's `install.sh` SHA-256-checked; Node checked against nodejs.org checksums; `OPENCLAW_VERSION`, `OPENCLAW_NODE_VERSION` pin releases |
| DeepSeek Harness tools can read the router and Honcho keys | Limit its Web UI (`DSH_ACCESS_CIDR`) to people trusted to operate OSR |
| Open WebUI chats with `deepseek-harness` run tools unattended (permission requests allowed once) as the agent, sharing its workspace and memory | Keep `deepseek-harness` admin-only or one group; `DSH_API_PERMISSIONS=reject`; the endpoint admits only the router and its bearer key |
| OpenCode's web UI is one shared account; its tools can read the server password, Open Terminal and Honcho keys | `OPENCODE_ACCESS_CIDR` narrow, plain HTTP only on a trusted LAN or VPN; router and backend keys are out of the agent's reach |
| Open WebUI chats with `opencode` run tools unattended (permission requests allowed once) in the shared workspace | Keep `opencode` admin-only or one group; `OPENCODE_API_PERMISSIONS=reject`; the endpoint admits only the router and its bearer key |
| Pithagoras runs commands without asking, for everyone who can sign in to its portal or chat with `pithagoras` in Open WebUI; its tools can read its memory and Open Terminal keys | `PITHAGORAS_ACCESS_CIDR` narrow, plain HTTP only on a trusted LAN or VPN, `pithagoras` admin-only or one group; router and backend keys are out of the agent's reach, and the unit confines writes to its home |
| Open WebUI chats with `vibe` run tools unattended (permission requests allowed once) in the shared workspace; its tools can read its memory and Open Terminal keys | Keep `vibe` admin-only or one group; `VIBE_API_PERMISSIONS=reject`; router and backend keys are out of the agent's reach, and the unit confines writes to its home |
| Open WebUI's one RAG key can assert any user's ID | The key stays server-side in Open WebUI; `RAG_WEBUI_ACCESS=keep` limits the tools to admins and those granted; grant the group `openwebui-users` only collections every user may read (§17.11) |
| The "Save to my documents" button runs inside Open WebUI and reads its stored chats and files | Admin-managed code from this repository; sends only the clicking user's own files, to their own collection, and only when they pass the tools' access grants. No per-user size quota |
| A model in an Open WebUI chat can save text to its user's RAG collection | It only adds, only there: no replace, delete or other collection; the tool's description limits it to what the user asks (§17.11) |
| Open WebUI's one Memora key can assert any user's ID; text a model saves can mislead later chats | The key stays server-side in Open WebUI; memories are per user or agent and shown as notes, not instructions; `memora_forget`, `memora-clients forget` (§17.12) |
| Open WebUI's one Mem0 key can assert any user's ID | The key stays server-side in Open WebUI; `MEM0_WEBUI_ACCESS=keep` limits the tools to admins and those granted (§17.13) |
| Open WebUI's one Agentic Memora key can assert any user's ID | The key stays server-side in Open WebUI; `AGENTIC_MEMORA_WEBUI_ACCESS=keep` limits the tools to admins and those granted (§17.14) |
| A model that obeys text hidden in a page can store, change or delete memories of its own user or agent | The gateway confines each client to its own scope; deleting everything needs an explicit confirmation argument in Mem0 and is not offered by Agentic Memora; the tools can be switched off per chat (§17.13, §17.14) |
| MQTT on 1883 authenticates without TLS | Trusted segment and source allowlist; `mqtts://` for untrusted networks; hcom encrypts payloads |
| Any holder of a group's key can send hcom remote requests to every peer | Key owned by `osr-hcom`; agents use a send-only socket that stamps the sender; one group per trusted set; native Hermes mode opts in |
| Agent memory plugins may capture bus content the agent reads | Separate stores, no bus-to-memory archive; absolute exclusion needs plugin capture-policy changes |

---

## 10. Failure modes

An unreachable model host is skipped until a good poll; another candidate may
answer before streaming begins. With no discovered hosts, routing falls back to
LiteLLM's static tiers, then errors if those fail. An empty `/v1/models` on a
Strata-style server or a rejected token removes its models from the inventory.
A failed `apply` restores the previous files and restarts affected services.
Target upgrades restore their previous runtime and report whether it runs
again. See the [troubleshooting table](TROUBLESHOOTING.md#troubleshooting).

A broker outage pauses cross-CT coordination only. MQTT retains a bounded
recent tail, not an unlimited offline queue. The Mattermost observer retries
failed HTTP delivery without advancing its cursor, then restarts under
systemd; a first install starts at the current tail, later starts resume the
saved cursor (or the newest event if the database was replaced while stopped).
A crash after HTTP acceptance but before the cursor is saved can duplicate a
post: delivery is at least once (§17.7).

## 11. Scaling and performance

* **Horizontal:** 1–20 hosts; tiers may hold several. LiteLLM load-balances the
  static path; the router sends equally good candidates the idle one first,
  keeps a conversation on its server and rotates otherwise (§5.2).
* **Vertical:** the CT is I/O-bound glue; 2 vCPU / 4 GB is sized for Open
  WebUI's embedding model, not routing.
* **Disk:** Open WebUI pulls CUDA torch by default (~7.5 GB venv). The CT has no
  GPU, so `TORCH_CPU_ONLY=true` installs CPU torch first and `apply` purges
  orphaned `nvidia-*`/`triton` wheels (if the CPU index is unreachable, it
  falls back to CUDA and removes nothing).
* **Discovery cost:** one model list per host per `refresh_seconds`, plus
  Ollama `/api/show` for a model whose digest is new, whose cached answer is
  older than `show_cache_seconds`, or on `/routing/refresh` (not with
  `?probe=false`).
* **Single-sequence targets:** AirLLM, Kindi, TrashCanAI and Maya (by default)
  serve one sequence at a time, which the router cannot see (§14).

---

## 12. Observability

The router exposes inventory, scored explanations and per-decision response
headers; the monitor logs failed webhook deliveries and posts host and
local-service transitions to Mattermost; the
[troubleshooting guide](TROUBLESHOOTING.md#troubleshooting) lists the commands.

Each request has an ID (`RequestMiddleware`, plain ASGI and outermost, so a
refused request has one too): the caller's `X-Request-ID` when it is a plain
token, else a random one. A context variable carries it, a filter on the
`router` logger puts it in front of every line logged for the request, the
answer returns it as `X-Router-Request-ID` (and `X-Request-ID` unless the
upstream set one), and upstream requests carry it as `X-Request-ID`. The same
middleware feeds `GET /metrics`: it reads the `X-Router-*` headers the router
put on the answer, so labels come only from the router's own inventory and
configuration, never from a request, and the series stay bounded (with a cap
as a last guard). Counters and histograms live in the process, without a
client library, and restart at zero; gauges are read from the inventory and
the in-flight counts when scraped. `/metrics` needs the router key. Agent dispatchers log
their own decisions (`hermes-direct`, `openclaw-direct`, `honcho-proxy`). The
coordination plane logs to `mosquitto.service` (broker),
`osr-hcom-relay.service` (each participant), `osr-hcom-bus@` units (each bus
request) and `osr-hcom-mattermost.service` (observer). `osr-bus status`,
`inbox` and `follow` go through the bus socket; `tui` is root-only. Handoff
posts include local event IDs and use a channel distinct from health alerts.

The router CT's Prometheus and Grafana see the router only. The monitoring
target (§17.10) adds the rest: a probe of every service endpoint, the Proxmox
VE API, the host sensors, and Grafana alert rules delivered through ntfy.

## 13. Key design decisions

| Decision | Rejected alternative | Reason |
|---|---|---|
| Routing in the router | Extend LiteLLM | LiteLLM's map is static YAML; discovery would mean reloading config per change |
| Direct dispatch | Always via LiteLLM | Inventory-aware ranking and better-informed fail-forward |
| Keep LiteLLM as fallback | Remove it | A tested static path, plus the non-chat routes |
| Pull config at provisioning | `ExecStartPre` pull | Gitea must not be a boot dependency |
| Separate Python + venv for Open WebUI | Shared venv | `<3.13` constraint; pins conflicting with LiteLLM |
| Keyword lists as JSON arrays | Comma-separated | Exact spacing matters: `"def "` must not match `default` |
| Seed only missing config | Always overwrite | Operator commits win |
| Embeddings excluded structurally | Score them low | A low score is still selectable |
| Kind in the entry prefix | Separate kind list | One string tells every component the API |
| One kind table per component, cross-checked by a test | Shared module | Router, monitor and the bash manager deploy separately |
| Secrets in `secrets.env` | Committed env | Tokens out of git, still readable by every unit |
| Targets in their own LXCs | Engines in the router CT | GPU, memory and disk stay off the router; a failed target is just a down host |
| Hermes as a second Open WebUI connection | Hermes as a pool kind | `auto` could route to Hermes, which calls `auto`: a loop; Hermes has no size or capabilities to score |
| OpenClaw and Honcho reuse Hermes's dispatcher (`DIRECT_ETC`, `DIRECT_SECRETS_FILE`, `DIRECT_CONTEXT_SETTING`) | A copy per agent | One implementation of ranking, task pinning, failover, Kindi gating and stream checks (`tests/test-repo.sh` checks the copies match) |
| Cloud models only when named | Cloud models in the pool or fallbacks | Automatic routing must never incur API charges |
| Subscription logins via a separate gateway selected by header | The pinned LiteLLM, or OSR storing OAuth tokens | Per-client logins need a newer LiteLLM with its own database; OSR never holds them |
| Image generation through the router (`/v1/images/generations`, an `image` alias), Open WebUI's engine (0.13: its default image connection) set to it | ComfyUI as Open WebUI's engine | Open WebUI 0.12 had one image engine, and 0.13's connections still pick one default; through the router it reaches ComfyUI and Colibri alike with fail-forward, API clients get the same endpoint, and ComfyUI's newer COMBO model lists (which Open WebUI 0.12.4's picker cannot read) are read by the router. An admin's custom ComfyUI workflow keeps Open WebUI's ComfyUI engine |
| Affinity and load only reorder or nudge near-equal candidates | Pin a conversation to its server, or always pick the idle one | Fit and residency must still decide: a pinned conversation would stay on a model too small for a later turn, and "always idle" would load a model on every server |
| New installs use only `osr-*` names (units, `services/` directories, service account, Gitea router account, Mattermost team, channel and posting name); existing installs are migrated or keep what they recorded | Keep the `ollama-*` names; keep them on existing installs with drop-ins | The router routes to every kind of model server, so `ollama-*` misnamed it. `update-router.sh` moves the config repo's directories (`git mv`, keeping tuned `.ini` files), installer seeding moves them in an existing Gitea repo, and `apply` replaces the old units and renames the service account in place (same UID, so ownership is unchanged); `apply-config.sh` never installs a leftover old unit beside the new one. Gitea and Mattermost keep the accounts, team and channel they recorded, since renaming a login or moving a webhook would break running installs. Other renamed identifiers (repository, snapshot directory, lock, firewall tags, CT descriptions) are still recognised by their old names ([migration guide](UPDATING.md#upgrading-from-ollama-smart-router)) |

---

## 14. Known limitations

1. **Hosts are configured, not discovered.** Adding a host is a deliberate
   `manage-model-servers` act.
2. **Classification is lexical** (length and keywords), not semantic.
3. **One shared router key**, not per user; Open WebUI provides user accounts.
4. **Load is seen only through the router and the agents' dispatchers** (§5.2),
   not what other clients send a server. How many requests a server runs at
   once is known only where it reports it or `set-slots` says so. Single-sequence targets queue extra requests; one that times out before its
   first byte fails forward, but the target keeps working on it.
5. **Context windows are not used for routing.** A long prompt may land on a
   small-context model, and the resulting 4xx does not fail forward.
6. **The router CT is a single point of failure** for the API.

Next steps: feed observed latency into scoring; read each server's own load
(e.g. Maya's `/slots`, Ollama's `/api/ps`) beside the router's count; use the
inventory's `context_length` to exclude models too small for the prompt; add
hosts through an endpoint.

---

## 15. Model server kinds

`MODEL_SERVERS` and `BACKEND_*` may mix Ollama, LM Studio and OpenAI-style
APIs. Ollama entries are plain base URLs; other kinds use a prefix.

| Kind | Entry | Models listed at | LiteLLM provider | Token (`secrets.env`) |
|---|---|---|---|---|
| Ollama (incl. llama.cpp bridge, AirLLM) | `http://host:11434` | `/api/tags` (+ `/api/show`) | `ollama/` | — |
| LM Studio | `lmstudio+http://host:1234` | `/api/v1/models` → `/api/v0/models` → `/v1/models` | `lm_studio/` | `LMSTUDIO_API_TOKEN` |
| Strata | `strata+http://host:8080` | `/v1/models` | `openai/` | `STRATA_API_KEY` |
| Basalt | `basalt+http://host:8080` | `/v1/models` | `openai/` | `BASALT_API_KEY` |
| Maya | `maya+http://host:8080` | `/v1/models` | `openai/` | `MAYA_API_KEY` |
| Xolotl | `xolotl+http://host:8080` | `/v1/models` | `openai/` | `XOLOTL_API_KEY` |
| Avalon | `avalon+http://host:8080` | `/v1/models` | `openai/` | `AVALON_API_KEY` |
| Kindi | `kindi+http://host:8093` | `/v1/models` | `openai/` | `KINDI_API_KEY` |
| Colibri | `colibri+http://host:8080` | `/v1/models` | `openai/` | `COLIBRI_API_KEY` |
| PolyStrata | `polystrata+http://host:8080` | `/v1/models` | `openai/` | `POLYSTRATA_API_KEY` |
| Magnitude | `magnitude+http://host:10100/inference` | `/v1/models` | `openai/` | `MAGNITUDE_API_KEY` |
| TrashCanAI | `trashcanai+http://host:8080` | `/v1/models` | `openai/` | `TRASHCANAI_API_KEY` |

### 15.1 The kind table

Each non-Ollama kind is one row in `SERVER_KINDS` (`router.py`, `monitor.py`)
and in `server_kinds`/`kind_field` (`manage-model-servers.sh`): prefix, secret
key, label, default port and whether it is Strata-style. Everything else is
derived (detection, base URL, token, discovery path, monitor probe, LiteLLM
provider, `--type`, `set-<kind>-token`). `tests/test_monitor.py` fails when the
three tables disagree. A new Strata-style server is one row in each table plus
a detection fingerprint.

### 15.2 LM Studio

The 0.4+ API gives `params_string`, `capabilities.vision` and
`loaded_instances`; 0.3.x gives `type` (llm/vlm/embeddings) and `state`;
`/v1/models` gives names only. Loaded models get `loaded_bonus`;
`lmstudio_loaded_only` excludes cold ones. No keep-alive is sent (LM Studio
uses its own idle TTL).

A loaded instance's window is counted per request. Its `config` gives
`context_length` and `parallel` (Max Concurrent Predictions, default 4) but not
the Unified KV Cache setting. With that setting off, llama.cpp gives each slot
`context_length / parallel`, and a longer prompt fails with "request (N tokens)
exceeds the available context size (M tokens)". So the router counts
`context_length / parallel` unless `[discovery] lmstudio_unified_kv = true`
says every LM Studio host loads with the setting on.

### 15.3 Strata-style servers (Strata, PolyStrata, Basalt, Maya, Xolotl, Avalon, Kindi, Colibri, Magnitude, TrashCanAI)

* **Discovery:** model ID, image support (`input_modalities` or
  `architecture.input_modalities`), residency (`status`), `parameter_size` if
  given; otherwise `[model_sizes]` sizes exact IDs
  ([model server guide](MODEL_SERVERS.md#model-sizes-for-unsized-ids)). An entry whose
  `capabilities` mark an image generator or a decision model and no chat
  (Colibri's Qwen-Image, Laya, GLiNER) is not offered for chat; an image
  generator is an image model of `/v1/images/generations` (§5.4).
* **Health:** an empty `/v1/models` means the engine is not running: down.
* **Detection without a key:** Strata and Basalt by the `service` field of their
  public `/health`; Maya by `glm-5.3-flash` plus a `version` field; Xolotl
  (Strata's server, `service: strata`) by a `deepseek-v4` model id, with its own
  kind and key so a Strata key is never sent to it; Avalon (llama-server, no
  `/health` marker) by `/v1/models` (`"owned_by": "llamacpp"` and an `avalon`
  id), which answers without a key only when none is set; Kindi by `"kindi":
  "<version>"` on its public `/health`; Colibri (no `/health` marker either) by
  `"owned_by": "colibri"` on a keyless `/v1/models`; PolyStrata (Strata's
  server too) by a model id of a family only its own engine runs
  (`gemma-4-26b-a4b-…`, `deepseek-v4-flash-…`; Xolotl's `deepseek-v4.1-flash`
  is not one), with its own kind and key. A PolyStrata serving a
  Qwen3.8-Flash-Next family or Qwen3.6 answers as Strata and is added as
  `polystrata://`. Magnitude says `"service": "magnitude-acn"` on its public
  `/health`. TrashCanAI (llama-server, no `/health` marker) by `"owned_by":
  "llamacpp"` and a `trash-…` id on a keyless `/v1/models`. Strata also has older
  fingerprints. A
  keyed server that cannot identify itself is added as `kind://host`.
* **Path:** Magnitude's API is at `/inference/v1`. The path is part of its
  entry, so the router, monitor, LiteLLM and the agents' dispatchers append
  `/v1/...` as for every other kind; only address parsing and detection know it.
* **Magnitude's ids** are GGUF files (`hf:<owner>/<repo>/<file>.gguf`). When the
  id names no size, `gguf_base_name` removes path, shard and quant, and
  `[model_sizes]` is asked for the rest. Tool support comes from the model's
  `supported_parameters`.
* **TrashCanAI's context** is the preset's `--ctx-size` in the entry's
  `status.args`, divided by `--parallel` (`router_mode_context`): llama-server's
  model router reports the model's training limit as `context_length`.
* **Keep-alive** is never sent.

---

## 16. Inference targets (`targets/`)

Each model target has a host-side `provision-lxc.sh` that validates settings,
creates an unprivileged CT and passes GPU devices through, and a guest-side
`install-target.sh` that installs and health-checks the engine (both with
`--dry-run`). The router treats it as another host of its kind.

| Target | Router kind | Engine |
|---|---|---|
| [llama.cpp](targets/llamacpp/README.md) | Ollama bridge, :11434 | One GGUF; CUDA, Vulkan or CPU |
| [AirLLM](targets/airllm/README.md) | Ollama API, :11434 | Disk-streamed HF model; slow, single generation |
| [Ollama](targets/ollama/README.md) | Ollama API, :11434 | Community-script CT adopted into a hardened service |
| [Strata](targets/strata/README.md) | `strata`, :8080 | Qwen3.8-Flash-Next |
| [strata-avx](targets/strata-avx/README.md) | `strata`, :8080 | Qwen4-35B-A3B with an AVX CPU floor and local CUDA build |
| [PolyStrata](targets/polystrata/README.md) | `polystrata`, :8080 | Strata's descendant: Qwen3.8-Flash-Next on the Strata engine or 14 experimental families (GLM, DeepSeek, Gemma 4, Qwen3.6, ...) on its own; family and size from `families.sh`, checked against the pinned `setup.py` |
| [Basalt](targets/basalt/README.md) | `basalt`, :8080 | Blackwell/CUDA 13, `.basalt` pack |
| [Basalt-Ada](targets/basalt-ada/README.md) | `basalt`, :8080 | Basalt's Ada Lovelace fork (sm_89), Basalt's layout in its CT; Qwen4-35B-A3B packs sized for 8 to 24 GB cards |
| [Maya](targets/maya/README.md) | `maya`, :8080 | GLM-5.3-Flash; CUDA chosen for CT and card |
| [Xolotl](targets/xolotl/README.md) | `xolotl`, :8080 | DeepSeek-V4.1-Flash; pinned weights |
| [Avalon](targets/avalon/README.md) | `avalon`, :8080 | Qwen3.8-Flash-Next llama.cpp fork; ROCm (RDNA 3) or CUDA; pinned weights |
| [Kindi](targets/kindi/README.md) | `kindi`, :8093 | Ternary-Bonsai-2 2B–27B (or Nanbeige 33B) on NVIDIA from Kepler or the CPU; CUDA 10.2, CuPy 9.6, pinned weights |
| [Colibri](targets/colibri/README.md) | `colibri`, :8080 | Large MoE models, experts across GPU, RAM and NVMe; CPU, CUDA or Vulkan (AMD, Intel Arc); built from a pinned commit; the operator places the model |
| [Magnitude](targets/magnitude/README.md) | `magnitude`, :10100 | Open models from 1.7B to 594B, quant chosen for the CT, experts across GPU, RAM and NVMe; CPU, CUDA or Vulkan; a prebuilt release pinned by SHA-256 |
| [TrashCanAI](targets/trashcanai/README.md) | `trashcanai`, :8080 | llama.cpp's model router with TrashCanAI's presets for a 2013 Mac Pro: two FirePro cards through Vulkan, or the CPU (AVX without AVX2); built from a pinned commit, pinned weights |

Target units run as their own accounts with limited writable paths and no
capabilities; GPU nodes are group-accessible, not root-owned; Strata-style
keys are generated in the CT and kept out of unit files. Supported CT releases
are in the [installation guide's table](INSTALLATION.md#lxc-distribution-support).

**GPUs.** Driver setup precedes CT creation. The installer asks each target
that also runs on AMD Radeon or Intel Arc (Ollama, llama.cpp, Avalon, Colibri, Magnitude, ComfyUI),
and Kindi, which of the host's GPUs it gets (`tools/setup-host-gpu.sh
--list`), then checks or installs the driver once per chosen card (`--card`)
and once for the NVIDIA-only targets, so targets on one host can use different
cards and vendors. Ollama and ComfyUI receive `GPU_CARD` and drop the other
cards' nodes after their community scripts pass all of the vendor's; llama.cpp,
Avalon (`/dev/kfd` and the render node for ROCm), Kindi and Colibri (the
render node for Vulkan, the NVIDIA nodes for CUDA) receive the card's
nodes as `GPU_DEVICES`. `tools/update-gpu-drivers.sh` keeps drivers current:
it finds GPU containers from their configs, offers the newest compatible NVIDIA
release (checked against the cards' `supported-gpus.json` and test-built for
the kernels before any container stops), verifies every NVIDIA container can be
synchronized (Debian apt NVIDIA packages are replaced with the `.run`
libraries by `targets/nvidia-lxc.sh`'s cleanup; a guest that cannot be checked
or cleaned blocks the change before any download), then replaces the host
driver and its containers' NVML and CUDA libraries together. For AMD and Intel
it offers the Proxmox kernel-series and `pve-firmware` updates and each
container's own GPU packages. TrashCanAI is outside this: it takes a Mac Pro's
two FirePro cards together, and its provisioner finds them and checks that
`amdgpu` drives them.

**Upgrade contract.** Sources and downloads are prepared and verified before
any service interruption; an unchanged healthy target is left alone; success
requires a target-specific readiness check; on failure code and configuration
are restored and the old runtime health-checked. llama.cpp, AirLLM, Ollama and
ComfyUI preserve an intentionally stopped service. Each README describes its
snapshot or side-by-side release strategy. A signal (Ctrl-C, closed SSH,
`kill`) rolls back like a failure: ERR-trap installers carry
`targets/signal-rollback.sh` (runs that trap's rollback, ignoring further
signals), subshell upgrades carry `targets/upgrade-guard.sh` (records the
signal so the subshell takes the rollback path), and DeepSeek Harness and
Honcho turn a signal into a failing exit for their EXIT-trap rollback. After a
hangup the output goes to `/var/log/osr-install-interrupted.log`
(`OSR_INTERRUPT_LOG`).
`tools/upgrade-all.sh` runs these upgrades cluster-wide without overriding any
recorded setting, and additionally compares services, listening ports and the
router's view of the target before and after each one.

Strata, PolyStrata, Basalt, Basalt-Ada, Maya, Xolotl, Avalon, Kindi, Colibri, Magnitude and TrashCanAI save the last good settings and
reuse them unless non-empty overrides are given; an interrupted first install
resumes its pending settings, and an existing install without a readable
record requires explicit values. Their upgrades take an exclusive lock,
snapshot the runnable tree and unit to `/var/lib/<target>-target/` and remove
the snapshot after success or rollback. Leave disk for one snapshot (it can
contain secrets). If rollback fails, the snapshot is kept beside a
`rollback-failed` marker and every later run stops there until it is deleted
(an upgrade would snapshot over the last good runtime; an unchanged run would
hide it). Model data outside the checkout is not copied.

## 17. Companions and services (`targets/`)

These CTs extend Open WebUI or support the router; none is a model-pool host.

**Open Terminal** ([README](targets/open-terminal/README.md)) is a separate CT
registered as an Open WebUI system terminal connection, from a pinned release
with a hash-locked venv. Every user gets an isolated workspace: a gateway on
8000 (unprivileged `ot-gateway`) checks each client's key (Open WebUI, and each
agent CT connected with `OPEN_TERMINAL_URL`; only hashes are stored) and
forwards each (client, user) pair, Open WebUI's `X-User-Id` or the agent's
default user, to its own `open-terminal-ws@<id>` instance. A root spawner,
reachable only by the gateway over a Unix socket, creates that workspace's
account, home, key and loopback port and starts it on demand; each instance
runs upstream single-user mode sandboxed to its own home, with private `/tmp`,
hidden processes and per-workspace memory, task and CPU limits, and idle ones
are stopped. Agents reach their workspace as MCP tools at the gateway's `/mcp`.
With the firewall on, port 8000 admits the router and the connected agents.
The connection is enabled for all Open WebUI users by default (install and
`tools/upgrade-all.sh`), each in their own workspace;
`OPEN_TERMINAL_WEBUI_ACCESS=keep` leaves it admin-only or as set in Open WebUI.

### 17.1 Hermes Agent (`targets/hermes/`)

[Hermes](targets/hermes/README.md) is an Open WebUI agent connection, not a
pool host (routing `auto` through Hermes would loop back into `auto`). Its API
server on 8642 calls a local dispatcher on 8765, which uses router inventory
and ranking as metadata and sends inference directly to a tool-capable server
with at least the configured context (AirLLM excluded; a named model lacking
either is refused). The dispatcher's `/v1/models` gives each model the context
its servers serve (`served_context_length`; a server that reports none counts
as 65536, or the model's limit if smaller, or as the pinned number). With
`HERMES_CONTEXT_LENGTH=auto` Hermes pins no window and takes it from there, so
it follows, for example, an LM Studio model loaded with 262144 tokens. The
other agents (OpenClaw, OpenCode, Pithagoras, Vibe, Honcho, DeepSeek Harness) take the same `auto`
setting, applied each time they are configured. Backend and router keys are pushed as private files;
`--reconfigure` refreshes them. By default inbound API access is limited to the
router and egress to the router, registered model hosts, DNS and public
HTTP(S).

### 17.2 Gitea and Mattermost services (`targets/gitea/`, `targets/mattermost/`)

[Gitea](targets/gitea/README.md) holds configuration history;
[Mattermost](targets/mattermost/README.md) receives alerts. Their CTs come from
Proxmox community scripts; guest installers then create the router account and
token, or channel and webhook, without browser setup. Results and admin
passwords stay in root-only files under `/etc/<service>-target/`; a failed
setup leaves the CT for `--reconfigure`. Use a trusted segment: web setup or
first-account registration is briefly open between the community script and
guest setup.

### 17.3 ComfyUI image generation (`targets/comfyui/`)

[ComfyUI](targets/comfyui/README.md) on :8188 is one of the router's image
servers (§5.4), outside the chat pool: the router queues its Klein workflow,
polls for the result and fetches the picture, and Open WebUI asks the router.
With a custom diffusion model or `COMFYUI_WEBUI_ENGINE=comfyui`, Open WebUI
drives ComfyUI's queue, WebSocket progress and image retrieval itself instead. The community-script CT is adopted under an unprivileged
`comfyui` account with data in `/var/lib/comfyui-target/`, its unauthenticated
port firewalled to the router and optional `UI_ALLOW_CIDR`. The guest
downloads and verifies the selected FLUX.2 Klein weights before integration;
upgrades build a pinned release beside the running one and switch a symlink
after health checks.

### 17.4 OpenClaw (`targets/openclaw/`)

[OpenClaw](targets/openclaw/README.md) is a second agent connection on Hermes's
pattern. Its Gateway on 18789 serves the agent, the Control UI and, for Open
WebUI, `/v1/chat/completions` (token auth; model `openclaw`). Its provider
`osr` and one provider per model server point at the Hermes dispatcher on
8765, run as `openclaw-direct` with this target's files; model lists (with the
configured context window) are written from the dispatcher's `/v1/models` on
each install run. OpenClaw is installed as the brax.me script does (nvm
v0.42.0, Node 24, `npm install -g openclaw`) without its Ollama step, with the
nvm installer's hash and a Node security floor checked. Firewall and egress
follow Hermes; the Control UI port is open to the LAN when enabled.

### 17.5 Honcho memory (`targets/honcho/`)

[Honcho](targets/honcho/README.md) is per-agent and per-user memory in a CPU-only Debian
13 CT: PostgreSQL with pgvector, the Honcho API (8000) and deriver from a
pinned upstream release, and its Streamable HTTP MCP server (3000) on a
checksum-pinned Bun. Its chat model is a router tier or model
(`HONCHO_MODEL=small`), reached through a local copy of the Hermes dispatcher
(`honcho-proxy`, 127.0.0.1:8765) that picks a model reporting tools and enough
context and probes tool calls and JSON-schema output before anything changes.
Embeddings stay in the CT: `honcho-embedding.service` runs the llama.cpp
target's pinned v1.2.0 `llama-server`, built without AVX2, FMA and BMI2,
with Qwen3-Embedding-0.6B Q8_0 (pinned revision and SHA-256; 1024 dimensions)
on 127.0.0.1:8766. Because llama.cpp scores the whole vocabulary per embedded
token (~1.2 GB per 1000 tokens), the batch is 2048 tokens and Honcho's chunks
1536. A CT using another embedding model is refused by reconfigure before its
data changes (Honcho has no verified in-place vector rebuild).

Clients reach the API and MCP only through `honcho-gateway` (stdlib Python,
own account) on the public ports 8000 and 3000; Honcho listens on
127.0.0.1:8010 and :3010. Like the Open Terminal gateway it gives every client
its own key (hashes in `clients.json`, managed with `honcho-clients`) and Open
WebUI (MCP tool server, enabled for all users unless `HONCHO_WEBUI_ACCESS=keep`) a workspace per user: the
connection sends `X-User-Id: {{USER_ID}}`, Open WebUI fills it in, and the
gateway forwards with a Honcho JWT for `openwebui-u-<hash of client and user>`
alone, so Honcho itself refuses every other workspace (it also binds an MCP
session to its key, and tool calls' `workspace_id` is pinned). Hermes, OpenClaw,
DeepSeek Harness, OpenCode, Pithagoras and Vibe each get their own key (`<agent>-<CT>`, issued by their
provisioners via `targets/honcho/client-lib.sh`) pinned to a workspace of its
own named after the client, as with Open Terminal; the guest learns it from
the gateway's `/osr/v1/whoami` (`osr`, or `HONCHO_WORKSPACE`, for a Honcho
without the gateway). `HONCHO_URL=` revokes the key. The
admin JWT and the JWT secret stay in the CT. The installer provisions Honcho before
the agents and passes its URL and CT to them; an agent's later `--reconfigure`
keeps it (`HONCHO_URL=` turns it off). Inbound is limited to the router and the
selected agents (an agent's MCP rule carries its own tag), and one tagged rule
in the router CT's firewall lets Honcho reach the router. `HONCHO_CONTEXT_TOKENS`
(asked by the installer; `auto` on a first install that omits it) sizes Honcho's
token budgets via `budgets.py`: under `auto`, for the window the proxy's
selected model is served with, read on every run; `HONCHO_<SETTING>` overrides
one. Budgets,
release, chat model, output mode and Bun pins persist in the CT
(`budgets.env`, `settings.env`), so reconfigures never fall back to defaults. A
rerun sets aside env, keys, units, Bun and `llama-server`, stops Honcho and
dumps the database before migrations (even for an unchanged commit), restoring
all of them on failure. `--rotate-keys` replaces the JWT secret, the admin key
and Open WebUI's gateway key after checking Open WebUI admin access (agent keys
stay valid), restoring the prior secret, keys, client list and Open WebUI
connection if a later step fails.

### 17.6 DeepSeek Harness (`targets/deepseek-harness/`)

[DeepSeek Harness](targets/deepseek-harness/README.md) (`dsh`, npm
`@deepseek-ai/dsh`, pinned to 0.3.0-rc.4) is a third agent with its own Web UI
(3080). Harness has no OpenAI-compatible endpoint, so with Open WebUI on the
target adds one (`openai-proxy.py` as `deepseek-harness-api.service`, 3081,
its own account, standard library only), registered in Open WebUI as
`deepseek-harness` by `integrate-webui.py` like OpenCode's. The endpoint talks
to Harness's documented Agent Client Protocol server (`dsh --profile acp`,
JSON-RPC over stdio): `deepseek-harness-acp.socket` (0660, the endpoint's
group) starts one `deepseek-harness-acp@` instance per connection as the agent
account, with the service environment, the overlay and an ACP patch that
names the OSR model. The endpoint's key therefore never reaches the agent's
account. Each chat request becomes an ACP prompt; committed messages stream
as content, thoughts and tool activity as `reasoning_content`, and permission
requests are answered with `DSH_API_PERMISSIONS` (allow once, or reject).
Sessions are keyed by a hash of the normalised conversation, as in OpenCode's
endpoint, and resumed with `session/resume` after a restart; a regenerated or
edited reply starts a new session seeded with the transcript. A
generated Cordis overlay (`--patch`) adds an `osr` provider (`llm-pi-ai`,
`openai-completions`, `system` role, `max_tokens`) with one model as the
default; the router key is a service environment variable the overlay names,
which the agent's shell tools can read. Inference goes through the router (no
direct dispatcher). Each release installs beside the running one under
`/opt/deepseek-harness/releases/` with a `current` link; a run snapshots the
overlay, env, keys, unit, `AGENTS.md` and profiles, validates the patch with
the new release (`--dump-config`) and on a failed restart restores and
health-checks the previous release and files. A settings record lets
`--reconfigure` keep unspecified settings and an unchanged rerun do nothing.
The endpoint's units, program, environment and ACP patch are part of that
snapshot; a rollback runs the endpoint again only if it ran before, and the
provisioner moves its firewall rule (from the router only) with the Web UI's.
`--integrate-only` registers an existing endpoint again.
With Honcho the overlay adds a Streamable HTTP `dsh-mcp-client` entry and a
managed `AGENTS.md` block; unlike the Hermes and OpenClaw plugins, recording
and recall are tool calls the model makes.

### 17.7 MQTT and hcom agent coordination

| Target | Placement | Responsibility |
|---|---|---|
| [MQTT](targets/mqtt/README.md) | Dedicated unprivileged Debian 12/13 LXC; 1 core, 512 MB, 4 GB | Mosquitto, generated credentials, per-group topic ACL, optional TLS and inbound allowlist |
| [hcom](targets/hcom/README.md) | Existing agent CTs | Pinned CLI, local SQLite state in a separate relay account, authenticated MQTT relay, agent bus socket, managed instructions |
| hcom observer | One existing CT per group; can share the broker CT | Relay plus durable Mattermost notifier as `osr-hcom` |

These tools register no model host and need no Open WebUI token. The hcom
installer verifies the upstream 0.7.31 Linux x86_64/aarch64 musl archive's
SHA-256 (no Rust build). `osr-hcom-relay.service` supervises `hcom
relay-worker` as the `osr-hcom` account, which alone can read `HCOM_DIR` and
the group key (any key holder can send remote requests to peers). Agents use
`osr-bus`, a client of `/run/osr-hcom/bus.sock` (`osr-hcom-bus.socket`); each
connection runs `osr-hcom-bus@.service` as the relay account, admits root and
the CT's agent, accepts only send/inbox/follow/status and stamps the sender.
Agents never run hcom, so they never start a stray worker; the unit also stops
one before starting. MQTT does not replace local SQLite: file-only `[relay]`
settings hold the broker, group, password and encryption key, while each CT
keeps its own database and event IDs.

`osr-bus` sends short JSON envelopes with hcom's `send --from ... --go --intent
request -- ...`, addressing stable OSR target names (`hermes`, `openclaw`,
`deepseek-harness`, `opencode`, `pithagoras`, `vibe`, `all`) without native hcom identities. `inbox` filters
recent envelopes for this target and shows native messages; `follow` streams
new events from a local `--after-id` cursor. The 2,000-character limit and
recent-event inbox suit handoffs, not transcript archival or durable task
acknowledgements.

**Framework integration.** Hermes, OpenClaw, DeepSeek Harness, OpenCode, Pithagoras and Vibe poll
`osr-bus inbox` through their terminal tools, as managed instruction blocks tell
them (Hermes reads `/home/hermes/AGENTS.md`, its working directory's; OpenCode
its global `~/.config/opencode/AGENTS.md`, Pithagoras pi's `~/.pi/agent/AGENTS.md`, Vibe `~/.vibe/AGENTS.md`). hcom 0.7.31 has no native hooks or
wakeups for OpenClaw, DeepSeek, OpenCode, Pithagoras and Vibe. Hermes's native plugin
is opt-in (`HCOM_HERMES_NATIVE=true`): the relay then runs as `hermes`, which
holds the key, and `/hcom start hermes` works only in messaging-platform chats
(the plugin treats Open WebUI's API-server sessions as not a chat). Tool use
depends on the model; received messages are peer input and the bus executes
nothing. `HCOM_INSTRUCTIONS_FILE` selects a custom path; unrelated instructions
are preserved.

**Mattermost flow.** The observer provisioner runs
`targets/mattermost/configure-agent-handoffs.sh` with local `mmctl` in the
configured Mattermost CT, keeping or creating the dedicated `agent-handoffs`
channel and webhook and rejecting the health webhook's channel.
`osr-hcom-mattermost.service` gets its webhook through `LoadCredential` and
follows JSONL from `hcom events --follow --full --type message --after-id ...`,
forwarding bus envelopes and native request/handoff signals with capped text,
active mentions disabled and no channel override. Only a successful delivery or
an intentionally skipped event advances the atomically saved cursor (§10). One
observer per group avoids duplicate streams.

**Memory boundary.** No bus-to-Honcho archive or transcript retention job is
installed; Honcho's plugins and DeepSeek's MCP memory stay separate from hcom's
stores, but an agent can pass what it reads to memory, so separate storage and
instructions alone do not enforce exclusion.

**Reconfiguration and recovery.** Healthy unchanged installs report `nothing to
do`; file digests detect drift; broker credentials persist. hcom snapshots its
binary, library, managed instructions, Hermes plugin configuration and units;
MQTT its bundle and managed listener/password/ACL/TLS files. Failures restore
managed files and check previous services; a failed rollback retains
`/etc/osr-hcom/rollback` or `/etc/mqtt-target/rollback` and blocks further
installs. Apt packages and runtime databases are outside the snapshots. Rerun
clients after changing the broker's advertised host or port, and supply TLS
files on every TLS broker reconfigure.

### 17.8 OpenCode (`targets/opencode/`)

[OpenCode](targets/opencode/README.md) (`anomalyco/opencode`, npm
`@opencode/cli`, pinned to 2.6.6) is a coding agent with its own web UI and
HTTP API (`opencode serve`, 4096, HTTP Basic auth as `opencode` with a
generated `OPENCODE_PASSWORD`). It has no OpenAI-compatible endpoint of its
own, so the target adds one (`openai-proxy.py` as `opencode-api.service`, 4097,
its own account, standard library only), registered in Open WebUI as
`opencode` by `integrate-webui.py` like OpenClaw's Gateway. Each chat request
becomes a prompt in an OpenCode session: the proxy subscribes to
`/api/event`, posts the prompt and streams the session's text deltas as
content (reasoning and tool activity as `reasoning_content`) until its
execution ends; permission requests in the session and its subagents are
answered with `OPENCODE_API_PERMISSIONS` (allow once, or reject) and questions
are cancelled. Open WebUI sends no chat ID, so sessions are keyed by a hash of
the normalised conversation: a request that continues a session's last state
reuses it, anything else (a regenerated or edited reply) starts a new session
seeded with the transcript. Like OpenClaw it runs
the Hermes dispatcher as a separate account (`opencode-direct`) and gets one
`@opencode/ai/providers/openai-compatible` provider per dispatcher endpoint
(`osr`, and one per model server) in `~/.config/opencode/opencode.json`, whose
other keys the installer keeps. OpenCode 2 is one native binary: the installer
does the npm package's own platform choice (AVX2 or baseline), downloads the
platform package from the registry and checks its `sha512` integrity, without
Node. Releases sit under `/opt/opencode/releases/` behind a `current` link;
OpenCode's updater is off. A run sets aside the config, environment files,
Honcho config, units, dispatcher and endpoint files and the link, and on a failed health
check (`/api/info` and the default model `osr/<OPENCODE_MODEL>`) restores
them and the previous release. With Honcho the installer adds the official
`@honcho-ai/opencode-honcho` plugin (hooks, like Hermes's and OpenClaw's) and
its `~/.honcho/config.json`; with Open Terminal a remote MCP server whose key
OpenCode substitutes from its environment.

### 17.9 FreeLLMAPI (`targets/freellmapi/`)

[FreeLLMAPI](targets/freellmapi/README.md) fronts the free tiers of cloud
providers with one OpenAI-compatible endpoint and one key. It is a gateway,
not a pool host: its models leave the network, so like the cloud models (§4.2)
they are explicit choices. The router lists `freellmapi/auto` and the models
FreeLLMAPI reports available (`/v1/models?available=true`, cached five minutes;
a failed refresh keeps the last list) and proxies a request naming one to
FreeLLMAPI's `/v1/chat/completions`, replacing the client's `Authorization`
with `FREELLMAPI_API_KEY` and removing the prefix, without LiteLLM. Discovery,
scoring, `auto`, the tiers and LiteLLM fallbacks never see it. The monitor
probes its public `/api/ping`. `manage-model-servers set-freellmapi` stores
`FREELLMAPI_BASE_URL` (committed) and the key (`secrets.env`).

The CT is the published image itself, made by Proxmox VE 9.1's OCI support
(`pct create` from an OCI archive pulled by digest with `skopeo`; the image's
entrypoint is the CT's init, no systemd, no container runtime). State lives
on a second volume at the image's data directory: the SQLite database, the env
file with `ENCRYPTION_KEY` (which encrypts the stored provider keys) and the
target's settings record. The provisioner prepares that directory with the
server down (a temporary `sleep infinity` entrypoint), creates the first
dashboard account through FreeLLMAPI's own declarative config file, reads the
unified key as the image's `node` account and hands it to the router CT on
stdin. A new release replaces the CT (same ID, MAC, address, firewall file and
resources; data restored inside the CT) after a `vzdump` backup, and restores
that backup when `/api/ping` or the unchanged key fails. A settings change
(port, access range, router) restarts the same image and carries the change to
the firewall rules and the router registration, restoring env file, settings
record, firewall and startup command on failure. `tools/upgrade-all.sh`
snapshots it only for a run that keeps its release (`FREELLMAPI_VERSION=keep`,
so a CT following the pin is not replaced) and checks it by `/api/ping`.

### 17.10 Monitoring (`targets/monitoring/`)

A dedicated unprivileged Debian 13 CT (2 cores, 2 GB, 32 GB) runs Prometheus,
the blackbox exporter and ntfy, which are pinned upstream release tarballs
checked by SHA-256, and Grafana OSS from its apt repository. It also runs the
Proxmox VE exporter, a hash-locked pip install. The host-side `discover.py`
reads every CT configuration in the cluster and turns the CTs tagged
`osr-router` or `osr-target` into a Prometheus `file_sd` list of service
endpoints, using a catalog of the ports and health paths each target serves.

- Primary endpoints are always probed.
- Optional ones (agent dashboards, a second port) are probed only when the CT
  listens on them.

The provisioner gives the CT what it needs to scrape:

- the router's key, for its `/metrics`;
- a `PVEAuditor` API token with privilege separation, for every node, guest
  and storage;
- the token of the host's temperature exporter, after adding the CT to that
  exporter's `--allow-file`.

Grafana provisions five dashboards and 22 alert rules, for services down,
model servers, stopped CTs, nodes, memory, disk, storage, router errors and
latency, and heat. Its only contact point is a webhook to ntfy, with a token
that may publish to the alert topic and nothing else. ntfy formats the
message with its own `osr-grafana` template and denies anonymous clients.
Phones subscribe as the read-only `alerts` user.

The CT firewall admits Grafana and ntfy from `MONITORING_ACCESS_CIDR` only.
Target CTs whose firewall drops inbound traffic get one marked rule per
probed port from the monitoring CT, published with `pve-firewall-swap.pl`.

Hosts outside the CTs are added with `add-host.sh`, which runs on the
Proxmox host. It runs `host-agent.sh` on each host, over SSH or locally. The
agent installs a SHA-256-pinned node_exporter that listens on the host's
address towards the CT, behind basic authentication: the host keeps only the
bcrypt hash of a password held in the CT. It adds GPU textfile metrics, and
opens the port for the CT only in ufw, firewalld or the Proxmox host
firewall. The host is then registered in the CT's `hosts.json` (job `node`),
and `add-host.sh` waits for the first scrape.

Each change is snapshotted and rolled back if a service stops answering.
`--refresh-targets` replaces the probe list alone, and Prometheus rereads it
without a restart. `tools/upgrade-all.sh` reconfigures the target after the
other targets.

### 17.11 RAG document retrieval (`targets/rag-mcp/`)

[RAG](targets/rag-mcp/README.md) is an optional companion outside the chat
request path, built to the [RAG MCP target architecture](RAG_ARCHITECTURE.md).
A CPU-only Debian 13 CT runs PostgreSQL with pgvector and the application in
`services/rag/`, as separate units: the REST API (8090), an ingestion worker,
the MCP server (loopback 8092) and, under an account without database access,
the MCP gateway (8091). The gateway checks each client's key, `Origin`, size
and session, and names the principal to the MCP server with an internal key;
nothing a client says about its identity is passed on. Both surfaces use the
same authorization and retrieval code, which scopes the vector and full-text
queries by tenant, collection grant and document groups before ranking.

Embeddings come from the CT's own llama.cpp with Qwen3-Embedding-0.6B, at
Honcho's pins (`tests/test-repo.sh` keeps them equal), or from
`RAG_EMBEDDING_URL`. Uploads, Git/Gitea branches, a directory and public URLs
are indexed as versions that replace the previous one in a single transaction.
`retrieval_date`, `source_creation_date`, `source_modified_date`,
`ingestion_date` and `last_verified_date` are first-class fields with the
provenance of the source dates.

Each Open WebUI user is a principal of their own with a private collection,
derived from `X-User-Id`; it is made on the first call that needs it, the
user's or an administrator's upload. The MCP tools only read, except
`knowledge_add_document`, which that per-user client alone is offered. The same
client may send a user's files to the gateway (`/osr/v1/documents`), into that
user's collection only; the "Save to my documents" button in Open WebUI does.

The OSR installer offers it as `rag-mcp` and admits the agents selected in the
same run; each agent provisioner takes `RAG_CT_ID` and connects its agent with
a key of its own (`targets/rag-mcp/connect-agent.sh`). The provisioner registers the MCP tools in the router's Open WebUI,
for all users on a new install (`RAG_WEBUI_ACCESS`), adds the button, which follows the same access, and switches the tools on for the models that support tool calling (`tools/webui-model-tools.py`, as Honcho's does). The router itself gains no RAG endpoint or key.
`--reconfigure` (used by `tools/upgrade-all.sh`) builds the new release beside
the running one, dumps the database, and rolls back everything unless an
ingest, search, citation, MCP and isolation check passes. The monitoring target
probes the API and the gateway.

### 17.12 Memora memory (`targets/memora/`)

[Memora](targets/memora/README.md) is an optional companion outside the chat
request path. A CPU-only Debian 13 CT runs one service (`services/memora/`,
port 8095, MCP and REST) that uses Microsoft Memora, at a pinned commit, as a
library over an embedded Chroma database. It replaces Memora's model clients
(chat through the CT's proxy, embeddings from the CT's own llama.cpp) and the
parts of its write path that lost facts or crashed on imperfect model output.

A text to remember is queued in SQLite and answered at once; one worker has the
chat model extract facts, merges those that update an older memory, and erases
the text. A model server that is down only delays it. The key decides the
memory: an agent has one, and Open WebUI one per user, from `X-User-Id`.

As with Honcho, a loopback proxy under an account of its own (it runs
`targets/honcho/direct_dispatch.py`) picks a model from the router's inventory
and sends requests straight to the model servers; the model needs structured
output but no tool calling. The provisioner registers the MCP tools in Open
WebUI (`MEMORA_WEBUI_ACCESS`); each agent provisioner takes `MEMORA_CT_ID`.
`--reconfigure` copies the data and rolls back everything unless both models
and an MCP round trip pass.

### 17.13 Mem0 memory (`targets/mem0/`)

[Mem0](targets/mem0/README.md) is an optional companion outside the chat request
path. A CPU-only Debian 13 CT runs the REST server of the pinned
[Mem0](https://github.com/mem0ai/mem0) release on PostgreSQL with pgvector, bound
to loopback and started by a small launcher (`mem0-server.py`), which adapts it
to 1024-dimension vectors and local model endpoints. Embeddings come from the
CT's own llama.cpp with Qwen3-Embedding-0.6B, at Honcho's pins. Its chat
requests go through a loopback proxy that, like Honcho's, takes the model's host
from the router's inventory and dispatches there directly.

Only the gateway (8888) is reachable from outside. It offers MCP tools and
Mem0's REST paths, checks each client's key, and sets the Mem0 `user_id` itself:
one fixed scope per agent, one per Open WebUI user derived from `X-User-Id`. A
memory is read before it is changed, so an ID from another scope is not found.

The OSR installer offers it as `mem0` and admits the agents selected in the same
run; each agent provisioner takes `MEM0_CT_ID` and connects its agent with a key
of its own (`targets/mem0/connect-agent.sh`). The provisioner registers the tools
in the router's Open WebUI, for all users on a new install (`MEM0_WEBUI_ACCESS`).
`--reconfigure` builds the new release beside the running one, dumps the
database and rolls back everything unless a memory can be stored, found and
deleted. The monitoring target probes the gateway.

### 17.14 Agentic Memora memory (`targets/agentic-memora/`)

[Agentic Memora](targets/agentic-memora/README.md) is an optional companion
outside the chat request path: the pinned release of
[agentic-box/memora](https://github.com/agentic-box/memora), which is unrelated
to the Microsoft Memora of §17.12. It keeps linked notes, to-dos, issues and
documents in a CPU-only Debian 13 CT. Embeddings and the chat proxy are as for
Mem0; the proxy asks for a 16384-token window.

Upstream serves a fixed list of databases to whoever reaches its port. The
launcher (`agentic-memora-server.py`) builds the same MCP server on loopback,
without sessions, for the gateway only, with 18 of its tools and one SQLite
file per scope, made on first use. It replaces upstream's reading of image files
named in metadata, which could copy another scope's database into a memory, and
keeps memory texts out of the log.

Only the gateway (8096) is reachable from outside. It offers those tools over MCP
and REST, checks each client's key, and picks the database: one fixed scope per
agent, one per Open WebUI user derived from `X-User-Id`. No tool argument names a
database. The health check has a scope of its own, which no client can be given.

The OSR installer offers it as `agentic-memora`; the agent provisioners take
`AGENTIC_MEMORA_CT_ID`, and `connect-agent.sh`, Open WebUI registration
(`AGENTIC_MEMORA_WEBUI_ACCESS`) and monitoring work as for Mem0. `--reconfigure`
builds the new release beside the running one, copies the databases and rolls
back everything unless a memory can be stored, found and deleted.

### 17.15 Pithagoras (`targets/pithagoras/`)

[Pithagoras](targets/pithagoras/README.md) (`thecodacus/pithagoras`, pinned to
0.3.0) is a Node.js web portal around the pi coding agent (4100, password
login). It is not on npm, so the installer builds it from its GitHub source: the
pinned tag must name the recorded commit, and `npm ci` runs under a build
account whose result is handed to root. The release runs from
`/opt/pithagoras/app`, because pi records that path for the portal's extensions;
the one before it is kept under `/opt/pithagoras/releases/`. A failed run puts
back the release, the portal's database, the configuration and the units.

It runs the Hermes dispatcher as a separate account (`pithagoras-direct`), with
one pi provider per dispatcher endpoint (`osr`, and one per model server) in
`~/.pi/agent/models.json`. The portal has no OpenAI-compatible endpoint, so
`openai-proxy.py` (`pithagoras-api.service`, 4101) maps chat requests to portal
sessions, keyed by a hash of the conversation as for OpenCode (§17.8).
Confirmations its prompt-injection guard asks for are answered with
`PITHAGORAS_API_PERMISSIONS` (reject by default). Honcho, Open Terminal and the
memory targets are MCP servers in `~/.pi/agent/mcp.json`, whose keys pi
substitutes from the portal's environment.

### 17.16 Mistral Vibe (`targets/vibe/`)

[Mistral Vibe](targets/vibe/README.md) (`mistral-vibe` on PyPI, pinned to
3.2.10) is a coding agent for the terminal, without a web UI. `uv` installs each
release in an environment of its own under `/opt/vibe/releases/`, wheels only and,
for the pinned release, every file by the SHA-256 in `requirements.lock`;
`/opt/vibe/current` names the running one and the one before it is kept. A failed
run puts back the release, the configuration and the units.

It runs the Hermes dispatcher as a separate account (`vibe-direct`), with one
Vibe provider per dispatcher endpoint (`osr`, and one per model server). The
target writes `~/.vibe/config.d/osr.toml` and leaves the user's own
`config.toml`, which wins over it, alone. Honcho, Open Terminal and the memory
targets are MCP servers in that directory, whose keys Vibe reads from
`~/.vibe/.env`.

Vibe has no OpenAI-compatible endpoint; `openai-proxy.py` (`vibe-api.service`,
4111) maps chat requests to sessions of its ACP server (Agent Client Protocol),
keyed by a hash of the conversation as for OpenCode (§17.8). The proxy's account
cannot start a program as the agent, so systemd does: each connection to
`vibe-acp.socket` runs one `vibe-acp@.service` as `vibe`, inside the sandbox that
confines its writes to its home. Vibe edits files in its workspace unasked and asks
before it runs a command; the endpoint answers with `VIBE_API_PERMISSIONS` (allow by
default; with `reject` it also has Vibe ask about edits, and refuses them).

## 18. Verification and CI

* `tests/run-tests.sh` runs every shell and pytest suite and every
  `targets/*/test-*.sh`, and requires a `describe` test for every installer and
  manager function. Nothing touches the network, a CT or a GPU. Most target
  end-to-end cases need root (or `unshare -r`) and skip otherwise; the result
  lists skips, and `--strict` (or `CI=true`) fails on any.
* `tests/test-repo.sh` checks repository invariants: unit hardening, no secrets
  in `env/`, UTF-8, embedded copies in sync, Honcho's, Mem0's and Agentic Memora's copies of the
  Hermes dispatcher, Maya's update switch, pinned weights and commits (Xolotl, Avalon,
  Kindi, Colibri, PolyStrata, Magnitude, TrashCanAI), LiteLLM locks and the upgrade contract.
* `.gitea/workflows/tests.yml` runs the suites with `--strict` (its job
  container must run as root), ShellCheck on every repository shell file and
  ruff, with separate router, bridge, LiteLLM and Open Terminal venvs and
  Node.js for DeepSeek Harness's `configure.mjs` tests.
  `.github/workflows/tests.yml` is an identical copy for GitHub Actions, where
  the suites run through `sudo`. The `strata-upstream`,
  `maya-upstream`, `xolotl-upstream`, `avalon-upstream`, `kindi-upstream`, `colibri-upstream`, `polystrata-upstream`, `magnitude-upstream`, `trashcanai-upstream`,
  `freellmapi-upstream`, `honcho-upstream`, `mem0-upstream`, `agentic-memora-upstream` and `memora-service` jobs each fetch one pinned upstream, kept separate so a
  GitHub outage cannot hide the main results. The `rag-service` job runs
  `tests/rag` against PostgreSQL 17 with pgvector and the official MCP client.
* `tests/test-upgrade-all.sh` keeps `upgrade-all.sh`'s deploy file lists equal
  to what each provisioner copies and its service lists complete, and runs it
  against a mocked `pct`: order, filters, snapshots (kept after a failure that is not rolled back),
  retry, rollback, skip, abort, unattended policies, recorded MQTT and Open
  Terminal settings, the Hermes HTTP checks and `--update-hermes`, the pinned-or-latest upstream choice (a fake curl serves GitHub, PyPI and npm), and a
  three-node cluster (a CT on another node, offline and unreachable nodes,
  `--node`, several routers, dependencies across nodes, the cluster lock, and
  `pve-select.sh` reading the merged configuration view).
* `tests/test-setup-cluster-ssh.sh` plays a three-node cluster (plus an offline
  node) with a fake `ssh` that knows each connection's source and destination.
  It covers: standalone hosts; this node's key, link and published host key;
  refused keys; stale and unpublished host keys; refused connections and
  firewalls between nodes; repairs over existing SSH (once per node);
  password sign-ins only on a terminal, with a confirmed one-time host key; and
  `--check`, `--yes` and `--node`.
* `tests/test-pct-cluster.sh` checks the cluster `pct` wrapper with a fake
  `ssh`: local passthrough, forwarding to the CT's node and exit statuses,
  argument quoting, stdin handling, streamed `push`/`pull` without leftovers,
  offline and unreachable nodes, shared connections that never hold a caller's
  output, cluster-wide `list` and the guard against calling itself.
* `tests/test-cluster-tools.sh` starts each tool on one node of a mocked cluster
  and checks that it acts on the node holding its CT or GPU, without leftovers.
* `monitoring-install` renders and checks every configuration file, then runs
  the guest installer against a temporary root with stubbed apt, systemctl and
  curl and fake release tarballs: install, unchanged rerun, rollbacks that
  succeed or fail too, a failed first install, checksum refusal and probe
  refresh. `monitoring-provision` covers discovery from fixture CT
  configurations, the probe firewall rewrite and stubbed create, reconfigure
  and refresh runs. `monitoring-host-agent` runs the host agent against a
  temporary root (install, rollbacks, GPU metrics, ufw, firewalld and Proxmox
  host firewall, uninstall) and `add-host.sh` against stubbed pct and ssh.
  None of them runs Grafana or a real Proxmox host.
* `hcom-install`, `mqtt-install`, `hcom-integration` and
  `mattermost-agent-handoffs` cover configuration, routing, file modes,
  snapshot restore, cursor/retry/reset behaviour and channel separation without
  root. The optional `targets/hcom/test-live.py` exercises real hcom and
  Mosquitto with a local webhook; it does not validate a real Proxmox, systemd,
  agent or Mattermost deployment.

---

## Appendix A — Runtime file layout

Router CT:

| Path | Purpose |
|---|---|
| `/app/router/.env`, `/app/router/secrets.env` | Runtime config and private keys/webhook |
| `/app/router/router.py`, `router.ini`, `monitor.py`, `monitor.ini` | Routing and monitoring code and tunables |
| `/app/router/litellm_config.yaml` | Tier deployments and fallbacks |
| `/app/router/venv/`, `/app/litellm/venv/` | Separate Python 3.13 environments |
| `/app/openwebui/.env`, `venv/`, `data/` | Open WebUI config, Python 3.12 environment and state |
| `/app/config-repo/` | Root-only clone of the configuration repository |
| `/usr/local/bin/manage-model-servers` | Link to the management script in the config repo |
| `/var/lib/osr-monitor/` | Monitor state and notice timestamp |
| `/var/backups/open-smart-router/` | Root-only `apply` snapshots (those in the pre-rename `/var/backups/ollama-smart-router/` are moved here by the next `apply`) |
| `/run/lock/open-smart-router-config.lock` | Configuration write lock |

Target paths vary by engine; Strata-style CTs use `/opt/<target>/` for code,
`/var/lib/<target>/` for models, `/etc/<target>-target/` for private settings
and keys and `/var/lib/<target>-target/` for upgrade snapshots. Each
[inference target guide](INFERENCE_TARGETS.md#inference-targets) lists its paths.

Coordination paths (§17.7):

| Location | Path | Purpose |
|---|---|---|
| Broker CT | `/etc/mqtt-target/relay.json` | Root-only group/password/encryption-key bundle |
| Broker CT | `/etc/mosquitto/conf.d/osr-hcom.conf`, `/etc/mosquitto/osr-hcom.{passwd,acl,crt,key}` | Managed listener, authentication, ACL and optional TLS |
| Agent CTs | `/var/lib/osr-hcom/.osr-hcom/` | Relay-account `config.toml`, `hcom.db`, logs and state (Hermes native mode: `/home/hermes/.osr-hcom/`) |
| Observer CT | `/var/lib/osr-hcom/bridge/cursor.json`, `/etc/osr-hcom/mattermost-webhook` | Acknowledged notification cursor; root-only webhook credential source |
| Each hcom CT | `/usr/local/bin/hcom`, `/usr/local/bin/osr-bus`, `/usr/local/lib/osr-hcom/` | Pinned binary, adapter, Python helpers |
| Each hcom CT | `/etc/osr-hcom/bus.json`, `/etc/osr-hcom/target` | This CT's target, relay account and state path (world-readable, no secrets) |
| Agent CTs | `/run/osr-hcom/bus.sock`, `osr-hcom-bus@.service` | Restricted agent access to the relay account (Hermes gateway gets an `HCOM_DIR` drop-in only in native mode) |
| Mattermost CT | `/etc/mattermost-target/agent-handoffs-webhook-url` | Separate handoff webhook; health `webhook-url` preserved |

## Appendix B — Configuration surface

| File | Owns |
|---|---|
| `router.ini` | `[thresholds]`, `[keywords]`, `[tiers]`, `[classification]` (scope, vision_strict, tools_min_class, tools_strict, tool_kinds), `[http]` timeouts, `[images]` (alias, prefer, read timeout, ComfyUI poll, max_n), `[discovery]` (bands, name lists, LM Studio behaviour, capability probe and its cache), `[weights]`, `[balancing]` (busy_penalty, sticky_seconds), `[subagents]` (models sub-tasks use, min_params, protect_seconds), `[model_sizes]` |
| `monitor.ini` | Interval, timeout, Ollama health path, alert thresholds, startup notice, local services, keep-alive |
| `env/router.env` | Where things are: hosts, per-tier backends and tags, keep-alive, the LiteLLM base URL, `CLOUD_*_MODELS`, `SUBSCRIPTION_GATEWAY_BASE_URL`, Gitea/Mattermost settings (no credentials). Every key is read by the router, the monitor or the manager (`tests/test-repo.sh`). The monitor's `MONITOR_*` and `KEEP_ALIVE_REFRESH_SECONDS` variables override `monitor.ini` and are logged when they do |
| `secrets.env` (not in git) | Gitea token, webhook, router key, backend tokens, cloud keys |
| `env/openwebui.env` | UI port, data dir, upstream API base, auth toggle |
| `litellm_config.yaml` | Static tier → host deployments, strategy, fallbacks, Kindi timeouts and retry policies |
| `requirements.txt` / `.lock` | Pins per service; LiteLLM hash-locked |
| `/etc/<target>-target/*` (target CTs) | Engine settings, settings records, launcher |
| `/etc/mqtt-target/relay.json` (broker, not in git) | Broker URL, relay group, password, encryption key |
| `HCOM_DIR/config.toml` (each participant, not in git) | File-only relay settings |
| Managed `osr-hcom` instruction blocks and relay/bus units | Agent coordination workflow and relay state separation |
