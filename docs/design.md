# NixOS Xen HVM server — architecture & design

Scope: headless NixOS HVM guest on Xen, NetBird at host level, one NixOS
container (`systemd-nspawn`) per service, one Podman container per NixOS
container, stateless host, single user `user`, service data under
`/home/user/<service>/`.

Verified against the local nixpkgs **25.11** channel (`25.11pre834687`,
`/nix/store/v201kj1m7cy6czzbvb3gy708w1c0ss48-nixpkgs/nixpkgs`) and, where
noted, nixpkgs `master`. Snippets marked **[eval-tested]** were evaluated with
`nix-instantiate --eval` against 25.11 (evaluation only, not built/booted).
Anything marked **[verify]** should be checked on the real VM or against the
pinned nixpkgs revision before relying on it.

---

## 0. Architecture at a glance

```
Xen HVM guest (NixOS, tmpfs /, persistent /nix /boot /persist)
├─ host systemd
│  ├─ netbird.service (wt0, host level; NetBird mesh IP)
│  ├─ sshd (key-only, reachable on wt0; serial console fallback)
│  ├─ NAT (ve-+ -> eth0/wt0) + firewall (wt0 only)
│  └─ container@forgejo.service  (systemd-nspawn, ephemeral rootfs)
│     └─ NixOS container "forgejo" (10.233.1.2/24, veth ve-forgejo)
│        ├─ bind mount: /home/user/forgejo -> /home/user/forgejo
│        ├─ virtualisation.podman.enable = true
│        └─ podman-forgejo.service (virtualisation.oci-containers)
│           └─ podman container (network=host inside NixOS container)
│              ├─ -v /home/user/forgejo/data:/data
│              ├─ --env-file /home/user/forgejo/service.env
│              └─ image codeberg.org/forgejo/forgejo:17
└─ /home/user/<svc>/   (persisted under /persist/home/user)
   ├─ service.env      (0600, not in Nix store, not in git)
   └─ <mounted paths>  (exact path mirror, e.g. /home/user/forgejo/data)
```

Host ports are exposed with `containers.<name>.forwardPorts` (systemd-nspawn
DNAT). The inner Podman container uses `--network=host` inside the NixOS
container, so it binds directly on the container's `eth0`; the outer NixOS
container publishes selected host ports. One Podman container per NixOS
container keeps networking and data ownership simple.

---

## 1. Host: Xen HVM, headless, stateless, pinned

### 1.1 Xen HVM guest specifics

NixOS's default kernel already builds Xen support (`CONFIG_XEN`,
`XEN_PVHVM`, `HVC_XEN`, etc. are enabled in
`pkgs/os-specific/linux/kernel/common-config.nix`); the block/network
frontends are modules and must be available early. Do **not** import
`nixos/modules/virtualisation/xen-domU.nix`: that profile is for PV guests
(`grub.device = "nodev"`, `hvc0`, no SeaBIOS). HVM uses SeaBIOS + serial
`ttyS0` + MBR GRUB, as in the NixOS `amazon-image` profile.

```nix
# modules/xen-hvm.nix  [eval-tested]
{ config, lib, pkgs, ... }:
{
  # Headless: no X11, no desktop, no display manager.
  services.xserver.enable = false;

  # Xen HVM block/net frontends (and emulated fallbacks for the installer).
  boot.initrd.kernelModules = [ "xen-blkfront" ];
  boot.initrd.availableKernelModules = [
    "xen-blkfront" "xen-netfront" "sd_mod" "sr_mod" "ahci" "ext4"
  ];
  boot.kernelModules = [ "xen-netfront" ];
  # Avoid the 30s delay caused by the Xen framebuffer driver (as amazon-image).
  boot.blacklistedKernelModules = [ "xen_fbfront" ];

  boot.kernelParams = [ "console=ttyS0,115200n8" "random.trust_cpu=on" ];
  systemd.services."serial-getty@ttyS0".enable = true;

  # Direct BIOS boot from the Xen HVM disk (SeaBIOS). Adjust device to the
  # real HVM disk name: /dev/xvda with Xen PV drivers, /dev/sda with emulated
  # SATA. Verify with `lsblk` in the installer.  [verify]
  boot.loader.grub = {
    enable = true;
    device = "/dev/xvda";
    efiSupport = false;
    configurationLimit = 5;
    extraConfig = ''
      serial --unit=0 --speed=115200 --word=8 --parity=no --stop=1
      terminal_output console serial
      terminal_input console serial
    '';
  };

  networking.hostName = "server";
  networking.useDHCP = true;
}
```

**pygrub alternative** (if the Xen host uses `pygrub` instead of SeaBIOS):
```nix
boot.loader.grub.device = "nodev";
boot.loader.grub.fsIdentifier = "provided";
boot.loader.grub.extraConfig = "set root=(hd0)";
```
and keep `/boot` on a real (persistent) partition. Confirm with the Xen host
config which boot path is used. **[verify]**

### 1.2 Stateless root + persistence

Layout: one disk, three ext4 partitions, tmpfs root. Using filesystem labels
avoids `xvda`/`sda` naming differences:

| Partition | Label | Mount | Size | Purpose |
|---|---|---|---|---|
| `/dev/xvda1` | `BOOT` | `/boot` | 1 GiB | GRUB, kernels/initrds |
| `/dev/xvda2` | `NIX` | `/nix` | 10–20 GiB | Nix store (must persist) |
| `/dev/xvda3` | `PERSIST` | `/persist` | rest | declared persistent state |

