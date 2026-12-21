# nixos-server

Headless NixOS server running as a **Qubes OS 4.x HVM StandaloneVM**, reachable
through NetBird (host-level client), running each application as a **Podman
container inside its own ephemeral NixOS container** (`systemd-nspawn`) with
persistent data under `/home/user/<service>/`.

```
flake.nix                     nixosConfigurations: server-base (step 1), server (+forgejo)
hosts/server/default.nix      host config: user, SSH, Nix, stateless + Qubes defaults
modules/qubes.nix             Qubes HVM: static /32 IP+gateway+DNS, Xen drivers, hvc0, GRUB
modules/stateless.nix         tmpfs root; /boot+/nix on root.img, /persist on private.img
modules/netbird.nix           host-level NetBird + first-boot enrollment
modules/service.nix           reusable service interface (NixOS container + Podman)
lib/mounts.nix                mount helper (container path -> /home/user/<svc><path>)
services/forgejo.nix          Forgejo service definition
services/forgejo/README.md    Forgejo first-boot notes
lib/oci.nix                   mkOciImage / mkOciImageStream (dockerTools)
keys/authorized_keys          your SSH public key(s) (NOT secrets, but edit this)
docs/design.md                architecture design (input)
docs/qubes-review.md          Qubes compatibility review (input)
docs/implementation-notes.md  what was merged/fixed, deviations, remaining [verify]
```

## Before you deploy

1. Add your SSH public key(s) to `keys/authorized_keys` (one per line).
2. After creating the Qubes qube (Step 0), put its assigned IP and gateway in
   `hosts/server/default.nix`:
   ```nix
   server.qubes = {
     enable = true;
     ip = "10.137.0.50";      # from `qvm-ls -n nixos-server` (usually /32)
     gateway = "10.138.10.87"; # netvm address, NOT necessarily 10.137.x.1
   };
   ```
   The defaults in the repo are placeholders. DNS defaults to Qubes' virtual
   resolvers `10.139.1.1` / `10.139.1.2`.
3. The guest NIC is assumed to be `eth0` (Xen netfront). If `ip -br link` in
   the guest shows a different name, set `server.externalInterface`.
4. Stateless mode is enabled by default (`server.stateless.enable = true`).
   Set it to `false` only if you want a legacy single ext4 root labelled
   `nixos` instead of the Qubes layout below.

