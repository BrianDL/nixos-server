{
  config,
  lib,
  pkgs,
  ...
}:

{
  imports = [
    ../../modules/stateless.nix
    ../../modules/netbird.nix
    ../../modules/service.nix
  ];

  # ---------------------------------------------------------------------------
  # Host identity / basics
  # ---------------------------------------------------------------------------
  system.stateVersion = "25.05";

  networking.hostName = lib.mkDefault "server";
  networking.useDHCP = lib.mkDefault true;

  # NIC name used for outbound NAT of the service containers.
  # Xen netfront interfaces are normally called eth0; override if `ip -br link` says otherwise.
  server.externalInterface = lib.mkDefault "eth0";

  time.timeZone = lib.mkDefault "UTC";

  # ---------------------------------------------------------------------------
  # Xen HVM guest
  # ---------------------------------------------------------------------------
  boot.loader.grub = {
    enable = true;
    device = lib.mkDefault "/dev/xvda";
    useOSProber = false;
  };

  boot.initrd.availableKernelModules = [
    "xen_blkfront"
    "xen_netfront"
    "xen_pcifront"
    "xenfs"
    "ext4"
    "sd_mod"
    "virtio_blk"
    "virtio_pci"
    "virtio_net"
  ];

  boot.kernelModules = [
    "xen_blkfront"
    "xen_netfront"
    "tun"
    "wireguard"
  ];

  # Serial console for Xen HVM (uncomment if you want kernel/systemd logs on the serial console):
  # boot.kernelParams = [ "console=tty0" "console=ttyS0,115200n8" ];

  # ---------------------------------------------------------------------------
  # Disks
  #
  # Default: classic persistent root on an ext4 partition labelled `nixos`.
  # `server.stateless.enable = true` (see modules/stateless.nix) switches to a
  # tmpfs root with a persistent /persist disk.
  # ---------------------------------------------------------------------------
  fileSystems."/" = lib.mkIf (!config.server.stateless.enable) {
    device = lib.mkDefault "/dev/disk/by-label/nixos";
    fsType = lib.mkDefault "ext4";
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
    # Public keys only (not secrets). Add your key(s) to keys/authorized_keys in this repo.
    openssh.authorizedKeys.keyFiles = [ ../../keys/authorized_keys ];
  };

  security.sudo.wheelNeedsPassword = false;

  services.openssh = {
    enable = true;
    settings = {
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      PermitRootLogin = "no";
    };
  };

  # NetBird + service containers are configured through the modules above.
}
