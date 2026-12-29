# m3-max-t6034-kernel

In-tree patchset and repeatable build/install script for **Apple MacBook Pro 14"/16" M3 Max (14-core CPU / 30-core GPU, `t6034`, J514m / J516m)** on macOS `14.7` stub firmware / `27.2` system firmware, tracking [`aurora-silicon/linux`](https://github.com/aurora-silicon/linux) `main` (Linux `7.4+`).

## Patches

1. **`patches/0001-t6034-internal-display-and-g15-gpu.patch`**
   - Port of `aurora-silicon/linux#2148` onto Linux `7.4`: T6034 `14.7` internal display (`t6034-dcp.dtsi`, `iomfb_v14_7.c`, `dcp.c`, `apple_drv.c`, `display-gate.c`, `pmp-report.c`) and 30-core G15C GPU (`drivers/gpu/drm/asahi/g15/`).
2. **`patches/0002-t6034-external-display-and-tbt.patch`**
   - Port of the remaining T6034 pieces of `omacom/linux-aurora#605` onto Linux `7.4`: `gate_t6034.dcpext = true`, `t6034-dcpext.dtsi` + `t6031-hdmi.dtsi` wiring (`dispext0`/`dispext1` power-domain alignment, stub display DART removal, `chosen { aurora,t6034-dispext = "1"; }`), M3 display crossbar flow, and Thunderbolt M3 Max `TB_HOST_DP_NO_BW_ALLOC` policy.
3. **`patches/0003-t6034-pmp-cpu-memory-floor.patch`**
   - Enables the built-in `pmp-floor` CPU/GPU memory-floor governor on `t6034` (`&pmp_report { apple,cpu-memory-floor = <0x21 2 0x25 4>; };`, matching `t6031-j514c-j516c.dtsi`), lifting the PMP DRAM bandwidth cap from ~60 GB/s to full hardware bandwidth on demand.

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

What `build-and-install.sh` does:
1. Keeps a persistent `aurora-silicon/linux` git checkout in `~/dev/aurora-linux` (clones on first run; fetches and resets cleanly to `origin/main` on subsequent runs—pass `--no-fetch` to rebuild offline from the current checkout).
2. Applies `patches/*.patch` cleanly.
3. Builds `tools/aurora-bindgen/build/bin/bindgen` if not already built for the current manifest.
4. Fetches the latest `aurora-kernel.config` + `aurora-fedora.config` from `aurora-silicon/fedora-aurora`, applies T6034 options (`-aurora-t6034`, 16K pages, `DRM_ASAHI_G15`, `APPLE_DISPLAY_GATE`, `DEBUG_INFO_NONE`), and compiles `Image.gz`, `modules`, and `dtbs`.
5. Packages a slim ~105 MB Fedora-style `/usr/src/kernels/<KVER>` with `LLVM ?= 1` defaulted in `Makefile` and smoke-tests an out-of-tree C module build against it (so DKMS modules like `evdi` build automatically).
6. Installs modules, DTBs, `/usr/src/kernels/<KVER>` (linking `/lib/modules/<KVER>/{build,source}`), runs `kernel-install` + `update-m1n1`, and pins stock `kernel-16k` while leaving `kernel-16k-devel` unblocked.

## Rollback

To restore stock Fedora Asahi `m1n1` + kernel config:

```sh
sudo ./rollback-asahi.sh
```
