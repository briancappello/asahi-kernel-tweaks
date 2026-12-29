#!/usr/bin/env bash
#
# Build and install a patched aurora-silicon/linux kernel for Apple M3 Max (T6034),
# including a slim /usr/src/kernels/<KVER> tree (with LLVM ?= 1) for DKMS modules.
#
# Keeps a persistent git checkout at ~/dev/aurora-linux (override with LINUX_DIR=...)
# so future 7.4.x / 7.5.x updates only need a fast git fetch.
#
# Usage:
#   ./build-and-install.sh              # Fetch origin/main, apply patches, build, install
#   ./build-and-install.sh --no-fetch   # Skip git fetch (use current ~/dev/aurora-linux HEAD)
#   ./build-and-install.sh --build-only # Build kernel + kernel-devel without installing
#   ./build-and-install.sh --dtb-only   # Recompile & install DTB only for running kernel (2s)
#

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PATCH_DIR="${SCRIPT_DIR}/patches"
LINUX_DIR="${LINUX_DIR:-${HOME}/dev/aurora-linux}"
DTB_REL="${DTB_REL:-apple/t6034-j514m.dtb}"
LOCALVER="${LOCALVER:--aurora-t6034}"
JOBS="${JOBS:-$(nproc)}"

DO_FETCH=1
BUILD_ONLY=0
DTB_ONLY=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-fetch)   DO_FETCH=0; shift ;;
    --build-only) BUILD_ONLY=1; shift ;;
    --dtb-only)   DTB_ONLY=1; shift ;;
    --dtb)        DTB_REL="$2"; shift 2 ;;
    -h|--help)    sed -n '2,14p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

if [[ "${EUID}" -eq 0 ]]; then
  echo "Run as your normal user (sudo will be invoked only for the install step)." >&2
  exit 1
fi

log() { echo "==> $*"; }

# ---------------------------------------------------------------------------
# 1. Prepare persistent aurora-silicon/linux checkout
# ---------------------------------------------------------------------------
if [[ ! -d "${LINUX_DIR}/.git" ]]; then
  log "Cloning aurora-silicon/linux (main) into ${LINUX_DIR}..."
  mkdir -p "$(dirname "${LINUX_DIR}")"
  git clone --depth 1 --branch main git@github.com:aurora-silicon/linux.git "${LINUX_DIR}" || \
    git clone --depth 1 --branch main https://github.com/aurora-silicon/linux.git "${LINUX_DIR}"
elif [[ "${DO_FETCH}" -eq 1 ]]; then
  log "Updating ${LINUX_DIR} from origin/main..."
  git -C "${LINUX_DIR}" fetch --depth 1 origin main
  git -C "${LINUX_DIR}" reset --hard FETCH_HEAD
  git -C "${LINUX_DIR}" clean -fd -e tools/aurora-bindgen/build
else
  log "Using existing checkout at ${LINUX_DIR} (--no-fetch)..."
  git -C "${LINUX_DIR}" reset --hard HEAD
  git -C "${LINUX_DIR}" clean -fd -e tools/aurora-bindgen/build
fi

log "Base commit: $(git -C "${LINUX_DIR}" log -1 --oneline)"