Root is tmpfs; `/persist` holds only explicitly declared state. Use
[nix-community/impermanence](https://github.com/nix-community/impermanence)
(flake input) for bind mounts and directory creation.

```nix
# modules/impermanence.nix  [eval-tested with impermanence + nixpkgs 25.11]
{ config, lib, pkgs, ... }:
{
  fileSystems."/" = {
    device = "none";
    fsType = "tmpfs";
    options = [ "mode=0755" "size=2G" ]; # tmpfs is RAM; size for the host root
  };
  fileSystems."/boot" = {
    device = "/dev/disk/by-label/BOOT";
    fsType = "ext4";
    neededForBoot = true;
  };
  fileSystems."/nix" = {
    device = "/dev/disk/by-label/NIX";
    fsType = "ext4";
    neededForBoot = true;
  };
  fileSystems."/persist" = {
    device = "/dev/disk/by-label/PERSIST";
    fsType = "ext4";
    neededForBoot = true;
  };

  environment.persistence."/persist" = {
    hideMounts = true;
    directories = [
      # All service folders, service.env and data live under /home/user.
      { directory = "/home/user";        user = "user"; group = "users"; mode = "0750"; }
      # NetBird enrollment/config/state (config.json, state.json, resolv.conf).
      { directory = "/var/lib/netbird";  user = "root"; group = "root";  mode = "0700"; }
      # NixOS uid/gid map, logs, SSH host keys, machine identity.
      { directory = "/var/lib/nixos";    user = "root"; group = "root";  mode = "0755"; }
      { directory = "/var/log";          user = "root"; group = "root";  mode = "0755"; }
      { directory = "/etc/ssh";          user = "root"; group = "root";  mode = "0700"; }
    ];
    files = [ "/etc/machine-id" ];
  };
}
```

What must persist:

- `/nix` — store, generations, container system closures. Separate filesystem
  (do not bind-mount `/nix` through impermanence; it is needed before stage 2).
- `/boot` — kernel/initrd and GRUB config.
- `/persist/home/user` — service data, `service.env`, user files.
- `/persist/var/lib/netbird` — NetBird peer identity/state. Without it the
  host re-enrolls on every boot and gets a new peer.
- `/persist/var/lib/nixos` — uid/gid allocation database.
- `/persist/etc/ssh` — SSH host keys (otherwise clients see new host keys).
- `/persist/etc/machine-id` — stable machine id.
- `/persist/var/log` — journal/logs across reboots (optional but useful).

Not persisted: `/`, `/etc` (regenerated from Nix), `/var/lib/nixos-containers`
(containers are `ephemeral = true`), Podman image storage inside containers
(re-loaded from Nix store or registry on each boot; see §3.4).

`users.mutableUsers = false` is recommended for a stateless host: users come
from Nix, and `hashedPasswordFile` (persisted) provides the serial-console
password:

```nix
users.mutableUsers = false;
users.users.user = {
  isNormalUser = true;
  uid = 1000;                       # matches container uid 1000 / Forgejo git user
  extraGroups = [ "wheel" ];
  hashedPasswordFile = "/home/user/secrets/user.passwd"; # create before switch; mode 0600 root
  openssh.authorizedKeys.keys = [ "ssh-ed25519 AAAA... you@example" ];
};
security.sudo.wheelNeedsPassword = false; # key-only server; set true if you set a password
```

Generate the hash with `mkpasswd -m yescrypt` and store only the hash in
`/home/user/secrets/user.passwd` (persisted). If the file is missing at
activation, NixOS will fail to set the password; create it during install.

### 1.3 Flakes, pinning, deployment

Pin nixpkgs to a stable branch and commit `flake.lock`. The local channel is
25.11; use `nixos-25.11` (or the current stable branch) unless a needed
feature only exists in unstable (see NetBird `login` below). **[verify current
stable branch at deploy time]**

```nix
# flake.nix  [eval-tested shape]
{
  description = "NixOS Xen HVM server";
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-25.11";
    impermanence = {
      url = "github:nix-community/impermanence";
      inputs.nixpkgs.follows = "";
      inputs.home-manager.follows = "";
    };
    # Optional, only for building disk images (no `xen` format exists; see below).
    # nixos-generators = { url = "github:nix-community/nixos-generators"; inputs.nixpkgs.follows = "nixpkgs"; };
  };
  outputs = { self, nixpkgs, impermanence, ... }: {
    nixosConfigurations.server = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        impermanence.nixosModules.impermanence
        ./modules/xen-hvm.nix
        ./modules/impermanence.nix
        ./modules/base.nix
        ./modules/netbird.nix
        ./modules/services/server        # interface module, §6
        ./modules/services/forgejo.nix   # services.server.forgejo = ...
        # ./modules/services/wmill.nix etc. added later
      ];
    };
  };
}
```

Deployment on the running VM:

```bash
sudo nixos-rebuild switch --flake /home/user/nixos-server#server
# or, from another machine:
nixos-rebuild switch --flake .#server --target-host user@<netbird-ip>
```

Enable flakes on the host in `base.nix`:
```nix
nix.settings.experimental-features = [ "nix-command" "flakes" ];
nix.gc.automatic = true;
nix.gc.dates = "weekly";
nix.gc.options = "--delete-older-than 14d";
# Optional:
# system.autoUpgrade = { enable = true; flake = "/home/user/nixos-server#server"; dates = "weekly"; allowReboot = false; };
```
Keep the repo at `/home/user/nixos-server` (persisted). Do not rely on a
mutable `/etc/nixos/configuration.nix`; the flake is the source of truth.

**nixos-generators:** there is no `xen` format. `raw`/`qcow` formats assume an
ext4 root (`/dev/disk/by-label/nixos`) and GRUB on `/dev/vda`, which conflicts
with the tmpfs-root layout. For step 0, install from the NixOS ISO (or let the
user provision the VM) and then `nixos-rebuild switch`. If a disk image is
wanted later, build a custom image with `make-disk-image.nix`/`nixos-generators`
after overriding the filesystem/GRUB device; do not expect the stock `raw`
format to match this layout. **[verify]**

### 1.4 Minimal base + SSH

```nix
# modules/base.nix  [eval-tested]
{ config, lib, pkgs, ... }:
{
  system.stateVersion = "25.11";
  services.resolved.enable = true;     # recommended by NetBird; see §3.5 for containers
  services.openssh = {
    enable = true;
    openFirewall = false;              # open only on wt0 below
    settings = {
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      PermitRootLogin = "no";
    };
  };
  networking.firewall = {
    enable = true;
    # Expose SSH and service ports only on the NetBird interface.
    interfaces.wt0.allowedTCPPorts = [ 22 3000 2222 ];
  };
  environment.systemPackages = with pkgs; [ git vim curl jq htop ];
  # No desktop/X11: services.xserver.enable defaults false.
}
```

SSH recovery path: serial console (`serial-getty@ttyS0`) + `user` password hash
or `services.getty.autologinUser` (only if the VM console is physically
trusted). Prefer key-only SSH over NetBird and a password hash for serial.

---

## 2. NetBird at host level

### 2.1 Module configuration

```nix
# modules/netbird.nix  [eval-tested on 25.11]
{ config, lib, pkgs, ... }:
{
  services.netbird = {
    enable = true;
    ui.enable = false;                 # headless
    clients.default = {
      port = 51820;
      interface = "wt0";               # firewall rules use this name
      hardened = false;                # runs as root; simplest with persistence
      autoStart = true;
      openFirewall = true;             # UDP 51820; restrict to eth0 if desired
    };
  };
}
```

Exact options in 25.11 (`nixos/modules/services/networking/netbird.nix`):
`services.netbird.{enable,package,ui.enable}`, and per client
`services.netbird.clients.<name>.{port,name,interface,hardened,autoStart,openFirewall,logLevel,config,environment,dir.baseName,dir.state,dir.runtime,service.name,user.name,user.group,bin.suffix,dns-resolver.address,dns-resolver.port}`.
`services.netbird.enable = true` is shorthand for a client named `default`
with `port = 51820`, `interface = "wt0"`, `hardened = false`.

State: `/var/lib/netbird` (`config.json`, `state.json`, `resolv.conf`), runtime
`/run/netbird/sock`, both configured by the module; persist
`/var/lib/netbird` (§1.2).

### 2.2 Enrollment (setup key)

The NixOS module has **no setup-key option in 25.11**. The NetBird daemon
stores no setup key; `NB_SETUP_KEY` / `--setup-key` / `--setup-key-file` are
consumed by `netbird up` (or `netbird login`). Two supported approaches:

**A. One-time manual enrollment (recommended, no secret in Nix):**
```bash
sudo install -d -m 0700 /home/user/netbird
sudo install -m 0600 /dev/null /home/user/netbird/setup-key
sudo nano /home/user/netbird/setup-key          # paste one-off setup key
sudo netbird up --setup-key-file /home/user/netbird/setup-key
sudo rm /home/user/netbird/setup-key            # state now lives in /var/lib/netbird
netbird status
```
`netbird` here is the module's wrapper on `PATH` (it sets `NB_DAEMON_ADDR`,
`NB_STATE_DIR`, `NB_CONFIG`). Works over the serial console before NetBird is
up. After enrollment, the peer identity is persisted in `/var/lib/netbird`; a
reboot reconnects without a setup key. The setup key file is never in the Nix
store or git.

**B. Optional unattended first-boot enrollment (only if you want to keep a
reusable key on disk):**
```nix
# [eval-tested; add wants = [ "network-online.target" ] to silence ordering warning]
systemd.services.netbird-enroll = {
  description = "One-shot NetBird enrollment";
  after = [ "netbird.service" "network-online.target" ];
  wants = [ "network-online.target" ];
  requires = [ "netbird.service" ];
  wantedBy = [ "multi-user.target" ];
  serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
  script = ''
    set -e
    NB=${config.services.netbird.clients.default.wrapper}/bin/netbird
    if $NB status 2>&1 | grep -q ': Connected'; then exit 0; fi
    if [ -s /home/user/netbird/setup-key ]; then
      $NB up --setup-key-file /home/user/netbird/setup-key
    fi
  '';
};
```
Use a one-off key if possible, then delete the file. Never put a reusable key
in `services.netbird.clients.default.environment` or `config` (both go to the
Nix store). Prefer `hashedPassword`-style secret handling later (sops-nix /
agenix decrypting to `/run/secrets/...`, with `login.systemdDependencies` on
newer nixpkgs).

