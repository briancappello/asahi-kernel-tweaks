#!/usr/bin/env bash
# Roll back custom 7.3.0-aurora-t6034+ kernel, aura Stage 2, and Aurora Mesa
# back to stock Fedora Asahi Remix 45.
set -euo pipefail

if [[ $EUID -ne 0 ]]; then
    echo "Please run as root: sudo bash $0" >&2
    exit 1
fi

KVER="7.3.0-aurora-t6034+"

echo "=== Rolling back to stock Fedora Asahi Remix 45 ==="

if [[ -f /etc/sysconfig/update-m1n1.asahi-stock ]]; then
    cp -a /etc/sysconfig/update-m1n1.asahi-stock /etc/sysconfig/update-m1n1
fi
if [[ -f /etc/m1n1.conf.asahi-stock ]]; then
    cp -a /etc/m1n1.conf.asahi-stock /etc/m1n1.conf
fi

if [[ -f /lib/modules/7.3.9-400.asahi.fc45.aarch64+16k/vmlinuz ]]; then
    kernel-install add 7.3.9-400.asahi.fc45.aarch64+16k /lib/modules/7.3.9-400.asahi.fc45.aarch64+16k/vmlinuz
fi

if [[ -f "/boot/vmlinuz-$KVER" ]] || [[ -d "/lib/modules/$KVER" ]]; then
    kernel-install remove "$KVER" || true
    rm -rf "/lib/modules/$KVER" "/boot/dtb-$KVER" "/boot/config-$KVER" "/boot/System.map-$KVER"
fi

. /usr/share/asahi-scripts/functions.sh
mkdir -p /run/.system-efi-restore-mount
mount_sys_esp /run/.system-efi-restore-mount
if [[ -f /run/.system-efi-restore-mount/m1n1/boot.bin.asahi-stock ]]; then
    cp --preserve=timestamps /run/.system-efi-restore-mount/m1n1/boot.bin.asahi-stock \
        /run/.system-efi-restore-mount/m1n1/boot.bin
    echo "Restored ESP m1n1/boot.bin from boot.bin.asahi-stock"
fi
umount /run/.system-efi-restore-mount
rmdir /run/.system-efi-restore-mount

rm -rf /usr/local/lib/aura
rm -f /etc/dnf/libdnf5.conf.d/99-pin-t6034-kernel.conf
rm -f /etc/yum.repos.d/aurora-mesa.repo

dnf install -y --allowerasing \
    mesa-filesystem \
    mesa-dri-drivers \
    mesa-libEGL \
    mesa-libGL \
    mesa-libgbm \
    mesa-vulkan-drivers \
    mesa-libOpenCL

echo "Rollback complete! Default GRUB kernel: $(grubby --default-kernel)"
