{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.server.stateless;
in
{
  options.server.stateless = {
    enable = lib.mkEnableOption "tmpfs root with persistent /boot, /nix and /persist disks (stateless host)";

    persistDevice = lib.mkOption {
      type = lib.types.str;
      default = "/dev/disk/by-label/persist";
      description = ''
        Block device holding persistent state (ext4, whole-disk filesystem).
        On Qubes this is private.img (/dev/xvdb) labelled `persist`.
      '';
    };

    bootDevice = lib.mkOption {
      type = lib.types.str;
      default = "/dev/disk/by-label/boot";
      description = ''
        Boot partition (ext4) holding kernels/initrd/GRUB.
        On Qubes this is root.img partition 1 (/dev/xvda1) labelled `boot`.
      '';
    };

    nixDevice = lib.mkOption {
      type = lib.types.str;
      default = "/dev/disk/by-label/nix";
      description = ''
        Nix store partition (ext4). Kept on root.img (/dev/xvda2) so a
        Qubes root-volume revert rolls back kernel + system closure together.
      '';
    };

    rootSize = lib.mkOption {
      type = lib.types.str;
      default = "2G";
      description = "Size of the tmpfs mounted on / (a cap, not a preallocation).";
    };
  };

  config = lib.mkIf cfg.enable {
    # Root is a fresh tmpfs on every boot.
    fileSystems."/" = {
      device = "tmpfs";
      fsType = "tmpfs";
      options = [
        "mode=0755"
        "size=${cfg.rootSize}"
      ];
    };

    # /boot and /nix live on root.img (xvda), persisted across reboots.
    fileSystems."/boot" = {
      device = cfg.bootDevice;
      fsType = "ext4";
      options = [ "defaults" ];
      neededForBoot = true;
    };

    fileSystems."/nix" = {
      device = cfg.nixDevice;
      fsType = "ext4";
      options = [ "defaults" ];
      neededForBoot = true;
    };

    # Persistent data disk (private.img /dev/xvdb), mounted early enough for
    # the bind mounts below.
    fileSystems."/persist" = {
      device = cfg.persistDevice;
      fsType = "ext4";
      options = [ "defaults" ];
      neededForBoot = true;
    };

    # Everything that must survive a reboot. The source directories on
    # /persist are created in stage-1 below on first boot.
    fileSystems."/home/user" = {
      device = "/persist/home/user";
      options = [ "bind" ];
      neededForBoot = true;
    };

    # Persists /var/lib/netbird (NetBird identity/config), /var/lib/nixos
    # (uid/gid map), /var/log and any other host state under /var.
    fileSystems."/var" = {
      device = "/persist/var";
      options = [ "bind" ];
      neededForBoot = true;
    };

    # Create the bind-mount source directories on the persist disk before
    # stage-1 mounts the filesystems (a freshly formatted persist disk is
    # otherwise empty and the binds would fail).
    boot.initrd.postDeviceCommands = lib.mkBefore ''
      persistDev=${lib.escapeShellArg cfg.persistDevice}
      if [ -b "$persistDev" ]; then
        mkdir -p /mnt-root/persist
        if mount -o rw "$persistDev" /mnt-root/persist; then
          mkdir -p /mnt-root/persist/home/user
          mkdir -p /mnt-root/persist/var
          mkdir -p /mnt-root/persist/etc/ssh
          touch /mnt-root/persist/etc/machine-id
          umount /mnt-root/persist || true
        fi
      fi
    '';

    # /etc is regenerated on the tmpfs root, so keep SSH host keys and the
    # machine-id on /persist.
    # services.sshd-keygen creates the key on first boot if it is missing.
    services.openssh.hostKeys = lib.mkForce [
      {
        type = "ed25519";
        path = "/persist/etc/ssh/ssh_host_ed25519_key";
      }
    ];
    environment.etc."machine-id".source = "/persist/etc/machine-id";

    systemd.tmpfiles.rules = [
      "d /persist/etc/ssh 0700 root root -"
      "f /persist/etc/machine-id 0444 root root -"
    ];
  };
}