**Newer nixpkgs note:** nixpkgs `master` (and the NixOS wiki) has
`services.netbird.clients.<name>.login = { enable = true; setupKeyFile = ...;
systemdDependencies = [...]; }` and `openInternalFirewall`. These options do
**not** exist in 25.11. If pinning unstable/master, replace approach B with:
```nix
services.netbird.clients.default.login = {
  enable = true;
  setupKeyFile = "/home/user/netbird/setup-key";  # plain path, not a Nix path literal
};
```
**[verify against the pinned nixpkgs revision]**

### 2.3 SSH, sudo, DNS, firewall

- **SSH:** `services.openssh.settings.PasswordAuthentication = false`,
  `PermitRootLogin = "no"`, `openFirewall = false`, and
  `networking.firewall.interfaces.wt0.allowedTCPPorts = [ 22 ... ]`. NetBird's
  WireGuard encrypts transport; no public port 22 on the Xen uplink. Keep the
  serial console as out-of-band access.
- **sudo:** `user` in `wheel`; `security.sudo.wheelNeedsPassword = false` for a
  key-only automation server (anyone with the SSH key or `user` shell is root),
  or `true` with a password hash for console. If `hardened = true`, add
  `users.users.user.extraGroups = [ "netbird" ]` so the wrapper can reach the
  daemon socket, and persist `/var/lib/netbird` as user/group `netbird`.
- **DNS:** `services.resolved.enable = true` is recommended (NetBird manages
  resolved DNS; the module installs the polkit rules when hardened). This has
  consequences for containers — see §3.5.
- **Firewall:** `openFirewall = true` opens UDP 51820 on all interfaces; for a
  stricter setup set `openFirewall = false` and open UDP 51820 only on the Xen
  uplink interface. Service ports are opened only on `wt0` (plus whatever the
  Xen host needs for initial setup). If `networking.nftables.enable = true`,
  NetBird's module uses nftables; otherwise iptables. Keep the default unless
  you have a reason to switch.
- **Containers and NetBird:** NetBird runs only on the host, not inside NixOS
  containers. Containers reach NetBird peers and the internet through host
  NAT (§3.3); inbound service traffic arrives on `wt0` at a host-published port
  and is DNATed by systemd-nspawn. No NetBird socket/interface needs to be
  exposed into containers. If containers must resolve NetBird MagicDNS names,
  see risk in §8 (not configured by default; containers use explicit upstream
  DNS).

---

## 3. Service model: one NixOS container per service, one Podman container inside

### 3.1 Declarative NixOS container

Every service gets a `containers.<service>` entry (generated by
`services.server.<name>`, §6):

```nix
containers.forgejo = {
  autoStart = true;
  ephemeral = true;                 # rootfs in RAM, rebuilt from Nix each boot
  privateNetwork = true;            # own netns + eth0 + host veth ve-forgejo
  hostAddress = "10.233.1.1/24";    # host side of veth
  localAddress = "10.233.1.2/24";   # container eth0
  forwardPorts = [
    { protocol = "tcp"; hostPort = 3000; containerPort = 3000; }
    { protocol = "tcp"; hostPort = 2222; containerPort = 22; }
  ];
  bindMounts."/home/user/forgejo" = {
    hostPath = "/home/user/forgejo";
    isReadOnly = false;
  };
  specialArgs = { hostPkgs = pkgs; hostStateVersion = config.system.stateVersion; };
  config = { config, lib, pkgs, hostPkgs, hostStateVersion, ... }: {
    nixpkgs.pkgs = hostPkgs;
    system.stateVersion = hostStateVersion;
    networking.useHostResolvConf = false;
    services.resolved.enable = true;
    services.resolved.extraConfig = "DNS=1.1.1.1 9.9.9.9";
    virtualisation.podman.enable = true;
    networking.firewall.enable = false;
    virtualisation.oci-containers.containers.forgejo = {
      image = "codeberg.org/forgejo/forgejo:17";
      volumes = [ "/home/user/forgejo/data:/data" ];
      environmentFiles = [ "/home/user/forgejo/service.env" ];
      networks = [ "host" ];
      pull = "missing";
      autoStart = true;
    };
  };
};
```

Exact `containers.<name>` options used (verified in
`nixos/modules/virtualisation/nixos-containers.nix`, 25.11):
`autoStart`, `ephemeral`, `privateNetwork`, `hostAddress`, `localAddress`,
`forwardPorts[{protocol,hostPort,containerPort}]`,
`bindMounts.<mountPoint>.{hostPath,isReadOnly}` (default `isReadOnly = true`,
so set `false` for writable data), `specialArgs`, `config`, `tmpfs`,
`restartIfChanged`, `timeoutStartSec`, `additionalCapabilities`,
`allowedDevices`, `extraFlags`, `enableTun`, `interfaces`, `macvlans`.

Important details:

- `bindMounts` keys are **mount points inside the container**; `hostPath` is
  the host path. We bind the whole `/home/user/<svc>` directory to the same
  path, so `service.env` is readable by Podman inside the NixOS container, and
  each Podman volume can map a subpath exactly (§5).
- `forwardPorts` is implemented by systemd-nspawn `--port=proto:host:container`
  (DNAT on the host). It publishes on host interfaces (including `wt0`);
  restrict exposure with the host firewall.
- `ephemeral = true` means the container rootfs lives under
  `/run/nixos-containers/<name>` / tmpfs and is discarded on stop. All
  persistent data must be in `bindMounts` (from `/home/user/<svc>`).
- Container `config` is a full NixOS module evaluation. Pass `hostPkgs` via
  `specialArgs` and set `nixpkgs.pkgs = hostPkgs` to reuse host nixpkgs and
  avoid re-evaluation; set `system.stateVersion` explicitly (pass host value).
  Do **not** write `nixpkgs.pkgs = pkgs` inside the container config using the
  container's own `pkgs` argument — that causes infinite recursion.
- `networking.firewall.enable = false` inside the container: the host firewall
  and DNAT are the boundary; the container is on a private veth.
- `containers.<name>.autoStart = true` hooks `container@<name>.service` into
  `machines.target`.

### 3.2 How a NixOS container boots on a stateless host

1. Host evaluation produces the container's NixOS toplevel (a `/nix/store`
   path) and `/etc/nixos-containers/<name>.conf` (`SYSTEM_PATH`, network
   addresses, `HOST_PORT`).
2. On boot, host `/nix` (persistent) is mounted, so the container toplevel and
   all its dependencies are available; `/nix/store` is bind-mounted read-only
   into the container by systemd-nspawn (`--bind-ro=/nix/store`).
3. `container@<name>.service` preStart creates the rootfs (ephemeral:
   `/run/nixos-containers/<name>`, tmpfs), populates `/etc`, `/var` skeleton
   and `/etc/resolv.conf` (copied from host), then starts systemd-nspawn with
   the container's `/nix/store/.../init`. `RequiresMountsFor` includes the
   bind-mount host paths, so `/home/user/<svc>` is mounted before start.
4. Inside the container, its own systemd starts `virtualisation.podman` units
   and `podman-<svc>.service` (`virtualisation.oci-containers`).
5. `podman-<svc>.service` preStart removes any old container, loads the image
   if `imageFile`/`imageStream` is set (from `/nix/store`, visible inside the
   container), then `podman run ...` with the declared volumes/env file. On
   stop it stops/removes the container; with `ephemeral = true` the container
   rootfs and Podman storage are discarded.

Thus the host root can be tmpfs: the container OS, Podman binary, and images
all come from the persistent Nix store; only `/home/user/<svc>` carries state.

### 3.3 Networking inside the NixOS container

Recommended topology (used in this design):

- Outer NixOS container: `privateNetwork = true`, `hostAddress`/`localAddress`
  (unique `/24` per service, e.g. `10.233.<index>.0/24`), `forwardPorts` for
  each published host port.
- Inner Podman container: `networks = [ "host" ]` → `podman run --network=host`.
  Podman runs in the NixOS container's network namespace, so the service binds
  directly to the container's `eth0` (`10.233.<index>.2`). Do **not** pass
  `ports` to `virtualisation.oci-containers` in this mode (Podman ignores
  published ports with host networking); `services.server.<name>.ports` is
  consumed only by the outer `forwardPorts`.
