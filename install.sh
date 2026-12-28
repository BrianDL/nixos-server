#!/usr/bin/env bash
# Install the repo's NixOS configuration (server-base-bootstrap, same as
# server-base + temporary root password "nixos") onto the Qubes HVM disk from
# the live ISO. WIPES /dev/xvda (root.img).
#
# Run as root from the live ISO with the repo checked out and network up:
#   sudo ./install.sh
# Optional: NETBIRD_SETUP_KEY=xxxx sudo ./install.sh  (pre-seeds auto-enroll)
set -euo pipefail

if [[ ${EUID} -ne 0 ]]; then
  echo "run as root: sudo $0" >&2
  exit 1
fi

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
DISK=${DISK:-/dev/xvda}
BOOT_END=${BOOT_END:-1025MiB}
MNT=${MNT:-/mnt}
FLAKE_ATTR=${FLAKE_ATTR:-server-base-bootstrap}

[[ -f $SCRIPT_DIR/flake.nix ]] || { echo "flake.nix not found in $SCRIPT_DIR" >&2; exit 1; }
[[ -b $DISK ]] || { echo "missing block device $DISK" >&2; exit 1; }

part() { if [[ $DISK =~ [0-9]$ ]]; then echo "${DISK}p$1"; else echo "${DISK}$1"; fi; }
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

echo "==> copying repo to $MNT/etc/nixos/nixos-server"
mkdir -p "$MNT/etc/nixos"
cp -a "$SCRIPT_DIR" "$MNT/etc/nixos/nixos-server"

if [[ -n ${NETBIRD_SETUP_KEY:-} ]]; then
  echo "==> seeding NetBird setup key"
  mkdir -p "$MNT/home/user/netbird"
  printf '%s\n' "$NETBIRD_SETUP_KEY" > "$MNT/home/user/netbird/setup-key"
  chown -R 1000:1000 "$MNT/home/user"
  chmod 600 "$MNT/home/user/netbird/setup-key"
fi

echo "==> nixos-install --flake $SCRIPT_DIR#$FLAKE_ATTR"
nixos-install --root "$MNT" --flake "$SCRIPT_DIR#$FLAKE_ATTR" --no-root-passwd

echo "==> install complete; powering off"
poweroff
