# Complete standalone NixOS configuration for the Qubes HVM (persistent ext4
# root). Copy to /etc/nixos/configuration.nix on the installed machine and run
# `nixos-rebuild switch`.
{ config, lib, pkgs, ... }:

{
  system.stateVersion = "26.11";
  networking.hostName = "server";

  # --- Qubes HVM boot: own GRUB (SeaBIOS/MBR), Xen PV drivers, hvc0 console --
  boot.loader.grub.enable = true;
  boot.loader.grub.device = "/dev/xvda";
  boot.loader.grub.efiSupport = false;
  boot.loader.grub.useOSProber = false;
  boot.loader.grub.configurationLimit = 5;
  boot.loader.timeout = 1;

  boot.initrd.kernelModules = [ "xen-blkfront" "xen-netfront" ];
  boot.initrd.availableKernelModules = [
    "xen-blkfront" "xen-netfront" "xen-pcifront" "xenfs"
    "ext4" "sd_mod" "ahci" "sr_mod"
  ];
  boot.kernelModules = [ "xen-blkfront" "xen-netfront" "tun" "wireguard" ];
  boot.kernelParams = [ "console=hvc0" "nomodeset" "random.trust_cpu=on" ];
  boot.blacklistedKernelModules = [ "xen_fbfront" "bochs_drm" ];
  systemd.services."serial-getty@hvc0".enable = true;
  services.xserver.enable = false;

  # --- Disks: persistent ext4 root on xvda2, /boot on xvda1 ------------------
  fileSystems."/" = {
    device = "/dev/disk/by-label/nixos";
    fsType = "ext4";
  };
  fileSystems."/boot" = {
    device = "/dev/disk/by-label/boot";
    fsType = "ext4";
    neededForBoot = true;
  };
  swapDevices = [ ];

  # --- Qubes static networking (eth0 = Xen netfront) ------------------------
  networking.useDHCP = false;
  networking.usePredictableInterfaceNames = false;
  networking.interfaces.eth0.ipv4.addresses = [
    { address = "10.137.0.6"; prefixLength = 32; }
  ];
  networking.defaultGateway = { address = "10.138.11.162"; interface = "eth0"; };
  networking.nameservers = [ "10.139.1.1" "10.139.1.2" ];
  networking.firewall.checkReversePath = "loose";
  networking.localCommands = ''
    ip link set eth0 up
    ip route replace 10.138.11.162 dev eth0 scope link
    ip route replace default via 10.138.11.162 dev eth0 onlink
  '';

  # --- Nix / flakes / packages ----------------------------------------------
  nix.settings = {
    experimental-features = [ "nix-command" "flakes" ];
    trusted-users = [ "root" "@wheel" ];
  };
  nix.gc = {
    automatic = true;
    dates = "weekly";
    options = "--delete-older-than 14d";
  };
  environment.systemPackages = with pkgs; [
    curl git htop jq tmux vim
  ];
  documentation.enable = false;

  # --- Users / SSH -----------------------------------------------------------
  users.mutableUsers = false;
  users.groups.user.gid = 1000;
  users.users.root.initialPassword = "nixos";
  users.users.user = {
    isNormalUser = true;
    uid = 1000;
    group = "user";
    home = "/home/user";
    createHome = true;
    extraGroups = [ "wheel" ];
    initialPassword = "nixos";
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIC2gArtet9W7D1ryyAfutlyhyAqsflugt6O/C6zWxo4P acid@example.com"
    ];
  };
  security.sudo.wheelNeedsPassword = false;
  services.openssh = {
    enable = true;
    openFirewall = true;
    settings = {
      PasswordAuthentication = true;
      PermitRootLogin = "no";
    };
  };

  # --- NetBird (host-level; enroll with: sudo netbird up --setup-key <KEY>) --
  services.netbird.enable = true;
  services.netbird.ui.enable = false;
  networking.firewall.interfaces.wt0.allowedTCPPorts = [ 22 ];
}
