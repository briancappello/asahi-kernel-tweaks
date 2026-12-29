# asahi-kernel-tweaks

Personal Apple Silicon Linux kernel modules, patches, and build tooling for **Fedora Asahi Remix** / **Aurora Silicon**.

*(Formerly `apple-pmp-floor`.)*

## Contents

| Directory | Target Machine | Base Kernel | Type | What It Does |
|---|---|---|---|---|
| [`m2-pmp-floor/`](m2-pmp-floor/) | Apple M2 (`t8112`) | Stock Fedora Asahi (`fairydust`) | Out-of-tree DKMS module | Demand-driven PMP memory-floor governor (`~20 GB/s → 89.2 GB/s` GPU / `50.2 GB/s` CPU STREAM, ~4.4 W idle) |
| [`m3-max-t6034-kernel/`](m3-max-t6034-kernel/) | Apple M3 Max 14-core / 30-core GPU (`t6034`, J514m / J516m, `14.7` firmware) | `aurora-silicon/linux` `main` (Linux 7.4+) | In-tree kernel patchset + builder | Internal display + 30-core G15C GPU (PR #2148), dual external DP/HDMI + USB4/TBT (`#605` 7.4 delta), PMP CPU/GPU memory floor (`apple,cpu-memory-floor`), slim `/usr/src/kernels/<KVER>` packaging for DKMS (`evdi`, etc.), and rollback script |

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
