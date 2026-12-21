# Strata inference target

`provision-lxc.sh` creates an unprivileged LXC on an NVIDIA GPU host, fetches
the [official Strata repository](https://github.com/Niko1221/Strata), runs
Strata's Linux setup without starting the model, and runs the API as the
hardened `strata` service with an API key generated in the CT. Register it as
`strata://<CT address>` (`strata+http://<address>:8080`).

Defaults: family `qwen` (Qwen3.8-Flash-Next) at `IQ2_XS`, context 65536, 8
cores, 64 GiB RAM, 160 GiB disk, port **8080**
(`STRATA_PORT=11434` if you prefer). The first install downloads tens of
gigabytes. Upstream requirements are in Strata's
[installation guide](https://github.com/Niko1221/Strata/blob/main/docs/INSTALL.md).

Interactive provisioning asks for the model family, then its size, from
[`families.sh`](families.sh) ([Models](#models)); enter a number or a name, or
Enter for the default. Preset `STRATA_FAMILY` or `STRATA_MODEL` skips its menu.
The OSR installer asks the same two questions when it creates Strata. The
guest checks the choice against the pinned checkout's `setup.sh --help` before
downloading.

## Models

`families.sh` lists every family Strata's setup offers at the tested commit,
with setup's own RAM estimate for each size (GB; the download is about as
large) and the KV cache formats its engine takes. `test-pinned-run-script.py`
checks it against upstream's `setup.py`, so a pin move that adds, drops or
renames a family or a size fails there.

| Family | Model | Engine | Sizes (RAM GB) | Default |
| --- | --- | --- | --- | --- |
| `qwen` | Qwen3.8-Flash-Next | Flash-Next | Q2_0 48, IQ2_XS 48, IQ3_XXS 60, IQ3_S 62 | IQ2_XS |
| `swift` | Swift 1.5 (Flash-Next fine-tune) | Flash-Next | IQ2_XS 48, IQ3_XXS 60, IQ3_S 62 | IQ2_XS |
| `coder` | Qwen3.8-Flash-Next Coder | Flash-Next | IQ1_M 32 | IQ1_M |
| `unsloth` | Qwen3.8-Flash-Next (Unsloth) | Flash-Next | UD-IQ4_XS, UD-Q4_K_XL and the smaller UD sizes 48; UD-Q5_K_XL 108, UD-Q6_K_XL 118, Q8_0 136 | UD-IQ4_XS |
| `gyro` | Qwen3.8-Flash-Next (Gyro) | Flash-Next | Gyro-S 28, Gyro-M 35 | Gyro-S |
| `nvfp4` | Qwen3.8-Flash-Next (NVFP4 experts) | Flash-Next | NVFP4, NVFP4-NVIDIA, NVFP4-QAD 80 | NVFP4 |
| `qwen36` | Qwen3.6-35B-A3B | strata-q36 | UD-Q4_K_XL 32, UD-Q6_K_XL 44, Q8_0 52 | UD-Q4_K_XL |
| `ornith` | Ornith 1.5 35B-A3B | strata-q36 | Q4_K_M 22, Q5_K_M 26, Q6_K 30, Q8_0 38 | Q4_K_M |
| `hy4-flash` | Tencent Hy4-Flash 220B-A12B | strata-hy4 | SQ-64 62, SQ-96 90, SQ-128 114, Q4_K_M_MTP_Q8_0 128, Q4_K_M_MTP_Q8_0_Prune25 96 | SQ-64 |
| `inkling-2-mini` | Inkling 2 Mini | strata-inkling | SQ-20 20, SQ-15 15, SQ-10 11, GSQ-RCO-IQ3_S 12, UD-Q4_K_XL 18 | SQ-20 |
| `ling-3.2-air` | inclusionAI Ling-3.2-Air | strata-ling32 | SQ-96 16 | SQ-96 |
| `qwen4-35b-a3b` | Qwen4-35B-A3B | strata-q4-lite | Compact 27, Balanced 37, Ultra 40, UD-Q4_K_XL 37, UD-IQ4_XS 33, UD-IQ3_XXS 29, UD-Q5_K_XL 44, UD-Q6_K_XL 53, UD-Q8_K_XL 63, UD-Q4_K_M 36, GSQ-RCO-IQ2_S 36, GSQ-RCO-Q2_K_XL 37, GSQ-RCO-IQ3_XXS 38, GSQ-RCO-IQ3_S 39, GSQ-RCO-IQ3_XXS-abliterated 38, GSQ-RCO-IQ2_S-abliterated 36, UkisAI-GSQ-RCO-IQ2_S 36, UkisAI-GSQ-RCO-Q2_K_XL 37, UkisAI-GSQ-RCO-IQ3_XXS 38, UkisAI-GSQ-RCO-IQ3_S 39, GSQ-RCO-Q3_K_XXS 37, GSQ-RCO-Q3_K 39, GSQ-RCO-Q3_K_XL 41, GSQ-RCO-Q4_K_S 43 | Compact |
| `nemochonk` | Mistral 5 Nano NemoChonk-Nano-95B-A7B | strata-nemochonk | Ultra 16, Compact 16 (downloads of 47 and 36 GiB: experts that do not fit in RAM are read from the SSD) | Ultra |

The Flash-Next defaults are the ones this target has always used. For the
other families the default is setup's own (`Compact`, Ling's one build) or the
first size it lists; setup's hardware recommendation is not used, because the
CT always names its size. The provisioner warns when `MEMORY_MB` is below the
size's estimate or `ROOTFS_GB` is below the estimate plus 30 GB. Switch an
existing CT to another family or size with a rerun (setup downloads the new
files; a failed setup rolls back):

```bash
pct exec <id> -- env STRATA_FAMILY=qwen4-35b-a3b STRATA_MODEL=Balanced bash /root/strata-target-deploy/install-target.sh
```

A new family without `STRATA_MODEL` or `STRATA_KV` takes that family's
defaults.

## Source and setup options

Runs fetch the tested commit
[`69332f62ec804194c8c32070e49c8bf4610a96a8`](https://github.com/Niko1221/Strata/commit/69332f62ec804194c8c32070e49c8bf4610a96a8),
which the launcher regression test checks. `STRATA_COMMIT=<sha>` selects
another commit; `STRATA_REF=<name>` (with `STRATA_COMMIT` unset) follows a
branch or tag, and `STRATA_COMMIT=` follows `main`. Check a moving ref with
`test-pinned-run-script.py` first ([Checks](#checks)).

Because `setup.sh` options differ between releases, the installer reads the
checkout's `setup.sh --help` and:

- passes only supported options (`--no-browser`, `--family`, `--context`,
  `--kv`, `--vision`, `--data-dir` or else `--models-dir`);
- stops before setup if `--setup`, `--no-start`, `--yes`, `--model`, `--port`
  or `--host` is missing (without `--host` the API binds to 127.0.0.1);
- refuses a checkout without `--api-key` unless `STRATA_ALLOW_NO_KEY=true`;
- checks `STRATA_FAMILY`, `STRATA_MODEL`, `STRATA_KV` and `STRATA_VISION`
  against the choices `setup.sh` lists (the thirteen families of
  [Models](#models) at the pin), and refuses a `STRATA_KV` other than `int8`
  or `auto` without `--kv`.

`STRATA_PARALLEL=1` is the default. Set it to 2–8 for concurrent requests;
the guest passes `--parallel` to `setup.sh` and rejects a checkout that lacks
that option before changing the running service. The setting is saved across
reruns and restored after a failed upgrade.

## KV cache

`STRATA_KV` is how Strata stores the text it is working on (its context). The
formats depend on the family's engine:

| Engine (families) | `STRATA_KV` | Default |
| --- | --- | --- |
| Flash-Next (`qwen`, `swift`, `coder`, `unsloth`, `gyro`, `nvfp4`) | `int8`, `k8v4`, `q4_0` | asked, see below |
| strata-q36 (`qwen36`, `ornith`) | `auto`, `fp16`, `fp8` | `auto` (the engine's fp32) |
| strata-hy4 (`hy4-flash`) | `auto`, `int8`, `fp16` | `auto` |
| strata-inkling (`inkling-2-mini`) | `auto`, `fp16`, `fp8`, `k8v8`, `k8v4` | `auto` |
| strata-ling32 (`ling-3.2-air`) | `auto` (setup takes no `--kv` for it) | `auto` |
| strata-q4-lite (`qwen4-35b-a3b`) | `auto`, `int8`, `k8v4`, `q4_0`, `fp8`, `fp16` | `auto` (int8, stepped down to k8v4 and q4_0 while the context does not fit) |
| strata-nemochonk (`nemochonk`) | `auto`, `bf16`, `q8_0`, `q4_0` | `auto` |

`auto` passes no `--kv`: setup's own choice for the engine. For a family of
another engine the prompts list its formats with `auto` as the default, and
ask nothing for Ling-3.2-Air. The rest of this section is about the Flash-Next
families:

| Value | Keys / values | Size | Trade-off |
| --- | --- | --- | --- |
| `int8` | 8-bit / 8-bit | Strata's default | the most precise |
| `k8v4` | 8-bit / 4-bit | 23% smaller | more of the model fits on the GPU |
| `q4_0` | 4-bit / 4-bit | 45% smaller | measurably less precise on long documents |

The provisioner (and the OSR installer when it creates Strata) asks for it and
suggests one by Strata's own rule for where the cache lives:

- From a 64K context, when the CT's RAM holds the model's RAM (32 GB for the
  Coder, 48 for Q2_0, IQ2_XS and the Unsloth sizes, 60 for IQ3_XXS, 62 for
  IQ3_S), the 8-bit cache (about 13.7 KB per token: 1.8 GB at 128K, 3.6 GB at
  256K) and 1 GB more, Strata keeps the cache in RAM with only a 32K-token
  window on the GPU. Then `int8`, on any card: the most precise cache costs the
  GPU about 0.1 GB more than `k8v4`.
- Otherwise the cache sits on the GPU, and the card decides: `k8v4` for 12 and
  16 GB cards, where each GB freed holds about 700 more of the model's experts,
  and `int8` for 24 and 32 GB cards or a card it cannot read.

For example, IQ3_S at 256K in an 88 GiB CT gets `int8`, and IQ3_XXS at 128K
in a 60 GiB CT on a 16 GB card gets `k8v4`. The provisioner uses `MEMORY_MB`;
the OSR installer asks for the CT's RAM with its container settings
(`STRATA_MEMORY_MB`, default 65536) and passes it on as `MEMORY_MB`, so the
suggestion uses the RAM the CT gets. Unattended runs take the suggestion.
Strata uses the setting above an 8192-token context (at 8192 or less it keeps a
16-bit cache, so nothing is asked). Change it on an existing CT with a rerun
(setup, restart, rollback on failure):

```bash
pct exec <id> -- env STRATA_KV=k8v4 bash /root/strata-target-deploy/install-target.sh
```

Installs from before this setting ran `int8` and keep it; their unchanged reruns
still do nothing. A saved `int8` is accepted for every family (records from
before `families.sh` hold it); for a family whose engine has no `int8` the
installer passes no `--kv`, as setup would ignore it. Strata's setup prints `KV cache: 4-bit (Hadamard-rotated)` for
`k8v4`, but writes `--kv k8v4`.

### Message cache

Strata keeps up to six conversation checkpoints by default (at each assistant
turn, every 16K tokens, and the end of a system prompt of 2,048+ tokens), so
each agent turn reads only what is new. An agent that rewrites its last message
on a long history misses the last of them and makes Strata read the gap again.
`STRATA_MESSAGE_CACHE=true` sets Strata's opt-in `STRATA_CACHE_MESSAGE_BOUNDARY=1`
in the service environment (`/etc/strata-target/strata.env`): one more
checkpoint before the last message of a prompt of 8,192+ tokens. Upstream
measured the first edit of a long agent task 33% faster; a fresh long request
costs about 0.2 s more, which is why it is off by default here too. Both
prompts ask for it (default `false`) for the Flash-Next families; the other
engines do not read it, so it stays `false` for them. Turn it on or off with a
rerun:

```bash
pct exec <id> -- env STRATA_MESSAGE_CACHE=true bash /root/strata-target-deploy/install-target.sh
```

## Draft layer and drafter

Strata guesses a few tokens ahead with a small drafter and checks the guesses
in one pass of the model. Two settings choose how, as for PolyStrata; both
default to `auto`, which passes nothing and keeps setup's defaults:

| Setting | Values | What it does |
| --- | --- | --- |
| `STRATA_MTP` | `auto`, `on`, `off` | The draft layer. Setup has it on wherever the model has one. `off` (setup's `--mtp off`) starts without it, frees about 1 GB of VRAM for the expert cache and skips its download, at the price of speed; setup keeps that in the run config (`"mtp": false`). `on`, or `auto` after an `off` for the same family, passes `--mtp on`. Inkling takes `off` as `--drafter off` |
| `STRATA_DRAFTER` | `auto`, `mtp`, `dflash2`, `dfly2` | Which drafter guesses: `auto` is Strata's Auto rule; `mtp` the model's draft layer; `dflash2` the DFlash2 drafter; `dfly2` Hy4-Flash's. Not with `STRATA_MTP=off` |

Each family takes the drafters `families.sh` lists for it:

| Families | `STRATA_DRAFTER` |
| --- | --- |
| qwen, coder, unsloth, gyro | `auto`, `mtp`, `dflash2` |
| swift, nvfp4 | `auto`, `mtp` |
| hy4-flash | `auto`, `dfly2` (SQ sizes) or `mtp` (`*_MTP_*` GGUF sizes) |
| inkling-2-mini | `auto`, `dflash2` |
| qwen4-35b-a3b | `auto` (the draft layer), `dflash2` (NVIDIA RTX 20 and newer) |
| qwen36, ornith, ling-3.2-air, nemochonk | `auto` |

The installer passes `--mtp` and `--drafter` to setup (Qwen4's setup has no use
for `--drafter`, so not there), and for the Flash, Hy4 and Qwen4 engines writes the choice to the run config's `"drafting"` key, which the
server reads at every start. Setup does not download a named DFlash2 drafter
for the Flash and Qwen4 engines, so the installer then runs Strata's
`strata drafting fetch --config <run config> --mode dflash2 --if-needed` as the
`strata` account. Going back to `auto` removes only the `"drafting"` value the
installer wrote; a value set in Strata itself stays. A failed fetch fails the
run, which rolls back. Change either on an existing CT with a rerun:

```bash
pct exec <id> -- env STRATA_DRAFTER=dflash2 bash /root/strata-target-deploy/install-target.sh
pct exec <id> -- env STRATA_MTP=off bash /root/strata-target-deploy/install-target.sh
```

Neither prompt asks for them; preset them, as above, or in the OSR
installer's environment, and the provisioner's summary shows them on its
`Drafting` row. A new family without them resets both to `auto`. Installs
from before these settings run `auto`.

## Requirements

Run as root on the Proxmox VE 9 **GPU host** with a downloaded
amd64 template (Ubuntu 22.04/24.04 or Debian 12/13; 24.04 is the tested one),
`rootdir` storage and an IP with internet access. On a terminal the
provisioner prompts for missing address, gateway, template and storage (no
address is chosen automatically). The CT ID defaults to the cluster's next free
ID (Enter, or an unattended run, takes it; preset `CT_ID` to choose another).
Dry runs make no Proxmox queries, so give `CT_ID`, `TEMPLATE` and `STORAGE`.

- **GPU nodes.** `/dev/nvidia0`, `/dev/nvidiactl`, `/dev/nvidia-uvm` (and
  `/dev/nvidia-uvm-tools` if present) are passed through with CT group
  `GPU_GID` (44, `video`); `strata` joins that group, never root. Set
  `GPU_DEVICES` for another GPU or explicit nodes.
- **Driver.** The provisioner installs NVIDIA user-space matching the loaded
  host driver and verifies NVML and CUDA first (`NVIDIA_DRIVER_VERSION=auto`,
  or an exact version to require).
- **Memory locking.** The CT gets `lxc.prlimit.memlock: unlimited` and the unit
  `LimitMEMLOCK=infinity`, so Strata can pin model memory.

## Create and launch

From the repository root on the Proxmox host:

```bash
bash targets/strata/provision-lxc.sh      # interactive
CT_ID=251 TEMPLATE=local:vztmpl/ubuntu-24.04-standard_24.04-2_amd64.tar.zst \
STORAGE=local-lvm IP_CIDR=192.0.2.51/24 GATEWAY=192.0.2.1 \
bash targets/strata/provision-lxc.sh --dry-run     # then without --dry-run
```

The installer waits `STRATA_READY_TIMEOUT` (900 s) for `/health` to report
`loaded=true`. A failed setup keeps the CT for inspection; the provisioner
never deletes a CT and stops if the ID exists. To resume or upgrade an existing
CT, run `pct exec <id> -- bash /root/strata-target-deploy/install-target.sh`
(see [Upgrade](#upgrade)).

Strata keeps its venv, engine and configs in `/opt/strata` and models in
`/var/lib/strata`, the only paths the `strata` account can write. From Strata
0.2.16 (the "0.2.16 layout") setup writes them in `/opt/strata/terminal/`
instead. Setup prints the generated `run-<model>.sh`; the installer checks it
(or, if not printed, the single new `run-*.sh`) where that release's setup
writes, writes its path to `/etc/strata-target/strata.env`, and the unit runs it
directly. The key is passed to `setup.sh --setup` once
and stored by Strata in its model config, never in the unit, env file or
output.

```bash
pct exec <id> -- journalctl -u strata -f
pct exec <id> -- cat /etc/strata-target/api-key
```

**CUDA build fallback.** If Strata has no ready engine for the GPU, setup
compiles one and tries `sudo` (Ubuntu) or stops (Debian) to get CUDA. The
installer intercepts that, installs NVIDIA's toolkit-only package as root
(`cuda-toolkit-13-0` on Ubuntu 22.04/24.04 and Debian 12, `13-1` on Debian 13)
and retries setup once. The CT's NVIDIA user-space must still match the host.
To resume a CT that failed here, push the current installer and rerun it;
`/etc/strata-target/pending-env` keeps the first attempt's choices.

### GPU node shows group root

```bash
pct config <id> | grep -E '^(dev[0-9]+|lxc\.mount\.entry):'
pct exec <id> -- stat -c '%n gid=%g mode=%a' /dev/nvidia0 /dev/nvidiactl /dev/nvidia-uvm
```

The provisioner's layout is `dev0` nvidia0, `dev1` nvidiactl, `dev2`
nvidia-uvm (match the indexes `pct config` shows). Only if a `devN` entry is
missing or wrong, set the CT-side group and mode and reboot:

```bash
pct set <id> --dev0 path=/dev/nvidia0,gid=44,mode=0660
pct set <id> --dev1 path=/dev/nvidiactl,gid=44,mode=0660
pct set <id> --dev2 path=/dev/nvidia-uvm,gid=44,mode=0660
pct reboot <id>
pct exec <id> -- runuser -u strata -- nvidia-smi -L
```

A root-group node that `strata` can already read and write (0666, older
mapping) is accepted with a warning, and `strata` still joins `video` so it
keeps the GPU once the mapping is tightened. If `pct config` already shows
`gid=44,mode=0660` but the CT reports `gid=0,mode=666`, repeating `pct set`
will not help; inspect the CT's device mounts. Installs that predate the check
need `usermod -aG video strata` or an installer rerun. Installs from an older
script that ran as root are handed to the `strata` account on rerun.

## Register with the router

```bash
manage-model-servers set-strata-token --apply        # prompts for the key
manage-model-servers add strata://192.0.2.51 --tier xlarge --apply
```

Use `strata://host:11434` for that port. Use the `strata://` form whenever a
keyed Strata's public `/health` does not identify it: auto-detection never
sends the key to an unidentified host.

Without a key (`STRATA_ALLOW_NO_KEY=true`), Strata answers only requests whose
`Host` is an IP, `localhost` or listed in `allowed_hosts` in
`/opt/strata/strata-<model>.json` (`/opt/strata/terminal/` from 0.2.16; or
`STRATA_ALLOWED_HOSTS`), so register it
by IP; a hostname gets 403. With a key that check is off.

The CT is created with its firewall flag on but no rules: restrict the API port
to the router and intended clients.

## Upgrade

Push the current files and rerun the installer (`--upgrade` is optional and
behaves the same):

```bash
pct push <id> targets/strata/install-target.sh /root/strata-target-deploy/install-target.sh --perms 0755
pct push <id> targets/strata/strata.service /root/strata-target-deploy/strata.service --perms 0644
pct push <id> targets/strata/families.sh /root/strata-target-deploy/families.sh --perms 0644
pct exec <id> -- bash /root/strata-target-deploy/install-target.sh
pct exec <id> -- env STRATA_REF=main bash /root/strata-target-deploy/install-target.sh   # follow main
```

An install that followed `main` moves to the tested pin on rerun unless you
pass its ref again (possibly to older code; a failed setup rolls back).
Upstream's `update.sh` is not used: its `git pull` cannot move a pinned
checkout or roll back.

**Settings record.** Every rerun reuses `/etc/strata-target/installed-env`
(older installs: the `installed-settings` fingerprint); non-empty environment
values override it, and a new `STRATA_FAMILY` without `STRATA_MODEL` or
`STRATA_KV` takes that family's defaults. Only a fresh install uses defaults; it writes `pending-env`
before its first change so an interrupted first install resumes with the same
choices. An existing checkout or unit without a readable record needs every
setting given explicitly; repair or remove a malformed `installed-env`.
Healthy unchanged reruns backfill a missing record.

**Rollback.** A rerun fetches the source while the service runs (a failed
fetch changes nothing) and does nothing if commit, settings (family, model,
context, KV cache, message cache, vision, port, data dir, key), unit and health
are unchanged.
Otherwise it stops the service, snapshots the runnable checkout, venv,
launcher and unit to the root-only `/var/lib/strata-target/` (a snapshot
failure restarts the original), re-runs setup and health-checks. On failure it
restores the snapshot without setup or downloads and health-checks the old
version. The snapshot can contain secrets and is deleted after success or
rollback. If the rollback also fails, it is kept beside a `rollback-failed`
marker and every later run stops there: inspect or restore it, then delete the
marker. Leave disk for one copy of the checkout; `/var/lib/strata` is not
copied (weights inside `/opt/strata` are).

The first upgrade to the 0.2.16 layout gets a new Python environment.
Upstream's `setup.sh` moves the old `/opt/strata/.venv` into `terminal/`, but a
virtualenv cannot be moved: the `cmake` launcher pip wrote in it still names
`/opt/strata/.venv/bin/python`, and setup stops with "cmake / ninja not found
after installing them". So the installer removes the old `.venv` after the
checkout (the snapshot still has it). Setup then makes a new one and installs
the Python packages again, which takes longer and needs PyPI. It also compiles
the engine afresh, in `terminal/engine/`.

## Checks

```bash
bash targets/strata/test-provision.sh       # dry-run plans, validation
bash targets/strata/test-install.sh         # end-to-end cases need root
git init /tmp/strata-src && git -C /tmp/strata-src fetch --depth 1 \
    https://github.com/Niko1221/Strata.git 69332f62ec804194c8c32070e49c8bf4610a96a8
git -C /tmp/strata-src checkout -q FETCH_HEAD
python3 targets/strata/test-pinned-run-script.py /tmp/strata-src
```

`test-install.sh` covers `setup.sh --help` and launcher handling, installs,
unchanged and changed reruns, a failed fetch, a pinned upgrade and a rollback
against stubs. The pinned check compares `families.sh` with upstream's
`setup.py` (families, sizes, RAM estimates, defaults and each install path's
KV formats), checks that every family reaches its own install path, which
names its launcher before `--no-start` returns, and runs upstream's real
launcher generator; CI runs it as the `strata-upstream` job, so an upstream
change is caught before the pin moves. None of these downloads a model or needs a GPU.
