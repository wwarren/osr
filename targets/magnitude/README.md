# Magnitude inference target

[Magnitude](https://github.com/magnitudedev/magnitude) (Apache 2.0) is an
inference engine for open models that measures the machine and fits the model
to it: experts of a mixture-of-experts model that do not fit the GPU stay in
RAM or are read from NVMe, kernels are tuned on the card, and each model gets a
speculative-decoding drafter. It runs GGUF files of the families it has kernels
for, on NVIDIA (CUDA), AMD and Intel (Vulkan) GPUs or the CPU.

`provision-lxc.sh` creates an unprivileged LXC, unpacks a pinned,
checksum-verified release into `/opt/magnitude`, and runs `magnitude serve` as
the hardened `magnitude` service with an API key generated in the CT. OSR knows
it as the `magnitude` server kind, key `MAGNITUDE_API_KEY`
(`manage-model-servers set-magnitude-token`).

**The API is under `/inference/v1`, not `/v1`.** OSR therefore stores the
server as `magnitude+http://<CT address>:10100/inference`;
`magnitude://<CT address>` is expanded to that. For another client the base URL
is `http://<CT address>:10100/inference/v1`.

Defaults: port **10100**, 8 cores (`CORES`), 64 GiB RAM (`MEMORY_MB`, at least
8192), 160 GiB disk (`ROOTFS_GB`, at least 20), a GPU if the host has one.

## With the OSR installer

`magnitude` is in the menu with the CPU-or-optional-GPU model servers. The
installer asks which GPU (or `none`), the template, RAM (`MAGNITUDE_MEMORY_MB`),
disk (`MAGNITUDE_ROOTFS_GB`) and the [model](#models). It then registers the CT
with the router and gives it the key. A CT without a model counts as down until
it has one.

## Standalone

From the repository root on the Proxmox VE 9 host:

```bash
bash targets/magnitude/provision-lxc.sh      # interactive
CT_ID=287 TEMPLATE=local:vztmpl/debian-13-standard_13.1-1_amd64.tar.zst \
STORAGE=local-lvm IP_CIDR=192.0.2.87/24 GATEWAY=192.0.2.1 MAGNITUDE_MODEL=auto \
  bash targets/magnitude/provision-lxc.sh --dry-run     # then without --dry-run
```

Then on OSR:

```bash
pct exec <id> -- cat /etc/magnitude-target/api-key
manage-model-servers set-magnitude-token            # paste the key
manage-model-servers add magnitude://192.0.2.87 --tier large --apply
```

`add 192.0.2.87` also works: Magnitude names itself on its public `/health`.

The provisioner never deletes a CT and stops if the ID exists. A failed step
keeps the CT; resume with
`pct exec <id> -- bash /root/magnitude-target-deploy/install-target.sh`.

### GPUs

Magnitude chooses the backend itself. With `GPU_DEVICES` empty the provisioner
finds the host's card with `tools/setup-host-gpu.sh`, as for Colibri;
`GPU_CARD=<PCI address>` picks one of several, `MAGNITUDE_BACKEND=cpu` skips the
search and `gpu` stops without a card.

| Card | Backend | Needs |
|---|---|---|
| NVIDIA Ampere and newer (RTX 30, A100, ...) | CUDA | host driver 525 or newer; no CUDA toolkit |
| Older NVIDIA | Vulkan 1.3 | a driver with Vulkan 1.3 |
| AMD Radeon, Intel Arc | Vulkan 1.3 (not ROCm) | the CT's Mesa: use Debian 13 |

The installer reports what Magnitude found, and warns with Magnitude's reason
when a CT with a GPU ends up on the CPU. `magnitude hardware` in the CT shows it.

## Models

| `MAGNITUDE_MODEL` | Meaning |
|---|---|
| `auto` | Magnitude's first recommendation for this CT (the menu's Enter) |
| `qwen3.6-35b-a3b`, ... | A model of its catalog (`model-select.sh`); Magnitude picks the quant for this CT |
| `qwen3.6-35b-a3b:gguf:q4` | That quant |
| `owner/repo`, `owner/repo:QUANT` | A Hugging Face GGUF of a supported family |
| `none` | No download (the default of an unattended run) |

`auto` and a catalog ID wait until Magnitude has checked its catalog against the
CT. If it has not finished measuring speeds after 5 minutes, a catalog ID takes
its largest quant that fits; `auto` stops and asks for a name.
`MAGNITUDE_CONTEXT` (such as `64k`) and `MAGNITUDE_DRAFTER` (`none`, `built-in`
or a reference) apply to that model; both default to Magnitude's choice.

Add a model later:

```bash
CT_ID=287 bash targets/magnitude/provision-lxc.sh --reconfigure     # the menu
pct exec <id> -- magnitude models list            # also show, load, stop, rm, context, drafter
pct exec <id> -- magnitude hf login               # for gated models
```

Models are added, not replaced. The API lists every model that fits, and
Magnitude loads the one a request names, so a request for another model than the
loaded one waits for a load. After a restart nothing is loaded until the first
request. `MAGNITUDE_IDLE_MINUTES` unloads an unused model (default `never`).

Some catalog licences restrict use (Mistral 5, LFM3, two Qwen3.8-Flash-Next
quants); the menu names each one.

### In the router

A model's ID is its file: `hf:unsloth/GLM-5.3-Flash-GGUF/UD-IQ2_XXS/GLM-5.3-Flash-UD-IQ2_XXS-00001-of-00004.gguf`.
The router takes its size from the ID when it names one (`...-35B-A3B-...`).
Otherwise it removes the path, shard number and quant and looks the rest up in
`[model_sizes]` (`glm-5.3-flash`), so one line covers every quant. A changed
model, such as a pruned one, keeps a different name and stays unsized. Context
window, image input and tool support come from what Magnitude reports.

## Settings

| Setting | Default | |
|---|---|---|
| `MAGNITUDE_PORT` | 10100 | |
| `MAGNITUDE_IDLE_MINUTES` | `never` | or 1-65535 |
| `MAGNITUDE_WEB_APP` | `false` | `true` serves Magnitude's browser app at `http://<CT address>:10100/`. It signs in with the API key, which then also allows downloading and deleting models |
| `MAGNITUDE_ALLOWED_HOSTS` | `none` | Host names clients use for the CT. Magnitude answers a request for a name it does not know with 421; IP addresses always work |

They are written to `/var/lib/magnitude/.magnitude/config.json`, whose other
keys are kept, and recorded; reruns keep them unless a non-empty value is given:

```bash
pct exec <id> -- env MAGNITUDE_WEB_APP=true bash /root/magnitude-target-deploy/install-target.sh
```

## Upgrade

Tested release: **0.3.49**, source commit
`0db32981877ffe1b3c43e1a54e061568d1c84f7f` (`magnitude-release.txt`).
`tools/upgrade-all.sh` upgrades the CT, or push `install-target.sh`,
`magnitude.service`, `magnitude-release.txt` and `model-select.sh` to
`/root/magnitude-target-deploy` and run `install-target.sh --upgrade` there.
`MAGNITUDE_VERSION=<release>` installs another release, checked against the
SHA-256 in that release's own manifest instead of a value reviewed here; the
next run without it returns to the tested one.

- Magnitude's own updater is off (pinned, no automatic download, and the service
  cannot write `/opt/magnitude`).
