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
     ip = "10.137.0.6";       # from `qvm-ls -n nixos-server` (usually /32)
     gateway = "10.138.11.162"; # netvm address, NOT necessarily 10.137.x.1
   };
   ```
   DNS defaults to Qubes' virtual resolvers `10.139.1.1` / `10.139.1.2`.
3. The guest NIC is `eth0` (Xen netfront with predictable names on recent
   kernels). If `ip -br link` in the guest shows a different name, set
   `server.externalInterface` (default in `hosts/server/default.nix`).
4. Default layout is a **regular persistent ext4 root**: `/` on
   `/dev/disk/by-label/nixos` (`xvda2`) and `/boot` on `/dev/disk/by-label/boot`
   (`xvda1`). Stateless tmpfs-root mode is opt-in (`server.stateless.enable = true`,
   see `modules/stateless.nix`).

No secrets are committed to this repo. Secrets live only on the host (see
[Secrets](#secrets)).

---

## Step 0 — create the Qubes HVM qube and bootstrap NixOS + NetBird by hand

The first install is done entirely from the qube's console — **no repo files
are needed in the guest yet**. Once NetBird is running there, the repo is
copied in over NetBird SSH (Step 1) and switched to declaratively.

### 0a. dom0 — create the qube

```sh
qvm-create --class StandaloneVM --label red \
  --property virt_mode=hvm --property kernel='' \
  --property netvm=sys-firewall --property memory=8192 --property maxmem=0 \
  --property vcpus=4 --property autostart=true --property shutdown_timeout=180 \
  --property ip=10.137.0.6 nixos-server
qvm-features nixos-server qrexec ''      # no Qubes agent in guest
qvm-volume extend nixos-server:root 20G
# private stays small; extend later only when services need it
# (volumes are thin: the virtual size does not reserve pool space, but keep
#  it modest; used blocks are what consume the pool)
qvm-ls -n nixos-server                   # record IP and GATEWAY -> default.nix
qvm-features nixos-server video-model none
```

If GATEWAY is blank for a halted qube, `qvm-start nixos-server` once, read
`qvm-ls -n nixos-server`, then `qvm-shutdown --wait nixos-server`.
(An already-created `nixos-server` qube only needs the `qvm-volume extend`
line if its root is smaller than ~20G.)

`kernel=''` + `virt_mode=hvm` is required: the qube boots its own NixOS kernel
and GRUB from `root.img` (`/dev/xvda`); Qubes' default dom0 kernel cannot boot
NixOS. Do **not** install `qubes-guest`/qrexec tools; manage the qube over SSH
(via NetBird) and the Xen PV console (`qvm-console-dispvm nixos-server` or
`qvm-console`, serial log in dom0
`/var/log/xen/console/guest-nixos-server.log`).

### 0b. boot the NixOS minimal ISO and install (console only)

```sh
qvm-start nixos-server --cdrom=<vm>:/home/user/nixos-minimal.iso
qvm-console-dispvm nixos-server
```

In the installer shell: load the Xen frontends, configure the static Qubes
network, partition (persistent root: `boot` + `nixos` labels), mount, and
install a minimal system.

```sh
modprobe xen-blkfront xen-netfront
ip link set eth0 up
ip addr add 10.137.0.6/32 dev eth0
ip route add 10.138.11.162 dev eth0
ip route add default via 10.138.11.162
echo 'nameserver 10.139.1.1' > /etc/resolv.conf

parted -s /dev/xvda -- mklabel msdos
parted -s /dev/xvda -- mkpart primary ext4 1MiB 1025MiB
parted -s /dev/xvda -- mkpart primary ext4 1025MiB 100%
mkfs.ext4 -L boot /dev/xvda1
mkfs.ext4 -L nixos /dev/xvda2
mkfs.ext4 -L data /dev/xvdb     # optional data disk (not mounted by default)

mount /dev/xvda2 /mnt
mkdir -p /mnt/boot
mount /dev/xvda1 /mnt/boot

nixos-generate-config --root /mnt
nano /mnt/etc/nixos/configuration.nix
nixos-install --root /mnt --no-root-passwd
```

In the generated `configuration.nix` add (minimal bootstrap only):
`boot.loader.grub.enable = true; boot.loader.grub.device = "/dev/xvda";`,
Xen kernel/initrd modules + `console=hvc0` + `serial-getty@hvc0`,
`networking.networkmanager.enable = true;` (or static eth0 networking),
`services.openssh.enable = true; services.openssh.openFirewall = true;`,
a user `user` (`initialPassword = "nixos"` for bootstrap, `extraGroups = [ "wheel" ]`,
passwordless sudo) and `nix.settings.experimental-features = [ "nix-command" "flakes" ];`.
`services.netbird.enable = true;` + `networking.firewall.interfaces.wt0.allowedTCPPorts = [ 22 ];`
lets you enroll NetBird right after first boot.

After install: `qvm-shutdown --wait nixos-server; qvm-start nixos-server`
(no `--cdrom`; SeaBIOS boots GRUB on `xvda`).

### 0c. manually get NetBird running in the guest

On the guest console (or `ssh user@10.137.0.6`), install and enroll NetBird
without any repo files — e.g.:

```sh
sudo nix profile add nixpkgs#netbird    # or: nix-env -iA nixpkgs.netbird
sudo netbird service install && sudo netbird service start   # if not auto-started
sudo netbird up --setup-key <NETBIRD_SETUP_KEY>
netbird status
ip -br addr show wt0
```

(self-hosted: add `--management-url https://netbird.example.com`).
End state: guest reachable over the NetBird mesh as `user@<netbird-ip>` with
SSH. From this point the repo is copied in over NetBird SSH — see Step 1.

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

## Step 1 — copy repo over NetBird SSH and switch to `server-base`

Once the guest is reachable over NetBird (`user@<netbird-ip>`), from this
machine (the AppVM holding this repo):

```sh
tar -C ~ -cz nixos-server | ssh user@<netbird-ip> 'tar -C ~ -xz'
# or: scp -r ~/nixos-server user@<netbird-ip>:/home/user/
```

Then on the guest (over NetBird SSH or console) clone the repo and switch:

```sh
nix shell nixpkgs#git -c git clone https://github.com/BrianDL/nixos-server /home/user/nixos-server
cd /home/user/nixos-server
sudo nixos-rebuild switch --flake .#server-base
```

This replaces the bootstrap config with `server-base`: declarative NetBird
(state in `/var/lib/netbird` on the persistent root), SSH only on `wt0`,
static `eth0` networking, firewall, weekly GC, etc. The persistent root means
`/etc`, `/home/user`, `/var` and the repo all survive reboots normally; no
`/persist` seeding is needed.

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
Resize without Qubes tools: `qvm-volume extend nixos-server:root 30G` (absolute
target size) then in the guest `growpart /dev/xvda 2 && resize2fs /dev/xvda2`;
for private `qvm-volume extend nixos-server:private 10G` then
`resize2fs /dev/xvdb`.
(Volumes are thin: virtual size reserves nothing; only written blocks use the
pool, so extend on demand instead of up front.)

Stateless tmpfs-root mode is opt-in: set `server.stateless.enable = true`
(see `modules/stateless.nix` for the `boot`/`nix`/`persist` layout).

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