- Outbound: host NAT masquerades the container veth traffic. Configure on the
  host:
  ```nix
  networking.nat = {
    enable = true;
    # iptables backend uses "ve-+"; nftables uses "ve-*" (nft wildcard).
    internalInterfaces = if config.networking.nftables.enable then [ "ve-*" ] else [ "ve-+" ];
    # externalInterface left null: masquerade on every egress (eth0 and wt0),
    # so containers can reach both the Xen uplink and NetBird peers.
    # If you set externalInterface = "eth0", add a second rule/NAT for wt0.
  };
  boot.kernel.sysctl."net.ipv4.ip_forward" = 1; # networking.nat also sets forwarding
  ```
  With `externalInterface = null`, `networking.nat` emits an unconditional
  masquerade for packets marked from `ve-+` (no `-o` restriction) and accepts
  forwarding from `ve-+`; `networking.nat`'s assertion only requires
  `externalInterface` when `forwardPorts` is used. **[verify on real NetBird
  + nftables/iptables combination]**
- Inbound: NetBird peer → host `wt0:<hostPort>` → systemd-nspawn DNAT →
  `10.233.<index>.2:<containerPort>` → service in Podman host netns.
  Host firewall allows only the intended ports on `wt0`.

Alternatives considered:

- **Podman default bridge (netavark) inside the NixOS container:** works, but
  needs a second NAT layer and `CAP_NET_ADMIN` inside the NixOS container; more
  moving parts for no benefit with one container per NixOS container. Could be
  used if you want per-service network isolation inside the NixOS container;
  then publish ports with Podman `ports` and also outer `forwardPorts` (mapping
  host → NixOS container eth0 → Podman bridge).
- **Rootless Podman + pasta/slirp4netns:** avoids rootful Podman, but requires
  user namespaces (`containers.<name>.privateUsers`/subuid setup), rootless
  storage, and port publishing through pasta; significantly more complex in a
  nested container. Keep rootful Podman inside the NixOS container for now.
- **`privateNetwork = false` (share host netns):** simplest networking (Podman
  publishes directly on host), but loses network isolation and lets Podman
  modify host firewall/routes; not recommended for this design.

### 3.4 Podman inside the NixOS container

```nix
virtualisation.podman.enable = true;
```
sets up `/etc/containers/*`, `podman` package, `virtualisation.containers`
(netavark backend), and the Podman systemd units. `virtualisation.oci-containers`
defaults to `backend = "podman"` and generates `podman-<name>.service`; it
runs `podman run` directly (no daemon required) with
`--cidfile`, `--cgroups=enabled`, `--sdnotify=conmon`, `-d`, `--replace`, etc.

Storage: default `virtualisation.containers.storage.settings.storage.driver =
"overlay"`, `graphroot = "/var/lib/containers/storage"` (tmpfs in an ephemeral
container). Images are re-loaded/pulled each boot. If RAM is tight or pulls are
slow, either:
- bind-mount a persistent graphroot under the service folder (exact path
  mirror, outer NixOS container mount):
  ```nix
  # host path /home/user/<svc>/var/lib/containers -> same path in NixOS container
  # (already covered by the whole /home/user/<svc> bind mount)
  virtualisation.containers.storage.settings.storage.graphroot =
    "/home/user/forgejo/var/lib/containers/storage";
  ```
  plus tmpfiles for `/home/user/forgejo/var/lib/containers/storage`; or
- use `containers.<name>.ephemeral = false` and persist
  `/var/lib/nixos-containers` (less stateless; rootfs state persists).

Nested-container caveats **[verify]**:
- Rootful Podman inside systemd-nspawn relies on cgroup delegation; the NixOS
  container unit has `Delegate = true`. If Podman fails with cgroup errors,
  check `podman info` inside the container and try
  `extraOptions = [ "--cgroups=disabled" ]` (oci-containers already passes
  `--cgroups=enabled`; passing both may conflict — test).
- Overlayfs on tmpfs generally works on modern kernels; if not, set
  `virtualisation.containers.storage.settings.storage.driver = "vfs"` (slower,
  more space).
- Do not run Podman on the host for these services; only inside each NixOS
  container.

### 3.5 DNS in containers (important with systemd-resolved)

`containers.<name>` sets `networking.useHostResolvConf = true` by default and
nixos-containers copies host `/etc/resolv.conf` into the container. If the
host uses `systemd-resolved`, that file is the stub `nameserver 127.0.0.53`,
which is the *container's* loopback and would break DNS unless the container
also runs resolved. Therefore, with resolved on the host:

```nix
# inside containers.<name>.config
networking.useHostResolvConf = false;   # required by resolved's assertion
services.resolved.enable = true;        # listens on 127.0.0.53 inside the container
services.resolved.fallbackDns = [ "1.1.1.1" "9.9.9.9" ];
services.resolved.extraConfig = "DNS=1.1.1.1 9.9.9.9";
```
The copied host stub `127.0.0.53` then hits the container's own resolved,
which forwards to the configured upstream. This was eval-tested. It does not
give containers NetBird MagicDNS names; use IPs/hostnames from the host or add
a resolver later (risk in §8). If you disable resolved on the host, remove the
container resolved config and the host's resolv.conf (DHCP/NetBird/openresolv)
is copied directly and used.

---

## 4. Building/loading OCI images from Nix

### 4.1 Comparison

| Approach | Output | oci-containers hook | Pros | Cons |
|---|---|---|---|---|
| Upstream registry image | none | `image = "..."; pull = "missing"` | simplest, upstream updates | runtime pull each boot (ephemeral storage), tag drift unless pinned by digest |
| `pkgs.dockerTools.pullImage` | docker-archive `.tar` | `imageFile = ...` | vendors upstream image in Nix store, pinned digest+hash, no runtime pull | update hash on version bump; store size |
| `pkgs.dockerTools.buildImage` | `.tar.gz` | `imageFile = ...` | built-in nixpkgs, simple | tar in store, duplicates closure, less layer reuse |
| `pkgs.dockerTools.streamLayeredImage` | executable stream | `imageStream = ...` | built-in, no tar in store, layered, direct `podman load` pipe | no registry push workflow; image must be named/tagged to match `image` |
| `nix2container.buildImage` | store image + skopeo scripts | not directly (`copyToPodman` writes containers-storage, not stdout) | no tar, fast layer reuse, registry push (`copyToRegistry`) | extra flake input; needs custom preStart/service to run `copyToPodman`; not a drop-in for `imageFile`/`imageStream` |

Recommendation: use upstream images for Forgejo/wmill (pinned tag/digest)
where they fit; use `dockerTools.streamLayeredImage` for Nix-built images; use
`dockerTools.pullImage` when you want an upstream image vendored in the Nix
store for fully offline/stateless boots. Keep `nix2container` for a future
registry-push workflow, not for `virtualisation.oci-containers` directly.

### 4.2 Snippets

**Upstream image (Forgejo):**
```nix
virtualisation.oci-containers.containers.forgejo = {
  image = "codeberg.org/forgejo/forgejo:17";  # pin minor/digest for reproducibility
  pull = "missing";
  # ...
};
```
For digest pinning: `image = "codeberg.org/forgejo/forgejo:17@sha256:...";`
(Podman accepts digest references; `pull = "missing"` pulls if absent.)

**Vendor upstream image into Nix store (`dockerTools.pullImage`):**
```nix
# get imageDigest with: skopeo inspect docker://codeberg.org/forgejo/forgejo:17 | jq -r .Digest
# get hash with: nix-prefetch-docker codeberg.org/forgejo/forgejo 17  (or run once with lib.fakeHash)
imageFile = pkgs.dockerTools.pullImage {
  imageName = "codeberg.org/forgejo/forgejo";
  imageDigest = "sha256:REPLACE_WITH_REGISTRY_DIGEST";
  finalImageName = "codeberg.org/forgejo/forgejo";
  finalImageTag = "17";
  hash = "sha256-REPLACE_WITH_NAR_HASH";
};
# image = "codeberg.org/forgejo/forgejo:17";  # must match finalImageName:finalImageTag
```
`pullImage` writes a docker-archive tar (`docker-archive://$out`); oci-containers
runs `podman load -i ${imageFile}` in preStart. **[verify hash workflow]**

