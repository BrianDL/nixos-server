# Forgejo service notes

Defined in `services/forgejo.nix`, deployed with the `server` config:

```sh
sudo nixos-rebuild switch --flake .#server
```

## Layout

| Host path | Container path | Purpose |
| --- | --- | --- |
| `/home/user/forgejo/data` | `/data` | repositories, sqlite DB, LFS, config (`gitea/conf/app.ini`) |
| `/home/user/forgejo/etc/ssh` | `/etc/ssh` | Forgejo SSH host keys |
| `/home/user/forgejo/service.env` | env file | environment overrides (0600, created empty on first boot) |

Ports: host `3000` -> container `3000` (HTTP), host `2222` -> container `22`
(Forgejo built-in SSH server).

## First boot

1. Make sure the host is enrolled in NetBird and note its NetBird IP
   (`netbird status`, e.g. `100.64.0.10`) or MagicDNS name.
2. Open `http://<netbird-ip>:3000/`.
3. Complete the initial configuration if the install page appears (the SQLite
   database and `/data` paths are already set up by the image defaults).
4. Register the first account — it becomes the administrator.

The podman container starts on boot via `service-forgejo.service` inside the
NixOS container `forgejo`. Check it:

```sh
sudo nixos-container status forgejo
sudo nixos-container run forgejo -- podman ps
journalctl -M forgejo -u service-forgejo -f
```

## Hostname and clone URLs

The Forgejo image reads config from `FORGEJO__<section>__<KEY>` environment
variables. Put host-specific values in `/home/user/forgejo/service.env`
(created on first deploy; owned by `user`, mode 0600):

```sh
# /home/user/forgejo/service.env
FORGEJO__server__DOMAIN=<netbird-hostname-or-ip>
FORGEJO__server__ROOT_URL=http://<netbird-hostname-or-ip>:3000/
FORGEJO__server__SSH_DOMAIN=<netbird-hostname-or-ip>
# Optional: disable open registration after creating your admin account
# FORGEJO__service__DISABLE_REGISTRATION=true
# Optional: mail / SMTP
# FORGEJO__mailer__ENABLED=true
# FORGEJO__mailer__HOST=...
```

`FORGEJO__server__SSH_PORT=2222` and `FORGEJO__server__SSH_LISTEN_PORT=22` are
set by the NixOS module (passed with `-e`, so they override `service.env`).
They make Forgejo advertise port `2222` in clone URLs while listening on port
`22` inside the container (host port `2222` maps to container port `22`).

Apply changes:

```sh
sudo nixos-container run forgejo -- systemctl restart service-forgejo
```

(The values can also be changed later in the web UI: Site Administration ->
Configuration, which writes `/home/user/forgejo/data/gitea/conf/app.ini`.)

Clone URLs then look like:

```
HTTP: http://<host>:3000/<user>/<repo>.git
SSH:  ssh://git@<host>:2222/<user>/<repo>.git
```

## Access via NetBird

Only the NetBird interface (`wt0`) is trusted by the host firewall, so use the
host's NetBird IP or MagicDNS name:

- Web: `http://<netbird-ip>:3000/`
- SSH: `ssh -p 2222 git@<netbird-ip>` (the `git` user is handled by Forgejo's
  built-in SSH server; your personal SSH key is added in Forgejo's UI)
- For SSH over NetBird the peer needs to be in the same NetBird network; no
  public port needs to be opened. To expose Forgejo publicly instead, set
  `exposePublicly = true;` on `server.services.forgejo`.

## SSH host keys

Forgejo's SSH host keys live in `/home/user/forgejo/etc/ssh` so they survive
container restarts and reboots. Clients will warn if this folder is deleted
and the keys are regenerated.

## Backup

Everything Forgejo needs is in `/home/user/forgejo/data` (plus
`/home/user/forgejo/etc/ssh` for SSH host keys). Stop the service or use
Forgejo's dump command for a consistent backup:

```sh
# stop the service for a cold copy (or use Forgejo's dump in the web UI/admin CLI)
sudo nixos-container run forgejo -- systemctl stop service-forgejo
sudo tar -C /home/user/forgejo -czf forgejo-backup-$(date +%F).tar.gz data etc/ssh
sudo nixos-container run forgejo -- systemctl start service-forgejo
```

## Upgrading

Bump `image` in `services/forgejo.nix` (e.g. `codeberg.org/forgejo/forgejo:17`
-> `:18` after reading the release notes), then
`sudo nixos-rebuild switch --flake .#server`. The service restarts and podman
pulls the new image (`--pull=missing`).

## Using a nix-built image instead

If you prefer an image built by Nix (e.g. Forgejo from nixpkgs), set in
`services/forgejo.nix`:

```nix
# at the top of services/forgejo.nix: { lib, pkgs, self, ... }:
imageDrv = self.lib.x86_64-linux.mkOciImage {
  name = "forgejo";
  tag = "latest";
  contents = [ pkgs.forgejo pkgs.bash pkgs.coreutils pkgs.git pkgs.openssh ];
  config = {
    Entrypoint = [ "/bin/forgejo" ];
    Cmd = [ "web" ];
  };
};
imageName = "forgejo:latest";
```

The module then runs `podman load -q -i <imageDrv>` before `podman run
--pull=never forgejo:latest`.
