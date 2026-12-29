#!/usr/bin/env bash
#
# Smart, idempotent builder & installer for Apple M3 Max (T6034) on aurora-silicon/linux.
# Works from a fresh checkout or on an existing install with zero flags needed:
#   - Keeps a persistent ~/dev/aurora-linux checkout; fetches origin/main and only updates if changed
#   - Skips full kernel rebuild if upstream commit + kernel code patches + config already match installed kernel
#   - Fast-paths DTB-only changes (~2s) when only the compiled DTB differs from /boot/dtb-<KVER>
#   - Always packages a slim /usr/src/kernels/<KVER> (with LLVM ?= 1) so DKMS modules build automatically
#
# Usage:
#   ./build-and-install.sh            # Smart idempotent sync / build / install
#   ./build-and-install.sh --force    # Force a full kernel rebuild + reinstall
#   ./build-and-install.sh --no-fetch # Offline mode (skip git fetch & remote config fetch)
#

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PATCH_DIR="${SCRIPT_DIR}/patches"
LINUX_DIR="${LINUX_DIR:-${HOME}/dev/aurora-linux}"
DTB_REL="${DTB_REL:-apple/t6034-j514m.dtb}"
LOCALVER="${LOCALVER:--aurora-t6034}"
JOBS="${JOBS:-$(nproc)}"
STAMP_FILE="/boot/.aurora-t6034-build.stamp"

DO_FETCH=1
FORCE_REBUILD=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-fetch) DO_FETCH=0; shift ;;
    --force)    FORCE_REBUILD=1; shift ;;
    --dtb)      DTB_REL="$2"; shift 2 ;;
    -h|--help)  sed -n '2,14p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

if [[ "${EUID}" -eq 0 ]]; then
  echo "Run as your normal user (sudo will be invoked only for the install step)." >&2
  exit 1
fi

log() { echo "==> $*"; }

# ---------------------------------------------------------------------------
# 1. Sync persistent aurora-silicon/linux checkout (clone once, fetch only deltas)
# ---------------------------------------------------------------------------
UPSTREAM_CHANGED=0
if [[ ! -d "${LINUX_DIR}/.git" ]]; then
  log "Cloning aurora-silicon/linux (main) into ${LINUX_DIR}..."
  mkdir -p "$(dirname "${LINUX_DIR}")"
  git clone --depth 1 --branch main git@github.com:aurora-silicon/linux.git "${LINUX_DIR}" || \
    git clone --depth 1 --branch main https://github.com/aurora-silicon/linux.git "${LINUX_DIR}"
  UPSTREAM_CHANGED=1
else
  OLD_SHA="$(git -C "${LINUX_DIR}" rev-parse HEAD)"
  if [[ "${DO_FETCH}" -eq 1 ]]; then
    log "Checking origin/main in ${LINUX_DIR}..."
    git -C "${LINUX_DIR}" fetch --depth 1 origin main
    NEW_SHA="$(git -C "${LINUX_DIR}" rev-parse FETCH_HEAD)"
    if [[ "${OLD_SHA}" != "${NEW_SHA}" ]]; then
      log "Upstream updated: ${OLD_SHA:0:9} -> ${NEW_SHA:0:9}"
      git -C "${LINUX_DIR}" reset --hard FETCH_HEAD
      UPSTREAM_CHANGED=1
    else
      log "Already at latest origin/main (${OLD_SHA:0:9})."
      git -C "${LINUX_DIR}" reset --hard HEAD
    fi
  else
    log "Using existing checkout at ${LINUX_DIR} (${OLD_SHA:0:9}, --no-fetch)."
    git -C "${LINUX_DIR}" reset --hard HEAD
  fi
fi

# Remove any stale untracked files added by earlier patch runs, preserving bindgen & build objects
git -C "${LINUX_DIR}" clean -fd \
  -e tools/aurora-bindgen/build \
  -e .config \
  arch/arm64/boot/dts/apple/ drivers/ include/ >/dev/null 2>&1 || true

BASE_SHA="$(git -C "${LINUX_DIR}" rev-parse HEAD)"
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
# 3. Fetch/prepare config and compute content stamps (kernel vs DTB)
# ---------------------------------------------------------------------------
CFG_TMP="$(mktemp -d /tmp/aurora-cfg.XXXXXX)"
trap 'rm -rf "${CFG_TMP}"' EXIT

if [[ "${DO_FETCH}" -eq 1 ]]; then
  curl -fsSL https://raw.githubusercontent.com/aurora-silicon/fedora-aurora/main/packages/kernel-aurora/config -o "${CFG_TMP}/aurora-kernel.config"
  curl -fsSL https://raw.githubusercontent.com/aurora-silicon/fedora-aurora/main/packages/kernel-aurora/fedora.config -o "${CFG_TMP}/aurora-fedora.config"
  cat "${CFG_TMP}/aurora-kernel.config" "${CFG_TMP}/aurora-fedora.config" > "${CFG_TMP}/base.config"
elif [[ -r /proc/config.gz ]]; then
  zcat /proc/config.gz > "${CFG_TMP}/base.config"
else
  echo "ERROR: --no-fetch set and /proc/config.gz unavailable." >&2
  exit 1
fi

