# nixos-server

Headless NixOS server running on a Xen HVM guest, reachable through NetBird
(host-level client), running each application as a **podman container inside its
own NixOS container** with persistent data under `/home/user/<service>/`.

```
flake.nix                     nixosConfigurations: server-base (step 1), server (+forgejo)
hosts/server/default.nix      host config: Xen HVM, grub, SSH, user, Nix
modules/stateless.nix         optional tmpfs root + persistent /persist disk
modules/netbird.nix           host-level NetBird + first-boot enrollment
modules/service.nix           reusable service interface (NixOS container + podman)
services/forgejo.nix          Forgejo service definition
services/forgejo/README.md    Forgejo first-boot notes
lib/oci.nix                   mkOciImage helper (dockerTools) for nix-built images
keys/authorized_keys          your SSH public key(s) (NOT secrets, but edit this)
```

## Before you deploy

1. Add your SSH public key(s) to `keys/authorized_keys` (one per line).
2. Check the disk device in `hosts/server/default.nix`: `boot.loader.grub.device`
   defaults to `/dev/xvda`, and the root filesystem is
   `/dev/disk/by-label/nixos` (ext4). Adjust if your HVM differs.
3. (Only if your NIC is not `eth0`): set `server.externalInterface = "enX0";`
   in `hosts/server/default.nix` (check with `ip -br link`). It is used for
   outbound NAT of the service containers.

