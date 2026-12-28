{
  config,
  lib,
  pkgs,
  ...
}:

{
  imports = [
    ../../modules/qubes.nix
    ../../modules/stateless.nix
    ../../modules/netbird.nix
    ../../modules/service.nix
  ];

  # ---------------------------------------------------------------------------
  # Host identity / basics
  # ---------------------------------------------------------------------------
  system.stateVersion = "25.05";

  networking.hostName = lib.mkDefault "server";
  console.keyMap = lib.mkDefault "es";

  # Guest NIC name. Used for the Qubes static network config and (as
  # server.qubes.interface) for the NetBird firewall rules. Xen netfront is
  # normally enX0; check `ip -br link` if your setup differs.
  server.externalInterface = lib.mkDefault "enX0";

  # Regular persistent ext4 root on root.img (xvda2, label `nixos`) with
  # /boot on xvda1 (label `boot`). Set to true only if you want the stateless
  # tmpfs-root layout (see modules/stateless.nix).
  server.stateless.enable = lib.mkDefault false;

  # Qubes HVM guest settings. REPLACE ip/gateway with the values assigned to
  # this qube (`qvm-ls -n <vm>`): IP is usually 10.137.x.y/32, GATEWAY is the
  # netvm address (not necessarily 10.137.x.1). Defaults are placeholders.
  server.qubes = {
    enable = lib.mkDefault true;
    ip = lib.mkDefault "10.137.0.6";
    gateway = lib.mkDefault "10.138.11.162";
    # nameservers default to Qubes virtual DNS 10.139.1.1 / 10.139.1.2
  };

  time.timeZone = lib.mkDefault "UTC";

  # ---------------------------------------------------------------------------
  # Xen HVM guest kernel / initrd modules
  # ---------------------------------------------------------------------------
  boot.initrd.availableKernelModules = [
    "xen-blkfront"
    "xen-netfront"
    "xen-pcifront"
    "xenfs"
    "ext4"
    "sd_mod"
    "ahci"
    "sr_mod"
    "virtio_blk"
    "virtio_pci"
    "virtio_net"
  ];

  boot.kernelModules = [
    "xen-blkfront"
    "xen-netfront"
    "tun"
    "wireguard"
    "fuse"
  ];

  # ---------------------------------------------------------------------------
  # Disks
  #
  # Default: persistent ext4 root (label `nixos`) on xvda2, /boot (label
  # `boot`) on xvda1. With `server.stateless.enable = true` (optional), / is a
  # tmpfs and /boot + /nix live on xvda1/xvda2 with /persist on xvdb.
  # ---------------------------------------------------------------------------
  fileSystems."/" = lib.mkIf (!config.server.stateless.enable) {
    device = lib.mkDefault "/dev/disk/by-label/nixos";
    fsType = lib.mkDefault "ext4";
  };
  fileSystems."/boot" = lib.mkIf (!config.server.stateless.enable) {
    device = lib.mkDefault "/dev/disk/by-label/boot";
    fsType = lib.mkDefault "ext4";
    neededForBoot = true;
  };

  swapDevices = [ ];

  # ---------------------------------------------------------------------------
  # Nix
  # ---------------------------------------------------------------------------
  nix.settings = {
    experimental-features = [
      "nix-command"
      "flakes"
    ];
    trusted-users = [
      "root"
      "@wheel"
    ];
  };

  nix.gc = {
    automatic = true;
    dates = "weekly";
    options = "--delete-older-than 14d";
  };

  # ---------------------------------------------------------------------------
  # Headless / minimal
  # ---------------------------------------------------------------------------
  documentation.enable = lib.mkDefault false;
  services.resolved.enable = true;

  environment.systemPackages = with pkgs; [
    curl
    git
    htop
    jq
    tmux
    vim
  ];

  # ---------------------------------------------------------------------------
  # User + SSH
  # ---------------------------------------------------------------------------
  users.mutableUsers = false;

  users.groups.user.gid = 1000;
  users.users.user = {
    isNormalUser = true;
    uid = 1000;
    group = "user";
    home = "/home/user";
    createHome = true;
    extraGroups = [ "wheel" ];
    # Unused while OpenSSH is disabled (NetBird SSH authenticates via SSO).
    # Kept so `ssh` works again if OpenSSH is ever re-enabled.
    openssh.authorizedKeys.keyFiles = [ ../../keys/authorized_keys ];
  };

  security.sudo.wheelNeedsPassword = false;

  # /home/user is a bind mount from /persist/home/user; make sure the home
  # directory itself is owned by user after mounting.
  systemd.tmpfiles.rules = [
    "d /home/user 0750 user user -"
  ];

  # SSH is served by NetBird's embedded SSH server (enabled in
  # modules/netbird.nix), not by OpenSSH. OpenSSH is disabled so it does not
  # bind port 22; port 22 is exposed only on the NetBird interface (wt0) and
  # access is governed by NetBird ACLs + SSO.
  services.openssh.enable = false;

  # NetBird + service containers are configured through the modules above.
}
