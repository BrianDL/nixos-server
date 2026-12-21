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
    enable = lib.mkEnableOption "tmpfs root with a persistent /persist disk (impermanent root)";

    persistDevice = lib.mkOption {
      type = lib.types.str;
      default = "/dev/disk/by-label/persist";
      description = "Block device holding the persistent data (ext4).";
    };

    bootDevice = lib.mkOption {
      type = lib.types.str;
      default = "/dev/disk/by-label/boot";
      description = "Boot partition (ext4) that holds kernels/initrd for the tmpfs root.";
    };

    rootSize = lib.mkOption {
      type = lib.types.str;
      default = "2G";
      description = "Size of the tmpfs mounted on /.";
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

    # /boot must live on a real partition so GRUB and the kernel survive reboots.
    fileSystems."/boot" = {
      device = cfg.bootDevice;
      fsType = "ext4";
      options = [ "defaults" ];
    };

    # Persistent data disk, mounted early enough for the bind mounts below.
    fileSystems."/persist" = {
      device = cfg.persistDevice;
      fsType = "ext4";
      options = [ "defaults" ];
      neededForBoot = true;
    };

    # Everything that must survive a reboot. The directories
    # /persist/{nix,home/user,var} must exist on the persist disk
    # (see README "Stateless mode").
    fileSystems."/nix" = {
      device = "/persist/nix";
      options = [ "bind" ];
      neededForBoot = true;
    };

    fileSystems."/home/user" = {
      device = "/persist/home/user";
      options = [ "bind" ];
      neededForBoot = true;
    };

    # Persists /var/lib/netbird (NetBird config), /var/lib/nixos-containers
    # (container root filesystems + podman image store), /var/lib/nixos, /var/log.
    fileSystems."/var" = {
      device = "/persist/var";
      options = [ "bind" ];
      neededForBoot = true;
    };

    # /etc is regenerated on the tmpfs root, so keep the SSH host key on /persist.
    # services.sshd-keygen creates the key on first boot if it is missing.
    services.openssh.hostKeys = lib.mkForce [
      {
        type = "ed25519";
        path = "/persist/etc/ssh/ssh_host_ed25519_key";
      }
    ];
  };
}
