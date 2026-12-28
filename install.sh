#!/usr/bin/env bash
# Install a normal (persistent-root) NixOS onto the Qubes HVM disk from the
# live ISO. WIPES /dev/xvda (root.img). Run as root from the live ISO:
#   sudo ./install.sh
# Assumes: live ISO network is up; repo checked out with configuration.nix.
set -euo pipefail

if [[ ${EUID} -ne 0 ]]; then
  echo "run as root: sudo $0" >&2
  exit 1
fi

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
DISK=${DISK:-/dev/xvda}
BOOT_END=${BOOT_END:-1025MiB}
MNT=${MNT:-/mnt}
CONFIG=${CONFIG:-"$SCRIPT_DIR/configuration.nix"}

[[ -f $CONFIG ]] || { echo "missing $CONFIG" >&2; exit 1; }
[[ -b $DISK ]] || { echo "missing block device $DISK" >&2; exit 1; }

part() {  # partition device path: /dev/xvda + 1 -> /dev/xvda1
  if [[ $DISK =~ [0-9]$ ]]; then echo "${DISK}p$1"; else echo "${DISK}$1"; fi
}
BOOT_PART=$(part 1)
ROOT_PART=$(part 2)

echo "==> unmounting $MNT"
umount -R "$MNT" 2>/dev/null || true

echo "==> partitioning $DISK (boot 1MiB-$BOOT_END, root rest)"
parted -s "$DISK" -- mklabel msdos
parted -s "$DISK" -- mkpart primary ext4 1MiB "$BOOT_END"
parted -s "$DISK" -- mkpart primary ext4 "$BOOT_END" 100%
partprobe "$DISK" 2>/dev/null || true
udevadm settle 2>/dev/null || true
sleep 1

echo "==> formatting $BOOT_PART (boot) and $ROOT_PART (nixos)"
mkfs.ext4 -F -L boot  "$BOOT_PART"
mkfs.ext4 -F -L nixos "$ROOT_PART"

echo "==> mounting"
mkdir -p "$MNT"
mount "$ROOT_PART" "$MNT"
mkdir -p "$MNT/boot"
mount "$BOOT_PART" "$MNT/boot"
chmod 755 "$MNT"

echo "==> generating hardware-configuration.nix"
nixos-generate-config --root "$MNT"

echo "==> installing configuration.nix"
cp "$CONFIG" "$MNT/etc/nixos/configuration.nix"

echo "==> nixos-install"
nixos-install --root "$MNT" --no-root-passwd

echo "==> install complete; powering off"
poweroff