**Nix-built image with `streamLayeredImage` (recommended for custom images):**
```nix
# [eval-tested]
image = "wmill-worker:local";
imageStream = pkgs.dockerTools.streamLayeredImage {
  name = "wmill-worker";
  tag = "local";
  contents = [ pkgs.bashInteractive pkgs.coreutils pkgs.cacert ];
  config = {
    Cmd = [ "${pkgs.windmill}/bin/windmill" "worker" ];
    Env = [ "SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt" ];
    WorkingDir = "/";
  };
};
```
`oci-containers` preStart does `${imageStream} | podman load`. `image` must be
the same `name:tag` the stream advertises.

**`buildImage` (tar file, simple):**
```nix
# [eval-tested]
image = "wmill-worker:local";
imageFile = pkgs.dockerTools.buildImage {
  name = "wmill-worker";
  tag = "local";
  copyToRoot = pkgs.buildEnv {
    name = "root";
    paths = [ pkgs.bashInteractive pkgs.coreutils pkgs.cacert pkgs.windmill ];
    pathsToLink = [ "/bin" "/etc" ];
  };
  config = {
    Cmd = [ "${pkgs.windmill}/bin/windmill" "worker" ];
    Env = [ "SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt" ];
    WorkingDir = "/";
  };
};
```
Output is `docker-image-wmill-worker.tar.gz`; `podman load -i` handles it.

**`nix2container` (if adopted):** `nix2container.buildImage` returns
`copyToPodman` (a skopeo script that copies `nix:<image>` to
`containers-storage:<name>:<tag>`) and `copyToRegistry`. It does not produce a
tar/stream for `imageFile`/`imageStream`. To use it declaratively, add a
custom systemd oneshot/preStart inside the NixOS container that runs
`copyToPodman` before `podman-<svc>.service` (requires `skopeo-nix2container`
in the container and writable Podman storage). Extra complexity for little
gain here; revisit if pushing images to a registry or building very large
layered images. **[verify API against pinned nix2container]**

When a plain upstream image is enough: Forgejo official image (actively
maintained, multi-arch, Podman-tested by upstream), Windmill official image,
and most standard services. Build with Nix when: the service has no official
OCI image (likely t3 server or a custom Beeper stack), you need extra Nix
packages/config baked in, or you want a fully pinned reproducible image.

---

## 5. File layout, mount mapping, service.env, secrets

### 5.1 Repo and runtime layout

```
/home/user/nixos-server/            # git repo (this project)
  flake.nix
  flake.lock
  docs/{spec.md,design.md}
  modules/
    xen-hvm.nix
    impermanence.nix
    base.nix
    netbird.nix
    services/server/default.nix     # interface module (services.server.<name>)
    services/server/forgejo.nix
    services/server/wmill.nix       # later
    services/server/beeper.nix      # later
    services/server/t3.nix          # later
  lib/mounts.nix

/home/user/<service_name>/          # runtime, persisted, NOT in git
  service.env                       # 0600 user:users, secrets/config
  <path>/...                        # exact mirror of container mount path
```

Examples:
- Forgejo: `/home/user/forgejo/service.env`, `/home/user/forgejo/data`
  mounted at `/data` in the Podman container.
- Generic: a mount entry `"/etc/data"` maps to
  `/home/user/<svc>/etc/data:/etc/data`; a mount `"/var/lib/foo"` maps to
  `/home/user/<svc>/var/lib/foo:/var/lib/foo`.

Rule: **only `user` exists as a human user; every service's persistent files
live under `/home/user/<service_name>/`; every Podman bind mount destination
`P` maps to `${serviceDir}/P` (same path under the service folder).**

The outer NixOS container bind-mounts `/home/user/<svc>` to the same path, so
Podman inside sees the exact paths and `service.env`.

### 5.2 Mount helper

```nix
# lib/mounts.nix
{ lib }:
let
  inherit (lib) optionalString;
in
rec {
  serviceDir = name: "/home/user/${name}";

  # mounts :: [ "/data" | { path = "/etc/data"; readOnly = true; } ]
  mountPath = m: if builtins.isString m then m else m.path;
  mountReadOnly = m: if builtins.isString m then false else (m.readOnly or false);

  # Podman -v flags: /home/user/<svc>/P:P[:ro]
  toVolumes = name: mounts:
    map (m:
      let p = mountPath m;
      in "${serviceDir name}${p}:${p}${optionalString (mountReadOnly m) ":ro"}"
    ) mounts;

  # tmpfiles entries: create host directories with the exact path mirror.
  toTmpfiles = name: user: group: mounts:
    map (m:
      let p = mountPath m;
      in "d ${serviceDir name}${p} 0750 ${user} ${group} -"
    ) mounts;
}
```

Usage in the service module:
```nix
volumes = toVolumes name svc.mounts;
systemd.tmpfiles.rules = [
  "d ${serviceDir name} 0755 ${svc.dataUser} ${svc.dataGroup} -"
  "f ${svc.envFile} 0600 ${svc.dataUser} ${svc.dataGroup} -"
] ++ toTmpfiles name svc.dataUser svc.dataGroup svc.mounts;
```
`f` creates `service.env` empty if missing and never truncates an existing
file. On first deployment, edit it as `user`:
```bash
sudo -u user install -m 600 /dev/null /home/user/forgejo/service.env
sudo -u user nano /home/user/forgejo/service.env
```

### 5.3 service.env injection

Use Podman's env file via `virtualisation.oci-containers`:

```nix
environmentFiles = [ "/home/user/forgejo/service.env" ];
```
which generates `--env-file /home/user/forgejo/service.env` in the Podman
command. The file is read by Podman inside the NixOS container; it is a plain
string path, so Nix never copies it to the store. Requirements: the path must
exist when the container starts (tmpfiles handles it), format is Podman
`--env-file` (`KEY=value`, `#` comments; no shell expansion). Changing
`service.env` requires restarting the Podman container:
`nixos-container run forgejo -- systemctl restart podman-forgejo`.

Why not `systemd.services.<name>.serviceConfig.EnvironmentFile`? That sets
environment variables for the *podman CLI process*, not for the container.
`oci-containers` only forwards `environment` (Nix attrs, goes into the store)
and `environmentFiles` (Podman `--env-file`). Use:
- `environment = { USER_UID = "1000"; USER_GID = "1000"; };` for non-secret
  static values (visible in Nix store; fine),
- `environmentFiles = [ "/home/user/<svc>/service.env" ]` for config and
  secrets,
- `systemd.services.podman-<svc>.serviceConfig.EnvironmentFile` only if you
  replace `virtualisation.oci-containers` with a hand-written systemd unit.

Secrets without committing:
- Runtime files live in `/home/user/<svc>/` outside the git repo
  (`/home/user/nixos-server`); never write `envFile = ./service.env` (Nix path
  literal → copied into `/nix/store`, world-readable). Always use an absolute
  string path.
- `service.env` is mode `0600`, owned by `user:users` (or `root:root` for
  host secrets). It is persisted by impermanence under `/persist/home/user`.
- Do not put secrets in `environment = { ... }` or in the flake.
- Future hardening: sops-nix/agenix decrypting to `/run/secrets/<svc>.env`
  with `environmentFiles = [ "/run/secrets/<svc>.env" ]` and a systemd
  ordering dependency (`preStart`/`wants`) before `podman-<svc>.service`.
- Back up `/home/user/<svc>` (includes service.env and app.ini-generated
  secrets); losing `service.env` may lose DB passwords/encryption keys.

---

## 6. Reusable per-service module interface

`services.server.<name>` generates the NixOS container, Podman container,
directories, env placeholder, NAT, and host firewall ports. Verified by
evaluating this module with Forgejo + a Nix-built image service against
nixpkgs 25.11.

