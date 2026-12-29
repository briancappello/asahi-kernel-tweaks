#!/usr/bin/env bash
#
# Unified, idempotent builder & installer for asahi-kernel-tweaks.
# Auto-detects the Apple Silicon machine from /proc/device-tree/compatible and
# applies/installs the matching kernel patchset or DKMS module:
#   - Apple M3 Max (apple,t6034, J514m / J516m):
#       Syncs aurora-silicon/linux, applies all m3-max-t6034-kernel/patches/*.patch,
#       and incrementally builds/installs the kernel, modules, slim kernel-devel,
#       and board DTB (skipping rebuild if nothing changed, fast-pathing DTB-only diffs).
#   - Apple M2 (apple,t8112):
#       Idempotently installs/updates the m2-pmp-floor DKMS module and ensures it is
#       built for all installed kernels with headers, configured for autoload, and loaded.
#
# Usage:
#   ./build-and-install.sh                      # Auto-detect machine, idempotent build/install
#   ./build-and-install.sh --no-fetch           # Offline mode (M3 Max: skip git/config fetch)
#   ./build-and-install.sh --force              # Force rebuild & reinstall even if up to date
#   ./build-and-install.sh --target m3-max|m2   # Override hardware auto-detection
#   ./build-and-install.sh --dtb <rel-dtb>      # Override M3 Max DTB (e.g. apple/t6034-j516m.dtb)
#

set -euo pipefail

REPO_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

TARGET=""
FORCE=0
M3_ARGS=()
USER_SET_DTB=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --target)
      TARGET="${2:-}"
      shift 2
      ;;
    --force)
      FORCE=1
      M3_ARGS+=("--force")
      shift
      ;;
    --no-fetch)
      M3_ARGS+=("--no-fetch")
      shift
      ;;
    --dtb)
      USER_SET_DTB=1
      M3_ARGS+=("--dtb" "${2:-}")
      shift 2
      ;;
    -h|--help)
      sed -n '2,20p' "$0"
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      echo "Run $0 --help for usage." >&2
      exit 1
      ;;
  esac
done

log() { echo "==> $*"; }

read_dt_compat() {
  local dt="/proc/device-tree/compatible"
  [[ -r "${dt}" ]] || return 1
  tr '\0' '\n' < "${dt}"
}

detect_target() {
  local compat
  if ! compat="$(read_dt_compat)"; then
    echo "ERROR: Cannot read /proc/device-tree/compatible to detect Apple Silicon SoC." >&2
    echo "Pass --target m3-max or --target m2 explicitly." >&2
    exit 1
  fi

  if grep -qx "apple,t6034" <<< "${compat}"; then
    echo "m3-max"
  elif grep -qx "apple,t8112" <<< "${compat}"; then
    echo "m2"
  else
    echo "ERROR: Unsupported SoC in /proc/device-tree/compatible:" >&2
    sed 's/^/  /' <<< "${compat}" >&2
    echo "Supported targets: m3-max (apple,t6034), m2 (apple,t8112)." >&2
    exit 1
  fi
}

detect_t6034_dtb() {
  local compat
  compat="$(read_dt_compat 2>/dev/null || true)"
  if grep -qx "apple,j516m" <<< "${compat}"; then
    echo "apple/t6034-j516m.dtb"
  else
    echo "apple/t6034-j514m.dtb"
  fi
}

run_m2_pmp_floor() {
  local src_dir="${REPO_DIR}/m2-pmp-floor"
  local pkg="apple-pmp-floor"
  local ver="0.2.0"
  local dkms_dir="/usr/src/${pkg}-${ver}"
  local needs_install=0

  if [[ "${FORCE}" -eq 1 ]]; then
    needs_install=1
  else
    # 1. Check staged DKMS sources match repo
    for f in Makefile dkms.conf apple-pmp-floor.c pmp-floor-gov.h; do
      if [[ ! -f "${dkms_dir}/${f}" ]] || ! cmp -s "${src_dir}/${f}" "${dkms_dir}/${f}"; then
        needs_install=1
        break
      fi
    done

    # 2. Check DKMS module is installed for every kernel with headers
    if [[ "${needs_install}" -eq 0 ]]; then
      local status_out
      status_out="$(dkms status -m "${pkg}" -v "${ver}" 2>/dev/null || true)"
      for build_dir in /lib/modules/*/build; do
        [[ -d "${build_dir}" ]] || continue
        local kver
        kver="$(basename "$(dirname "${build_dir}")")"
        if ! grep -qE "${pkg}/${ver}, ${kver}, .*: installed" <<< "${status_out}"; then
          needs_install=1
          break
        fi
      done
    fi

    # 3. Check boot autoload config & live module status
    if [[ "${needs_install}" -eq 0 ]]; then
      if [[ ! -f /etc/modules-load.d/apple-pmp-floor.conf ]] || \
         [[ ! -f /etc/modprobe.d/apple-pmp-floor.conf ]] || \
         [[ ! -r /sys/kernel/apple_pmp_floor/status ]]; then
        needs_install=1
      fi
    fi
  fi

  if [[ "${needs_install}" -eq 0 ]]; then
    log "M2 PMP floor DKMS (${pkg} ${ver}) is already up to date and loaded. Nothing to do!"
    cat /sys/kernel/apple_pmp_floor/status
    exit 0
  fi

  log "Installing/updating M2 PMP floor DKMS module (${pkg} ${ver})..."
  if [[ "${EUID}" -eq 0 ]]; then
    exec "${src_dir}/install-dkms.sh"
  else
    exec sudo "${src_dir}/install-dkms.sh"
  fi
}

run_m3_max_kernel() {
  if [[ "${USER_SET_DTB}" -eq 0 ]]; then
    local dtb
    dtb="$(detect_t6034_dtb)"
    M3_ARGS+=("--dtb" "${dtb}")
  fi
  exec "${REPO_DIR}/m3-max-t6034-kernel/build-and-install.sh" "${M3_ARGS[@]}"
}

if [[ -z "${TARGET}" ]]; then
  TARGET="$(detect_target)"
fi

case "${TARGET}" in
  m3-max|t6034)
    log "Target: Apple M3 Max (t6034) — Aurora 7.4+ kernel & all patchsets"
    run_m3_max_kernel
    ;;
  m2|t8112)
    log "Target: Apple M2 (t8112) — PMP memory-floor DKMS module"
    run_m2_pmp_floor
    ;;
  *)
    echo "ERROR: Unknown target '${TARGET}' (expected: m3-max or m2)." >&2
    exit 1
    ;;
esac