No secrets are committed to this repo. Secrets live only on the host (see
[Secrets](#secrets)).

---

## Step 0 — create the Qubes HVM qube (dom0 + installer)

Run in **dom0** (as root/admin):

```sh
qvm-create --class StandaloneVM --label red \
  --property virt_mode=hvm --property kernel='' nixos-server
qvm-volume extend nixos-server:root 40G
qvm-volume extend nixos-server:private 100G
qvm-prefs nixos-server memory 8192
qvm-prefs nixos-server maxmem 0          # disable balancing for HVM w/ own kernel
qvm-prefs nixos-server vcpus 4
qvm-prefs nixos-server netvm sys-firewall
qvm-prefs nixos-server autostart true
qvm-prefs nixos-server shutdown_timeout 180
qvm-prefs nixos-server ip 10.137.0.50    # optional; or use auto IP
qvm-features nixos-server qrexec ''      # no Qubes agent in guest
qvm-ls -n nixos-server                   # record IP and GATEWAY -> server.qubes.*
# after install (keeps it headless; keep VGA during ISO install):
# qvm-features nixos-server video-model none
# optional snapshot history:
# qvm-volume config nixos-server:private revisions_to_keep 2
```

`kernel=''` + `virt_mode=hvm` is required: the qube boots its own NixOS kernel
and GRUB from `root.img` (`/dev/xvda`); Qubes' default dom0 kernel cannot boot
NixOS. Do **not** install `qubes-guest`/qrexec tools; manage the qube over SSH
via NetBird and the Xen PV console (`qvm-console-dispvm nixos-server` or
`qvm-console`, serial log in dom0
`/var/log/xen/console/guest-nixos-server.log`).

Boot the NixOS minimal ISO from another qube (never copy untrusted data to
dom0):

```sh
qvm-start nixos-server --cdrom=work:/home/user/nixos-minimal.iso
```

In the installer shell, load the Xen frontends (the stock ISO initrd lacks
them), configure the static Qubes network, then partition and install:

```sh
modprobe xen-blkfront xen-netfront
ip addr add 10.137.0.50/32 dev eth0
ip route add <gateway> dev eth0
ip route add default via <gateway>
echo 'nameserver 10.139.1.1' > /etc/resolv.conf

# Qubes disk layout (MBR for SeaBIOS; labels must match modules/stateless.nix):
parted -s /dev/xvda -- mklabel msdos
parted -s /dev/xvda -- mkpart primary ext4 1MiB 1025MiB
parted -s /dev/xvda -- mkpart primary ext4 1025MiB 100%
mkfs.ext4 -L boot /dev/xvda1
mkfs.ext4 -L nix  /dev/xvda2
mkfs.ext4 -L persist /dev/xvdb     # private.img, whole-disk filesystem

# Install with the same tmpfs-root layout:
mount -t tmpfs none /mnt
mkdir -p /mnt/{boot,nix,persist}
mount /dev/xvda1 /mnt/boot
mount /dev/xvda2 /mnt/nix
mount /dev/xvdb  /mnt/persist
mkdir -p /mnt/persist/{home/user,var,etc/ssh}

# Copy/clone this repo to /mnt/home/user/nixos-server, then:
nixos-install --root /mnt --flake /mnt/home/user/nixos-server#server-base --no-root-passwd
```

(`server-base` = step 1 config. `user` gets no password; access is SSH-key only,
so make sure `keys/authorized_keys` contains your key.)

After install: `qvm-shutdown nixos-server; qvm-start nixos-server` (no
`--cdrom`; SeaBIOS boots GRUB on `xvda`). Then optionally
`qvm-features nixos-server video-model none`.

### Qubes firewall

Qubes' outbound firewall defaults to **accept all**, so NetBird works out of
the box. If you tighten it, allow DNS (`specialtarget=dns`), UDP 51820
(WireGuard), UDP 3478 (STUN), UDP/TCP 443, UDP 123 (NTP), and TCP 80/443 for
Nix/Forgejo/image pulls:

```sh
qvm-firewall nixos-server reset
qvm-firewall nixos-server add action=accept specialtarget=dns
qvm-firewall nixos-server add action=accept proto=udp dstports=51820 comment=wireguard
qvm-firewall nixos-server add action=accept proto=udp dstports=3478  comment=stun
qvm-firewall nixos-server add action=accept proto=tcp dstports=443   comment=https
qvm-firewall nixos-server add action=accept proto=udp dstports=443   comment=relay-quic
qvm-firewall nixos-server add action=accept proto=udp dstports=123   comment=ntp
# default drop; add self-hosted relay ports / tcp 80 if needed
```

Other qubes reach Forgejo/SSH through NetBird (`http://<netbird-ip>:3000`,
`ssh://git@<netbird-ip>:2222`). For Qubes-local access without NetBird in the
client, add an nft rule in the netvm (`sys-firewall`
`/rw/config/qubes-firewall-user-script`) allowing the client IP to the server
IP on 3000/2222.

---

## Step 1 — deploy headless host + NetBird (`server-base`)

On the host (or via `nixos-rebuild --target-host`):

```sh
sudo nixos-rebuild switch --flake .#server-base
```

What you get:

- headless NixOS (no X11/desktop, minimal packages), GRUB on `/dev/xvda`
  (SeaBIOS/MBR), flakes enabled, weekly Nix GC
- Qubes static networking: `/32` IP, gateway-with-interface, DNS
  `10.139.1.1/2`, `useDHCP = false`, `systemd-resolved`
- Xen PV drivers in initrd (`xen-blkfront`, `xen-netfront`), kernel cmdline
  `console=hvc0 nomodeset random.trust_cpu=on`, blacklist `bochs_drm` /
  `xen_fbfront`, `serial-getty@hvc0`
- single user `user` (uid/gid 1000, home `/home/user`, passwordless sudo)
- OpenSSH key-only auth, **not** opened on all interfaces; port 22 opened on
  `wt0` only
- host-level NetBird (`services.netbird`, interface `wt0`), state persisted in
  `/var/lib/netbird`, explicit `wt0` firewall ports (no `trustedInterfaces`)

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
not enrolled yet, using the NixOS NetBird wrapper (`NB_DAEMON_ADDR`/state env
set correctly) and `netbird up --setup-key ...`. Afterwards delete
`/home/user/netbird/setup-key`.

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

Note the host's NetBird IP (100.x.y.z) or MagicDNS name — that is how you
reach services (service ports are opened only on `wt0`; see
`exposePublicly = true` for public exposure).

### Stateless layout (default)

`/` is a fresh tmpfs (`size=2G` cap) every boot. Persistent state:

| Qubes volume | Guest device | Label | Mount | Contents |
| --- | --- | --- | --- | --- |
| `root.img` | `/dev/xvda1` | `boot` | `/boot` | GRUB, kernels/initrds |
| `root.img` | `/dev/xvda2` | `nix` | `/nix` | Nix store / system closures |
| `private.img` | `/dev/xvdb` | `persist` | `/persist` | `/home/user`, `/var`, `/etc/ssh`, `/etc/machine-id` |

Bind mounts: `/home/user -> /persist/home/user`, `/var -> /persist/var`.
`/boot`, `/nix` and `/persist` are `neededForBoot`; stage-1 creates the
`/persist/{home/user,var,etc/ssh}` directories on first boot. SSH host key is
`/persist/etc/ssh/ssh_host_ed25519_key`; `/etc/machine-id` is symlinked to
`/persist/etc/machine-id`. Containers are ephemeral (rootfs in
`/run/nixos-containers`, Podman image storage in RAM, rebuilt each boot).

`qvm-volume revert nixos-server:root` rolls back kernel + system + Nix store
together; `qvm-volume revert nixos-server:private` rolls back data only.
Resize without Qubes tools: `qvm-volume extend nixos-server:root 60G` then in
the guest `growpart /dev/xvda 2 && resize2fs /dev/xvda2`; for private
`qvm-volume extend nixos-server:private 200G` then `resize2fs /dev/xvdb`.

To use the legacy persistent ext4 root instead: set
`server.stateless.enable = false` and create one ext4 partition labelled
`nixos`; `/boot` must then be a directory on that root.

---

## Step 2 — add Forgejo (`server`)

```sh
sudo nixos-rebuild switch --flake .#server
```

This adds `services/forgejo.nix` (`services.server.forgejo`), which creates:

- NixOS container `forgejo` (ephemeral, Podman inside, veth
  `10.233.1.1/24 <-> 10.233.1.2/24`), auto-started at boot
- host folders `/home/user/forgejo/`, `/home/user/forgejo/data`,
  `/home/user/forgejo/etc/ssh` and an empty `/home/user/forgejo/service.env`
  (0600, owned by `user`)
- Podman container `forgejo` (managed by `podman-forgejo.service` inside the
  NixOS container) running `codeberg.org/forgejo/forgejo:17` with
  `/home/user/forgejo/data -> /data`,
  `/home/user/forgejo/etc/ssh -> /etc/ssh`, and
  `--env-file /home/user/forgejo/service.env`
- port publishing: host `3000 -> 3000` (HTTP), host `2222 -> 22` (SSH);
  opened on `wt0` only, with inbound forwarding from other interfaces dropped
  unless `exposePublicly = true`

First-boot steps (admin account, `service.env`, clone URLs, NetBird access) are
in [`services/forgejo/README.md`](services/forgejo/README.md).

Quick check:

```sh
sudo nixos-container status forgejo
sudo nixos-container run forgejo -- podman ps
sudo nixos-container run forgejo -- systemctl status podman-forgejo
curl -I http://$(netbird status | awk '/NetBird IP/{print $3}' | cut -d/ -f1):3000
```

---

## Step 3 — add more services (wmill, beeper, t3)

Every service is one module using the same interface (`modules/service.nix`,
option namespace `services.server.<name>`). Create `services/<name>.nix`:

```nix
{ lib, pkgs, self, ... }:
{
  services.server.wmill = {
    enable = true;
    index = 2;                     # unique per host: 1=forgejo, 2=wmill, 3=beeper, 4=t3
    image = "ghcr.io/windmill-labs/windmill:<release>";  # pin tag/digest
    ports = [
      # { host = 8000; container = 8000; protocol = "tcp"; }  # only if it serves inbound
    ];
    mounts = [ "/data" ];          # -> /home/user/wmill/data mounted at /data
    # optional: Nix-built image instead of upstream registry image
    # imageFile = self.lib.x86_64-linux.mkOciImage {
    #   name = "wmill"; tag = "latest";
    #   contents = [ pkgs.windmill pkgs.bash pkgs.coreutils ];
    #   config.Entrypoint = [ "/bin/windmill" ];
    # };
    # image = "wmill:latest";      # must match name:tag in imageFile/imageStream
    # or: imageStream = self.lib.x86_64-linux.mkOciImageStream { ... };
    environment = { };             # fixed -e values (override service.env)
    user = null;                   # e.g. "1000:1000"
    cmd = [ ];                     # args appended to the image entrypoint
    extraOptions = [ ];            # extra `podman run` arguments
    autoStart = true;
    exposePublicly = false;        # true = open host ports on all interfaces
  };
}
```

Add it to `flake.nix`:

```nix
server = mkHost [ ./services/forgejo.nix ./services/wmill.nix ./services/beeper.nix ./services/t3.nix ];
```

and deploy with `sudo nixos-rebuild switch --flake .#server`.

Notes per service (see `docs/design.md` §7.4 for details):
- **wmill worker:** upstream `ghcr.io/windmill-labs/windmill:<release>`, usually
  `cmd = [ "windmill" "worker" ]` or worker env vars in
  `/home/user/wmill/service.env`; no inbound ports needed.
- **beeper server:** ambiguous scope (single bridge-manager container vs full
  Matrix+bridge stack). If single container, mount `/data` and put tokens in
  `/home/user/beeper/service.env`; if multi-container, add one
  `services.server.<component>` per container with unique `index`.
- **t3 server:** likely a Nix-built image via `mkOciImage`/`mkOciImageStream`,
  `mounts = [ "/data" ]`, `ports = [ { host = 3773; container = 3773; } ]`,
  `user = "1000:1000"`; nested sandbox/container needs are still an open
  question.

### How the service interface works

| Option | Meaning |
| --- | --- |
| `enable` | include the service (default `false`; set `true`) |
| `index` | unique positive int; selects `10.233.<index>.0/24` (default 1) |
| `image` | OCI image reference passed to `podman run` (required; also matches `imageFile`/`imageStream`) |
| `imageFile` | docker-archive tarball loaded with `podman load -i` (e.g. `mkOciImage`) |
| `imageStream` | executable streaming a tar to stdout (`mkOciImageStream`/`streamLayeredImage`) |
| `mounts` | container paths (`"/data"` or `{ path; readOnly; }`) persisted at `/home/user/<name><path>` and bind-mounted back |
| `ports` | `{ host; container; protocol ? "tcp"; }` — host `forwardPorts` + firewall |
| `envFile` | env file passed via Podman `--env-file` (default `/home/user/<name>/service.env`, created empty 0600 at boot) |
| `environment` | fixed env vars passed with `-e` (override `envFile`) |
| `user` | Podman `--user` (null = image default) |
| `cmd` | arguments appended to the image entrypoint |
| `extraOptions` | extra `podman run` arguments |
| `autoStart` | start at boot (default `true`) |
| `exposePublicly` | open host ports on all interfaces and allow forwarding from non-NetBird interfaces (default `false`) |
| `dataUser` / `dataGroup` | owner of service directory/mounts (default `user` / `user`, uid/gid 1000) |
| `hostAddress` / `localAddress` | veth addresses (default `10.233.<index>.1/24` / `.2/24`) |

Layout generated per service:

- NixOS container `<name>` (ephemeral tmpfs rootfs, private veth, Podman
  inside, `/home/user/<name>` bind-mounted at the same path), systemd device
  policy opened for `/dev/null,zero,full,random,urandom,tty,net/tun,fuse`
- container DNS: own `systemd-resolved` with Qubes DNS `10.139.1.1/10.139.1.2`
  (does not inherit host stub/NetBird resolver); no MagicDNS in containers
- Podman container via `virtualisation.oci-containers` (`podman-<name>.service`)
  with `--network=host`, so it binds directly on the NixOS container's `eth0`;
  outer `forwardPorts` publishes `host -> container` ports
- host NAT masquerades `10.233.0.0/16` on **all** egress (`eth0` and `wt0`;
  `externalInterface` intentionally null), so containers can pull images and
  reach NetBird peers, while Qubes antispoof still sees the qube IP on `eth0`
- host firewall: `wt0` allows 22 + every service port explicitly (no
  `trustedInterfaces`); other interfaces drop new inbound forwarding to the
  container subnet unless `exposePublicly = true`
- `/home/user/<name>`, each `mounts` path and `service.env` are created by
  `systemd.tmpfiles` as `user:user`; `service.env` is never copied into the
  Nix store and is read by Podman via `--env-file`

To change a service's env file, edit `/home/user/<name>/service.env` and restart
the Podman service inside the NixOS container:

```sh
sudo nixos-container run forgejo -- systemctl restart podman-forgejo
```

### Nix-built images (optional)

If an upstream image is missing software, build an OCI image from nixpkgs:

```nix
imageFile = self.lib.x86_64-linux.mkOciImage {
  name = "myservice";
  tag = "latest";
  contents = [ pkgs.curl pkgs.bash pkgs.coreutils pkgs.myservice ];
  config.Entrypoint = [ "/bin/myservice" ];
};
image = "myservice:latest";
```

`nix build .#example-oci-image` builds the bundled example.
`mkOciImage` uses `pkgs.dockerTools.buildLayeredImage` (tarball loaded with
`podman load -i`); `mkOciImageStream` uses `streamLayeredImage` (no tarball in
the store, loaded with `<imageStream> | podman load`). Both need no extra flake
inputs. With `imageFile`/`imageStream` the service uses `--pull=never`.

### Inspecting / debugging a service

```sh
sudo nixos-container status forgejo
sudo nixos-container run forgejo -- podman ps
sudo nixos-container run forgejo -- podman logs forgejo
sudo nixos-container run forgejo -- systemctl restart podman-forgejo
journalctl -M forgejo -u podman-forgejo -f   # Podman service logs
sudo nixos-container run forgejo -- podman info   # nested Podman/cgroups check
curl -I http://10.233.1.2:3000               # container IP directly from host
```

Troubleshooting:

- **Image pull / DNS fails inside the container**: check host internet, host
  `systemctl status systemd-resolved`, Qubes DNS `10.139.1.1/2`, and container
  resolved (`nixos-container run forgejo -- resolvectl status`).
- **Nested Podman cgroup/device errors**: `podman info` inside the container;
  container unit is `Delegate=true`, device policy is closed with standard
  devices allowed, and Podman uses its default systemd cgroup manager. Overlay
  on tmpfs is expected to work on the NixOS 6.12 kernel; fallback is
  `virtualisation.containers.storage.settings.storage.driver = "vfs"` or a
  persistent graphroot under `/home/user/<svc>`.
- **Port not reachable via NetBird**: `ip -br addr show wt0` on the host; the
  firewall opens only explicit `wt0` ports. For public exposure set
  `exposePublicly = true`.
- **Container logs**: `journalctl -M <name> -u podman-<name>`; shell in the
  NixOS container: `sudo nixos-container root-login <name>`.
- **No serial console login**: the `hvc0` getty works on the Xen PV console
  (`qvm-console-dispvm nixos-server`), but `user` is SSH-key-only with no
  password hash; add `users.users.user.hashedPasswordFile =
  "/home/user/secrets/user.passwd"` (persisted, mode 0600 root) if you need
  console password login.

---

## Secrets

Nothing secret is in this repository.

| Secret / config | Location on host | Notes |
| --- | --- | --- |
| NetBird setup key | `/home/user/netbird/setup-key` | placeholder file, 0600, delete after enrollment (or enroll manually) |
| Forgejo config/env | `/home/user/forgejo/service.env` | created empty at boot, 0600; put `FORGEJO__...` variables here |
| SSH host keys | `/persist/etc/ssh/` (stateless) | generated on first boot |
| NetBird config | `/var/lib/netbird/config.json` | persisted via `/var -> /persist/var` |

`sops-nix` / `agenix` can be added later as another flake input + module if you
want declarative secrets; nothing here depends on them.
