{
  config,
  lib,
  pkgs,
  ...
}:

# Reusable service interface: `services.server.<name>`.
#
# Every enabled entry becomes:
#   * a NixOS container `<name>` (systemd-nspawn, ephemeral tmpfs rootfs,
#     private veth 10.233.<index>.1/24 <-> 10.233.<index>.2/24)
#   * a persistent folder /home/user/<name>/ bind-mounted into the container
#     at the same path
#   * one Podman container (virtualisation.oci-containers, `--network=host`
#     inside the NixOS container) managed by `podman-<name>.service`
#
# Mount rule: a container path P maps exactly to /home/user/<name>P, e.g.
#   /data     -> /home/user/forgejo/data
#   /etc/ssh  -> /home/user/forgejo/etc/ssh
#
# `envFile` (default /home/user/<name>/service.env, created empty 0600 on
# first boot) is passed to Podman via `--env-file` (environmentFiles).
#
# Host ports are published via `containers.<name>.forwardPorts`; inside the
# NixOS container the Podman container shares the network namespace, so the
# service binds directly on the container's eth0 (no Podman -p needed).
# Ports are opened in the host firewall on the NetBird interface only, unless
# `exposePublicly = true`.

let
  inherit (lib)
    mkOption
    mkEnableOption
    mkIf
    types
    ;

  cfg = config.services.server;

  hostStateVersion = config.system.stateVersion;
  hostDns = config.server.qubes.nameservers;
  netbirdInterface = config.server.netbird.interface;

  mountsLib = import ../lib/mounts.nix { inherit lib; };

  serviceType = types.submodule (
    { name, config, ... }:
    {
      options = {
        enable = mkEnableOption "service ${name}";

        index = mkOption {
          type = types.ints.positive;
          default = 1;
          description = ''
            Unique positive integer per host; selects the container subnet
            10.233.<index>.0/24 (1=forgejo, 2=wmill, 3=beeper, 4=t3).
          '';
        };

        image = mkOption {
          type = types.str;
          default = "";
          example = "codeberg.org/forgejo/forgejo:17";
          description = ''
            OCI image reference passed to `podman run` (name:tag or digest).
            When imageFile/imageStream is used this must match the image's
            name:tag contained in the archive/stream.
          '';
        };

        imageFile = mkOption {
          type = types.nullOr types.package;
          default = null;
          example = lib.literalExpression "self.lib.x86_64-linux.mkOciImage { name = \"myservice\"; contents = [ pkgs.curl ]; }";
          description = ''
            Docker-archive tarball loaded with `podman load -i` before start
            (e.g. from mkOciImage / dockerTools.buildLayeredImage).
          '';
        };

        imageStream = mkOption {
          type = types.nullOr types.package;
          default = null;
          example = lib.literalExpression "pkgs.dockerTools.streamLayeredImage { ... }";
          description = ''
            Executable streaming an image tar to stdout (e.g.
            dockerTools.streamLayeredImage); loaded with `<imageStream> | podman load`.
          '';
        };

        mounts = mkOption {
          type = types.listOf (
            types.either types.str (
              types.submodule {
                options = {
                  path = mkOption { type = types.str; };
                  readOnly = mkOption {
                    type = types.bool;
                    default = false;
                  };
                };
              }
            )
          );
          default = [ ];
          example = [
            "/data"
            {
              path = "/etc/ssh";
              readOnly = false;
            }
          ];
          description = ''
            Paths inside the Podman container that are persisted at
            /home/user/<name><path> on the host and bind-mounted back to the
            same path inside the container.
          '';
        };

        ports = mkOption {
          type = types.listOf (
            types.submodule {
              options = {
                host = mkOption { type = types.port; };
                container = mkOption { type = types.port; };
                protocol = mkOption {
                  type = types.enum [
                    "tcp"
                    "udp"
                  ];
                  default = "tcp";
                };
              };
            }
          );
          default = [ ];
          example = [
            {
              host = 3000;
              container = 3000;
            }
            {
              host = 2222;
              container = 22;
            }
          ];
          description = ''
            Host -> NixOS-container port forwarding (outer forwardPorts) and
            host firewall openings. The service inside the Podman container
            must listen on `container` (Podman shares the NixOS container netns).
          '';
        };

        envFile = mkOption {
          type = types.str;
          default = "${mountsLib.serviceDir name}/service.env";
          description = ''
            Environment file passed to Podman via `--env-file` (created empty,
            0600, on first boot if missing). Must be an absolute path outside
            the Nix store; do not use a Nix path literal.
          '';
        };

        environment = mkOption {
          type = types.attrsOf types.str;
          default = { };
          example = {
            USER_UID = "1000";
            USER_GID = "1000";
          };
          description = "Non-secret static environment passed to Podman with -e (overrides envFile).";
        };

        user = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = "Podman `--user` (null = image default).";
        };

        cmd = mkOption {
          type = types.listOf types.str;
          default = [ ];
          description = "Arguments appended to the image entrypoint (podman run ... image <cmd>).";
        };

        extraOptions = mkOption {
          type = types.listOf types.str;
          default = [ ];
          description = "Extra arguments passed to `podman run`.";
        };

        autoStart = mkOption {
          type = types.bool;
          default = true;
          description = "Start the NixOS container (and the service) automatically at boot.";
        };

        exposePublicly = mkOption {
          type = types.bool;
          default = false;
          description = "Open the host ports in the firewall on all interfaces. Default: only on the NetBird interface.";
        };

        dataUser = mkOption {
          type = types.str;
          default = "user";
          description = "Owner of the service directory and persistent mounts.";
        };

        dataGroup = mkOption {
          type = types.str;
          default = "user";
          description = "Group of the service directory and persistent mounts.";
        };

        hostAddress = mkOption {
          type = types.str;
          default = "10.233.${toString config.index}.1/24";
          description = "Host side of the container veth pair.";
        };

        localAddress = mkOption {
          type = types.str;
          default = "10.233.${toString config.index}.2/24";
          description = "Container eth0 address.";
        };
      };
    }
  );

  enabled = lib.filterAttrs (_: s: s.enable) cfg;
  items = lib.mapAttrsToList (name: svc: { inherit name svc; }) enabled;

  mkTmpfiles =
    { name, svc, ... }:
    [
      "d ${mountsLib.serviceDir name} 0755 ${svc.dataUser} ${svc.dataGroup} -"
      "f ${svc.envFile} 0600 ${svc.dataUser} ${svc.dataGroup} -"
    ]
    ++ mountsLib.toTmpfiles name svc.dataUser svc.dataGroup svc.mounts;

  mkContainer =
    { name, svc, ... }:
    lib.nameValuePair name {
      autoStart = svc.autoStart;
      ephemeral = true;
      privateNetwork = true;
      inherit (svc) hostAddress localAddress;
      forwardPorts = map (p: {
        inherit (p) protocol;
        hostPort = p.host;
        containerPort = p.container;
      }) svc.ports;

      # The host service folder is visible inside the NixOS container at the same path.
      bindMounts."${mountsLib.serviceDir name}" = {
        hostPath = mountsLib.serviceDir name;
        isReadOnly = false;
      };

      # NixOS containers run with DevicePolicy=closed; rootful Podman inside
      # needs the standard device nodes (plus tun/fuse for common tooling).
      allowedDevices = [
        {
          node = "/dev/null";
          modifier = "rwm";
        }
        {
          node = "/dev/zero";
          modifier = "rwm";
        }
        {
          node = "/dev/full";
          modifier = "rwm";
        }
        {
          node = "/dev/random";
          modifier = "rwm";
        }
        {
          node = "/dev/urandom";
          modifier = "rwm";
        }
        {
          node = "/dev/tty";
          modifier = "rwm";
        }
        {
          node = "/dev/net/tun";
          modifier = "rwm";
        }
        {
          node = "/dev/fuse";
          modifier = "rwm";
        }
      ];

      specialArgs = {
        hostPkgs = pkgs;
        hostStateVersion = hostStateVersion;
      };

      config =
        {
          config,
          lib,
          pkgs,
          hostPkgs,
          hostStateVersion,
          ...
        }:
        {
          nixpkgs.pkgs = hostPkgs;
          system.stateVersion = hostStateVersion;
          networking.hostName = name;

          # Do not inherit the host's resolv.conf (resolved stub / NetBird
          # resolver); run resolved inside the container with Qubes DNS.
          networking.useHostResolvConf = false;
          networking.nameservers = hostDns;
          services.resolved.enable = true;
          services.resolved.fallbackDns = hostDns;

          networking.firewall.enable = false;
          virtualisation.podman.enable = true;

          virtualisation.oci-containers.containers.${name} = {
            inherit (svc)
              image
              imageFile
              imageStream
              environment
              user
              cmd
              extraOptions
              ;
            volumes = mountsLib.toVolumes name svc.mounts;
            environmentFiles = [ svc.envFile ];
            # Share the NixOS container netns; the service listens directly on
            # the container's eth0 and outer forwardPorts publish it.
            networks = [ "host" ];
            pull = if svc.imageFile != null || svc.imageStream != null then "never" else "missing";
            autoStart = true;
          };
        };
    };
