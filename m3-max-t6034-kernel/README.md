# m3-max-t6034-kernel

In-tree patchset and repeatable build/install script for **Apple MacBook Pro 14"/16" M3 Max (14-core CPU / 30-core GPU, `t6034`, J514m / J516m)** on macOS `14.7` stub firmware / `27.2` system firmware, tracking [`aurora-silicon/linux`](https://github.com/aurora-silicon/linux) `main` (Linux `7.4+`).

## Patches

1. **`patches/0001-t6034-internal-display-and-g15-gpu.patch`**
   - Port of `aurora-silicon/linux#2148` onto Linux `7.4`: T6034 `14.7` internal display (`t6034-dcp.dtsi`, `iomfb_v14_7.c`, `dcp.c`, `apple_drv.c`, `display-gate.c`, `pmp-report.c`) and 30-core G15C GPU (`drivers/gpu/drm/asahi/g15/`).
2. **`patches/0002-t6034-external-display-and-tbt.patch`**
   - Port of the remaining T6034 pieces of `omacom/linux-aurora#605` onto Linux `7.4`: `gate_t6034.dcpext = true`, `t6034-dcpext.dtsi` + `t6031-hdmi.dtsi` wiring (`dispext0`/`dispext1` power-domain alignment, stub display DART removal, `chosen { aurora,t6034-dispext = "1"; }`), M3 display crossbar flow, and Thunderbolt M3 Max `TB_HOST_DP_NO_BW_ALLOC` policy.
3. **`patches/0003-t6034-pmp-cpu-memory-floor.patch`**
   - Enables the built-in `pmp-floor` CPU/GPU memory-floor governor on `t6034` (`&pmp_report { apple,cpu-memory-floor = <0x21 2 0x25 4>; };`, matching `t6031-j514c-j516c.dtsi`), lifting the PMP DRAM bandwidth cap from ~60 GB/s to full hardware bandwidth on demand while dropping back to `0` at idle.

### Verified M3 Max (`t6034-j514m`) DRAM Bandwidth (201–268 MB buffers, exceeds SLC)

| Workload | Without `apple,cpu-memory-floor` | With `<0x21 2 0x25 4>` | Speedup |
|---|---:|---:|---:|
| 1 P-core STREAM Copy | 46.14 GB/s | **109.06 GB/s** | **2.36×** |
| 1 P-core STREAM Triad | 54.07 GB/s | **109.52 GB/s** | **2.03×** |
| 4 P-cores STREAM Read | 49.26 GB/s | **123.14 GB/s** | **2.50×** |
| 4 P-cores STREAM Copy | 57.71 GB/s | **164.24 GB/s** | **2.85×** |
| 10 P-cores STREAM Copy | 60.55 GB/s | **198.09 GB/s** | **3.27×** |
| 10 P-cores STREAM Triad | 60.48 GB/s | **169.75 GB/s** | **2.81×** |
| 10 P-cores Non-RFO Copy (`ldnp`/`stnp`) | — | **227.03 GB/s** (~126R / ~124W) | CPU fabric ceiling |

*(The 30-core GPU shares the same `<0x21 2 0x25 4>` PMP floor via `apple_pmp_floor_gpu_activity` to saturate the full 300 GB/s 384-bit LPDDR5 bus.)*

## Prerequisites

- **Aura Stage 2 bootloader** installed at `/usr/local/lib/aura/aura.bin` and configured in `/etc/sysconfig/update-m1n1`
- **`/etc/m1n1.conf`** containing:
  ```ini
  chosen.aurora,t6034-dcp=1
  chosen.aurora,t6034-dcpext=1
  chosen.aurora,t6034-dispext=1
  chosen.aurora,t6034-gpu=1
  ```
- **Aurora Mesa** (`mesa-aurora*`) installed from `/etc/yum.repos.d/aurora-mesa.repo`
- Build dependencies:
  ```sh
  sudo dnf install clang llvm lld rust rust-src cargo bindgen-cli bison flex \
    dwarves dtc elfutils-libelf-devel openssl-devel ncurses-devel bc perl \
    zstd xz patch
  ```

## Build & Install

```sh
./build-and-install.sh
```

`build-and-install.sh` is idempotent and handles both fresh checkouts and incremental upgrades automatically with no flags required:
1. Keeps a persistent `aurora-silicon/linux` git checkout in `~/dev/aurora-linux` (clones on first run; fetches `origin/main` and only resets when upstream has moved).
2. Applies `patches/*.patch` cleanly and compares a build stamp (`/boot/.aurora-t6034-build.stamp`) against the installed kernel:
   - **Nothing changed** (upstream SHA, non-DTS patches, config, and compiled DTB all match) → exits immediately (~2s).
   - **DTB-only change** (only the compiled DTB differs) → installs the updated DTB and runs `update-m1n1` (~2s, skips kernel compile).
   - **Fresh install or kernel/upstream/config changed** → builds `aurora-bindgen` (if needed), compiles `Image.gz`, `modules`, and `dtbs`, packages + smoke-tests slim `/usr/src/kernels/<KVER>` (`LLVM ?= 1` defaulted for DKMS), runs `kernel-install` + `update-m1n1`, pins stock `kernel-16k` (leaving `kernel-16k-devel` unblocked), and records the new stamp.

Optional flags: `--force` (force full kernel rebuild), `--no-fetch` (offline mode).

## Rollback

To restore stock Fedora Asahi `m1n1` + kernel config:

```sh
sudo ./rollback-asahi.sh
```
