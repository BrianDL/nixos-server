# Forgejo (git forge) as a Podman container inside a NixOS container.
#
# Persistent data (all under /home/user/forgejo on the host):
#   /home/user/forgejo/data     -> /data      in the Podman container
#   /home/user/forgejo/etc/ssh  -> /etc/ssh   in the Podman container
#   /home/user/forgejo/service.env  loaded via --env-file
#
# Ports (host -> NixOS container -> Podman host-netns):
#   3000 -> 3000 HTTP
#   2222 -> 22   SSH (clone URL ssh://git@<host>:2222/...)
#
# First-boot notes: services/forgejo/README.md

{ lib, ... }:

{
  services.server.forgejo = {
    enable = lib.mkDefault true;
    index = lib.mkDefault 1;

    # Upstream Forgejo image. Bump the tag to upgrade (read release notes first).
    # Pin a minor tag or digest for reproducibility; alternative: build an image
    # with imageFile/imageStream and set image to the matching name:tag.
    image = lib.mkDefault "codeberg.org/forgejo/forgejo:17";

    ports = lib.mkDefault [
      {
        host = 3000;
        container = 3000;
        protocol = "tcp";
      }
      {
        host = 2222;
        container = 22;
        protocol = "tcp";
      }
    ];

    mounts = lib.mkDefault [
      "/data"
      "/etc/ssh"
    ];

    # Plumbing env vars (fixed with -e, override service.env). Anything
    # host-specific (DOMAIN, ROOT_URL, ...) goes into service.env instead.
    environment = {
      USER_UID = "1000";
      USER_GID = "1000";
      FORGEJO__server__START_SSH_SERVER = "true";
      FORGEJO__server__SSH_PORT = "2222";
      FORGEJO__server__SSH_LISTEN_PORT = "22";
    };

    autoStart = lib.mkDefault true;
  };
}