# ---------------------------------------------------------------------------
# 2. Apply local T6034 patches
# ---------------------------------------------------------------------------
shopt -s nullglob
PATCHES=("${PATCH_DIR}"/*.patch)
shopt -u nullglob
if [[ ${#PATCHES[@]} -eq 0 ]]; then
  echo "ERROR: No patches found in ${PATCH_DIR}" >&2
  exit 1
fi

for p in "${PATCHES[@]}"; do
  log "Applying $(basename "$p")..."
  git -C "${LINUX_DIR}" apply --check "$p"
  git -C "${LINUX_DIR}" apply "$p"
done

# ---------------------------------------------------------------------------
# Fast path: --dtb-only (compile & install DTB for running kernel in ~2s)
# ---------------------------------------------------------------------------
if [[ "${DTB_ONLY}" -eq 1 ]]; then
  KVER="$(uname -r)"
  cd "${LINUX_DIR}"
  if [[ ! -f .config && -r /proc/config.gz ]]; then
    zcat /proc/config.gz > .config
    make LLVM=1 olddefconfig >/dev/null
  fi
  log "Building ${DTB_REL} for ${KVER}..."
  make -j"${JOBS}" LLVM=1 "${DTB_REL}"
  log "Installing ${DTB_REL} to /boot/dtb-${KVER} and running update-m1n1 (sudo)..."
  sudo bash -s "${LINUX_DIR}/arch/arm64/boot/dts/${DTB_REL}" "${KVER}" "${DTB_REL}" <<'DTB_EOF'
set -euo pipefail
DTB_SRC="$1"
KVER="$2"
DTB_REL="$3"
install -D -m 644 "${DTB_SRC}" "/lib/modules/${KVER}/dtb/${DTB_REL}"
install -D -m 644 "${DTB_SRC}" "/boot/dtb-${KVER}/${DTB_REL}"
sed -i "s|^DTBS=.*|DTBS=\"/boot/dtb-${KVER}/${DTB_REL}\"|" /etc/sysconfig/update-m1n1
update-m1n1
DTB_EOF
  log "Done! Reboot to pick up the updated ${DTB_REL}."
  exit 0
fi

# ---------------------------------------------------------------------------
# 3. Ensure aurora-bindgen is built for this tree
# ---------------------------------------------------------------------------
BINDGEN_BIN="${LINUX_DIR}/tools/aurora-bindgen/build/bin/bindgen"
if [[ ! -x "${BINDGEN_BIN}" ]]; then
  log "Building tools/aurora-bindgen..."
  rm -rf "${LINUX_DIR}/tools/aurora-bindgen/build"
  python3 "${LINUX_DIR}/tools/aurora-bindgen/build.py" --jobs "${JOBS}"
fi

# ---------------------------------------------------------------------------
# 4. Configure & build kernel, modules, and DTBs
# ---------------------------------------------------------------------------
CFG_TMP="$(mktemp -d /tmp/aurora-cfg.XXXXXX)"
trap 'rm -rf "${CFG_TMP}"' EXIT

if [[ "${DO_FETCH}" -eq 1 ]]; then
  log "Fetching Aurora Fedora base configs..."
  curl -fsSL https://raw.githubusercontent.com/aurora-silicon/fedora-aurora/main/kernel/config -o "${CFG_TMP}/aurora-kernel.config"
  curl -fsSL https://raw.githubusercontent.com/aurora-silicon/fedora-aurora/main/kernel/fedora.config -o "${CFG_TMP}/aurora-fedora.config"
  cat "${CFG_TMP}/aurora-kernel.config" "${CFG_TMP}/aurora-fedora.config" > "${LINUX_DIR}/.config"
elif [[ -r /proc/config.gz ]]; then
  log "Using running /proc/config.gz as base (--no-fetch)..."
  zcat /proc/config.gz > "${LINUX_DIR}/.config"
else
  echo "ERROR: --no-fetch set and /proc/config.gz unavailable." >&2
  exit 1
fi

cd "${LINUX_DIR}"
./scripts/config \
  --set-str LOCALVERSION "${LOCALVER}" \
  --disable LOCALVERSION_AUTO \
  --disable DEBUG_INFO \
  --disable DEBUG_INFO_DWARF5 \
  --disable DEBUG_INFO_BTF \
  --disable DEBUG_INFO_BTF_MODULES \
  --enable DEBUG_INFO_NONE \
  --enable APPLE_DISPLAY_GATE \
  --enable APPLE_PMP \
  --enable APPLE_PMP_REPORT \
  --enable DRM_APPLE_AUDIO \
  --enable DRM_APPLE_DCP_T6030_AUDIO \
  --module DRM_ASAHI \
  --enable DRM_ASAHI_G15 \
  --enable ARM64_16K_PAGES \
  --enable ARM64_CTXR_EXECMEM \
  --enable SECURITY_SELINUX \
  --module TYPEC_DP_ALTMODE \
  --module MUX_APPLE_DPXBAR \
  --module PHY_APPLE_ATC \
  --module USB4_APPLE_SOC \
  --module BTRFS_FS \
  --enable NVME_APPLE \
  --enable SPMI_APPLE \
  --enable APPLE_DART \
  --enable APPLE_SART \
  --enable RUST

make LLVM=1 rustavailable
make LLVM=1 olddefconfig
KVER="$(make LLVM=1 -s kernelrelease)"
log "Building kernel ${KVER} (-j${JOBS})..."
make -j"${JOBS}" LLVM=1 Image.gz modules dtbs

# ---------------------------------------------------------------------------
# 5. Package and smoke-test slim kernel-devel tree for DKMS
# ---------------------------------------------------------------------------
DEVEL_STAGE="${CFG_TMP}/kernel-devel-${KVER}"
log "Packaging slim kernel-devel for ${KVER}..."
mkdir -p "${DEVEL_STAGE}"
(cd "${LINUX_DIR}" && find . -maxdepth 5 \( -name 'Makefile*' -o -name 'Kconfig*' -o -name 'Kbuild*' \) \
  ! -path './.git/*' ! -path './tools/aurora-bindgen/*' -print0 | \
  tar --null -T - -cf -) | tar -xf - -C "${DEVEL_STAGE}"

cp -a "${LINUX_DIR}/.config" "${LINUX_DIR}/Module.symvers" "${LINUX_DIR}/System.map" "${DEVEL_STAGE}/"
cp -a "${LINUX_DIR}/include" "${DEVEL_STAGE}/"
cp -a "${LINUX_DIR}/scripts" "${DEVEL_STAGE}/"
mkdir -p "${DEVEL_STAGE}/arch/arm64/kernel"
cp -a "${LINUX_DIR}/arch/arm64/include" "${DEVEL_STAGE}/arch/arm64/"
[[ -d "${LINUX_DIR}/arch/arm64/tools" ]] && cp -a "${LINUX_DIR}/arch/arm64/tools" "${DEVEL_STAGE}/arch/arm64/"
[[ -f "${LINUX_DIR}/arch/arm64/kernel/module.lds" ]] && cp -a "${LINUX_DIR}/arch/arm64/kernel/module.lds" "${DEVEL_STAGE}/arch/arm64/kernel/"
[[ -f "${LINUX_DIR}/arch/arm64/kernel/asm-offsets.s" ]] && cp -a "${LINUX_DIR}/arch/arm64/kernel/asm-offsets.s" "${DEVEL_STAGE}/arch/arm64/kernel/"

python3 - "${DEVEL_STAGE}/Makefile" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
idx = s.index("NAME = ")
nl = s.index("\n", idx) + 1
inject = "\n# Default to LLVM=1 so out-of-tree/DKMS modules match this clang-built kernel\nLLVM ?= 1\n"
open(p, "w").write(s[:nl] + inject + s[nl:])
PY

log "Smoke-testing out-of-tree module build against slim kernel-devel..."
SMOKEDIR="${CFG_TMP}/smoketest"
mkdir -p "${SMOKEDIR}"
cat > "${SMOKEDIR}/smoketest.c" <<'EOF'
#include <linux/module.h>
#include <linux/init.h>
#include <drm/drm_drv.h>
static int __init st_init(void) { pr_info("st: %px\n", drm_dev_alloc); return 0; }
static void __exit st_exit(void) {}
module_init(st_init);
module_exit(st_exit);
MODULE_LICENSE("GPL");
EOF
echo 'obj-m += smoketest.o' > "${SMOKEDIR}/Makefile"
make -C "${DEVEL_STAGE}" M="${SMOKEDIR}" modules
modinfo -F vermagic "${SMOKEDIR}/smoketest.ko"

if [[ "${BUILD_ONLY}" -eq 1 ]]; then
  log "Build complete (--build-only). Kernel: ${LINUX_DIR}/arch/arm64/boot/Image"
  exit 0
fi

# ---------------------------------------------------------------------------
# 6. Install (requires sudo)
# ---------------------------------------------------------------------------
log "Installing ${KVER} (sudo)..."
sudo bash -s "${LINUX_DIR}" "${KVER}" "${DEVEL_STAGE}" "${DTB_REL}" <<'INSTALL_EOF'
set -euo pipefail
KDIR="$1"
KVER="$2"
DEVEL_SRC="$3"
DTB_REL="$4"
DEVEL_DST="/usr/src/kernels/${KVER}"

make -C "${KDIR}" LLVM=1 INSTALL_MOD_STRIP=1 modules_install
make -C "${KDIR}" LLVM=1 INSTALL_DTBS_PATH="/lib/modules/${KVER}/dtb" dtbs_install
rm -rf "/boot/dtb-${KVER}"
cp -a "/lib/modules/${KVER}/dtb" "/boot/dtb-${KVER}"

rm -rf "${DEVEL_DST}"
mkdir -p /usr/src/kernels
cp -a "${DEVEL_SRC}" "${DEVEL_DST}"
chown -R root:root "${DEVEL_DST}"
ln -sfn "${DEVEL_DST}" "/lib/modules/${KVER}/build"
ln -sfn "${DEVEL_DST}" "/lib/modules/${KVER}/source"

install -m 644 "${KDIR}/.config" "/boot/config-${KVER}"
install -m 644 "${KDIR}/System.map" "/boot/System.map-${KVER}"

kernel-install add "${KVER}" "${KDIR}/arch/arm64/boot/Image"
grubby --set-default="/boot/vmlinuz-${KVER}"

sed -i "s|^DTBS=.*|DTBS=\"/boot/dtb-${KVER}/${DTB_REL}\"|" /etc/sysconfig/update-m1n1
update-m1n1

cat > /etc/dnf/libdnf5.conf.d/99-pin-t6034-kernel.conf <<'DNF_EOF'
# Keep stock @asahi kernel-16k updates from overwriting our custom T6034 kernel/DTB,
# while allowing kernel-16k-devel so out-of-tree RPMs (e.g. displaylink) satisfy Requires.
[main]
excludepkgs=kernel-16k,kernel-16k-core,kernel-16k-modules*
DNF_EOF

grubby --info=ALL
INSTALL_EOF

log "Done! Reboot into ${KVER}. Persistent kernel tree kept at ${LINUX_DIR}."