in
{
  options.services.server = mkOption {
    type = types.attrsOf serviceType;
    default = { };
    description = "Declarative NixOS-container + Podman service definitions.";
  };

  config = mkIf (items != [ ]) {
    assertions = [
      {
        assertion =
          builtins.length (map (item: item.svc.index) items)
          == builtins.length (lib.unique (map (item: item.svc.index) items));
        message = "services.server.<name>.index must be unique (it selects the 10.233.<index>.0/24 subnet).";
      }
    ]
    ++ lib.concatMap (
      item:
      [
        {
          assertion = item.svc.image != "";
          message = "services.server.${item.name}: `image` must be set (name:tag to run, also for imageFile/imageStream).";
        }
        {
          assertion = !(item.svc.imageFile != null && item.svc.imageStream != null);
          message = "services.server.${item.name}: set at most one of imageFile/imageStream.";
        }
        {
          assertion = lib.hasPrefix "/" item.svc.envFile;
          message = "services.server.${item.name}: envFile must be an absolute path string (got '${item.svc.envFile}').";
        }
      ]
      ++ map (m: {
        assertion =
          let
            p = mountsLib.mountPath m;
          in
          p != "/" && lib.hasPrefix "/" p;
        message = "services.server.${item.name}: mounts paths must be absolute container paths and not '/'.";
      }) item.svc.mounts
    ) items;

    systemd.tmpfiles.rules = lib.concatMap mkTmpfiles items;

    containers = lib.listToAttrs (map mkContainer items);

    # Outbound internet / NetBird peers for containers. externalInterface is
    # intentionally left null: masquerade on every egress (eth0 and wt0) so
    # containers can reach NetBird peers too; this still rewrites container
    # source addresses to the qube IP on eth0 (Qubes antispoof).
    networking.nat = {
      enable = true;
      internalInterfaces = if config.networking.nftables.enable then [ "ve-*" ] else [ "ve-+" ];
      internalIPs = [ "10.233.0.0/16" ];
    };

    # Publish service ports on the NetBird interface only, plus SSH (22).
    networking.firewall.interfaces.${netbirdInterface} = {
      allowedTCPPorts = lib.unique (
        [ 22 ]
        ++ lib.concatMap (item: map (p: p.host) (lib.filter (p: p.protocol == "tcp") item.svc.ports)) items
      );
      allowedUDPPorts = lib.unique (
        lib.concatMap (item: map (p: p.host) (lib.filter (p: p.protocol == "udp") item.svc.ports)) items
      );
    };

    networking.firewall.allowedTCPPorts = lib.concatMap (
      item:
      lib.optionals item.svc.exposePublicly (
        map (p: p.host) (lib.filter (p: p.protocol == "tcp") item.svc.ports)
      )
    ) items;
    networking.firewall.allowedUDPPorts = lib.concatMap (
      item:
      lib.optionals item.svc.exposePublicly (
        map (p: p.host) (lib.filter (p: p.protocol == "udp") item.svc.ports)
      )
    ) items;

    # systemd-nspawn forwardPorts DNAT on all host interfaces. Unless a service
    # opts into exposePublicly, only allow new inbound connections to the
    # container subnet from the NetBird interface (blocks exposure on eth0 /
    # other Qubes interfaces; established outbound replies still pass).
    networking.firewall.extraCommands = lib.mkIf (!(lib.any (item: item.svc.exposePublicly) items)) ''
      iptables -w -A FORWARD -d 10.233.0.0/16 -i ${netbirdInterface} -j ACCEPT
      iptables -w -A FORWARD -d 10.233.0.0/16 ! -i ${netbirdInterface} -m conntrack --ctstate NEW -j DROP
    '';
  };
}
