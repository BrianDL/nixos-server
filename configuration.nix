# Standalone bootstrap configuration for a normal (persistent-root) NixOS
# install of the Qubes HVM. Copy to /mnt/etc/nixos/configuration.nix in the
# live ISO, after `nixos-generate-config --root /mnt` (which creates
# hardware-configuration.nix next to it).
{ pkgs, ... }: {
  imports = [ ./hardware-configuration.nix ];
  system.stateVersion = "26.11";

  # Qubes HVM: own kernel/GRUB (SeaBIOS/MBR), Xen PV drivers in initrd,
  # serial console on hvc0.
  boot.loader.grub.enable = true;
  boot.loader.grub.device = "/dev/xvda";
  boot.initrd.kernelModules = [ "xen-blkfront" "xen-netfront" ];
  boot.kernelParams = [ "console=hvc0" ];
  systemd.services."serial-getty@hvc0".enable = true;

  # Qubes static networking (enX0 = Xen netfront; /32 + gateway from qvm-ls -n).
  networking.useDHCP = false;
  networking.interfaces.enX0.ipv4.addresses = [ { address = "10.137.0.6"; prefixLength = 32; } ];
  networking.defaultGateway = { address = "10.138.11.162"; interface = "enX0"; };
  networking.nameservers = [ "10.139.1.1" "10.139.1.2" ];

  # Bootstrap login (console): root / nixos
  users.users.root.initialPassword = "nixos";

  nix.settings.experimental-features = [ "nix-command" "flakes" ];
  environment.systemPackages = [ pkgs.git pkgs.curl ];
}
