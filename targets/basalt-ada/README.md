# Basalt-Ada inference target

`provision-lxc.sh` creates an unprivileged LXC on a host with an NVIDIA Ada
Lovelace GPU, installs host-matched NVIDIA user-space and a CUDA 13 toolkit,
builds the [Basalt-Ada engine](https://github.com/KurrynDev13/Basalt-Ada) for
compute capability 8.9, downloads one `.basalt` model and runs its API as the
`basalt` account with a generated key. Register it as `basalt://<CT address>`
(port 8080).

Basalt-Ada is the Ada Lovelace (`sm_89`) fork of
[Basalt](https://github.com/jesdga95/basalt), kept close to upstream: the same
server (`serve.server`), flags, `.basalt` packs and `/health`. It adds native
`sm_89` kernels, KV streaming with `k8v4` (`--kv k8v4 --kv-resident`, for long
contexts on 8 to 16 GB cards) and a RAM-backed MTP expert cache on cards of
16 GiB or less. Use [targets/basalt](../basalt/README.md) for a Blackwell card
(RTX 50, RTX PRO Blackwell); this target is for:

| GPU | Examples |
|---|---|
| Ada Lovelace, compute capability 8.9 | RTX 4060/4060 Ti, 4070/4070 Ti/SUPER, 4080/SUPER, 4090, RTX 2000/4000/4500/5000/6000 Ada, L4, L40/L40S |

Inside the CT it keeps Basalt's layout: the `basalt` account and
`basalt.service`, the checkout in `/opt/basalt`, models in
`/var/lib/basalt/models`, and the key and records in `/etc/basalt-target`. The
router therefore treats it as any Basalt server (`basalt://`, the
`BASALT_API_KEY`). Its settings are `BASALT_ADA_*`, and its installer refuses
a checkout whose origin is not `BASALT_ADA_URL`, so the two targets'
installers never run over each other's CT. The deploy directory is
`/root/basalt-ada-target-deploy`, and the CT carries the tag `basalt-ada`.

## Model packs

The provisioner lists packs that suit an Ada card and suggests one by the
card's memory (`nvidia-smi`), the planned CT RAM and disk, and the host's
available RAM. A dry run, or a host whose driver is not loaded yet, takes the
card as 12 GB.

| Key | Pack | Size | Routed experts | Card | Repository |
|---|---|---|---|---|---|
| `STQ-8GB` | `Qwen4-35B-A3B-STQ-2.500bpw-8GB.basalt` | 24.7 GiB | 9.5 GiB | 8 GB | [florian862-art/Qwen4-35B-A3B-STQ-Basalt](https://huggingface.co/florian862-art/Qwen4-35B-A3B-STQ-Basalt) |
| `STQ-12GB` | `Qwen4-35B-A3B-STQ-2.750bpw-12GB.basalt` | 25.6 GiB | 10.5 GiB | 12 GB | same |
| `STQ-16GB` | `Qwen4-35B-A3B-STQ-3.000bpw-16GB.basalt` | 26.6 GiB | 11.4 GiB | 16 GB | same |
| `NVFP4` | `Qwen4-35B-A3B-NVFP4.basalt` | 32.0 GiB | 16.9 GiB | 20 GB | [jesdga/Qwen4-35B-A3B-Basalt](https://huggingface.co/jesdga/Qwen4-35B-A3B-Basalt) |
| `SWIFT-NVFP4` | `Swift-Qwen4-35B-A3B-NVFP4.basalt` | 32.0 GiB | 16.9 GiB | 20 GB | [ukisai/Swift-Qwen4-35B-A3B-Basalt](https://huggingface.co/ukisai/Swift-Qwen4-35B-A3B-Basalt) |
| `QWEN36-NVFP4` | `Qwen3.6-35B-A3B-NVFP4.basalt` | 21.1 GiB | all on the card | 24 GB | [jesdga/Qwen3.6-35B-A3B-Basalt](https://huggingface.co/jesdga/Qwen3.6-35B-A3B-Basalt) |

The Qwen4 packs are served as `qwen4-35b-a3b`, Swift
(UkisAI's fine-tune, which thinks less before it answers) as
`swift-qwen4-35b-a3b`, Qwen3.6 as `qwen3.6-35b-a3b`.
The STQ packs are community per-expert quantizations of the published NVFP4
pack: smaller, with a lower quality (Basalt-Ada's
[precision notes](https://github.com/KurrynDev13/Basalt-Ada/blob/main/docs/precision/qwen4-35b-a3b.md#stq-packs)),
and they run on one card. Experts that do not fit the card stay in pinned RAM.
The suggestion allows 16 GiB of RAM beyond the pack's routed experts and 30
GiB of disk beyond its file; it is conservative, not a runtime guarantee. Only
the Qwen4 packs are suggested; Swift is chosen by name, as is Qwen3.6-35B-A3B, which keeps all its weights on
one 24 GB card.

`BASALT_ADA_MODEL` presets the choice (a key such as `NVFP4`, or the file
name), also in unattended runs. A listed pack brings its repository and
alias. Another pack needs `BASALT_ADA_HF_REPO`; its alias defaults to its file
name in lower case. Unless `BASALT_ADA_BUILD_MODELS` is set, the provisioner
adds the pack's architecture to the build (for Qwen3.6-35B-A3B,
`qwen4exp;qwen35moe`). A standalone guest install defaults to
`Qwen4-35B-A3B-NVFP4.basalt`.

The fork also runs Qwen3.8-Flash-Next, Qwen3.8-27B, DeepSeek-V4.1-Flash,
Hy4-flash, Inkling 2 Mini, ERNIE-5.5-Flash, Gemma 4, Mistral 5 Nano and
GLM-5.3-Flash ([its model table](https://github.com/KurrynDev13/Basalt-Ada#models)).
Most of them want more RAM than a typical Ada host has. Both scripts know
their pack names and refuse, before changing anything, a build list that
lacks the pack's architecture or a setting the model does not take:

| Architecture (`BASALT_ADA_BUILD_MODELS`) | Packs | `BASALT_ADA_KV` | Streams (`KV_RESIDENT`) | Several requests | Context |
|---|---|---|---|---|---|
| `qwen4exp` | `Qwen4-35B-A3B*`, `Swift-Qwen4-*`, `Qwen3.8-FN-*` | `fp16`, `int8`, `nvfp4`, `k8v4`, `k8v5` | all five | yes | up to 999999 here |
| `qwen35moe` | `Qwen3.6-35B-A3B*` | `fp16`, `int8`, `nvfp4`, `k8v5` | `fp16`, `int8` | yes | 262144; one card |
| `qwen35` | `Qwen3.8-27B*` | `fp16`, `int8`, `nvfp4`, `k8v5` | `fp16`, `int8` | yes | 262144 |
| `gemma4` | `Gemma-4-*` | `fp16`, `fp8` | no | yes | 262144; one card |
| `inkling2` | `Inkling-2-Mini*` | `fp16`, `fp8`, `int8`, `nvfp4` | no | yes | |
| `mistral5` | `Mistral-5-Nano*` | `fp16` (its own fp8), `fp8`, `int8` | no | yes | |
| `ernie55` | `ERNIE-5.5-Flash*` | `fp16` (its own fp8), `fp8` | no | no | |
| `deepseek41` | `DeepSeek-V4.1-Flash*` | `fp16` (its own fp8), `fp8` | no | yes | |
| `hy4flash` | `Hy4-flash*` | `fp16`, `fp8` | no | yes | |
| `glm5next` | `GLM5.3-Flash*`, `GLM-5.3-Flash*` | `fp16` | no | no | |

`fp16` passes no `--kv`, so a model whose own default is fp8 keeps it. A pack
with another name is not checked. For a pack that is converted locally (such
as GLM-5.3-Flash), place it in `/var/lib/basalt/models` before the installer
runs; it then skips the download, as described for
[Basalt](../basalt/README.md#other-models).

## Requirements

Run as root on the Proxmox VE 9 GPU host with a downloaded **Ubuntu 24.04 or
26.04, or Debian 13** amd64 template, `rootdir` storage, network access, an
Ada Lovelace card driven by the host's NVIDIA driver, `/dev/nvidiactl` and
`/dev/nvidia-uvm`. Basalt's configure needs
GCC 13 or newer, which Ubuntu 22.04 (GCC 11) and Debian 12 (GCC 12) do not
have; both scripts refuse them. The host's NVIDIA driver must be of the R580
branch or newer (CUDA 13), and the CT gets the matching user-space.

**Which GPU.** The card is always the host's Ada Lovelace card, wherever it
sits on the PCI bus. The router installer lists the host's RTX 40 / RTX Ada /
L4 / L40 cards (from `lspci`, `vfio-pci`-bound ones left out), takes the only
one without asking, or asks when there are several (an unattended run takes
the first); `BASALT_ADA_GPU_CARD=<PCI address>` presets it, and `none` is
refused. It passes the address to the provisioner as `GPU_CARD`. Run on its
own, the provisioner takes `GPU_CARD`, or else asks `nvidia-smi` for the
host's Ada cards (compute capability 8.9) and uses the first. From the address
it reads the card's `/dev/nvidia<N>` from `/proc/driver/nvidia/gpus/<address>`,
passes that node through, refuses any selected card that is not compute
capability 8.9, and writes the card's UUID to `/etc/basalt-target/gpu.env` in
the CT (`CUDA_VISIBLE_DEVICES`, read by `basalt.service`). The service sees only
that card, so the engine runs with `--gpu 0` however CUDA numbers the CT's
devices. `BASALT_ADA_GPUS` and `GPU_DEVICES` still choose cards by hand, by
their host device numbers (`0,1` for two cards; the nodes follow).

Missing address, gateway, template and storage are prompted for on a
terminal; the CT ID defaults to the cluster's next free ID. Dry runs query
nothing, so they need `CT_ID`, `TEMPLATE` and `STORAGE`. GPU nodes get CT
group `GPU_GID` (44, `video`), which `basalt` joins; the CT gets unlimited
`lxc.prlimit.memlock` and the unit `LimitMEMLOCK=infinity`. Group-root GPU
nodes are handled as in the
[Basalt target](../basalt/README.md#gpu-node-appears-as-group-root).

**CUDA.** The toolkit comes from NVIDIA's apt repository for the CT's
distribution. Ubuntu 24.04 carries the default 13.0; **Debian 13 starts at
13.1** and **Ubuntu 26.04 at 13.3**, so set `CUDA_VERSION` accordingly (the
router installer does this for those templates unless you set it).

Defaults: 8 cores, 48 GiB RAM (floor 32 GiB: the experts that do not fit the
card are pinned RAM, and experts that fit neither are read from the pack,
which is slow), 100 GiB disk (floor 80), context 65536, KV `int8` (upstream's
recommendation for Qwen4-35B-A3B).

## Create and launch

```bash
CT_ID=251 TEMPLATE=local:vztmpl/debian-13-standard_13.1-2_amd64.tar.zst CUDA_VERSION=13.1 \
STORAGE=local-lvm IP_CIDR=192.0.2.51/24 GATEWAY=192.0.2.1 \
bash targets/basalt-ada/provision-lxc.sh --dry-run     # then without --dry-run

pct exec 251 -- cat /etc/basalt-target/api-key
pct exec 251 -- journalctl -u basalt -f
```

The first build and download take time; the installer waits
`BASALT_ADA_READY_TIMEOUT` (3600 s) for a loaded model. A failed step leaves
the CT for inspection; push the current installer into it and rerun it there
(its `pending-env` keeps the original choices). An interrupted model download
stays as `.part` and resumes on the next run.

Settings: `BASALT_ADA_PORT`, `BASALT_ADA_MODEL`, `BASALT_ADA_HF_REPO`,
`BASALT_ADA_ALIAS`, `BASALT_ADA_BUILD_MODELS`, `BASALT_ADA_GPUS` (host
device numbers, e.g. `1` or `0,1`; their `/dev/nvidia<N>` nodes are passed
through, and the CT's engine numbers them from 0), `BASALT_ADA_CONTEXT` (at most
999999), `BASALT_ADA_PARALLEL` (1 to 64), `BASALT_ADA_KV`,
`BASALT_ADA_KV_RESIDENT`, `BASALT_ADA_VRAM_RESERVE_MIB`, `BASALT_ADA_MTP`,
`BASALT_ADA_DRAFTER`, `CUDA_VERSION`, `BASALT_ADA_API_KEY` (below), and
`BASALT_ADA_ALLOW_NO_KEY=true` for an unauthenticated API. `BASALT_ADA_URL`
and `BASALT_ADA_REF` (default `main`) select the source; pin a tested commit
with `BASALT_ADA_COMMIT` for production. These work as the `BASALT_*`
settings of the [Basalt target](../basalt/README.md), with these differences:

- **KV streaming with `k8v4`.** `BASALT_ADA_KV_RESIDENT=N` keeps N cells (at
  least 20480) in VRAM and the whole cache in pinned RAM; Basalt-Ada streams
  `k8v4` too (816 bytes a cell per layer, about 1.2 GiB of RAM at 131,072
  tokens), which upstream Basalt refuses. The Qwen3.x stacks (Qwen3.6, Qwen3.8-27B)
  stream `fp16` and `int8` only. Both scripts warn when the pinned cache, the
  pack's routed experts and 16 GiB exceed the CT's (or host's) RAM.
- **No legacy records.** Every setting is in `installed-env` and in the
  `installed-settings` fingerprint, and a record that lacks one is refused. Only
  `BASALT_ADA_GPU_MODE`, added later, may be missing (it is then `auto`).
- **Drafting.** `BASALT_ADA_MTP=off` passes `--spec 0` on every pack;
  `BASALT_ADA_DRAFTER` (`mtp`, `dflash2`, `dmtp`) is for Qwen4 packs that
  hold that drafter. The STQ packs keep the published pack's DFlash 2 and MTP
  drafters; on an 8 GB card `BASALT_ADA_DRAFTER=mtp` saves about 0.5 GiB of
  VRAM.

For example, a 12 GB card with a long context, streaming the cache:

```bash
pct exec 251 -- env BASALT_ADA_CONTEXT=131072 BASALT_ADA_KV=k8v4 BASALT_ADA_KV_RESIDENT=32768 \
    bash /root/basalt-ada-target-deploy/install-target.sh
```

## Several GPUs

Two or more Ada cards (`BASALT_ADA_GPUS=0,1`) need a mode, which Basalt-Ada
does not pick itself: `BASALT_ADA_GPU_MODE=auto` (the default) is `peer`, and
`split` or `tensor` can be named (its docs describe `tensor` for Blackwell
cards only, so expect less there). The modes and the models that take them are
in the [Basalt README](../basalt/README.md#several-gpus); here
DeepSeek-V4.1-Flash takes up to 5 cards as peers, Qwen3.8-27B takes `peer` (2)
or `split` (up to 8), and ERNIE-5.5-Flash `peer` (up to 6) or `split` (2). The
STQ packs, Qwen3.6-35B-A3B and Gemma 4 run on one card.

## Router registration

```bash
manage-model-servers set-basalt-token --apply
manage-model-servers add basalt://192.0.2.51 --tier medium --apply
manage-model-servers set-server-model medium basalt://192.0.2.51 qwen4-35b-a3b --apply
```

The router has **one Basalt key** (`BASALT_API_KEY`) for all its Basalt
servers. If it already serves a Basalt or Basalt-Ada CT, give the new CT the
same key with `BASALT_ADA_API_KEY=<that key>`: the provisioner writes it to
`/etc/basalt-target/api-key` (on stdin, mode 0600) before the install, which
keeps a key it finds. The router installer does this for either variant when
the router already has a Basalt key, and refuses a different preset key before
creating the CT. For an existing CT, write the key there and rerun the
installer, which restarts Basalt with it:

```bash
printf '%s' "$KEY" | pct exec 251 -- sh -c 'umask 077; cat > /etc/basalt-target/api-key'
pct exec 251 -- bash /root/basalt-ada-target-deploy/install-target.sh
```

The aliases above name their size (`35b`), so the router sizes them without a
`[model_sizes]` line. Basalt's public `/health` also allows auto-detection of
a bare address; use `basalt://host:port` for a custom port.

## Upgrade

```bash
pct push 251 targets/basalt-ada/install-target.sh /root/basalt-ada-target-deploy/install-target.sh --perms 0755
pct push 251 targets/basalt-ada/cuda-toolkit.sh /root/basalt-ada-target-deploy/cuda-toolkit.sh --perms 0755
pct push 251 targets/basalt-ada/basalt.service /root/basalt-ada-target-deploy/basalt.service --perms 0644
pct exec 251 -- bash /root/basalt-ada-target-deploy/install-target.sh --upgrade   # a plain rerun is the same
```

`tools/upgrade-all.sh` does the same for every CT tagged `basalt-ada`. The
target follows the tip of `main` (the fork moves fast); set
`BASALT_ADA_COMMIT` to stay on a tested commit. Settings records, the no-op
rerun, the runtime snapshot and the rollback work exactly as for
[Basalt](../basalt/README.md#upgrade): the source is fetched before anything
stops, a failed upgrade restores the previous checkout, launcher and unit
without rebuilding, and a failed rollback keeps its snapshot beside a
`rollback-failed` marker in `/var/lib/basalt-target/`.

## Checks

`bash targets/basalt-ada/test-provision.sh`, `test-install.sh`,
`test-upgrade.sh` (root, against stubs) and `test-cuda-toolkit.sh` cover the
plans, the pack menu and suggestion, validation, the launcher, failed
downloads, install, no-op rerun, upgrade and rollback. A real build, download
and health check need an Ada host; none was run for this target yet.