```nix
# modules/services/server/default.nix  [eval-tested]
{ config, lib, pkgs, ... }:
let
  inherit (lib)
    mkOption mkEnableOption mkIf types mapAttrs mapAttrsToList mapAttrs'
    nameValuePair concatLists optionalString filterAttrs any attrValues;

  cfg = config.services.server;

  svcDir = name: "/home/user/${name}";
  mountPath = m: if builtins.isString m then m else m.path;
  mountReadOnly = m: if builtins.isString m then false else (m.readOnly or false);
  toVolumes = name: mounts:
    map (m:
      let p = mountPath m;
      in "${svcDir name}${p}:${p}${optionalString (mountReadOnly m) ":ro"}"
    ) mounts;

  serviceType = types.submodule ({ name, config, ... }: {
    options = {
      enable = mkEnableOption "service ${name}";
      # Unique per host; used for 10.233.<index>.0/24.
      index = mkOption { type = types.ints.positive; default = 1; };

      image = mkOption {
        type = types.str;
        description = "Image reference passed to podman run (name:tag, or digest).";
      };
      imageFile = mkOption {
        type = types.nullOr types.package;
        default = null;
        description = "Tar file to `podman load -i` (e.g. buildImage/pullImage).";
      };
      imageStream = mkOption {
        type = types.nullOr types.package;
        default = null;
        description = "Executable streaming a tar to stdout (streamLayeredImage).";
      };

      mounts = mkOption {
        type = types.listOf (types.either types.str (types.submodule {
          options = {
            path = mkOption { type = types.str; };
            readOnly = mkOption { type = types.bool; default = false; };
          };
        }));
        default = [ ];
        description = "Container paths; P maps to /home/user/<name>/P:P.";
      };

      ports = mkOption {
        type = types.listOf (types.submodule {
          options = {
            host = mkOption { type = types.port; };
            container = mkOption { type = types.port; };
            protocol = mkOption { type = types.enum [ "tcp" "udp" ]; default = "tcp"; };
          };
        });
        default = [ ];
        description = "Host -> NixOS-container ports (outer forwardPorts).";
      };

      envFile = mkOption {
        type = types.str;
        default = svcDir name + "/service.env";
      };
      environment = mkOption {
        type = types.attrsOf types.str;
        default = { };
        description = "Non-secret static env passed to podman -e.";
      };
      user = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "podman --user (null = image default, e.g. Forgejo root entrypoint).";
      };
      cmd = mkOption { type = types.listOf types.str; default = [ ]; };
      extraOptions = mkOption { type = types.listOf types.str; default = [ ]; };

      dataUser = mkOption { type = types.str; default = "user"; };
      dataGroup = mkOption { type = types.str; default = "users"; };

      hostAddress = mkOption {
        type = types.str;
        default = "10.233.${toString config.index}.1/24";
      };
      localAddress = mkOption {
        type = types.str;
        default = "10.233.${toString config.index}.2/24";
      };
    };
  });

  enabled = filterAttrs (_: s: s.enable) cfg;
in
{
  options.services.server = mkOption {
    type = types.attrsOf serviceType;
    default = { };
    description = "Declarative NixOS-container + Podman service definitions.";
  };

  config = mkIf (enabled != { }) {
    assertions = [
      {
        assertion = builtins.length (map (s: s.index) (attrValues enabled))
          == builtins.length (lib.unique (map (s: s.index) (attrValues enabled)));
        message = "services.server.<name>.index must be unique (it selects the 10.233.<index>.0/24 subnet).";
      }
    ] ++ mapAttrsToList (name: svc: {
      assertion = !(svc.imageFile != null && svc.imageStream != null);
      message = "services.server.${name}: set at most one of imageFile/imageStream.";
    }) enabled;

    networking.nat = {
      enable = true;
      internalInterfaces =
        if config.networking.nftables.enable then [ "ve-*" ] else [ "ve-+" ];
      # externalInterface = null -> masquerade on all egress (eth0 and wt0).
    };

    systemd.tmpfiles.rules = concatLists (mapAttrsToList (name: svc:
      [
        "d ${svcDir name} 0755 ${svc.dataUser} ${svc.dataGroup} -"
        "f ${svc.envFile} 0600 ${svc.dataUser} ${svc.dataGroup} -"
      ] ++ map (m:
        "d ${svcDir name}${mountPath m} 0750 ${svc.dataUser} ${svc.dataGroup} -"
      ) svc.mounts
    ) enabled);

    # Publish each service's ports on the host firewall, NetBird interface only.
    networking.firewall.interfaces.wt0.allowedTCPPorts =
      lib.concatMap (svc: map (p: p.host) (lib.filter (p: p.protocol == "tcp") svc.ports))
        (attrValues enabled);

    containers = mapAttrs (name: svc: {
      autoStart = true;
      ephemeral = true;
      privateNetwork = true;
      inherit (svc) hostAddress localAddress;
      forwardPorts = map (p: {
        inherit (p) protocol;
        hostPort = p.host;
        containerPort = p.container;
      }) svc.ports;
      bindMounts."${svcDir name}" = {
        hostPath = svcDir name;
        isReadOnly = false;
      };
      specialArgs = {
        hostPkgs = pkgs;
        hostStateVersion = config.system.stateVersion;
      };
      config = { config, lib, pkgs, hostPkgs, hostStateVersion, ... }: {
        nixpkgs.pkgs = hostPkgs;
        system.stateVersion = hostStateVersion;
        networking.useHostResolvConf = false;
        services.resolved.enable = true;
        services.resolved.fallbackDns = [ "1.1.1.1" "9.9.9.9" ];
        services.resolved.extraConfig = "DNS=1.1.1.1 9.9.9.9";
        virtualisation.podman.enable = true;
        networking.firewall.enable = false;
        virtualisation.oci-containers.containers.${name} = {
          inherit (svc) image imageFile imageStream environment user cmd extraOptions;
          volumes = toVolumes name svc.mounts;
          environmentFiles = [ svc.envFile ];
          networks = [ "host" ];   # share NixOS container netns; ports via outer forwardPorts
          pull = "missing";
          autoStart = true;
        };
      };
    }) enabled;
  };
}
```

Notes / extension points:
- The interface is deliberately service-agnostic: all four future services
  are just `services.server.<name> = { enable; index; image; mounts; ports;
  envFile; ... }`.
- `ports` only drives outer `forwardPorts` and host firewall. Inner Podman uses
  `networks = [ "host" ]`; if a service needs a different network mode, add a
  `networkMode` option and pass it to `oci-containers.networks` (and then set
  Podman `ports` as well).
- `mounts` accepts strings or `{ path; readOnly; }`; the exact path mirror is
  enforced by `toVolumes`/tmpfiles.
- Add `dependsOn`/`preRunExtraOptions`/`devices`/`capabilities` only when a
  service needs them; keep the interface minimal until then.
- `index` must be unique (1=forgejo, 2=wmill, 3=beeper, 4=t3). Alternatively
  expose explicit `hostAddress`/`localAddress`; both are options.

Example declarations:

```nix
# modules/services/forgejo.nix
{ ... }:
{
  services.server.forgejo = {
    enable = true;
    index = 1;
    image = "codeberg.org/forgejo/forgejo:17";
    mounts = [ "/data" ];
    ports = [
      { host = 3000; container = 3000; }  # HTTP
      { host = 2222; container = 22; }    # Git SSH
    ];
    environment = { USER_UID = "1000"; USER_GID = "1000"; };
    # envFile default: /home/user/forgejo/service.env
    # user = null -> image entrypoint runs as root and drops to git (uid 1000)
  };
}

# modules/services/wmill.nix (later)
{ ... }:
{
  services.server.wmill = {
    enable = true;
    index = 2;
    image = "ghcr.io/windmill-labs/windmill:main"; # pin a release tag
    cmd = [ "windmill" "worker" ];                  # or MODE=worker in env; verify tag
    mounts = [ ];                                   # cache/tmp is disposable
    # envFile: /home/user/wmill/service.env
    # user = "1000:1000"; extraOptions = [ ... ];
  };
}
```

---

## 7. Forgejo service design

### 7.1 Image and runtime

- Use the official upstream image `codeberg.org/forgejo/forgejo:17` (pin a
  minor tag or digest; mirror `data.forgejo.org` if Codeberg is unreachable).
  It is multi-arch, rootful Podman is supported by upstream, and it runs an
  entrypoint as root that drops to the `git` user (uid 1000). No Nix-built
  image is needed initially. `pull = "missing"`; optionally vendor with
  `dockerTools.pullImage` (§4.2) for deterministic offline boots.
