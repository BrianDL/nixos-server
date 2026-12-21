{
  config,
  lib,
  pkgs,
  ...
}:

# Reusable service interface.
#
# Every entry in `server.services.<name>` becomes:
#   * a NixOS container `<name>` (systemd-nspawn) running podman
#   * a persistent folder /home/user/<name>/ on the host, bind-mounted into
#     the NixOS container at the same path
#   * a podman container started by systemd inside that NixOS container
#
# Container paths listed in `dataDirs` are mapped 1:1 from the service folder:
#   /etc/data  ->  /home/user/<name>/etc/data
#   /data      ->  /home/user/<name>/data
# and mounted into the podman container at the same path.
#
# `envFile` (default /home/user/<name>/service.env) is passed via `--env-file`.
#
# Ports use the podman syntax "HOST:CONTAINER" (e.g. "2222:22"). The host
# forwards HOST to the NixOS container, and podman forwards CONTAINER to the
# service. Ports are reachable through NetBird (trusted interface wt0) and,
# with `exposePublicly = true`, on all interfaces.

let
  inherit (lib)
    mkOption
    mkIf
    types
    ;

  cfg = config.server;
  hostStateVersion = config.system.stateVersion;

  parsePort =
    p:
    let
      protoParts = lib.splitString "/" p;
      proto = if lib.length protoParts > 1 then lib.elemAt protoParts 1 else "tcp";
      hostContainer = lib.splitString ":" (lib.head protoParts);
      hostPort = lib.toInt (lib.head hostContainer);
      containerPort =
        if lib.length hostContainer > 1 then lib.toInt (lib.elemAt hostContainer 1) else hostPort;
    in
    {
      inherit proto hostPort containerPort;
    };

  cleanDir = d: if d == "/" then "" else lib.removeSuffix "/" d;

  serviceType = types.submodule (
    { name, ... }:
    {
      options = {
        enable = mkOption {
          type = types.bool;
          default = true;
          description = "Enable this service.";
        };

        image = mkOption {
          type = types.str;
          default = "";
          example = "codeberg.org/forgejo/forgejo:17";
          description = "Upstream OCI image reference (used when imageDrv is null).";
        };

        imageDrv = mkOption {
          type = types.nullOr types.package;
          default = null;
          example = lib.literalExpression "self.lib.x86_64-linux.mkOciImage { name = \"myservice\"; contents = [ pkgs.curl ]; }";
          description = ''
            Nix-built OCI image (dockerTools tarball, e.g. from mkOciImage).
            When set, it is loaded with `podman load` and used instead of `image`.
          '';
        };

        imageName = mkOption {
          type = types.str;
          default = "${name}:latest";
          description = "Image name:tag to run after loading imageDrv (must match the name/tag given to mkOciImage).";
        };

        containerName = mkOption {
          type = types.str;
          default = name;
          description = "Name of the podman container inside the NixOS container.";
        };

        ports = mkOption {
          type = types.listOf types.str;
          default = [ ];
          example = [
            "3000:3000"
            "2222:22"
          ];
          description = ''
            Port mappings in podman syntax "HOST_PORT:CONTAINER_PORT[/proto]".
            A bare port ("8080") maps the same port on host and container.
          '';
        };

        dataDirs = mkOption {
          type = types.listOf types.str;
          default = [ ];
          example = [
            "/data"
            "/etc/ssh"
          ];
          description = ''
            Paths inside the podman container that are persisted at
            /home/user/<name><path> on the host and bind-mounted back to the
            same path inside the container.
          '';
        };

        envFile = mkOption {
          type = types.str;
          default = "/home/user/${name}/service.env";
          description = "Environment file passed to podman via --env-file (created empty on first boot if missing).";
        };

        extraEnv = mkOption {
          type = types.attrsOf types.str;
          default = { };
          example = {
            USER_UID = "1000";
          };
          description = "Extra environment variables passed with -e (override envFile values).";
        };

        extraArgs = mkOption {
          type = types.listOf types.str;
          default = [ ];
          example = [
            "--network=host"
          ];
          description = "Extra arguments appended to `podman run` before the image name.";
        };

        autoStart = mkOption {
          type = types.bool;
          default = true;
          description = "Start the NixOS container (and the service) automatically at boot.";
        };

        restart = mkOption {
          type = types.str;
          default = "always";
          description = "systemd Restart= policy for the podman service (always, on-failure, no, ...).";
        };

        restartSec = mkOption {
          type = types.int;
          default = 10;
          description = "systemd RestartSec= (seconds between restarts).";
        };

        exposePublicly = mkOption {
          type = types.bool;
          default = false;
          description = "Open the host ports in the firewall on all interfaces. Default: only reachable via NetBird (wt0).";
        };
      };
    }
  );

  # Enabled services, sorted by name, with a stable index for their container subnet.
  enabled = lib.filterAttrs (_: s: s.enable) cfg.services;
  names = lib.sort (a: b: a < b) (lib.attrNames enabled);
  items = lib.imap0 (i: name: {
    idx = i + 1;
    inherit name;
    svc = enabled.${name};
  }) names;

  mkTmpfiles =
    { name, svc, ... }:
    [
      "d /home/user/${name} 0750 user user -"
      "f ${svc.envFile} 0600 user user -"
    ]
    ++ map (d: "d /home/user/${name}${cleanDir d} 0750 user user -") svc.dataDirs;

  mkContainer =
    {
      idx,
      name,
      svc,
    }:
    let
      ports = map parsePort svc.ports;
    in
    lib.nameValuePair name {
      autoStart = svc.autoStart;
      privateNetwork = true;
      hostAddress = "10.233.${toString idx}.1";
      localAddress = "10.233.${toString idx}.2";
      forwardPorts = map (p: {
        protocol = p.proto;
        inherit (p) hostPort containerPort;
      }) ports;

      # The host service folder is visible inside the NixOS container at the same path.
      bindMounts."/home/user/${name}" = {
        hostPath = "/home/user/${name}";
        isReadOnly = false;
      };

      config =
        {
          config,
          pkgs,
          lib,
          ...
        }:
        let
          podman = lib.getExe config.virtualisation.podman.package;
          imageRef = if svc.imageDrv != null then svc.imageName else svc.image;

          runArgs = [
            "--cgroup-manager=cgroupfs"
            "run"
            "--rm"
            "--name"
            svc.containerName
            "--pull=${if svc.imageDrv != null then "never" else "missing"}"
            "--env-file"
            svc.envFile
          ]
          ++ lib.concatMap (e: [
            "-e"
            e
          ]) (lib.mapAttrsToList (k: v: "${k}=${v}") svc.extraEnv)
          ++ lib.concatMap (p: [
            "-p"
            p
          ]) svc.ports
          ++ lib.concatMap (d: [
            "-v"
            "/home/user/${name}${cleanDir d}:${d}"
          ]) svc.dataDirs
          ++ svc.extraArgs
          ++ [ imageRef ];
        in
        {
          system.stateVersion = hostStateVersion;
          networking.hostName = name;
          networking.firewall.enable = false;
          virtualisation.podman.enable = true;

          systemd.services."service-${name}" = {
            description = "Podman container for service '${name}'";
            wantedBy = [ "multi-user.target" ];
            after = [
              "local-fs.target"
              "network-online.target"
            ];
            wants = [ "network-online.target" ];
            path = [ config.virtualisation.podman.package ];
            script = ''
              set -eu
              ${lib.optionalString (svc.imageDrv != null) "${podman} load -q -i ${svc.imageDrv}"}
              exec ${podman} ${lib.escapeShellArgs runArgs}
            '';
            serviceConfig = {
              Type = "simple";
              Restart = svc.restart;
              RestartSec = svc.restartSec;
              TimeoutStopSec = 90;
            };
          };
        };
    };
