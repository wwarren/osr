# Basalt inference target

`provision-lxc.sh` creates an unprivileged LXC on a Blackwell GPU host,
installs host-matched NVIDIA user-space and a CUDA 13 toolkit, builds the
[Basalt engine](https://github.com/jesdga95/basalt), downloads one
[`.basalt` model](https://huggingface.co/jesdga/Qwen3.8-Flash-Next-Basalt) and
runs its API as the `basalt` account with a generated key. Register it as
`basalt://<CT address>` (port 8080).

The host installer lists the current Qwen3.8-Flash-Next packs and asks which
one to install. Its suggested pack uses the selected GPUs' VRAM, available
host RAM, planned CT RAM and root disk. It allows 16 GiB of RAM beyond the
pack's expert weights and 30 GiB of disk beyond the pack file, then limits the
suggestion on smaller GPUs to favor throughput. This is a conservative
estimate, not a runtime guarantee; any listed pack can be chosen. A preset
`BASALT_MODEL` (full `.basalt` filename, or a listed suffix) skips the prompt,
including in unattended runs. Dry runs do not probe host resources and use a
conservative GPU tier; a standalone guest install still defaults to the
81.6 GiB UD-IQ3_XXS pack. When launched from the router installer,
`BASALT_MEMORY_MB` and `BASALT_ROOTFS_GB` set the planned CT sizes used for
the recommendation; otherwise they are 131072 MiB and 200 GiB.
Set `BASALT_MODEL` alongside a custom `BASALT_HF_REPO`; the menu describes
the official repository's packs.

Other defaults: alias `qwen3.8-flash-next`, context 65536, 8 cores, 128 GiB
RAM (floor 64 GiB: the expert arena is pinned host RAM), 200 GiB disk.
Basalt needs a Blackwell GPU (sm_120: RTX 50 or RTX PRO
Blackwell), CUDA 13 and CMake 3.24+ (installed into its venv if the system's
is older).
The engine is built with `-DBASALT_MODELS="$BASALT_BUILD_MODELS"`, which
Basalt requires since 2026-11-25. The default, `qwen4exp`, covers
Qwen3.8-Flash-Next and Qwen4-35B-A3B; leaving the other models out shortens
the build. See [Other models](#other-models) for adding one.

## Requirements

Run as root on the Proxmox VE 9 GPU host with a downloaded **Debian 13 or
Ubuntu 26.04** amd64 template, `rootdir` storage, network access and
`/dev/nvidia0`, `/dev/nvidiactl`, `/dev/nvidia-uvm`. Only these two are
accepted: they are the current releases with long-term support, and Basalt's
configure needs GCC 13 or newer, which Ubuntu 22.04 (GCC 11) and Debian 12
(GCC 12) lack. The guest installer checks the compiler before it stops
anything, so a CT created earlier on an older release fails a rerun with that
message rather than mid-build; Ubuntu 24.04 (GCC 13) still builds, but new CTs
are not created on it.
Missing address, gateway, template and storage are prompted for on a
terminal (no address is chosen automatically); the CT ID defaults to the
cluster's next free ID (Enter, or an unattended run, takes it; preset `CT_ID`
to choose another). Dry runs query nothing, so they need `CT_ID`, `TEMPLATE`
and `STORAGE`. GPU nodes get CT group `GPU_GID` (44, `video`), which `basalt`
joins; the CT gets unlimited `lxc.prlimit.memlock` and the unit
`LimitMEMLOCK=infinity`. Host-driver matching and group-root troubleshooting
work as in the [Strata target](../strata/README.md#gpu-node-shows-group-root)
(`NVIDIA_DRIVER_VERSION=auto` or an exact version).

### GPU node appears as group root

The guest installer checks whether the `basalt` account can read and write
each NVIDIA node and run `nvidia-smi`. A node shown as `root:root` is accepted
with a warning when that access works; the account is never added to group
`root`. Inspect the host mapping and the node permissions if it fails:

```bash
pct config <id> | grep -E '^(dev[0-9]+|lxc\.mount\.entry):'
pct exec <id> -- stat -c '%n gid=%g mode=%a' /dev/nvidia0 /dev/nvidiactl /dev/nvidia-uvm
pct exec <id> -- runuser -u basalt -- nvidia-smi -L
```

The default layout is `dev0` for nvidia0, `dev1` for nvidiactl and `dev2`
for nvidia-uvm. If a `devN` mapping is missing or wrong, correct the matching
entry to `path=/dev/nvidiaN,gid=44,mode=0660` and reboot the CT. If `pct config`
already shows that mapping but the CT reports `gid=0,mode=666`, repeating
`pct set` will not change the effective node; inspect any competing
`lxc.mount.entry` and the CT device mounts. Mode 0666 exposes the GPU to all
CT users, so restore the intended mapping after diagnosis.

After a failed first provision, push the current installer into the existing
CT and run it there. The saved `pending-env` keeps the original model, port
and other settings; do not rerun `provision-lxc.sh` against that CT.

If a download of the former `Qwen3.8-FN-GSQ-RCO-IQ3_S.basalt` default returned
404, the pack has been removed from the model repository's `main` branch.
Resume the existing CT with the current pack name explicitly, because its
`pending-env` retains the previous selection:

```bash
pct push 164 targets/basalt/install-target.sh /root/basalt-target-deploy/install-target.sh --perms 0755
pct exec 164 -- env BASALT_MODEL=Qwen3.8-FN-UD-IQ3_XXS.basalt \
    bash /root/basalt-target-deploy/install-target.sh
```

Use your CT ID in place of `164`. The previous `.part` file can be left in
place; the new pack has a different filename. An interrupted download of the
new pack resumes on the next run.

**CUDA.** The toolkit comes from NVIDIA's apt repository for the CT's
distribution. **Debian 13 starts at 13.1** and **Ubuntu 26.04 at 13.3**, so
set `CUDA_VERSION` accordingly (the router installer does this unless you set
it; the default 13.0 is refused for both). Both scripts refuse a combination the repository
cannot provide before changing anything, unless a toolkit meeting
`CUDA_VERSION` is already installed in the CT.

## Create and launch

```bash
CT_ID=250 TEMPLATE=local:vztmpl/debian-13-standard_13.1-2_amd64.tar.zst CUDA_VERSION=13.1 \
STORAGE=local-lvm IP_CIDR=192.0.2.50/24 GATEWAY=192.0.2.1 \
bash targets/basalt/provision-lxc.sh --dry-run     # then without --dry-run

pct exec 250 -- cat /etc/basalt-target/api-key
pct exec 250 -- journalctl -u basalt -f
```

The first build and download take time; the installer waits
`BASALT_READY_TIMEOUT` (3600 s) for a loaded model. A failed step leaves the CT
for inspection. An interrupted model download stays as `.part` and resumes on
the next run.

Settings: `BASALT_PORT`, `BASALT_MODEL`, `BASALT_HF_REPO`, `BASALT_ALIAS`,
`BASALT_GPUS` (for `0,1` also add `/dev/nvidia1` to `GPU_DEVICES`),
`BASALT_GPU_MODE` ([several GPUs](#several-gpus)),
`BASALT_CONTEXT` (at most 999999), `BASALT_PARALLEL` (1 to 64),
`BASALT_KV`, `BASALT_KV_RESIDENT`,
`BASALT_VRAM_RESERVE_MIB`,
`CUDA_VERSION`, `BASALT_API_KEY` for an existing router's shared Basalt key,
and `BASALT_ALLOW_NO_KEY=true` for an unauthenticated API. `BASALT_URL` and `BASALT_REF` (default `main`) select the
source; pin a tested commit with `BASALT_COMMIT` for production.

To increase the context while keeping 32,768 KV cells on the GPU and streaming
the rest from pinned CT RAM, set `BASALT_KV=int8` and
`BASALT_KV_RESIDENT=32768`. The resident count must be at least 20,480 and no
greater than `BASALT_CONTEXT`. The defaults are `fp16` and `0` (all KV in
VRAM). For Qwen3.8-Flash-Next and Qwen4-35B-A3B, Basalt takes:

| `BASALT_KV` | Bytes per cell | Streams (`BASALT_KV_RESIDENT`) | Notes |
| --- | --- | --- | --- |
| `fp16` | 2,048 | yes | the default; passes no `--kv` |
| `int8` | 1,056 | yes | half of `fp16`; upstream's recommendation for Qwen4-35B-A3B |
| `k8v5` | 928 | yes | Q8_0 keys and Q5_1 values, both rotated; experimental upstream; keeps every cell on one card |
| `k8v4` | 816 | no | int8 keys and 4-bit values |
| `nvfp4` | 576 | yes | 4-bit after rotation (E2M1 codes, an E4M3 scale per 16 values) |

Basalt added `nvfp4` and `k8v5` on 2026-11-29 and 2026-11-30 and removed its
`q4_0` cache on 2026-12-12; `nvfp4` takes the memory `q4_0` did. The installers refuse `BASALT_KV=q4_0`, and a saved
`q4_0` moves to `nvfp4` on the next rerun (a changed setting, so that run
re-applies). These settings are saved across reruns, and an existing install
with the defaults is not restarted by an installer that adds them.

`BASALT_PARALLEL` caps concurrent requests. Current Basalt (from 2026-12-01)
takes them from its KV pool by itself, so the default `1` passes nothing and
leaves the number to Basalt: several at once (up to 64 for Qwen4-35B-A3B),
or one when `BASALT_KV_RESIDENT` is set. A larger number is passed as
`--max-running N`; the installer reads the checkout and passes `--parallel N`
to Basalt from before 2026-12-01 instead. Each request keeps the whole
`BASALT_CONTEXT`, and every KV format serves several slots (`int8`, `k8v5`
and `nvfp4` slots, and `fp16` slots without streaming, share batch windows;
the others take turns). With KV streaming each slot
pins its own copy of the whole context in RAM, so the RAM estimate and
warning above scale with the count. Basalt from before 2026-12-01 split the
context among slots and needed `int8` KV; it refuses a combination it does
not take, and the installer then rolls back. For example:

```bash
pct exec 164 -- env BASALT_PARALLEL=2 bash /root/basalt-target-deploy/install-target.sh
```

`BASALT_VRAM_RESERVE_MIB` controls how much GPU memory Basalt's automatic
expert cache leaves for other allocations. Its default is 700 MiB; the Linux
minimum is 128 MiB. A larger value reduces the expert cache and can help a
new engine version start on a nearly full GPU, at a possible speed cost. For
example, set `BASALT_VRAM_RESERVE_MIB=2048` on a 16 GiB card that has less
than 1 GiB free after the model loads. The installer saves this setting and
restores the previous value if the new configuration fails its health check.

The pinned RAM copy holds the whole context, not only the cells beyond the
resident count: about 26 KiB per token for `fp16`, 13.4 KiB for `int8`, 11.8
KiB for `k8v5` and 7.3 KiB for `nvfp4` (3.3, 1.7, 1.5 and 0.9 GiB at 131,072
tokens). It comes out of
the same CT RAM as the experts. The provisioner sets it aside before
suggesting a pack, and both the provisioner and `install-target.sh` warn when
the cache, the pack's routed experts and 16 GiB for the server exceed the CT's
RAM (and, on the host, its available RAM). The warning does not stop the
install; raise the CT memory (`pct set <id> --memory <MiB>`), lower the
context or KV precision, or set `BASALT_KV_RESIDENT=0`.

For an existing CT (replace `164` if yours differs), run from the repository
clone on the Proxmox host:

```bash
pct push 164 targets/basalt/install-target.sh /root/basalt-target-deploy/install-target.sh --perms 0755
pct exec 164 -- env BASALT_CONTEXT=131072 BASALT_KV=int8 BASALT_KV_RESIDENT=32768 \
    bash /root/basalt-target-deploy/install-target.sh
```

The installer reuses the other saved settings, updates the launcher, and
health-checks the restarted service. It may also fetch a newer Basalt commit
when `BASALT_REF` is unpinned; set `BASALT_COMMIT` to the installed commit to
keep the engine version. The native context limit of Qwen3.8-Flash-Next is
262,144 tokens.

## Other models

Besides the Qwen packs, Basalt runs these architectures. `BASALT_BUILD_MODELS`
lists the ones compiled into the engine, as Basalt ids separated by commas, or
`all`. It is saved like the other settings, and changing it rebuilds the
engine. The default `qwen4exp` adds nothing to the settings record, so
existing installs are unaffected.

| Model | Build id | Pack (Hugging Face) | KV | Several requests | Context |
|---|---|---|---|---|---|
| Swift Qwen4-35B-A3B (UkisAI's fine-tune, shorter thinking) | `qwen4exp` (the default) | [ukisai/Swift-Qwen4-35B-A3B-Basalt](https://huggingface.co/ukisai/Swift-Qwen4-35B-A3B-Basalt): `Swift-Qwen4-35B-A3B-NVFP4` 34.4 GB (all experts fit a 32 GB card), `-MXFP8` 61.9 GB | as Qwen4-35B-A3B | yes | up to 999999 here |
| DeepSeek-V4.1-Flash | `deepseek41` | [jesdga/DeepSeek-V4.1-Flash-1017-Basalt](https://huggingface.co/jesdga/DeepSeek-V4.1-Flash-1017-Basalt): `-UD-IQ1_M` 260 GB, `-UD-IQ2_XXS` 285 GB, `-NVFP4` 428 GB | its own fp8 (`fp16` passes none), `fp8` | yes | up to 999999 here |
| Hy4-flash | `hy4flash` | [jesdga/Hy4-flash-Basalt](https://huggingface.co/jesdga/Hy4-flash-Basalt): `Hy4-flash-NVFP4.basalt` 158.7 GB | `fp16`, `fp8` | yes | up to 999999 here |
| Gemma 4 | `gemma4` | [jesdga/Gemma-4-Basalt](https://huggingface.co/jesdga/Gemma-4-Basalt): `Gemma-4-26B-A4B-it-NVFP4-F8` 18.4 GB, `Gemma-4-31B-it-NVFP4-F8` 26.1 GB, `Gemma-4-12B-it-F8` 14.4 GB | `fp16`, `fp8` | yes | up to 262144 |
| Inkling 2 Mini | `inkling2` | [jesdga/Inkling-2-Mini-Basalt](https://huggingface.co/jesdga/Inkling-2-Mini-Basalt): `Inkling-2-Mini-NVFP4-MX8` 19.6 GB | `fp16`, `fp8`, `int8`, `nvfp4` | yes | up to 999999 here |
| Mistral 5 Nano (95B) | `mistral5` | [jesdga/Mistral-5-Nano-Basalt](https://huggingface.co/jesdga/Mistral-5-Nano-Basalt): `Mistral-5-Nano-Preview-MXFP4` 59.2 GB | its own fp8 (`fp16` passes none), `fp8`, `int8` | yes | up to 999999 here |
| GLM-5.3-Flash | `glm5next` | none: converted from [unsloth/GLM-5.3-Flash-GGUF](https://huggingface.co/unsloth/GLM-5.3-Flash-GGUF) (UD-IQ1_S 93.3 GB) | `fp16` | no (`BASALT_PARALLEL=1`) | the pack's own |

The installer recognises these pack names (`Qwen3.8-FN-*`, `Qwen4-35B-A3B*`,
`Swift-Qwen4-35B-A3B*`, `DeepSeek-V4.1-Flash*`, `Hy4-flash*`, `Gemma-4-*`, `Inkling-2-Mini*`,
`Mistral-5-Nano*`, `GLM5.3-Flash*` and `GLM-5.3-Flash*`) and refuses, before changing anything, a build list that
lacks the pack's architecture or a setting the model does not take. KV
streaming (`BASALT_KV_RESIDENT`) is for the Qwen packs only (Basalt's
`--kv-resident host` for Mistral 5 Nano has no setting here); `fp8` is for the
models above that list it. A pack with another name is not checked.

Memory, from Basalt's guides: DeepSeek's community STQ packs (254 and 279 GiB,
about 121 and 146 GiB loaded) suit 128 to 192 GB of RAM; Hy4-flash-NVFP4
loads about 78 GiB of experts into RAM (128 GB of system RAM, 96 GB tight);
Gemma 4 runs on the card (the 31B needs a 32 GB card), with the 26B A4B's
experts in RAM when the card cannot hold them; Inkling 2 Mini wants about 17
GiB of VRAM for its weights and drafter, plus the cache, and moves its least
used experts to RAM when the card is short; Mistral 5 Nano is meant for a 32 GB
card with about the pack's size (55 GiB) in free RAM for its experts; GLM-5.3-Flash keeps its 78 GiB
of routed experts in RAM. Experts that fit neither the card nor RAM are read
from the pack, which is slow. The provisioner warns when `ROOTFS_GB` is
smaller than a known pack plus 30 GiB.

A CT for one of them, from the repository clone on the Proxmox host (here
Hy4-flash; set `BASALT_HF_REPO`, `BASALT_MODEL` and `BASALT_ALIAS` for the
others, keeping `qwen4exp` in the list if a rollback may return to a Qwen
pack):

```bash
BASALT_BUILD_MODELS=qwen4exp,hy4flash \
BASALT_HF_REPO=https://huggingface.co/jesdga/Hy4-flash-Basalt \
BASALT_MODEL=Hy4-flash-NVFP4.basalt BASALT_ALIAS=hy4-flash BASALT_KV=fp8 \
ROOTFS_GB=200 MEMORY_MB=131072 BASALT_READY_TIMEOUT=7200 \
    bash targets/basalt/provision-lxc.sh
```

For the two smaller ones, use these values in the same command (the aliases are
ones the router can size by itself):

| Model | `BASALT_BUILD_MODELS` | `BASALT_HF_REPO` | `BASALT_MODEL` | `BASALT_ALIAS` |
| --- | --- | --- | --- | --- |
| Inkling 2 Mini | `qwen4exp,inkling2` | `https://huggingface.co/jesdga/Inkling-2-Mini-Basalt` | `Inkling-2-Mini-NVFP4-MX8.basalt` | `inkling-2-mini` |
| Mistral 5 Nano | `qwen4exp,mistral5` | `https://huggingface.co/jesdga/Mistral-5-Nano-Basalt` | `Mistral-5-Nano-Preview-MXFP4.basalt` | `mistral-5-nano-95b` |

Mistral 5 Nano's licence (Mistral 5 Ecosystem Open-Weight License) asks some
businesses for a commercial licence; read it before commercial use.

GLM-5.3-Flash has no download: convert the pack inside the CT and place it in
`/var/lib/basalt/models` before the installer runs (it then skips the
download; `BASALT_HF_REPO` may be any https URL). Allow disk for the GGUF and
the pack together:

```bash
pct exec <id> -- runuser -u basalt -- bash -c '
  python3 -m venv /var/lib/basalt/hf-cli && /var/lib/basalt/hf-cli/bin/pip install -q -U huggingface_hub
  /var/lib/basalt/hf-cli/bin/hf download unsloth/GLM-5.3-Flash-GGUF --include "UD-IQ1_S/*" \
      --local-dir /var/lib/basalt/gguf
  cd /opt/basalt && .venv/bin/python tools/convert/convert.py \
      --gguf /var/lib/basalt/gguf/UD-IQ1_S/GLM-5.3-Flash-UD-IQ1_S-00001-of-0000N.gguf \
      --out /var/lib/basalt/models/GLM5.3-Flash-UD-IQ1_S.basalt'
```

(replace `0000N` with the shard count in the download). For an existing CT,
download or convert the pack into `/var/lib/basalt/models` first, so the
running model keeps serving, then rerun `install-target.sh` with the new
settings. Router registration is the same as for any Basalt CT; add a
`[model_sizes]` line for the alias.

## Several GPUs

Basalt (0.5.7 on) refuses several cards without a mode. `BASALT_GPU_MODE` sets
it; the default, `auto`, is `peer` for two or more cards and nothing for one.
The first card in `BASALT_GPUS` is the main one.

| Mode | What the cards do |
| --- | --- |
| `peer` | the main card runs every layer; the others hold experts or help with long prompts |
| `split` | the layers are divided between the cards |
| `tensor` | two cards share every layer; not with `BASALT_DRAFTER=dmtp` (nor is `split`) |

| Model | `peer` | `split` | `tensor` |
| --- | --- | --- | --- |
| Qwen3.8-Flash-Next | up to 4 cards | up to 8 | no |
| Qwen4-35B-A3B, Swift | up to 4 | up to 8 | 2 |
| DeepSeek-V4.1-Flash | up to 9 | 2 | no |
| Hy4-flash | up to 4 | 2 | no |
| Inkling 2 Mini | 2 | 2 | no |
| Mistral 5 Nano | up to 6 | no | 2, one request at a time |
| GLM-5.3-Flash | 2 | no | no |
| Gemma 4 | no | no | no |

The provisioner and installer refuse a combination outside this table for the
packs they recognise. An install that already names several cards gets its mode
on the next rerun of `install-target.sh`, which restarts it once; one-card
installs are unaffected. For example, for a CT with both cards passed through:

```bash
pct exec <id> -- env BASALT_GPUS=0,1 BASALT_GPU_MODE=split bash /root/basalt-target-deploy/install-target.sh
```

Going back to one card needs `BASALT_GPU_MODE=auto` too if a mode was named.

## Drafting

Basalt drafts with the pack's own drafter by default. Two settings change it;
both default to `auto`, which passes nothing:

| Setting | Values | What it does |
| --- | --- | --- |
| `BASALT_MTP` | `auto`, `off` | `off` passes `--spec 0`: no draft tokens, on every pack architecture. It saves the drafter's VRAM, at the price of speed |
| `BASALT_DRAFTER` | `auto`, `mtp`, `dflash2`, `dmtp` | Qwen4 (`qwen4exp`) packs only: which of the pack's drafters guesses (`--drafter`). The pack must hold it. Not with `BASALT_MTP=off` |

The other architectures (DeepSeek V4.1, Hy4-flash, Gemma 4, Inkling 2 Mini,
Mistral 5 Nano, GLM-5.3-Flash)
have one drafter each, so the provisioner and installer refuse a
`BASALT_DRAFTER` for them. A rerun with any new pack resets a saved drafter
to `auto`, since even two Qwen4 packs may hold different drafters. Change
either on an existing CT with a rerun:

```bash
pct exec <id> -- env BASALT_DRAFTER=dflash2 bash /root/basalt-target-deploy/install-target.sh
```

The provisioner does not ask for them; its summary shows them on the
`Drafting` row. Installs from before these settings run `auto`.

## Compaction from clients

Basalt's chat and Responses APIs are stateless: a client sends the active
conversation on each request. To compact a conversation, the client asks the
model to summarize older turns, retains the summary and recent turns, and
sends that shorter history on its next request. Basalt matches the new prompt
against its cached prefixes and reads the changed portion. No Basalt cache
command or server-side Responses compaction endpoint is involved. Keep
`BASALT_KV_RESIDENT` if you need KV streaming; it does not prevent client
compaction.

| Client | How to use compaction with Basalt |
| --- | --- |
| [Open WebUI](https://docs.openwebui.com/troubleshooting/context-window/#the-built-in-option-context-compaction) | An admin enables **Context Compaction** in Settings > Interface. Set its token threshold below the Basalt context served, leaving room for the summary and next answer. For the default 65,536-token Basalt window, 49,152 is a starting point. If other models use the same WebUI, set their model-specific thresholds in Advanced Params; the global token cap must be at least as high as any per-model threshold. An admin or API client can request compaction with `POST /api/v1/chats/{id}/compact` on Open WebUI, not on Basalt. |
| [OpenClaw](https://docs.openclaw.ai/concepts/compaction) | Its built-in runtime automatically summarizes near the configured model window. Use `/compact` in the chat for an immediate summary. Keep `OPENCLAW_CONTEXT_LENGTH=auto` (or set it to the actual served window). |
| [Hermes](https://github.com/NousResearch/hermes-agent/blob/main/website/docs/developer-guide/context-compression-and-caching.md) | Its `compression.enabled` default is `true`; use `/compress` to summarize now. Keep `HERMES_CONTEXT_LENGTH=auto` (or set it to the actual served window). Its compression model must have enough context to read the history being summarized. |
| [DeepSeek Harness](https://github.com/deepseek-ai/deepseek-harness/blob/master/packages/compaction/README.md) | The shipped `dsh` base enables automatic summary compaction and `/compact`. Keep `DSH_CONTEXT_WINDOW=auto` (or set it to the actual served window). |
| [OpenCode](https://opencode.ai/docs/compaction) | Automatic summary compaction is on by default. Use `opencode api post /api/session/<session-id>/compact --data '{}'` to request it. Keep `OPENCODE_CONTEXT_LENGTH=auto` (or set it to the actual served window). Use OpenCode's `summary` compaction type for Basalt; its `native` type calls a provider compaction endpoint that Basalt does not implement. |

Select the concrete Basalt model in an agent when possible: an `auto` or tier
alias can route the summary request to another model with a different context
window. The router advertises Basalt's served context from `/v1/models`, and
the agent installers use that value with their `auto` context setting.

Compaction reduces the **tokens in later requests**. It does not shrink the KV
cache allocated for `BASALT_CONTEXT`, change the pinned RAM estimate above, or
immediately erase cached checkpoints of the old prompt. Size the CT and KV
settings for the configured maximum context even when clients compact early.

## Router registration

```bash
manage-model-servers set-basalt-token --apply
manage-model-servers add basalt://192.0.2.50 --tier xlarge --apply
manage-model-servers set-server-model xlarge basalt://192.0.2.50 qwen3.8-flash-next --apply
```

The key goes to the router's `secrets.env` for discovery, dispatch, monitoring
and LiteLLM. Basalt's public `/health` also allows auto-detection of a bare
address; use `basalt://host:port` for a custom port. With a custom
`BASALT_ALIAS`, use it in `set-server-model` and add `<alias> = 125B` to
`[model_sizes]` in `router.ini` so discovery sizes it.

The router uses one `BASALT_API_KEY` for Basalt and Basalt-Ada CTs. When adding
a Basalt CT to a router that already serves either variant, set
`BASALT_API_KEY` to that key. The router installer supplies it automatically
and refuses a different preset key before creating the CT.

## Upgrade

```bash
pct push 250 targets/basalt/install-target.sh /root/basalt-target-deploy/install-target.sh --perms 0755
pct push 250 targets/basalt/cuda-toolkit.sh /root/basalt-target-deploy/cuda-toolkit.sh --perms 0755
pct push 250 targets/basalt/basalt.service /root/basalt-target-deploy/basalt.service --perms 0644
pct exec 250 -- bash /root/basalt-target-deploy/install-target.sh --upgrade   # a plain rerun is the same
```

**Python packages.** Basalt commits up to 2026-12-11 list the server's
packages in `requirements.txt`, which the installer installs into `.venv` with
pip. Later commits pin them in `pyproject.toml` and `uv.lock`, and the build
itself runs `uv sync` into `.venv` (with the uv on `PATH`, or a pinned uv
release that the configure step downloads from GitHub and checks against its
SHA-256). The installer handles both layouts. An installer from before this
change fails on newer commits with `Could not open requirements file`, so
push the current one before upgrading.

**Settings record.** Every rerun reuses `/etc/basalt-target/installed-env`
(older installs: the `installed-settings` fingerprint); non-empty environment
values override it. Only a fresh install uses defaults; it writes
`pending-env` first so an interrupted first install resumes with the same
choices. An existing checkout or unit without a readable record needs every
setting explicitly; repair or remove a malformed `installed-env`. Healthy
unchanged reruns backfill a missing record.

**Rollback.** The source is fetched before anything stops; nothing happens if
commit, settings, model, unit and health are unchanged. Otherwise Basalt is
stopped, its runnable checkout, venv, launcher and unit are snapshotted to the
root-only `/var/lib/basalt-target/` (a snapshot failure restarts the
original), and it is rebuilt and health-checked. On failure the snapshot is
restored without rebuilding or pip and the old service is health-checked. The
snapshot can contain secrets and is deleted after success or rollback; if the
rollback also fails, it is kept beside a `rollback-failed` marker and every
later run stops until you inspect or restore it and delete the marker. Leave
disk for one checkout copy; `/var/lib/basalt` is not copied (weights inside
`/opt/basalt` are).

## Checks

`bash targets/basalt/test-provision.sh`, `test-install.sh` and
`test-upgrade.sh` (root, against stubs) cover plans, validation, failed
downloads, install, no-op rerun, upgrade and rollback. A real build, download
and health check need the target host.
