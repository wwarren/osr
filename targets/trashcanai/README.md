# TrashCanAI (2013 Mac Pro) inference target

[TrashCanAI](https://github.com/devwithzachary/TrashCanAI) (GPL-3.0) turns a
2013 Mac Pro (MacPro6,1: Ivy Bridge Xeon, two FirePro D300, D500 or D700) into
an LLM server: llama.cpp over Vulkan with presets that split a model across
both cards, plus MoE presets for the CPU. This target serves those presets
from an LXC on a Mac Pro running Proxmox VE. Register it as
`trashcanai://<CT address>` (port 8080); the model ids are the presets' names
(`trash-qwen35-9b`, ...), sized in `router.ini`'s `[model_sizes]`.

`provision-lxc.sh` creates an unprivileged LXC with the two cards (or none)
and runs `install-target.sh`, which

- fetches TrashCanAI at the tested commit and takes only its preset file,
  `scripts/trashcan-models.ini`. **None of upstream's scripts is run**: they
  set up a whole Ubuntu host. Preset options outside a known list are refused;
- builds llama.cpp at a pinned commit for what the CPU lists (AVX and F16C on
  Ivy Bridge, no AVX2 or FMA), with Vulkan for the cards;
- downloads the selected presets' GGUF files (`trashcanai-weights.txt`: size and
  SHA-256 at a pinned Hugging Face commit);
- starts the hardened `trashcanai` service (`llama-server` with
  `--models-preset`) with a generated API key, and asks each selected preset
  for a short answer before the install counts as done.

> **Not run on a Mac Pro yet.** The installer was tested with stubs, and its
> presets with the pinned llama-server on another machine's CPU. The Vulkan
> build and the FirePro passthrough have not been run on real cards. The speeds
> below are upstream's.

## Prepare the host

The FirePro cards are GCN 1.0, which Linux gives to the old `radeon` driver.
Vulkan needs `amdgpu`, which the Proxmox kernel already has; two options on the
**Proxmox host's** kernel command line switch the cards to it:

```
amdgpu.si_support=1 radeon.si_support=0
```

`provision-lxc.sh` does this before it creates anything:

1. It reads each card's driver. With `amdgpu` on both there is nothing to do.
2. It finds the boot loader with `proxmox-boot-tool status`.
3. It asks, then adds the options to `GRUB_CMDLINE_LINUX_DEFAULT` in
   `/etc/default/grub` and runs `update-grub`, or to `/etc/kernel/cmdline` and
   runs `proxmox-boot-tool refresh` (systemd-boot). The old file is kept beside
   it as `*.osr-<date>`; if the boot loader's update fails, it is put back.
4. It asks whether to reboot the host now, which shuts down every guest on it.
   Only a typed `y` reboots. The router installer does not offer it, since it
   goes on with its other CTs: reboot when it has finished.

After the reboot, run it again to create the CT. If the host's own screen is on
these cards, have SSH access ready before you reboot.

An unattended run changes the host only with `TRASHCANAI_HOST_FIX=yes`, and
never reboots it; `no` leaves the host alone. `--dry-run` shows the change. A
host with an `amdgpu` blacklist, a card reserved for a VM (`vfio-pci`), or a boot
file it cannot edit safely is reported, not changed. To undo it, remove the two
options, update the boot loader and reboot.