# Hash of everything that affects the kernel binary/modules (excluding DTS-only diffs)
git -C "${LINUX_DIR}" add -N drivers/ include/ 2>/dev/null || true
KERNEL_CODE_HASH="$(git -C "${LINUX_DIR}" diff -- . ':!arch/arm64/boot/dts/' | sha256sum | awk '{print $1}')"
git -C "${LINUX_DIR}" reset -q 2>/dev/null || true
CONFIG_HASH="$(sha256sum "${CFG_TMP}/base.config" | awk '{print $1}')"
WANT_KERNEL_STAMP="base=${BASE_SHA} code=${KERNEL_CODE_HASH} cfg=${CONFIG_HASH} localver=${LOCALVER}"

HAVE_KERNEL_STAMP=""
HAVE_KVER=""
if [[ -r "${STAMP_FILE}" ]]; then
  HAVE_KERNEL_STAMP="$(grep '^kernel_stamp=' "${STAMP_FILE}" 2>/dev/null | cut -d= -f2- || true)"
  HAVE_KVER="$(grep '^kver=' "${STAMP_FILE}" 2>/dev/null | cut -d= -f2- || true)"
fi

NEED_KERNEL_BUILD=1
if [[ "${FORCE_REBUILD}" -eq 0 && -n "${HAVE_KVER}" && "${HAVE_KERNEL_STAMP}" == "${WANT_KERNEL_STAMP}" && \
      -f "/boot/vmlinuz-${HAVE_KVER}" && -d "/usr/src/kernels/${HAVE_KVER}" ]]; then
  NEED_KERNEL_BUILD=0
fi

# ---------------------------------------------------------------------------
# 4. Fast path: kernel already up to date -> check if DTB changed (~2s)
# ---------------------------------------------------------------------------
cd "${LINUX_DIR}"
if [[ "${NEED_KERNEL_BUILD}" -eq 0 ]]; then
  KVER="${HAVE_KVER}"
  if [[ ! -f .config && -r "/boot/config-${KVER}" ]]; then
    cp "/boot/config-${KVER}" .config
    make LLVM=1 olddefconfig >/dev/null
  fi
  log "Kernel ${KVER} is already up to date; checking ${DTB_REL}..."
  make -j"${JOBS}" LLVM=1 "${DTB_REL}" >/dev/null
  NEW_DTB="${LINUX_DIR}/arch/arm64/boot/dts/${DTB_REL}"
  CUR_DTB="/boot/dtb-${KVER}/${DTB_REL}"

  if [[ -f "${CUR_DTB}" ]] && cmp -s "${NEW_DTB}" "${CUR_DTB}"; then
    log "Everything is already up to date (${KVER}, DTB unchanged). Nothing to do!"
    exit 0
  fi

  log "DTB changed; installing updated ${DTB_REL} for ${KVER} (skipping kernel rebuild)..."
  sudo bash -s "${NEW_DTB}" "${KVER}" "${DTB_REL}" <<'DTB_EOF'
set -euo pipefail
DTB_SRC="$1"
KVER="$2"
DTB_REL="$3"
install -D -m 644 "${DTB_SRC}" "/lib/modules/${KVER}/dtb/${DTB_REL}"
install -D -m 644 "${DTB_SRC}" "/boot/dtb-${KVER}/${DTB_REL}"
sed -i "s|^DTBS=.*|DTBS=\"/boot/dtb-${KVER}/${DTB_REL}\"|" /etc/sysconfig/update-m1n1
update-m1n1
DTB_EOF
  log "DTB updated for ${KVER}! Reboot to activate the new DTB."
  exit 0
fi

# ---------------------------------------------------------------------------
# 5. Full build path: ensure aurora-bindgen, configure, build kernel+modules+dtbs
# ---------------------------------------------------------------------------
BINDGEN_BIN="${LINUX_DIR}/tools/aurora-bindgen/build/bin/bindgen"
BINDGEN_MANIFEST_SHA="$(sha256sum "${LINUX_DIR}/tools/aurora-bindgen/sources.json" | awk '{print $1}')"
BINDGEN_STAMP="${LINUX_DIR}/tools/aurora-bindgen/build/.manifest.sha256"
if [[ ! -x "${BINDGEN_BIN}" ]] || [[ "$(cat "${BINDGEN_STAMP}" 2>/dev/null || true)" != "${BINDGEN_MANIFEST_SHA}" ]]; then
  log "Building tools/aurora-bindgen..."
  rm -rf "${LINUX_DIR}/tools/aurora-bindgen/build"
  python3 "${LINUX_DIR}/tools/aurora-bindgen/build.py" --jobs "${JOBS}"
  echo "${BINDGEN_MANIFEST_SHA}" > "${BINDGEN_STAMP}"
fi

cp "${CFG_TMP}/base.config" "${LINUX_DIR}/.config"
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
# 6. Package and smoke-test slim kernel-devel tree for DKMS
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

# ---------------------------------------------------------------------------
# 7. Install (requires sudo) & record build stamp
# ---------------------------------------------------------------------------
log "Installing ${KVER} (sudo)..."
sudo bash -s "${LINUX_DIR}" "${KVER}" "${DEVEL_STAGE}" "${DTB_REL}" "${STAMP_FILE}" "${WANT_KERNEL_STAMP}" <<'INSTALL_EOF'
set -euo pipefail
KDIR="$1"
KVER="$2"
DEVEL_SRC="$3"
DTB_REL="$4"
STAMP_FILE="$5"
KERNEL_STAMP="$6"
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

cat > "${STAMP_FILE}" <<STAMP_EOF
kver=${KVER}
kernel_stamp=${KERNEL_STAMP}
STAMP_EOF
chmod 644 "${STAMP_FILE}"

grubby --info=ALL
INSTALL_EOF

log "Done! Reboot into ${KVER}. Persistent kernel tree kept at ${LINUX_DIR}."
