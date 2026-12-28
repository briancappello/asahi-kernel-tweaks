# apple-pmp-floor (DKMS)

Standalone, demand-driven PMP (Power Management Processor) CPU/GPU memory-floor governor for **Apple M2 (`apple,t8112-pmp-v2`)** on unmodified **Fedora Asahi Remix (`fairydust`)** kernels, packaged for automatic DKMS rebuilds across kernel upgrades.

## Why this exists

Stock Asahi Linux kernels on Apple M2 leave the PMP `SOC-DEV-DVFS` `PACC0` client memory floor at `0x0`, capping unified LPDDR5 GPU bandwidth at ~`20 GB/s` (out of `100 GB/s` hardware bandwidth). Disabling PMP entirely unlocks bandwidth at the cost of higher idle/battery power draw.

This module keeps PMP active and raises the memory/fabric floor **only on demand**:
- Publishes `on=0x2004000200000000` (fabric class `0x21` level `2`, DCS class `0x25` level `4` → `DVFS-STATE = 0x24`) on CPU (`>=80%` single / `>=90%` cluster sum) or GPU energy (`gfx_to_smc[0] >= 20,000 / 30 ms`) demand — unlocking **`89.2 GB/s`** GPU DRAM bandwidth and **`50.2 GB/s`** CPU STREAM bandwidth on Apple M2.
- Releases cleanly back to valid floor `0` (`0x2000000000000000`, `DVFS-STATE = 0x0`) after `500 ms` idle, on suspend, reboot, or module unload — preserving baseline ~`4.4 W` laptop idle power (`1.1 W` heatpipe).
- Automatically refuses to touch `PACC0` if a future upstream/Asahi kernel already owns it.

> **Apple M2 GPU inference note:** PMP only grants the full `89.2 GB/s` bandwidth for `PACC0`'s `0x24` vote while the `PACC0` P-core cluster is awake (otherwise GPU bandwidth drops to ~`50.9 GB/s`). For Vulkan compute/LLM workloads on Mesa Honeykrisp, pin the inference process to P-cores (`taskset -c 4-7`) and use submit-wait polling (`HK_SUBMIT_POLL_US=100000` on `mesa-hk-v3`) so a P-core stays awake only during active inference and idles at 0% CPU afterward.

## Install (DKMS — auto-rebuilds on `sudo dnf upgrade --refresh`)

Prerequisites on Fedora Asahi Remix:

```sh
sudo dnf install dkms kernel-16k-devel
```

Clone and install:

```sh
git clone https://github.com/briancappello/apple-pmp-floor.git
cd apple-pmp-floor
sudo ./install-dkms.sh
```

`install-dkms.sh` stages the sources into `/usr/src/apple-pmp-floor-0.2.0`, builds and installs the module for every installed kernel with headers, enables boot autoload via `/etc/modules-load.d/apple-pmp-floor.conf` and `/etc/modprobe.d/apple-pmp-floor.conf` (`softdep apple-pmp-floor pre: pmp`), and loads it immediately. Whenever `sudo dnf upgrade --refresh` installs a newer `kernel-16k` + `kernel-16k-devel`, Fedora's `/usr/lib/kernel/install.d/40-dkms.install` hook automatically compiles and installs `apple-pmp-floor` into the new kernel before reboot.

Check live status or uninstall:

```sh
dkms status -m apple-pmp-floor
cat /sys/kernel/apple_pmp_floor/status
sudo ./uninstall-dkms.sh
```

## Origin & Credits

This out-of-tree DKMS module is a direct port of the demand-driven PMP memory-floor governor developed in **[aurora-silicon/linux](https://github.com/aurora-silicon/linux)**:

- **Upstream source files:**
  - `drivers/pmdomain/apple/pmp-floor.c`
  - `drivers/pmdomain/apple/pmp-floor-gov.h` (carried directly here with its original `GPL-2.0-only OR MIT` header)
  - `arch/arm64/boot/dts/apple/t8112.dtsi` (`apple,cpu-memory-floor = <0x21 2 0x25 4>`)
- **Upstream contributors** in `aurora-silicon/linux` whose work this builds directly upon:
  - **Ryan Murray** ([@RyanTheTide](https://github.com/RyanTheTide)) — initial DT-driven PMP CPU memory-floor governor (`pmp-floor-gov.h`) and T8112 constraint readiness/readback fixes
  - **Marcelo Alcantara** ([@maralcbr](https://github.com/maralcbr)) — GPU demand integration and GPU window expiration in the memory-floor governor
  - **DjDeveloperr** ([@DjDeveloperr](https://github.com/DjDeveloperr)) — isolating PMP memory-floor control (`pmp-floor.c`) and shared PTD encoding
  - **Muness Castle** ([@muness](https://github.com/muness)) — post-sleep PS request re-claiming and status reporting
  - **Naeem Malik** ([@malik-na](https://github.com/malik-na)), **Jian Chao Man** ([@jnchman](https://github.com/jnchman)), and **Temidaradev** ([@temidaradev](https://github.com/temidaradev)) — additional PMP floor bring-up and polish
- **Broader ecosystem:** Builds on the foundational Apple Silicon PMP / `pmp_report` reverse-engineering by the **[Asahi Linux](https://asahilinux.org/)** and **Aurora Silicon** communities, and **Joshua Warren**'s ([joshuawarren.com](https://joshuawarren.com/)) Apple Silicon Linux GPU/PMP bandwidth investigations.

What this repository adds on top of upstream is strictly standalone out-of-tree packaging for stock Fedora Asahi `fairydust` kernels: self-contained GPU energy-counter demand sensing (`gfx_to_smc[0]` delta without requiring an in-tree `drm/asahi` hook), `PACC0` admission safety checks, and DKMS/autoload scripts.

## License

Dual-licensed under `GPL-2.0-only OR MIT`, matching the upstream SPDX headers in `aurora-silicon/linux`.
