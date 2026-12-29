#!/usr/bin/env bash
set -euo pipefail

PKG="apple-pmp-floor"
VER="0.2.0"

if [[ "${EUID}" -ne 0 ]]; then
    echo "Run as root: sudo ${BASH_SOURCE[0]}" >&2
    exit 1
fi

modprobe -r apple_pmp_floor 2>/dev/null || true
rm -f /etc/modules-load.d/apple-pmp-floor.conf /etc/modprobe.d/apple-pmp-floor.conf
if dkms status -m "${PKG}" -v "${VER}" 2>/dev/null | grep -q "${PKG}"; then
    dkms remove -m "${PKG}" -v "${VER}" --all
fi
rm -rf "/usr/src/${PKG}-${VER}"
echo "Removed ${PKG}/${VER} from DKMS and boot autoload."
