# Forgejo (git forge) as a podman container inside a NixOS container.
#
# Persistent data (all under /home/user/forgejo on the host):
#   /home/user/forgejo/data     -> /data      in the podman container
#   /home/user/forgejo/etc/ssh  -> /etc/ssh   in the podman container
#   /home/user/forgejo/service.env  loaded via --env-file
#
# Ports:
#   3000 -> HTTP (host 3000)
#   22   -> SSH  (host 2222, so the clone URL is ssh://git@<host>:2222/...)
#
# First-boot notes: services/forgejo/README.md

{ lib, ... }:

{
  server.services.forgejo = {
    enable = lib.mkDefault true;

    # Upstream Forgejo image. Bump the tag to upgrade (read release notes first).
    # Alternative: build an image with `imageDrv` and set `imageName` accordingly.
    image = lib.mkDefault "codeberg.org/forgejo/forgejo:17";

    ports = lib.mkDefault [
      "3000:3000"
      "2222:22"
    ];

    dataDirs = lib.mkDefault [
      "/data"
      "/etc/ssh"
    ];

    # Plumbing env vars (fixed with -e, override service.env). Anything
    # host-specific (DOMAIN, ROOT_URL, ...) goes into service.env instead.
    extraEnv = {
      USER_UID = "1000";
      USER_GID = "1000";
      FORGEJO__server__START_SSH_SERVER = "true";
      FORGEJO__server__SSH_PORT = "2222";
      FORGEJO__server__SSH_LISTEN_PORT = "22";
    };

    autoStart = lib.mkDefault true;
    restart = lib.mkDefault "always";
    restartSec = lib.mkDefault 10;
  };
}