- Do **not** set `user = "1000:1000"` for the standard image: its entrypoint
  edits `/etc/passwd` and starts s6 as root before dropping to `git`. Leave
  `user = null` (image default root). The rootless image is an alternative
  (`17-rootless`, `user = "1024:100"`, data at `/var/lib/gitea`), but more
  fiddly with SSH and permissions.
- Data: `/data` in the container maps to `/home/user/forgejo/data` on the host
  (contains `git` repositories, `gitea`/`forgejo` conf/app.ini, SQLite DB, LFS,
  attachments, generated secrets). This is the only persistent volume.
- DB choice: **SQLite** (default) — single container, no sidecar, fits the
  one-service-one-container model and small/personal scale. If you later need
  PostgreSQL, add a separate `services.server.forgejo-db` (postgres image,
  mount `/var/lib/postgresql/data`, no host port) and point Forgejo at it via
  `FORGEJO__database__*` in `service.env`; or a separate NixOS Postgres
  service. Note the `services.server` module can express both as separate
  NixOS containers; Forgejo's DB host would be the DB container's
  `10.233.<index>.2` address (or add a shared bridge). Keep SQLite for step 2.

### 7.2 Ports / URLs

- HTTP: container 3000 -> NixOS container 3000 -> host `forwardPorts` 3000.
- SSH: container 22 -> NixOS container 22 -> host `forwardPorts` 2222.
- Firewall: `wt0` allows 3000 and 2222 (module derives this from `ports`).
- NetBird gives the host a mesh IP/hostname; set in `service.env`:
  `FORGEJO__server__DOMAIN=<netbird-hostname-or-ip>`,
  `FORGEJO__server__ROOT_URL=http://<netbird-hostname-or-ip>:3000/`,
  `FORGEJO__server__SSH_DOMAIN=<same host>`,
  `FORGEJO__server__SSH_PORT=2222` (advertised clone URL),
  `FORGEJO__server__SSH_LISTEN_PORT=22` (actual listener in container),
  `FORGEJO__server__HTTP_PORT=3000`.
- No TLS initially: NetBird's WireGuard encrypts traffic in transit. Add a
  reverse proxy (Caddy/Traefik as another service) or Forgejo's built-in
  HTTPS later if browser-trusted TLS is required. Clone URL: 
  `ssh://git@<host>:2222/owner/repo.git`.

### 7.3 service.env contents

`/home/user/forgejo/service.env` (mode 0600, user:users, not committed):
```dotenv
# --- Forgejo image user ---
USER_UID=1000
USER_GID=1000

# --- Server ---
FORGEJO__server__DOMAIN=server.netbird.cloud
FORGEJO__server__ROOT_URL=http://server.netbird.cloud:3000/
FORGEJO__server__SSH_DOMAIN=server.netbird.cloud
FORGEJO__server__SSH_PORT=2222
FORGEJO__server__SSH_LISTEN_PORT=22
FORGEJO__server__HTTP_PORT=3000
FORGEJO__service__DISABLE_REGISTRATION=true
FORGEJO__database__DB_TYPE=sqlite3

# --- Secrets (optional here; Forgejo generates into /data/.../conf/app.ini if omitted) ---
# Generate with: openssl rand -hex 32  (or `forgejo generate secret SECRET_KEY`)
FORGEJO__security__SECRET_KEY=CHANGE_ME_64_HEX
FORGEJO__oauth2__JWT_SECRET=CHANGE_ME_64_HEX
# Set after initial setup so the installer page is locked:
# FORGEJO__security__INSTALL_LOCK=true
```
Notes:
- Env names are `FORGEJO__<section>__<KEY>` (case-insensitive section; double
  underscore). They override `app.ini` on every start and cannot remove an
  existing value. `app.ini` and generated secrets live in
  `/home/user/forgejo/data/.../conf/app.ini`; back up the whole `data/`.
- First run: leave `INSTALL_LOCK` unset, open `http://<host>:3000/`, create the
  admin user and site settings (or run
  `nixos-container run forgejo -- podman exec -u git forgejo forgejo admin user create --username admin --password '...' --email you@example.com --admin`),
  then set `FORGEJO__security__INSTALL_LOCK=true` and restart
  `podman-forgejo`. `SECRET_KEY`/`JWT_SECRET` can be pre-set in `service.env`
  or left for Forgejo to generate into `app.ini`.
- Data dir ownership: host `/home/user/forgejo/data` created `0750 user:users`
  (uid 1000); the entrypoint chowns to uid/gid 1000 on start. Host `user`
  (uid 1000) owns it either way.
- Backups: stop or quiesce, archive `/home/user/forgejo/data` (includes SQLite
  DB, repos, app.ini secrets), or use `forgejo dump` inside the container.
- Upgrades: change image tag, `nixos-rebuild switch`, check Forgejo release
  notes (SQLite migrations run on start).

### 7.4 Short notes on the other services (same interface)

- **wmill worker:** `image = "ghcr.io/windmill-labs/windmill:<release>"`,
  `cmd = [ "windmill" "worker" ]` (or `MODE=worker` env; verify against the
  chosen tag), `mounts = [ ]` (worker cache is disposable; mount `/tmp` or a
  cache dir only if needed), no `ports`. `service.env`: `DATABASE_URL`
  (Postgres; either a remote Windmill DB or a separate `services.server` DB
  container), `BASE_URL`, `WORKER_GROUP`, `WORKER_TAGS`. Worker needs outbound
  internet; no inbound port. If scripts need Docker, prefer Windmill's nsjail
  sandbox rather than mounting a Podman socket; mounting a socket would require
  a special `extraOptions` and breaks the isolation model. A Nix-built image
  is only needed if you need extra Python/Go/system packages baked in.
- **beeper server:** ambiguous: "Beeper self-host" is normally a Matrix
  homeserver + bridges (multiple containers), while Beeper Bridge Manager
  (`ghcr.io/selfref/beeper-bridge-manager` or official `bbctl`) is a single
  container with `/data` state and no ports, using `MATRIX_ACCESS_TOKEN`,
  `BRIDGES`, `DATA_DIR=/data`. Fit with `mounts = [ "/data" ]`, `service.env`
  for the token, no `ports`. If the full Beeper self-host stack is meant,
  model each component (Synapse, bridges, etc.) as its own
  `services.server.<component>` entry or one image with a supervisor; confirm
  scope before step 3. **[verify image choice]**
- **t3 server:** likely no official OCI image; build with
  `dockerTools.streamLayeredImage` (or `buildImage`) from the pinned T3
  source/package. `image = "t3-server:local"`, `imageStream = ...`, `mounts =
  [ "/data" ]` (projects/threads/config), `ports = [ { host = 3773; container
  = 3773; } ]`, `service.env` for auth/tokens, `user = "1000:1000"`. If it
  needs to spawn sandboxes/containers, that requires nested Podman/Docker
  access — decide before step 3 (risk in §8). **[verify]**

---

## 8. Rollout plan (matches spec steps 0–3) and open questions/risks

### Step 0 — user creates the Xen HVM guest

- Create the HVM with SeaBIOS (or note if pygrub), a disk, and serial console
  access. Suggested disk layout: `BOOT` 1G, `NIX` 10–20G, `PERSIST` rest.
- Install NixOS (ISO install with tmpfs root or normal ext4 first, then switch
  to tmpfs; see below). Confirm `lsblk` device names (`xvda` vs `sda`) and
  whether the Xen host uses pygrub.
