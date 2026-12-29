# asahi-kernel-tweaks

Personal Apple Silicon Linux kernel modules, patches, and build tooling for **Fedora Asahi Remix** / **Aurora Silicon**.

## Contents

| Directory | Target Machine | Base Kernel | What It Does |
|---|---|---|---|
| [`m2-pmp-floor/`](m2-pmp-floor/) | Apple M2 (`t8112`) | Stock Fedora Asahi (`fairydust`) | <ul><li>Demand-driven PMP memory-floor governor (DKMS)</li><li>Unlocks <code>~20 GB/s → 89.2 GB/s</code> GPU / <code>50.2 GB/s</code> CPU STREAM bandwidth</li><li>Preserves <code>~4.4 W</code> baseline idle power</li></ul> |
| [`m3-max-t6034-kernel/`](m3-max-t6034-kernel/) | Apple M3 Max 14-core / 30-core GPU (`t6034`, J514m / J516m, `14.7` firmware) | `aurora-silicon/linux` `main` (Linux 7.4+) | <ul><li>Internal display + 30-core G15C GPU (PR #2148)</li><li>Dual external DP/HDMI + USB4/TBT (<code>#605</code> 7.4 delta)</li><li>PMP CPU/GPU memory floor (<code>apple,cpu-memory-floor</code>)</li><li>Slim <code>/usr/src/kernels/&lt;KVER&gt;</code> packaging for DKMS (<code>evdi</code>, etc.)</li><li>Repeatable kernel patch/build pipeline and rollback script</li></ul> |

## Quick Start

From the repository root, run the unified, idempotent installer — it auto-detects your Apple Silicon SoC (`apple,t6034` vs `apple,t8112`) and builds/installs the matching patchset or DKMS module:

```sh
./build-and-install.sh
```

Useful flags:
- `./build-and-install.sh --no-fetch` — offline mode (skip upstream git/config fetch on M3 Max)
- `./build-and-install.sh --force` — force a full rebuild & reinstall even if already up to date
- `./build-and-install.sh --target m3-max|m2` — override SoC auto-detection

See [`m3-max-t6034-kernel/README.md`](m3-max-t6034-kernel/README.md) and [`m2-pmp-floor/README.md`](m2-pmp-floor/README.md) for machine-specific details and rollback/uninstall scripts.

## License

Dual-licensed under `GPL-2.0-only OR MIT` where matching upstream `aurora-silicon/linux` / Asahi Linux sources (see per-directory READMEs and file SPDX headers).
