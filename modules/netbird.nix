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
    services.netbird.ui.enable = false;
    services.netbird.clients.default = {
      interface = cfg.interface;
      hardened = false;
      openFirewall = true;
      # Embedded NetBird SSH server replaces OpenSSH (which is disabled in the
      # host config). Auth is NetBird SSO/JWT, not SSH keys.
      config = {
        ServerSSHAllowed = true;
        EnableSSHRoot = true;
        EnableSSHSFTP = true;
      };
    };

    # Do NOT trust the whole wt0 interface: only explicit ports are exposed
    # (SSH here, service ports in modules/service.nix). NetBird ACLs remain
    # the outer access control.
    networking.firewall.interfaces.${cfg.interface}.allowedTCPPorts = [ 22 ];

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
          # Use the module's wrapper: it sets NB_DAEMON_ADDR/NB_STATE_DIR/NB_CONFIG
          # so the CLI talks to the daemon with the persisted state directory.
          netbird = lib.getExe config.services.netbird.clients.default.wrapper;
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
