# strata-avx inference target

This target adapts the [Strata AVX Installer](https://github.com/FirstEverTech/Strata-AVX-Installer/)
build choice to a Linux Proxmox CT. That project is a Windows PowerShell
installer; this target compiles the same engine on Linux, then serves its
OpenAI-compatible API through the router's existing `strata://` protocol. It
does not run the Windows installer in the CT.

The CPU must expose AVX; AVX2 is not required. An NVIDIA GPU with compute
capability 7.5 or newer, a working host driver, and sufficient RAM and disk are
needed. Defaults are Qwen4-35B-A3B `UD-IQ4_XS`, 131072 context tokens, 8
cores, 64 GiB RAM, 160 GiB disk, and API port 8080 (the OSR installer suggests
65536 context tokens, as for every target).

## The AVX engine

Strata's ready-made engines need AVX2, and for Qwen4-35B-A3B its `setup.sh`
downloads the ready-made one even with `--build`. The guest installer therefore
compiles that engine itself before it runs setup:

1. It installs NVIDIA's CUDA toolkit in the CT (13.0, or 13.1 on Debian 13).
2. It runs Strata's own release script, `tools/packaging/build_cuda_linux.sh`,
   for the `q4_lite` engine with `STRATA_ISA_FLOOR=avx` and
   `STRATA_PORTABLE=OFF`, for the compute capability of the CT's GPUs. With
   `STRATA_VISION` on, the picture reader is compiled the same way.
3. It puts the package in `/opt/strata/.osr-components` and points Strata there
   (`STRATA_COMPONENTS_DIR`). `STRATA_UPDATE_FEED` names a feed that does not
   exist, so neither setup nor the server replaces it with a ready-made engine.

Allow 10 to 40 minutes for the build, plus the toolkit's download of several
GB on the first install. It runs once per Strata commit, GPU type and
toolkit; other setting changes reuse the engine. During an upgrade the service
is stopped while it compiles. A failed build stops the install, or returns to
the previous commit and engine. A CT installed before this build was added
compiles the engine on its next run of `install-target.sh`.

The Qwen3.8-Flash-Next families (`qwen`, `swift`, `coder`, `unsloth`, `gyro`,
`nvfp4`), `qwen36` and `ornith` are compiled by `setup.sh --build`, which honours
the AVX floor for them. The other families are refused: Strata has no AVX build
of their engines. Upstream calls builds for older CPUs experimental, and the
CPU's share of the work is slower than with AVX2.

## Install

Run on the Proxmox GPU host (replace the sample template and network):

```bash
CT_ID=241 TEMPLATE=local:vztmpl/debian-13-standard_13.0-1_amd64.tar.zst \
  STORAGE=local-lvm IP_CIDR=192.0.2.41/24 GATEWAY=192.0.2.1 \
  bash targets/strata-avx/provision-lxc.sh --dry-run
```

Run again without `--dry-run` to create the CT. The provisioner tags it
`strata-avx`. The guest writes its key at `/etc/strata-target/api-key`; the
router registers it with the existing Strata key and a
`strata+http://<CT address>:8080` entry. The service is `strata.service` inside
its own CT. The Strata target's install, upgrade and rollback behavior also
applies here.

Target-specific presets for the OSR installer include `STRATA_AVX_MODEL`,
`STRATA_AVX_CONTEXT`, `STRATA_AVX_PARALLEL`, `STRATA_AVX_KV`,
`STRATA_AVX_MEMORY_MB`, and `STRATA_AVX_ROOTFS_GB`. For standalone provisioning,
the shared `STRATA_*` settings also work. See [Strata](../strata/README.md) for
other settings and upgrade commands.
