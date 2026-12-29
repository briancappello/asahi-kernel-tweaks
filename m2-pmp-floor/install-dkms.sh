#!/usr/bin/env bash
set -euo pipefail

PKG="apple-pmp-floor"
VER="0.2.0"
SRC_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
DKMS_DIR="/usr/src/${PKG}-${VER}"

if [[ "${EUID}" -ne 0 ]]; then
    echo "Run as root: sudo ${BASH_SOURCE[0]}" >&2
    exit 1
fi

command -v dkms >/dev/null 2>&1 || { echo "dkms is not installed (run: sudo dnf install dkms kernel-16k-devel)" >&2; exit 1; }

echo "=== 1. Staging ${PKG} ${VER} into ${DKMS_DIR} ==="
if dkms status -m "${PKG}" -v "${VER}" 2>/dev/null | grep -q "${PKG}"; then
    dkms remove -m "${PKG}" -v "${VER}" --all
fi
rm -rf "${DKMS_DIR}"
install -d -m 0755 "${DKMS_DIR}"
install -m 0644 \
    "${SRC_DIR}/Makefile" \
    "${SRC_DIR}/dkms.conf" \
    "${SRC_DIR}/apple-pmp-floor.c" \
    "${SRC_DIR}/pmp-floor-gov.h" \
    "${DKMS_DIR}/"

echo "=== 2. Registering with DKMS ==="
dkms add -m "${PKG}" -v "${VER}"

echo "=== 3. Building & installing for all installed kernels with headers ==="
BUILT_ANY=0
for build_dir in /lib/modules/*/build; do
    [[ -d "${build_dir}" ]] || continue
    kver="$(basename "$(dirname "${build_dir}")")"
    echo "  -> ${kver}"
    dkms install -m "${PKG}" -v "${VER}" -k "${kver}" --force
    BUILT_ANY=1
done
if [[ "${BUILT_ANY}" -eq 0 ]]; then
    echo "No kernel headers found under /lib/modules/*/build" >&2
    exit 1
fi

echo "=== 4. Enabling boot autoload & DKMS service ==="
install -d -m 0755 /etc/modules-load.d /etc/modprobe.d
printf 'apple-pmp-floor\n' > /etc/modules-load.d/apple-pmp-floor.conf
printf 'softdep apple-pmp-floor pre: pmp\n' > /etc/modprobe.d/apple-pmp-floor.conf
systemctl enable dkms.service >/dev/null 2>&1 || true

echo "=== 5. Loading module on running kernel ($(uname -r)) ==="
modprobe -r apple_pmp_floor 2>/dev/null || true
modprobe apple-pmp-floor
sleep 1

echo "=== 6. Verification ==="
dkms status -m "${PKG}"
echo ""
if [[ -r /sys/kernel/apple_pmp_floor/status ]]; then
    cat /sys/kernel/apple_pmp_floor/status
else
    echo "Warning: /sys/kernel/apple_pmp_floor/status not yet visible; check dmesg | grep apple_pmp_floor" >&2
    exit 1
fi