in
{
  options.server = {
    externalInterface = mkOption {
      type = types.str;
      default = "eth0";
      description = "Host NIC used for outbound NAT of the service containers.";
    };

    services = mkOption {
      type = types.attrsOf serviceType;
      default = { };
      description = "Declarative podman services, each running in its own NixOS container.";
    };
  };

  config = mkIf (items != [ ]) {
    systemd.tmpfiles.rules = lib.concatMap mkTmpfiles items;

    containers = lib.listToAttrs (map mkContainer items);

    networking.firewall.allowedTCPPorts = lib.concatMap (
      item: lib.optionals item.svc.exposePublicly (map (p: p.hostPort) (map parsePort item.svc.ports))
    ) items;

    # Outbound internet for the containers (image pulls, etc.).
    networking.nat = {
      enable = true;
      externalInterface = lib.mkDefault cfg.externalInterface;
      internalIPs = [ "10.233.0.0/16" ];
    };

    assertions =
      map (item: {
        assertion = item.svc.image != "" || item.svc.imageDrv != null;
        message = "server.services.${item.name}: set either `image` or `imageDrv`.";
      }) items
      ++ lib.concatMap (
        item:
        map (d: {
          assertion = d != "/" && lib.hasPrefix "/" d;
          message = "server.services.${item.name}: dataDirs entries must be absolute container paths and not '/' (got '${d}').";
        }) item.svc.dataDirs
      ) items;
  };
}