- The new release is downloaded and checked before anything stops.
- It must report ready, want its key from the network, and offer every model
  offered before. Otherwise the previous release, settings and unit come back,
  without a download. Models are never moved or deleted.
- A rollback that fails too leaves `rollback-failed` in
  `/var/lib/magnitude-target` with the previous settings, and later runs stop
  until someone removes it.

An upgrade needs about 1.8 GB free in the CT for the second release.

## Paths

| Path | What it holds |
| --- | --- |
| `/opt/magnitude/cli/<version>`, `/opt/magnitude/inference/<version>` | the release (root-owned); `current` names the one in use |
| `/var/lib/magnitude/.magnitude` | models, `config.json` (0600, holds the key), compiled kernels, logs |
| `/etc/magnitude-target/api-key` | the key (0600), read by the OSR installer |
| `/etc/magnitude-target/installed-env`, `installed-settings` | the last good settings and their fingerprint |
| `/usr/local/bin/magnitude` | the CLI, run as the service account |

The CT's firewall flag is on with no rules: restrict port 10100 to the router
and intended clients.

## Checks

```bash
bash targets/magnitude/test-install.sh       # release pin, catalog, records, unit
bash targets/magnitude/test-provision.sh     # dry-run plans
bash targets/magnitude/test-upgrade.sh       # install, settings, upgrade, rollback, models
python3 targets/magnitude/test-pinned-upstream.py <checkout> [magnitude-release.json]
```

None needs a GPU or downloads a model.