No secrets are committed to this repo. Secrets live only on the host (see
[Secrets](#secrets)).

---

## Step 0 — create the NixOS HVM (you do this)

Create a Xen HVM guest with a disk (e.g. 20 GB) attached as `/dev/xvda`.
The config assumes a normal BIOS/GRUB boot (`boot.loader.grub.device =
"/dev/xvda"`).

Recommended partitioning for `/dev/xvda` (BIOS + GPT):

```sh
sgdisk -n1:0:+1M   -t1:ef02 -c1:bios_grub /dev/xvda
sgdisk -n2:0:+1G   -t2:8300 -c2:boot      /dev/xvda
sgdisk -n3:0:0     -t3:8300 -c3:nixos     /dev/xvda
mkfs.ext4 -L boot /dev/xvda2
mkfs.ext4 -L nixos /dev/xvda3
```

A single ext4 partition labelled `nixos` (no separate `/boot`) also works for
the default persistent-root mode.

Install NixOS onto it with any method you like (NixOS minimal ISO +
`nixos-install`, `nixos-anywhere`, provider image, ...), making sure the
installed system has flakes enabled and SSH access for `user`. The simplest path:
boot the NixOS minimal ISO, then:

```sh
# in the ISO:
mount /dev/disk/by-label/nixos /mnt
mkdir -p /mnt/boot && mount /dev/disk/by-label/boot /mnt/boot
nix-shell -p git
git clone <this repo> /mnt/etc/nixos-config   # or copy it over
nixos-install --flake /mnt/etc/nixos-config#server-base --no-root-passwd
```

(`server-base` = step 1 config. `user` gets no password; access is SSH-key only,
so make sure `keys/authorized_keys` contains your key.)

---

## Step 1 — deploy headless host + NetBird (`server-base`)

On the host (or via `nixos-rebuild --target-host`):

```sh
sudo nixos-rebuild switch --flake .#server-base
```

What you get:

- headless NixOS (no X11/desktop, minimal packages), grub on `/dev/xvda`,
  flakes enabled, weekly Nix GC
- single user `user` (uid 1000, home `/home/user`, passwordless sudo)
- OpenSSH with key-only auth (port 22), `keys/authorized_keys`
- host-level NetBird (`services.netbird`, interface `wt0`), config persisted in
  `/var/lib/netbird`, firewall trusts `wt0`

### NetBird enrollment

Pick one:

**A. Automatic (setup key placeholder file)** — on the host:

```sh
install -d -m 700 -o user -g user /home/user/netbird
printf '%s\n' '<NETBIRD_SETUP_KEY>' | sudo tee /home/user/netbird/setup-key >/dev/null
sudo chown user:user /home/user/netbird/setup-key
sudo chmod 600 /home/user/netbird/setup-key
sudo systemctl restart netbird-enroll    # or just reboot
```

`netbird-enroll.service` runs once at boot when the file exists and the host is
not enrolled yet, then runs `netbird up --setup-key ...`. Afterwards delete
`/home/user/netbird/setup-key` (and optionally `sudo systemctl disable
netbird-enroll`).

**B. Manual** — on the host:

```sh
sudo netbird up --setup-key <NETBIRD_SETUP_KEY>
# self-hosted management server: add --management-url https://netbird.example.com
```

Verify:

```sh
netbird status
ip -br addr show wt0
```

The NetBird config (`/var/lib/netbird/config.json`) is persistent, so
enrollment survives reboots. Note the host's NetBird IP (100.x.y.z) or MagicDNS
name — that is how you reach services (only `wt0` is trusted by the firewall;
service ports are not exposed on the public interface unless you set
`exposePublicly = true`).

---

## Step 2 — add Forgejo (`server`)

```sh
sudo nixos-rebuild switch --flake .#server
```

This adds `services/forgejo.nix`, which creates:

- NixOS container `forgejo` (podman inside), auto-started at boot
- host folders `/home/user/forgejo/`, `/home/user/forgejo/data`,
  `/home/user/forgejo/etc/ssh` and an empty `/home/user/forgejo/service.env`
- podman container `forgejo` running `codeberg.org/forgejo/forgejo:17` with
  `/home/user/forgejo/data -> /data` and `/home/user/forgejo/etc/ssh -> /etc/ssh`
- port publishing: host `3000 -> 3000` (HTTP), host `2222 -> 22` (SSH)

First-boot steps (admin account, `service.env`, clone URLs, NetBird access) are
in [`services/forgejo/README.md`](services/forgejo/README.md).

Quick check:

```sh
sudo nixos-container status forgejo
curl -I http://$(netbird status | awk '/NetBird IP/{print $3}' | cut -d/ -f1):3000
```

---

## Step 3 — add more services (wmill, beeper, t3)

Every service is one module using the same interface (`modules/service.nix`).
Create `services/<name>.nix`:

```nix
{ lib, pkgs, self, ... }:
{
  server.services.wmill = {
    enable = true;
    image = "ghcr.io/windmill-labs/windmill:main";  # upstream image
    ports = [ "8000:8000" ];                         # host:container
    dataDirs = [ "/data" ];                          # -> /home/user/wmill/data
    # optional: nix-built image instead of upstream
    # imageDrv = self.lib.x86_64-linux.mkOciImage {
    #   name = "wmill"; tag = "latest";
    #   contents = [ pkgs.windmill pkgs.bash pkgs.coreutils ];
    #   config.Entrypoint = [ "/bin/windmill" ];
    # };
    # imageName = "wmill:latest";  # name:tag of the loaded imageDrv
    extraEnv = { };                # fixed -e values (override service.env)
    extraArgs = [ ];               # extra `podman run` arguments
    autoStart = true;
    restart = "always";
    restartSec = 10;
    exposePublicly = false;        # true = open the host ports on all interfaces
  };
}
```

Add it to `flake.nix`:

```nix
server = mkHost [ ./services/forgejo.nix ./services/wmill.nix ./services/beeper.nix ./services/t3.nix ];
```

and deploy with `sudo nixos-rebuild switch --flake .#server`.

### How the service interface works

For each `server.services.<name>`:

| Option | Meaning |
| --- | --- |
| `enable` | include the service (default `true`) |
| `image` | upstream OCI image reference |
| `imageDrv` | nix-built OCI image tarball (`mkOciImage`); loaded with `podman load`, overrides `image` |
| `imageName` | image name:tag to run after loading `imageDrv` (default `<name>:latest`) |
| `ports` | `"HOST:CONTAINER"` mappings (podman syntax, optional `/udp`) |
| `dataDirs` | container paths persisted at `/home/user/<name><path>` and bind-mounted back to the same path |
| `envFile` | env file passed with `--env-file` (default `/home/user/<name>/service.env`, created empty at boot, 0600) |
| `extraEnv` | fixed env vars passed with `-e` (override envFile) |
| `extraArgs` | extra `podman run` arguments |
| `containerName` | podman container name (default `<name>`) |
| `autoStart` | start at boot (default `true`) |
| `restart` / `restartSec` | systemd restart policy for the podman service (default `always` / 10s) |
| `exposePublicly` | open the host ports in the firewall on all interfaces (default `false`: only via NetBird `wt0`) |

Layout generated per service:

- NixOS container `<name>` (private network `10.233.<n>.2`, host side
  `10.233.<n>.1`) with `/home/user/<name>` bind-mounted at the same path
- host forwards each `HOST:CONTAINER` port into the NixOS container
  (`containers.<name>.forwardPorts`), podman publishes `CONTAINER` inside it
- inside the NixOS container: `virtualisation.podman.enable = true`, firewall
  off, and `systemd.services.service-<name>` runs
  `podman --cgroup-manager=cgroupfs run --rm ...`
- host NAT masquerades `10.233.0.0/16` out of `server.externalInterface` so
  containers can pull images
- `/home/user/<name>` and each `dataDirs` path are created by
  `systemd.tmpfiles` as `user:user`; `service.env` is created empty if missing

To put the service folder on a different host path or change mappings, edit the
module (the mapping rule is `container path -> /home/user/<name><path>`).

### Nix-built images (optional)

If an upstream image is missing software, build an OCI image from nixpkgs:

```nix
imageDrv = self.lib.x86_64-linux.mkOciImage {
  name = "myservice";
  tag = "latest";
  contents = [ pkgs.curl pkgs.bash pkgs.coreutils pkgs.myservice ];
  config.Entrypoint = [ "/bin/myservice" ];
};
imageName = "myservice:latest";
```

`nix build .#example-oci-image` builds the bundled example.
`imageDrv` uses `pkgs.dockerTools.buildLayeredImage` (no extra flake inputs).
On start the service runs `podman load -q -i <imageDrv>` and then
`podman run --pull=never <imageName>`.

### Inspecting / debugging a service

```sh
sudo nixos-container status forgejo
sudo nixos-container run forgejo -- podman ps
sudo nixos-container run forgejo -- systemctl restart service-forgejo
journalctl -M forgejo -u service-forgejo -f      # podman + service logs
curl -I http://10.233.1.2:3000                   # container IP directly from host
```

Troubleshooting:

- **Image pull / DNS fails inside the container**: check the host can reach the
  internet and that `networking.nat.externalInterface` matches your NIC
  (`server.externalInterface`).
- **Nested podman networking fails**: the service already passes
  `--cgroup-manager=cgroupfs`; as a fallback add `extraArgs = [ "--network=host" ];`
  and make the service listen on the host port directly (ports then must match).
- **Port not reachable via NetBird**: `ip -br addr show wt0` on the host; the
  firewall trusts `wt0` only. For public exposure set `exposePublicly = true`.
- **Container logs**: `journalctl -M <name> -u service-<name>`; for a shell in
  the container: `sudo nixos-container root-login <name>`.

---

## Stateless mode (optional)

Default mode keeps a normal ext4 root on `/dev/disk/by-label/nixos`, with all
state in documented persistent paths:

- `/home/user` — all service data, `service.env`, NetBird setup key
- `/var/lib/netbird` — NetBird enrollment/config
- `/var/lib/nixos-containers` — container root filesystems + podman image store
- `/var/lib/nixos` — uid/gid allocation
- `/etc/ssh` — SSH host keys

The machine is fully declarative: wiping/reinstalling the root from this flake
and keeping `/home/user` + `/var/lib/netbird` + `/var/lib/nixos-containers`
restores everything.

For a true impermanent (tmpfs) root set `server.stateless.enable = true;`
(e.g. in `hosts/server/default.nix` or a small extra module). That mounts a
fresh tmpfs on `/` at every boot and binds from a persistent ext4 disk labelled
`persist`:

| Persistent | Path on `/persist` | Boot mount |
| --- | --- | --- |
| `/nix` | `/persist/nix` | initrd bind |
| `/home/user` | `/persist/home/user` | initrd bind |
| `/var` | `/persist/var` | initrd bind (NetBird state, container rootfs, podman images) |
| `/boot` | separate ext4 partition labelled `boot` | initrd mount |
| SSH host key | `/persist/etc/ssh/ssh_host_ed25519_key` | created by `sshd-keygen` |

`/etc` and everything else is regenerated on the tmpfs root each boot.

Migration steps (safe order):

```sh
# 1. Create a persistent ext4 disk/partition (e.g. /dev/xvdb, or reuse a spare partition)
mkfs.ext4 -L persist /dev/xvdb
mkdir -p /mnt/persist && mount /dev/disk/by-label/persist /mnt/persist
mkdir -p /mnt/persist/{nix,home/user,var,etc/ssh}

# 2. Build the stateless system first (writes the closure into the current /nix)
#    after setting `server.stateless.enable = true;`
sudo nixos-rebuild boot --flake .#server

# 3. Copy the store and the persistent state onto /persist
#    (stop services first: sudo systemctl stop 'container@*' netbird)
rsync -aHAX --delete /nix/ /mnt/persist/nix/
rsync -aHAX --delete /home/user/ /mnt/persist/home/user/
rsync -aHAX --delete /var/ /mnt/persist/var/

# 4. Reboot
umount /mnt/persist && sudo reboot
```

`/boot` must be its own ext4 partition labelled `boot` (see Step 0 layout) when
stateless mode is enabled, because `/` is a tmpfs. To roll back, boot the
previous GRUB generation (which still uses the disk root) and disable
`server.stateless.enable`.

---

## Secrets

Nothing secret is in this repository.

| Secret / config | Location on host | Notes |
| --- | --- | --- |
| NetBird setup key | `/home/user/netbird/setup-key` | placeholder file, 0600, delete after enrollment (or enroll manually) |
| Forgejo config/env | `/home/user/forgejo/service.env` | created empty at boot, 0600; put `FORGEJO__...` variables here |
| SSH host keys | `/etc/ssh/` (or `/persist/etc/ssh/` stateless) | generated on host |
| NetBird config | `/var/lib/netbird/config.json` | created on host by `netbird up` |

`sops-nix` / `agenix` can be added later as another flake input + module if you
want secrets declarative; nothing here depends on them.
