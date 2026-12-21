# Colibri inference target

[colibri](https://github.com/JustVugg/colibri) is an inference engine for large
mixture-of-experts models: it keeps a model's always-used weights in RAM and
spreads the routed experts over the GPU (hot), RAM (warm) and NVMe (cold,
streamed). Its engines are C; `coli`, its Python launcher, serves an
OpenAI-compatible API (`/v1/chat/completions`, `/v1/models`, tool calls on every
chat engine except Inkling and OLMoE). It is **CPU-first**: every engine runs on
the CPU, with CUDA (NVIDIA) and Vulkan (AMD Radeon, Intel Arc) as options.

`provision-lxc.sh` creates an unprivileged LXC, builds colibri from a pinned
commit into `/opt/colibri`, and runs `coli serve` as the hardened `colibri`
service with an API key generated in the CT. OSR knows it as the `colibri`
server kind: `colibri+http://<CT address>:8080`, key `COLIBRI_API_KEY`
(`manage-model-servers set-colibri-token`).

Defaults: port **8080**, 8 cores (`CORES`), 64 GiB RAM (`MEMORY_MB`, at least
8192), 160 GiB disk (`ROOTFS_GB`, at least 40), backend `auto`, model directory
`/var/lib/colibri/model`.

Setup suggests a model after GPU and RAM selection and asks before downloading
it. Press Enter to skip; the service starts *parked* until you copy one in.
See [Placing a model](#placing-a-model).

## With the OSR installer

`colibri` is in the installer's menu with the CPU-or-optional-GPU model
servers. For it the installer asks:

- **Which GPU**, from the host's NVIDIA, AMD Radeon RX 7000/9000 and Intel Arc
  cards, or `none` (CPU). An NVIDIA card gives `COLIBRI_BACKEND=cuda` and its
  `/dev/nvidia<minor>`, control and UVM nodes; an AMD or Intel card gives
  `COLIBRI_BACKEND=vulkan` and its render node; `none` gives `cpu`. Presets:
  `COLIBRI_GPU_CARD` (a PCI address or `none`), `COLIBRI_BACKEND`, `GPU_DEVICES`.
- **Template**: Debian 13 (first; its Mesa 25 is what the Vulkan lane wants),
  Debian 12, Ubuntu 24.04 or 22.04.
- **RAM** (`COLIBRI_MEMORY_MB`, default 65536, at least 8192) and **disk**
  (`COLIBRI_ROOTFS_GB`, default 160, at least 40). Size both for the model you
  will place: Qwen3.6-35B-A3B is a 23 GB download, needs at least 10 GB RAM
  (20 GB preferred). GLM-5.2 needs 429 GB of disk. More RAM keeps more experts
  resident.
- **Model**: a menu of every model in the
  [tested Colibri catalog](https://github.com/JustVugg/colibri/blob/3f367b9bd0b426db1856948c0df94219e1b1a0b7/c/setup_catalog.py),
  in three groups: chat models that run from RAM, large chat models whose
  experts stream from disk, and image models (text to picture). Each is marked
  `fits`, `fits, tight` (below the RAM colibri measured it at) or with what
  it lacks (RAM, or room on the root disk less about 10 GiB); models whose
  engine has no lane for the CT's GPU say `CPU only here`. Each group marks
  its `(suggested)` model; see [Suggestions](#suggestions). Enter downloads
  nothing. Unattended, set `COLIBRI_MODEL_ID=<id>` to download one; unset or
  `none` skips it. See [Downloading a catalog model](#downloading-a-catalog-model).

It adds the CT to the router's server list up front, then, once the CT is
built, reads `/etc/colibri-target/api-key` and gives it to the router with
`set-colibri-token`. If the download was skipped, the router and monitor see
the parked server as down until a model is placed.

## Standalone

From the repository root on the Proxmox VE 9 host:

```bash
bash targets/colibri/provision-lxc.sh      # interactive
CT_ID=251 TEMPLATE=local:vztmpl/debian-13-standard_13.1-2_amd64.tar.zst \
STORAGE=local-lvm IP_CIDR=192.0.2.51/24 GATEWAY=192.0.2.1 \
bash targets/colibri/provision-lxc.sh --dry-run     # then without --dry-run
```

The standalone provisioner shows the same model menu after detecting the GPU.
To choose without a prompt, set `COLIBRI_MODEL_ID=<id>`; unattended without
it, nothing is downloaded and the provisioner says which ID it would suggest.

With `GPU_DEVICES` empty (the default) the provisioner finds the host's GPU the
way the OSR installer does: `tools/setup-host-gpu.sh` checks the driver for an
NVIDIA, AMD Radeon RX 7000/9000 or Intel Arc card and, if it is missing, offers
to install it (on a terminal; unattended, `INSTALL_HOST_DRIVER=yes` and
`GPU_GENERATION=<gen>`). It may ask for a reboot, after which you run the
provisioner again. An NVIDIA card gives `COLIBRI_BACKEND=cuda`, its
`/dev/nvidia<minor>`, control and UVM nodes, and NVIDIA user space in the CT
matching the host's driver (580 series or newer); an AMD or Intel card gives
`COLIBRI_BACKEND=vulkan` and its render node. With no usable card the CT runs
on the CPU, and the provisioner says so. `GPU_CARD=<PCI address>` picks the
card on a host with several; `COLIBRI_BACKEND=cpu` skips the search;
`COLIBRI_BACKEND=cuda` or `vulkan` stops unless that vendor's GPU is ready.

Or name the devices: `GPU_DEVICES='/dev/nvidia0 /dev/nvidiactl /dev/nvidia-uvm'`
(plus `/dev/nvidia-uvm-tools` when the host has it) for CUDA, or the card's
render node, e.g. `/dev/dri/renderD128`, for Vulkan. Both are mapped with
`gid=44` (video), which the `colibri` account joins.

Then on OSR:

```bash
pct exec <id> -- cat /etc/colibri-target/api-key
manage-model-servers set-colibri-token            # paste the key
manage-model-servers add colibri://192.0.2.51 --tier large --apply
```

A keyed Colibri cannot be identified without its key, so add it as
`colibri://host` (or `--type colibri`).

The provisioner never deletes a CT and stops if the ID exists. A failed step
keeps the CT; resume or upgrade with
`pct exec <id> -- bash /root/colibri-target-deploy/install-target.sh`.

## Changing the model

One model is served at a time; picking another replaces it. Three ways in:

```bash
bash targets/colibri/provision-lxc.sh --reconfigure            # on the host: the menu
CT_ID=251 COLIBRI_MODEL_ID=glm-5.3 bash targets/colibri/provision-lxc.sh --reconfigure --dry-run
pct exec <id> -- bash /root/colibri-target-deploy/install-target.sh --model   # in the CT
```

`--reconfigure` takes `CT_ID` (or the one CT tagged `colibri` on the node),
reads its memory, GPU line, model directory, free disk and current model, shows
the menu (Enter keeps the current model, `r` removes it), pushes the current
deployment files and runs `install-target.sh --model` in the CT. Unattended,
`COLIBRI_MODEL_ID` is an ID, `keep` or `remove`. `tools/upgrade-all.sh` keeps
the served model, as it does for every other model target; with
`--colibri-model` it asks for each Colibri CT whether to serve another model
after its upgrade (default no; unattended and dry runs keep it).

`install-target.sh --model`:

- downloads the new model into its stage while the current one keeps serving
  (the free-space check counts both; unfinished downloads of other models are
  removed first);
- stops the service, moves the served files aside and the new ones in (each
  phase recorded in the publication marker, so any interrupted run finishes
  it), restarts and waits for `/v1/models`; the old files stay aside until the
  new model answers, including across a plain `--upgrade` rerun;
- if the new model does not answer, swaps the previous one back, restarts it,
  keeps the download to try again, and fails;
- on success deletes the replaced model when it was a catalog download (it can
  be fetched again); a model placed by hand is kept in
  `/var/lib/colibri/model-replaced-<time>` for you to delete;
- `remove` takes the served model away the same way and leaves the service
  parked.

## Source and build

The installer **pins by default**: with neither `COLIBRI_COMMIT` nor
`COLIBRI_REF` set it installs `COLIBRI_DEFAULT_COMMIT`
(`3f367b9bd0b426db1856948c0df94219e1b1a0b7`, upstream `main` when this target
was written and checked; `test-pinned-upstream.py` and the `colibri-upstream`
CI job check the target against that commit). Set `COLIBRI_REF` to follow a
branch, or `COLIBRI_COMMIT` to pin another SHA.

One `make -C c install PREFIX=/opt/colibri`, as the `colibri` account, builds
every engine and installs `coli` to `/opt/colibri/bin` and the engines to
`/opt/colibri/libexec/colibri` (where `coli` looks for them). Nothing goes to
`/usr/local`, and a rollback of the checkout takes the build with it. The
backend decides the make flags:

| Backend | Chosen by `auto` when | Build | Installs |
|---|---|---|---|
| `cuda` | NVIDIA nodes are in the CT | `CUDA=1 CUDA_HOME=<toolkit>` | NVIDIA's `cuda-toolkit-13-x` when no `nvcc` is found |
| `vulkan` | a render node is in the CT | `VK=1` | `mesa-vulkan-drivers libvulkan1 libvulkan-dev glslc spirv-headers vulkan-tools`; `vulkaninfo` must show the `colibri` account a GPU |
| `cpu` | neither | — | nothing |

An explicit backend the CT cannot honour is warned about and built for the CPU.
The backend actually built is part of the settings fingerprint, so passing a
GPU in later (or taking it away) makes the next run rebuild for it.

## The service

The generated launcher, `/opt/colibri/run-colibri.sh`, runs what upstream's own
`coli start` runs:

```bash
coli serve --host 0.0.0.0 --port 8080 --allowed-host '*' \
  --model /var/lib/colibri/model --auto-tier [--gpu auto]
```

- `--auto-tier` applies colibri's RAM/VRAM plan (without it most families run
  a fixed default expert cache); `--gpu auto` puts the plan's VRAM tier on a
  CUDA card. A Vulkan build also gets `COLI_VULKAN=1` (without it a Vulkan
  engine stays on the CPU) and `COLI_VK_SHADERS=/opt/colibri/c/shaders`.
- **`--allowed-host '*'`.** colibri's DNS-rebinding guard accepts only loopback,
  the bind address and `--allowed-host` names. Bound to `0.0.0.0`, the router
  reaches it by the CT's address, which the CT cannot know in advance (DHCP, a
  hostname, a proxy), so `*`, upstream's own advice for a public bind. The API
  key still guards every request. `COLIBRI_ALLOWED_HOST` takes a
  comma-separated list instead.
- **The key** is in `/etc/colibri-target/api-key` (0600) and reaches
  `coli serve` as `COLI_API_KEY` from `/etc/colibri-target/secrets.env` (0600),
  which systemd reads before it drops to the `colibri` account. It is never on
  a command line, in the unit, the launcher or the logs.
- The unit runs `/bin/sh ${COLIBRI_RUN_SCRIPT}`; the path is in
  `/etc/colibri-target/colibri.env`. `ProtectSystem=strict`, no capabilities,
  writable paths `/opt/colibri` and `/var/lib/colibri` only,
  `LimitMEMLOCK=infinity` (the CT gets `lxc.prlimit.memlock: unlimited`).

Health is `GET /v1/models` with the key; it lists the served model as
`owned_by: colibri` with its `context_length`, input modalities and
capabilities. The router sizes the ids colibri announces without a size
(`qwen3.6-colibri`, `glm-5.2-colibri`, ...) from `[model_sizes]` and does not
offer an image or decision model (Qwen-Image, Laya, GLiNER) for chat. An image
model (Qwen-Image, listed with `capabilities: ["image_generation"]`) is one of
the router's image models instead: `POST /v1/images/generations` on the router
sends it the request (its `image` alias too), and Open WebUI draws through the
router ([README](../../IMAGE_GENERATION.md#image-generation)).

## The dashboard

**At the tested commit colibri has no dashboard for this target to build.**
Since 2026-12 its `web/` app is gone; its chat UI is `ui/` (no build step), a
server of its own that runs beside the gateway (`coli ui`, or `coli web` with
the gateway, on the gateway's port + 790) and proxies `/v1/` to it. This target
does not run that server, so `COLIBRI_DASHBOARD=true` installs the API only
and says so. The rest of this section applies to a `COLIBRI_COMMIT` from
before 2026-12.

colibri's own web UI (chat, pictures with an image model, the expert map) is
served by `coli serve` at **`http://<CT address>:8080/`**, while a model is
served (a parked CT serves nothing). Open it, paste the key from
`pct exec <CT_ID> -- cat /etc/colibri-target/api-key` into its settings, and it
talks to `http://<CT address>:8080/v1` with it. The key is not stored by the
page; you paste it again on the next visit. The page itself needs no key (it
holds no secret, like `/health`); every request it makes does.

`COLIBRI_DASHBOARD=true` (the default for new installs) builds it: before
`make install`, the installer makes sure the CT has Node.js 20.19+ or 22.12+
(Vite 8's floor; Debian 13's own 20.19 is used, else NodeSource's signed
`node_24.x` repository is added, as for DeepSeek Harness), then runs
`npm ci && npm run build` in `/opt/colibri/web` as the `colibri` account from
upstream's lockfile; `make install` copies `web/dist` to
`/opt/colibri/libexec/colibri/web/dist`, next to `openai_server.py`. The
build's `node_modules` (about 140 MB) and npm cache are removed afterwards. A
failed build (no Node.js, npm registry unreachable) is a warning: the API is
installed, any previous dashboard stays served (the summary says it is the
previous build), and `/etc/colibri-target/dashboard-build-pending` has the next
run retry. That retry, like a rerun that finds the installed dashboard
missing, rebuilds **only the dashboard**: when Colibri is otherwise unchanged,
the engines are not rebuilt and the service is not stopped, so a build that
keeps failing costs one npm attempt per run. The new files replace the old in
one rename while Colibri serves; colibri picks its dashboard folder when it
starts, so a dashboard it did not have then gets one restart. A checkout
without the dashboard source (`web/package-lock.json`, e.g. an explicit
`COLIBRI_REF` to an older upstream) is installed without one and never retried.
`COLIBRI_DASHBOARD=false` installs the API only and removes a dashboard at the
next build. The setting is recorded with the others; an install from before it
keeps running without the dashboard (and is not rebuilt for it) until you ask:

```bash
pct exec <CT_ID> -- env COLIBRI_DASHBOARD=true bash /root/colibri-target-deploy/install-target.sh
```

(push the current `install-target.sh`, `colibri.service` and `model-select.sh`
first, as under [Upgrade](#upgrade), or let `tools/upgrade-all.sh` do it).
That run rebuilds once with the dashboard, under the usual rollback.

## Downloading a catalog model

`COLIBRI_MODEL_ID` names one of colibri's models in `model-select.sh`, each
pinned to a Hugging Face commit (`test-pinned-upstream.py` keeps the table
equal to colibri's catalog at the tested pin, groups and ranks included):

| ID | Model | Download | RAM at least (good) | Repository @ commit |
|---|---|---|---|---|
| **Chat, from RAM** | | | | |
| `bonsai-4b` | Ternary-Bonsai-2-4B Q2_0 (Prism ML asks for a credit line where it is deployed) | 1.21 GB | 3 GiB (4) | `prism-ml/Ternary-Bonsai-2-4B-gguf` @ `8d655716` |
| `bonsai-9b` | Ternary-Bonsai-2-9B Q2_0 (Prism ML asks for a credit line where it is deployed) | 2.56 GB | 4 GiB (6) | `prism-ml/Ternary-Bonsai-2-9B-gguf` @ `82265ccc` |
| `bonsai-27b` | Ternary-Bonsai-2.5-27B Q2_0 (Prism ML asks for a credit line where it is deployed) | 7.91 GB | 10 GiB (12) | `prism-ml/Ternary-Bonsai-2.5-27B-GGUF` @ `28a7093c` |
| `qwen38-27b-iq2` | Qwen3.8-27B UD-IQ2_XXS | 8.58 GB | 10 GiB (12) | `unsloth/Qwen3.8-27B-GGUF` @ `4af51b35` |
| `inkling2-mini-iq2` | Inkling-2-Mini UD-IQ2_XXS | 9.1 GB | 4 GiB (12) | `unsloth/Inkling-2-Mini-GGUF` @ `8078d149` |
| `qwen3-coder-q3` | Qwen3-Coder-30B-A3B UD-Q3_K_XL | 13.81 GB | 7 GiB (15) | `unsloth/Qwen3-Coder-30B-A3B-Instruct-GGUF` @ `b17cb02d` |
| `qwen38-27b` | Qwen3.8-27B UD-Q4_K_XL | 17.66 GB | 20 GiB (24) | `unsloth/Qwen3.8-27B-GGUF` @ `4af51b35` |
| `qwen3-coder` | Qwen3-Coder-30B-A3B UD-Q4_K_XL | 17.67 GB | 8 GiB (18) | `unsloth/Qwen3-Coder-30B-A3B-Instruct-GGUF` @ `b17cb02d` |
| `inkling2-mini` | Inkling-2-Mini UD-Q4_K_XL | 18.3 GB | 6 GiB (21) | `unsloth/Inkling-2-Mini-GGUF` @ `8078d149` |
| `flint-q3` | Flint UD-Q3_K_XL | 18.49 GB | 7 GiB (21) | `unsloth/flint-GGUF` @ `20468edf` |
| `qwen3-coder-30b` | Qwen3-Coder-30B-A3B int4 | 19.4 GB | 8 GiB (18) | `Colibri-Engine/Qwen3-Coder-30B-A3B-colibri-int4` @ `d839110a` |
| `qwen36-35b` | Qwen3.6-35B-A3B | 23.1 GB | 10 GiB (20) | `Kreuzzelg/qwen36-35b-a3b-colibri-i4-gs64` @ `c619aa59` |
| `flint` | Flint UD-Q4_K_XL | 25.05 GB | 8 GiB (28) | `unsloth/flint-GGUF` @ `20468edf` |
| `qwen4-35b` | Qwen4-35B-A3B UD-Q4_K_XL | 37.14 GB | 10 GiB (28) | `unsloth/Qwen4-35B-A3B-GGUF` @ `3260a77d` |
| `qwen4-35b-iq3` | Qwen4-35B-A3B GSQ-RCO IQ3_XXS | 38.21 GB | 8 GiB (18) | `ISTA-DASLab/Qwen4-35B-A3B-GSQ-RCO-GGUF` @ `59927ab1` |
| **Chat, experts from disk** | | | | |
| `qwen38-flash-next-iq2xs` | Qwen3.8-Flash-Next UD-IQ2_XS | 80.0 GB | 16 GiB (54) | `unsloth/Qwen3.8-Flash-Next-GGUF` @ `f5d175de` |
| `deepseek-v4-flash-reap` | DeepSeek V4 Flash REAP 150B | 84.7 GB | 16 GiB (32) | `puwaer/DeepSeek-V4-Flash-0731-reap-150b` @ `7c76db22` |
| `qwen38-flash-next-iq3` | Qwen3.8-Flash-Next UD-IQ3_XXS | 87.8 GB | 16 GiB (62) | `unsloth/Qwen3.8-Flash-Next-GGUF` @ `f5d175de` |
| `deepseek-v4-flash` | DeepSeek V4 Flash | 166.9 GB | 16 GiB (32) | `deepseek-ai/DeepSeek-V4-Flash-0731` @ `7872f01b` |
| `mimo-v2.6-flash` | MiMo-V2.6 Flash | 171.8 GB | 32 GiB (52) | `XiaomiMiMo/MiMo-V2.6-Flash-MOPD` @ `5220c3f5` |
| `qwen38-flash-next` | Qwen3.8-Flash-Next | 185.6 GB | 24 GiB (32) | `Qwen/Qwen3.8-Flash-Next-FP8` @ `bcd9f01d` (upstream's pin) |
| `glm-5.3` | GLM-5.3 | 419.3 GB | 16 GiB (24) | `Justvugg/GLM-5.3-colibri-int4-g64` @ `3930f4bb` |
| `glm-5.2` | GLM-5.2 | 429.3 GB | 16 GiB (24) | `mastouri/GLM-5.2-colibri-int4-g64-with-int8-mtp` @ `6bbb01ed` |
| `inkling` | Inkling | 514.1 GB | 120 GiB (128) | `nbeerbower/Inkling-colibri-int4` @ `3981e658` |
| `mimo-v2.6-pro` | MiMo-V2.6 Pro | 563.6 GB | 54 GiB (64) | `XiaomiMiMo/MiMo-V2.6-Pro-MOPD` @ `da71ee15` |
| `kimi-k3` | Kimi K3 | 1561.0 GB | 32 GiB (64) | `moonshotai/Kimi-K3` @ `f831ab66` |
| `kimi-k3.1-pro` | Kimi K3.1 Pro | 1561.3 GB | 32 GiB (64) | `moonshotai/Kimi-K3.1-Pro` @ `80aff651` |
| **Images** | | | | |
| `qwen-image-2.1-turbo` | Qwen-Image-2.1-Turbo (non-commercial licence) | 32.5 GB | 12 GiB (18) | `Qwen/Qwen-Image-2.1-Turbo` @ `fc13ba19` |
| `qwen-image-2.1` | Qwen-Image-2.1 (non-commercial licence) | 33.1 GB | 12 GiB (18) | `Qwen/Qwen-Image-2.1` @ `d26bb612` |

The two MiMo models skip what the engine never reads (`dflash/`,
`audio_tokenizer/`, `model_mtp.safetensors`), as colibri's catalog does; Kimi
K3 and K3.1 Pro get their `tokenizer.json` from colibri's
`tools/k3_tokenizer.py` before they are published. The GGUF entries (Bonsai,
Qwen3.8-27B, Qwen3-Coder, Inkling-2-Mini, Flint, Qwen4-35B-A3B and the
Qwen3.8-Flash-Next quantizations) download only the files in their catalog
include list, then run colibri's `tools/gguf_link.py`, which writes
`gguf.json`. Several share one repository and commit; the download manifest's
file list tells them apart (`colibri_model_from_manifest`). Qwen3-Coder-30B's
int4 repository moved to `Colibri-Engine/`; a download made under its former
name (`Justvugg/`) is still recognised. The large models stream their experts
from disk.

Qwen-Image-2.1 and its Turbo draw pictures and do not chat: a CT serving one answers
`POST /v1/images/generations` (the OpenAI images API, `b64_json`, one image
at a time) and lists the model with `capabilities: ["image_generation"]`.
colibri's image engine runs on a CUDA or Vulkan GPU at the tested commit
(Turbo, 1024x1024 in 8 steps: 24 s with CUDA, 47 s with Vulkan, by colibri's
README), or the CPU (minutes a picture). Older colibri checkouts have no CUDA
lane for it: the launcher reads the checkout's registry (`colibri_image_gpu`)
and passes `--gpu auto` to an image model only when the image family has one.

Through OSR the router lists it as `qwen-image-2.1-colibri` and answers
`POST /v1/images/generations` with it (also as the `image` alias, after any
ComfyUI CT). The OSR installer then points Open WebUI's image engine at the
router (it asks for the Open WebUI admin key); after `--reconfigure` or a
standalone install run `bash tools/webui-images.sh --expect-model
qwen-image-2.1-colibri` on the Proxmox host.

### Suggestions

Each group's `(suggested)` model comes from the CT's RAM, disk and GPU:

- **Chat, from RAM**: Qwen3.6-35B-A3B with at least 20 GiB on the CPU or
  10 GiB with a GPU, otherwise Qwen3-Coder-30B-A3B (the most capable that fits
  if that one does not).
- **Chat, experts from disk**: the most capable model (colibri's rank) that
  fits with the RAM colibri measured it at, the smaller download on a tie;
  with a GPU, models whose engine has a lane for it come first (every
  catalog model has CUDA and Vulkan lanes at the tested commit). If none fits that well, the smallest download that fits.
- **Images**: Qwen-Image-2.1 when it fits.

An unattended run without `COLIBRI_MODEL_ID` names the chat-from-RAM
suggestion (else the large one) and downloads nothing.

An install or rerun downloads it only when the model directory holds no model
(to replace a served model, see [Changing the model](#changing-the-model)):

```bash
pct exec <CT_ID> -- env COLIBRI_MODEL_ID=qwen36-35b bash /root/colibri-target-deploy/install-target.sh
```

- colibri's own downloader (`setup_download.py`, installed with colibri) does
  the transfer as the `colibri` account. It uses Python's standard library
  only, so nothing is installed from PyPI. It checks every file against the
  commit's SHA-256 listing.
- It stops before fetching anything when the model's filesystem lacks the
  remaining download plus 1 GiB.
- Files land in an ID- and revision-specific folder under
  `/var/lib/colibri/model/.colibri-staging`, on the model's own filesystem even
  when that is a separate mount. A publication marker keeps the launcher parked
  while files move, then records validation while the service starts. Staging
  from another model is never published with the selected one.
- An interrupted download is resumed by the same command. An interrupted
  publication is finished by any later run, with or without
  `COLIBRI_MODEL_ID` (upgrade-all's plain `--upgrade` included); while files
  are still moving, the launcher parks and logs the interruption.
- After a publication every stage is removed. A plain rerun keeps an
  unfinished download and names the ID that resumes it.
- On an installed CT, the run then restarts the service; nothing is rebuilt.
- `COLIBRI_MODEL_ID` is not recorded as a setting, so later runs and upgrades
  never download anything unless asked.

## Placing a model

A parked service logs one line (`journalctl -u colibri`) and stays inactive:
its launcher exits 0 while the model directory is empty, and checks again at
every start. As root in the CT:

```bash
# 1. put a model directory colibri reads in /var/lib/colibri/model: a
#    Hugging Face safetensors checkout copied there, or a GGUF imported into
#    it (link mode: the weights stay in the GGUF, which must stay in place):
#    runuser -u colibri -- /opt/colibri/bin/coli import \
#      /var/lib/colibri/<file>.gguf --model /var/lib/colibri/model
#    (colibri's README lists the models and formats it supports)
chown -R colibri:colibri /var/lib/colibri
# 2. start it
systemctl restart colibri
journalctl -u colibri -f
```

Rerunning `install-target.sh` does the same (it restarts a parked or stopped
service and rebuilds only if that does not bring it back). To serve another
model, use [Changing the model](#changing-the-model) (or replace the
directory's contents and restart). `COLIBRI_MODEL_DIR` moves
the directory (it must be under `/var/lib/colibri`); changing it is a settings
change, so the next run re-applies the build.

Keep disk and RAM in mind: the weights must fit on the CT's disk (or a mount
under `/var/lib/colibri`), and RAM decides how many experts stay resident.
On the CPU a large model answers slowly; raise the router's
`read_timeout_seconds` if the first token takes longer than its 300 s.

## Drafting with the MTP head

Some catalog models carry a multi-token-prediction (MTP) head that drafts
tokens for the model to check. Colibri's engines decide by themselves when it
helps (for example only with the experts on the card). `COLIBRI_MTP` overrides
that; it defaults to `auto`, which sets nothing:

| Models | Engine switch | `on` / `off` |
| --- | --- | --- |
| bonsai-27b, qwen38-27b-iq2 | `Q36_MTP` | `1` / `0` |
| qwen38-flash-next-iq2xs, qwen38-flash-next-iq3, qwen38-flash-next | `Q38_MTP` | `1` / `0` |
| glm-5.2 | `DRAFT` | `1` / `0` (`0` also stops n-gram drafts) |

`on` drafts even where the engine would not; `off` never drafts. The setting
is saved with the others, and the installer writes the served model's switch
to `/etc/colibri-target/colibri.env`, again at every model swap (`--model`),
because each engine reads only its own switch. Other catalog models have no
head the target can switch (the provisioner refuses `on`/`off` for them), and
a model placed by hand is not switched: the run says so. Change it with a
rerun:

```bash
pct exec <id> -- env COLIBRI_MTP=off bash /root/colibri-target-deploy/install-target.sh
```

### DFlash2

`COLIBRI_DRAFTER=dflash2` drafts with a DFlash2 drafter in the MTP head's
place (colibri's `COLI_DFLASH`): a small model that proposes a block of up to
7 tokens in one pass. It runs on the **CUDA** backend only, for these models,
each with its drafter pinned to a commit (all Apache 2.0):

| Models | Drafter | Download |
| --- | --- | --- |
| qwen38-27b, qwen38-27b-iq2 | `z-lab/Qwen3.8-27B-DFlash2` | 3.85 GB |
| qwen4-35b, qwen4-35b-iq3 | `RadixArk/Qwen4-35B-A3B-Dflash2` | 0.79 GB |
| the three qwen38-flash-next | `incoai/Qwen3.8-Flash-Next-DFlash2` | 1.21 GB |

```bash
pct exec <id> -- env COLIBRI_DRAFTER=dflash2 bash /root/colibri-target-deploy/install-target.sh
```

By colibri's measurements it helps most on Qwen3.8-27B and Qwen4-35B-A3B
writing code; on Qwen3.8-Flash-Next the MTP head is level or ahead. The drafter
is downloaded to `/var/lib/colibri/drafters/` before the service is stopped,
follows a model change (`--model`), and is deleted when no longer used
(`COLIBRI_DRAFTER=auto`). It needs VRAM of its own; when it does not fit, or
the engine's CUDA chain is not up, colibri says so in a `[dflash]` log line and
starts without it. The provisioner refuses it for other models and
GPUs; an installed CT notes that it is not used. Not with `COLIBRI_MTP=off`.

## Upgrade

`tools/upgrade-all.sh` upgrades the CT (it finds it by its `osr-target` and
`colibri` tags), or by hand:

```bash
pct push <id> targets/colibri/install-target.sh /root/colibri-target-deploy/install-target.sh --perms 0755
pct push <id> targets/colibri/colibri.service /root/colibri-target-deploy/colibri.service --perms 0644
pct push <id> targets/colibri/model-select.sh /root/colibri-target-deploy/model-select.sh --perms 0644
pct exec <id> -- bash /root/colibri-target-deploy/install-target.sh --upgrade
```

Reruns keep the recorded settings (`/etc/colibri-target/installed-env`);
non-empty environment values override them. The model directory is never
fetched, moved or rewritten.

- The same commit, settings, built backend and unit, serving (or parked
  without a model): **nothing to do**.
- The same but not serving: restart; rebuild only if that fails.
- A fetch failure stops nothing and changes nothing.
- Otherwise the previous commit stays reachable (`refs/colibri/previous`), the
  runnable checkout, unit and env file are snapshotted to
  `/var/lib/colibri-target`, and a failed upgrade restores all of it offline,
  restarts the service and checks it again. A rollback that does not come back
  keeps its snapshot and a `rollback-failed` marker, and every later run stops
  until someone removes it (`Rollback to <commit> failed too`).

## Paths

| Path | What it holds |
| --- | --- |
| `/opt/colibri` | checkout, `bin/coli`, `libexec/colibri/` engines (and `web/dist`, the dashboard), `run-colibri.sh` |
| `/var/lib/colibri` | the model directory and the account's HOME |
| `/etc/colibri-target/colibri.env` | `COLIBRI_RUN_SCRIPT` |
| `/etc/colibri-target/secrets.env` | `COLI_API_KEY` (0600) |
| `/etc/colibri-target/api-key` | the key (0600), read by the OSR installer |
| `/etc/colibri-target/installed-env`, `installed-settings` | the last good settings and their fingerprint |
| `/root/colibri-target-deploy/` | the pushed installer, model catalog and unit |

The CT's firewall flag is on with no rules: restrict port 8080 to the router
and intended clients.

## Checks

```bash
bash targets/colibri/test-install.sh         # settings, backends, records, launcher
bash targets/colibri/test-provision.sh       # dry-run plans, GPU devices, validation
bash targets/colibri/test-upgrade.sh         # install, park, restart, upgrade, rollback
                                             # (needs root; re-execs in a user namespace)
python3 targets/colibri/test-pinned-upstream.py /path/to/fetched/colibri
```

None downloads a model or needs a GPU. `tests/test-repo.sh` keeps the unit's
hardening and the upgrade contract.