Upstream also tunes the machine for speed and cooling. That belongs to the
host, so this target leaves it to you: CPU governor `performance`,
`power_dpm_force_performance_level` `high` for both cards, transparent huge
pages `always` (for the CPU's MoE presets), and a minimum fan speed through
`applesmc` (`fan1_min`; the Mac Pro cools CPU and both GPUs with one fan).
See upstream's README and `scripts/` before copying any of it.

## Requirements

- **GPU:** one or two AMD cards driven by `amdgpu`. On a Mac Pro the
  provisioner takes Apple's two cards and leaves an external one alone;
  elsewhere it takes the host's AMD cards when there are at most two.
  `GPU_DEVICES` names them otherwise. The cards may be shared with other CTs.
- **No GPU:** `TRASHCANAI_BACKEND=cpu` (also `auto` without an AMD card).
- **RAM:** sized for the selected presets from what the host has available
  ([below](#the-cts-ram)); at least 4 GiB.
- **Disk:** 64 GiB by default: the models below, about 2 GB for the build, and
  one rollback snapshot.
- **Template:** Debian 13 (Mesa's Vulkan driver and shader compiler). The CPU
  backend also runs on Debian 12 and Ubuntu 24.04.

## Presets

| Preset | Model | Download | Runs on | Upstream's D500 speed (prompt / answer tok/s) |
|---|---|---|---|---|
| `trash-qwen35-9b` | Qwen3.5 9B | 5.7 GB | Both cards | 113 / 14.5 |
| `trash-qwen35-code` | Qwen3.5 4B | 2.7 GB | Both cards | 226 / 22 |
| `trash-qwen35-fast` | Qwen3.5 2B | 1.3 GB | Both cards | 656 / 38 |
| `trash-maple` | Maple Preview 20B (ternary) | 5.0 GB | Both cards | 344 / 27 |
| `trash-gemma4-e2b` | Gemma 4 E2B | 3.1 GB | Both cards | 845 / 15 |
| `trash-gemma4-e4b` | Gemma 4 E4B | 5.0 GB | Both cards | 339 / 13 |
| `trash-moe-qwen` | Qwen3.6 35B-A3B | 22.1 GB | CPU | 62 / 12 |
| `trash-moe-gemma` | Gemma 4 26B-A4B | 16.9 GB | CPU | 60 / 11 |
| `trash-code` | Qwen2.5 Coder 7B | 4.7 GB | Both cards | 111 / 18 |
| `trash-fast` | Qwen2.5 Coder 1.5B | 1.9 GB | Both cards | 393 / 37 |
| `trash-social` | Qwen2.5 3B | 2.1 GB | Both cards | 178 / 22 |
| `trash-deep` | Qwen2.5 Coder 14B | 9.0 GB | Half on the cards, half on the CPU | 28 / 6.4 |
| `trash-heavy` | Qwen2.5 Coder 32B | 19.9 GB | CPU | 9 / 2.5 |
| `trash-vision` | moondream2 (images) | 3.7 GB | Both cards | |

`TRASHCANAI_MODELS=auto` installs **one** preset, the largest that fits:

| Cards together | Preset | | CPU only, CT RAM | Preset |
|---|---|---|---|---|
| Two, 6 GB+ (D500, D700), or 8 GB+ | `trash-qwen35-9b` | | 30 GB+ (or chosen by `provision-lxc.sh`) | `trash-moe-qwen` |
| 4 GB+ (two D300) | `trash-qwen35-code` | | 9 GB+ | `trash-qwen35-code` |
| Less | `trash-qwen35-fast` | | Less | `trash-qwen35-fast` |

**More than one preset.** `TRASHCANAI_MODELS=trash-qwen35-9b,trash-moe-qwen`
installs a list; the first is loaded at start. The server holds one model at a
time: a request for another preset waits for the running one to finish and
then for the load. OSR sees every installed preset, so it may route to either
and cause such swaps. With one preset nothing ever waits for a swap.

**Context.** Upstream's presets serve 4096 tokens (8192 for the two MoE presets). That is short
for agents: Hermes wants 64000. `TRASHCANAI_CONTEXT` sets another window for the
presets (`trash-vision` keeps its 2048), and costs GPU memory. The server
reports each model's training limit as `context_length`; OSR reads the served
window from the preset's `--ctx-size` instead.

## The CT's RAM

`provision-lxc.sh` reads the host's total and available RAM (`/proc/meminfo`)
and sizes the CT for the most demanding selected preset, since one is loaded at
a time:

| Preset runs on | CT RAM |
|---|---|
| The cards | Model + 4 GiB, at least 8 GiB (`trash-qwen35-9b`: 10 GiB) |
| The CPU, or partly (`trash-deep`) | Model + 4 GiB + 256 KiB per token of context, counted as 8192 tokens with `TRASHCANAI_CONTEXT=auto` (`trash-moe-qwen`: 27 GiB) |

A tenth of the host's RAM, at least 2 GiB, stays free for the host. If less
than the table's amount is left, the CT gets what is left; if the model would
not fit, nothing is created. `auto` without cards picks the largest of
`trash-moe-qwen`, `trash-qwen35-code` and `trash-qwen35-fast` that the host has
room for.

`MEMORY_MB` (`TRASHCANAI_MEMORY_MB` in the router installer) sets the RAM
yourself; more than the host can spare gives a warning. Available RAM is what is
free now: guests that are stopped, or not using all of their limit, do not
count. An existing CT keeps its size; when you switch it to a larger preset,
raise it with `pct set <CT ID> --memory <MiB>`.

## Metrics

The CT has no metrics page of its own. The [monitoring target](../monitoring/README.md)
shows its llama.cpp figures on the Grafana dashboard *OSR TrashCanAI*: the loaded
preset, tokens per second, requests, CT memory and, with the Proxmox host added,
the GPUs. Run `bash tools/install-monitoring.sh --reconfigure` when you add this
CT after the monitoring one.

Open it on the monitoring CT:
`http://<monitoring CT>:3000/d/osr-trashcanai`. The router CT's own Grafana,
also on port 3000, does not have this dashboard and says *Dashboard not found*.

## Create and launch

```bash
CT_ID=256 TEMPLATE=local:vztmpl/debian-13-standard_13.1-2_amd64.tar.zst \
STORAGE=local-lvm IP_CIDR=192.0.2.56/24 GATEWAY=192.0.2.1 \
bash targets/trashcanai/provision-lxc.sh --dry-run     # then without --dry-run
```

Missing address, gateway, template and storage are prompted for on a terminal;
the CT ID defaults to the cluster's next free ID. An existing CT ID is refused,
a failed new CT is kept, and an interrupted install or download resumes on
rerun. The router installer offers the target as `trashcanai`
(`TRASHCANAI_MEMORY_MB` and `TRASHCANAI_ROOTFS_GB` set its RAM and disk).

| Setting | Default | |
|---|---|---|
| `TRASHCANAI_BACKEND` | `auto` | `vulkan` or `cpu` |
| `TRASHCANAI_HOST_FIX` | `ask` | `yes` or `no`: set the host's kernel options without asking, or never |
| `TRASHCANAI_MODELS` | `auto` | Presets above, comma-separated; the first is loaded at start |
| `TRASHCANAI_PORT` | `8080` | |
| `TRASHCANAI_CONTEXT` | `auto` | The presets' own, or tokens per request |
| `TRASHCANAI_THREADS` | `auto` | The CT's cores, at most the CPU's physical cores |
| `TRASHCANAI_REF` / `TRASHCANAI_COMMIT` | Commit in `upstream-commit.txt` | A branch or another full commit |
| `TRASHCANAI_LLAMA_COMMIT` | Commit in `llama-commit.txt` | Another full llama.cpp commit |
| `TRASHCANAI_VERIFY` | `true` | Ask every preset for a short answer before finishing |

Host-side settings (`CORES=12`, `MEMORY_MB`, `ROOTFS_GB=64`,
`GPU_DEVICES`, `GPU_GID=44`, ...) are listed by `--help`.

## Connect the router

```bash
pct exec 256 -- cat /etc/trashcanai-target/api-key
manage-model-servers set-trashcanai-token --apply
manage-model-servers add trashcanai://192.0.2.56 --tier small --apply
```

With an API key the server does not name itself, so give the kind
(`trashcanai://`). It answers one request at a time, and OSR counts it so.
Restrict the port to the router (the CT's
firewall flag is on, without rules). Logs:
`pct exec 256 -- journalctl -u trashcanai -f`.

**The router's read timeout.** The server sends nothing while it reads a
prompt, and the CPU presets read slowly (about 60 tok/s): with
`read_timeout_seconds = 300` (`router.ini`) a prompt over about 18,000 tokens
would be cut off. So `provision-lxc.sh` ends with `set-router-timeout.sh`. It
has each preset read about 1000 tokens, works out how long a full context takes
at that speed plus half as much again, and raises the router's
`read_timeout_seconds` to the slowest one's (32768 tokens at 60 tok/s: 840 s).
It never lowers it, and restarts the router only when the value changes.
`ROUTER_CT_ID=none` leaves the router alone. Run it again on a Proxmox node
after changing `TRASHCANAI_CONTEXT` or `TRASHCANAI_MODELS`:

```bash
bash targets/trashcanai/set-router-timeout.sh            # --dry-run only measures
```

- The timeout applies to every model server: one that hangs without closing the
  connection is also given up on later.
- An answer that is not streamed arrives in one piece, so writing it counts too.
- LiteLLM, which the router uses only when it knows no live server, still gives
  up after 600 s. Agents that call model servers directly (the dispatcher of
  Hermes, OpenClaw and others) keep their own 300 s.

## Where things are

| Path | |
|---|---|
| `/opt/trashcanai` | TrashCanAI checkout; the built server in `.osr/` (read-only to the service) |
| `/var/lib/trashcanai/models` | GGUF files |
| `/etc/trashcanai/models.ini` | The served presets, rewritten by every install; do not edit |
| `/etc/trashcanai/api-key` | The server's copy of the key (root-owned, `trashcanai` group read); never in argv, unit or env |
| `/etc/trashcanai-target/` | Root-only key, settings, verified-weights record, `trashcanai.env` (port, no key) |

Model files of presets you no longer select stay until you delete them.

## Versions and upgrade

Every run uses TrashCanAI `87d16521ae22d5c11c34fd19de7a78bdd6b97f05`
(`upstream-commit.txt`) and llama.cpp
`7b923e60af99239b876f33c192b736623ab573cf` (`llama-commit.txt`), both checked
by `test-pinned-upstream.py` and CI's `trashcanai-upstream` job. Move a pin only
after that check passes. `tools/upgrade-all.sh` can take the tip of upstream's
`main` for the presets; llama.cpp stays at the pin.

```bash
for f in install-target.sh trashcanai.service trashcanai-weights.txt upstream-commit.txt llama-commit.txt; do
    pct push 256 targets/trashcanai/$f /root/trashcanai-target-deploy/$f
done
pct exec 256 -- bash /root/trashcanai-target-deploy/install-target.sh --upgrade
```

**Settings record.** Every rerun reuses `/etc/trashcanai-target/installed-env`;
non-empty environment values override it, and a new `TRASHCANAI_BACKEND` chooses
the preset again unless given. An existing install without a readable record
needs every setting explicitly.

**Rollback.** The commits are fetched, a new engine built and missing models
downloaded while the service runs; a failure there changes nothing. Then the
checkout with its engine, the unit and the configuration are snapshotted to
`/var/lib/trashcanai-target/` and the service restarted. If the new version does
not load its first preset or answer, the previous one is restored without
building or downloading and health-checked. If that fails too, the snapshot is
kept beside a `rollback-failed` marker and every later run stops until you have
looked and deleted the marker.

## Checks

```bash
bash targets/trashcanai/test-install.sh      # stubbed end-to-end runs need root
bash targets/trashcanai/test-provision.sh    # dry-run plans, validation
bash targets/trashcanai/test-router-timeout.sh
python targets/trashcanai/test-pinned-upstream.py <TrashCanAI checkout> <llama.cpp checkout>
```
