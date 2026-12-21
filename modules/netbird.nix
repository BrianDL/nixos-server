{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.server.netbird;
in
{
  options.server.netbird = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Enable the host-level NetBird client.";
    };

    interface = lib.mkOption {
      type = lib.types.str;
      default = "wt0";
      description = "NetBird WireGuard interface name (max 15 chars).";
    };

    setupKeyFile = lib.mkOption {
      type = lib.types.str;
      default = "/home/user/netbird/setup-key";
      description = ''
        Path to a file containing a NetBird setup key (placeholder, NOT committed).
        If the file exists, the host enrolls automatically on first boot.
        Delete or empty the file after enrollment.
      '';
    };

    managementUrl = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "https://netbird.example.com";
      description = "Management URL for self-hosted NetBird. Null uses the NetBird cloud default.";
    };

    autoEnroll = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Run `netbird up --setup-key ...` on boot when setupKeyFile exists and the host is not enrolled yet.";
    };
  };

  config = lib.mkIf cfg.enable {
    services.netbird.enable = true;
    services.netbird.clients.default.interface = cfg.interface;

    # Persistent NetBird config lives in /var/lib/netbird (on /persist in stateless mode).
    networking.firewall.trustedInterfaces = [ cfg.interface ];

    boot.kernelModules = [
      "tun"
      "wireguard"
    ];

    # /home/user/netbird/ is created on the persistent home; put the setup key
    # (one line, 0600, owned by user) in /home/user/netbird/setup-key.
    systemd.tmpfiles.rules = [
      "d /home/user/netbird 0700 user user -"
    ];

    systemd.services.netbird-enroll = lib.mkIf cfg.autoEnroll {
      description = "Enroll this host in NetBird (first boot, uses setup key file if present)";
      after = [
        "netbird.service"
        "network-online.target"
      ];
      wants = [
        "netbird.service"
        "network-online.target"
      ];
      wantedBy = [ "multi-user.target" ];
      unitConfig.ConditionPathExists = cfg.setupKeyFile;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script =
        let
          netbird = lib.getExe pkgs.netbird;
          mgmtFlag = lib.optionalString (
            cfg.managementUrl != null
          ) "--management-url ${lib.escapeShellArg cfg.managementUrl}";
        in
        ''
          set -eu
          if ${netbird} status 2>/dev/null | grep -q "NetBird IP"; then
            echo "NetBird is already enrolled"
            exit 0
          fi
          key="$(tr -d '[:space:]' < ${lib.escapeShellArg cfg.setupKeyFile})"
          if [ -z "$key" ]; then
            echo "setup key file is empty, skipping auto-enrollment"
            exit 0
          fi
          ${netbird} up --setup-key "$key" ${mgmtFlag}
        '';
    };
  };
}