- If installing directly with tmpfs root from the ISO:
  ```bash
  # in the NixOS installer (destructive; adjust device)
  parted /dev/xvda -- mklabel msdos
  parted /dev/xvda -- mkpart primary ext4 1MiB 1GiB
  parted /dev/xvda -- mkpart primary ext4 1GiB 16GiB
  parted /dev/xvda -- mkpart primary ext4 16GiB 100%
  mkfs.ext4 -L BOOT /dev/xvda1
  mkfs.ext4 -L NIX  /dev/xvda2
  mkfs.ext4 -L PERSIST /dev/xvda3
  mount -t tmpfs none /mnt
  mkdir -p /mnt/{boot,nix,persist}
  mount /dev/xvda1 /mnt/boot
  mount /dev/xvda2 /mnt/nix
  mount /dev/xvda3 /mnt/persist
  # clone/copy this repo to /mnt/home/user/nixos-server, then:
  nixos-install --root /mnt --flake /mnt/home/user/nixos-server#server
  ```
  Create `/mnt/persist/secrets/user.passwd` (hash) before first boot if using
  `hashedPasswordFile`. Alternatively install normally and migrate to tmpfs
  after step 1; the flake config is the same once `/persist` exists.
- Ensure the VM has outbound network/DHCP and serial console login.

### Step 1 — headless base + NetBird

1. Add `flake.nix`, `modules/xen-hvm.nix`, `modules/impermanence.nix`,
   `modules/base.nix`, `modules/netbird.nix`; create `service` module skeleton
   later.
2. `sudo nixos-rebuild switch --flake /home/user/nixos-server#server` (or
   `nixos-rebuild boot` + reboot for the first tmpfs-root activation).
3. Verify: `systemctl status netbird`, `ip addr show wt0`,
   `netbird status`; SSH from a NetBird peer to `<host>:22`; serial console
   works; `/persist` and `/home/user` persist across reboot.
4. Enroll NetBird with a one-off setup key (§2.2); delete the key file; verify
   state survives reboot.
5. Confirm host firewall: only `wt0` SSH/services exposed; UDP 51820 reachable
   as needed.

### Step 2 — Forgejo

1. Add `modules/services/server/default.nix`, `modules/services/forgejo.nix`
   with `services.server.forgejo` (§6, §7).
2. `nixos-rebuild switch`; create `/home/user/forgejo/service.env` (0600) with
   `DOMAIN`/`ROOT_URL` set to the host's NetBird name/IP; create
   `/home/user/forgejo/data` (tmpfiles already creates it).
3. Check: `nixos-container list`, `systemctl status container@forgejo`,
   `nixos-container run forgejo -- systemctl status podman-forgejo`,
   `nixos-container run forgejo -- podman ps`, `podman logs forgejo`; open
   `http://<host>:3000/`; clone over `ssh://git@<host>:2222/...`.
4. Complete Forgejo setup, set `INSTALL_LOCK=true`, restart Podman container;
   verify reboot persistence (container ephemeral, `/home/user/forgejo`
   persisted).
5. Test container outbound (Forgejo pulling avatars/webhooks or
   `nixos-container run forgejo -- curl -I https://codeberg.org`); verify NAT
   on both `eth0` and `wt0` if needed.

### Step 3 — add wmill worker, beeper server, t3 server one by one

For each: add `modules/services/<name>.nix` with
`services.server.<name> = { enable = true; index = N+1; image = ...; mounts =
[ ... ]; ports = ...; };`; create `/home/user/<name>/service.env`; rebuild;
check logs/ports/persistence. Keep `index` unique. Beeper/t3 may require
image-building or multi-container decisions (see §7.4).

### Open questions / risks

1. **Xen boot/device details:** `/dev/xvda` vs `/dev/sda`, SeaBIOS vs pygrub,
   serial console availability; confirm in step 0. `xen-domU.nix` is PV-only.
2. **NetBird setup-key option:** 25.11 has no `login.setupKeyFile`; use manual
   enrollment or the custom oneshot. `login.*` is on nixpkgs master; verify if
   pinning unstable. NetBird enrollment requires network; serial console is
   the fallback.
3. **NetBird + container NAT/NAT rules:** `networking.nat` with
   `externalInterface = null` masquerades all egress (including `wt0`); verify
   it coexists with NetBird's own iptables/nftables rules and that containers
   can reach both internet and NetBird peers. If `externalInterface = "eth0"`
   is used instead, add explicit masquerade for `wt0`. If `nftables.enable`,
   `internalInterfaces` must be `ve-*`, not `ve-+`.
4. **Container DNS vs NetBird MagicDNS:** containers run their own resolved
   with static upstream DNS; they do not resolve `*.netbird.cloud` names.
   Use host IPs/hostnames or configure a resolver if services need MagicDNS.
5. **Nested Podman in systemd-nspawn:** cgroup delegation/overlay-on-tmpfs;
   if Podman fails, check `podman info`, cgroup errors, and try `vfs` storage
   or persistent graphroot. This is the main runtime risk of the nested model.
6. **RAM/tmpfs:** ephemeral container rootfs and Podman image storage live in
   RAM. With 4 services and large images, size the VM RAM (or persist
   graphroot / use non-ephemeral containers). Host root tmpfs `size=2G` is a
   cap, not preallocation.
7. **Image supply/reproducibility:** upstream tags move; pin digests or vendor
   with `dockerTools.pullImage`; Nix-built images via `streamLayeredImage`
   need `image` name:tag to match. `dockerTools.pullImage` hash workflow needs
   `nix-prefetch-docker`/`skopeo` verification.
8. **Service.env secrets:** file is persisted and root/user readable; back it
   up; do not commit. Future sops-nix/agenix integration changes
   `environmentFiles` to `/run/secrets/...` with ordering. Forgejo `app.ini`
   secrets generated on first start also need backup.
9. **Forgejo:** SQLite is fine for small scale; no TLS initially (NetBird
   encrypts transport, but browser trust/clone URLs use `http://` and
   `ssh://...:2222`). Confirm NetBird hostname/IP in `ROOT_URL`, and confirm
   image's internal SSH listener port (`SSH_LISTEN_PORT=22` while
   `SSH_PORT=2222` advertised). Backups/upgrades need care.
10. **Beeper/t3 scope:** Beeper self-host may be a multi-container stack, not
    a single "beeper server"; t3 may need a Nix-built image and possibly
    nested container/sandbox access. Resolve before step 3.
11. **`nixos-generators`:** no `xen` format; stock `raw`/`qcow` conflict with
    tmpfs root + 3 partitions. Use ISO install + `nixos-rebuild`, or custom
    `make-disk-image.nix` if an image is required.
12. **Port exposure on `eth0`:** `forwardPorts` DNATs on all host interfaces;
    the host firewall only opens `wt0`, but confirm firewall/forward behavior
    on the Xen uplink so services are not reachable from the Xen network
    unintentionally.
13. **`system.autoUpgrade` + flake:** if enabled, ensure the flake path and
    `nix.gc` behave with the tmpfs root and committed lock; test before relying
    on unattended upgrades.
14. **`users.mutableUsers = false` + `hashedPasswordFile`:** missing hash file
    at activation can break user setup; create it during install and keep it
    persisted. Sudo passwordless is a deliberate trade-off for a key-only
    server.

---

### Appendix: verification log (for the implementer)

- Evaluated with nixpkgs 25.11pre834687 (local channel):
  - `services.netbird.enable = true` + `clients.default` options.
  - `containers.<name>` with `ephemeral`, `privateNetwork`, `forwardPorts`,
    `bindMounts`, `specialArgs`, nested `virtualisation.podman.enable`,
    `virtualisation.oci-containers.containers.<name>` with `imageStream`,
    `environmentFiles` (absolute string), `networks = [ "host" ]`.
  - `services.resolved` inside container requires
    `networking.useHostResolvConf = false` (assertion otherwise).
  - `nixpkgs.pkgs = hostPkgs` + `specialArgs` works; assigning container's own
    `pkgs` recursively fails.
  - `dockerTools.streamLayeredImage` and `dockerTools.buildImage` argument
    names (`contents`, `copyToRoot`, `config.Cmd`, `config.Env`).
  - impermanence module from `github.com/nix-community/impermanence` with
    `environment.persistence."/persist".{directories,files}` on 25.11.
  - `services.netbird.clients.default.login` does **not** exist on 25.11; it
    exists on nixpkgs master (verified from master's `netbird.nix`).
- Not built/booted: Xen HVM boot, nested Podman runtime, NetBird enrollment,
  Forgejo image start, NAT/NetBird coexistence. Treat these as **[verify]** on
  the real VM.
