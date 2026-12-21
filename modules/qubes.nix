{ config, lib, ... }:

# Qubes OS 4.x HVM StandaloneVM guest configuration.
#
# Qubes HVM guests boot with SeaBIOS + their own kernel/GRUB on root.img
# (`qvm-prefs <vm> kernel ''`, `virt_mode hvm`), use Xen PV block/net
# frontends, get a static /32 IP + gateway + DNS from the netvm (no DHCP for
# the PV netfront), and use the Xen PV console hvc0 (not ttyS0).
#
# See docs/qubes-review.md for the full rationale and dom0 setup.

let
  cfg = config.server.qubes;
in
{
  options.server.externalInterface = lib.mkOption {
    type = lib.types.str;
    default = "eth0";
    description = "Guest NIC name (Xen netfront is normally eth0). Used for the Qubes static network config.";
  };

  options.server.qubes = {
    enable = lib.mkEnableOption "Qubes OS HVM guest support (networking, Xen drivers, hvc0 console)";

    ip = lib.mkOption {
      type = lib.types.str;
      default = "10.137.0.50";
      example = "10.137.0.50";
      description = ''
        Static IPv4 address assigned by Qubes to this qube (`qvm-ls -n <vm>`).
        Configured as a /32; the gateway may be outside this address' subnet.
      '';
    };

    gateway = lib.mkOption {
      type = lib.types.str;
      default = "10.138.10.1";
      example = "10.138.10.87";
      description = ''
        Qubes netvm gateway for this qube (`qvm-ls -n <vm>` GATEWAY column).
        Not necessarily 10.137.x.1; use the value Qubes assigned.
      '';
    };

    nameservers = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "10.139.1.1"
        "10.139.1.2"
      ];
      description = ''
        DNS servers. Qubes' virtual DNS (10.139.1.1/2) is mandatory before
        NetBird enrollment because there is no DHCP-provided resolver.
        Also used as the upstream DNS inside service containers.
      '';
    };

    interface = lib.mkOption {
      type = lib.types.str;
      default = config.server.externalInterface;
      defaultText = lib.literalExpression "config.server.externalInterface";
      description = "Guest network interface (Xen netfront is normally eth0).";
    };
  };

  config = lib.mkIf cfg.enable {
    # --- Networking (no DHCP on the Qubes PV netfront) ---------------------
    networking.useDHCP = lib.mkForce false;
    networking.usePredictableInterfaceNames = lib.mkDefault false;
    networking.interfaces.${cfg.interface}.ipv4.addresses = [
      {
        address = cfg.ip;
        prefixLength = 32;
      }
    ];
    networking.defaultGateway = {
      address = cfg.gateway;
      interface = cfg.interface;
    };
    networking.nameservers = cfg.nameservers;
    services.resolved.enable = true;

    # --- Xen HVM kernel / initrd / console ---------------------------------
    # xen-blkfront/xen-netfront MUST be loaded explicitly in the initrd with
    # hyphenated module names to find /dev/xvda, /dev/xvdb before stage 2.
    boot.initrd.kernelModules = [
      "xen-blkfront"
      "xen-netfront"
    ];
    boot.kernelModules = [
      "xen-blkfront"
      "xen-netfront"
      "xenfs"
    ];
    boot.kernelParams = [
      "console=hvc0"
      "nomodeset"
      "random.trust_cpu=on"
    ];
    boot.blacklistedKernelModules = [
      "xen_fbfront"
      "bochs_drm"
    ];

    # Xen PV console (serial output in dom0 /var/log/xen/console/guest-<vm>.log).
    systemd.services."serial-getty@hvc0".enable = true;

    # --- Bootloader (SeaBIOS + MBR on root.img) ----------------------------
    boot.loader.grub = {
      enable = true;
      device = lib.mkForce "/dev/xvda";
      efiSupport = false;
      useOSProber = false;
      configurationLimit = 5;
    };
    boot.loader.timeout = lib.mkDefault 1;

    # NetBird + container NAT: asymmetric routes via wt0/eth0.
    networking.firewall.checkReversePath = lib.mkDefault "loose";
  };
}
