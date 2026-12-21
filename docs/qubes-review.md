# Qubes OS compatibility review — NixOS HVM server

Scope: review `docs/spec.md`, `docs/design.md` and the implementation
(`flake.nix`, `hosts/server/default.nix`, `modules/{stateless,netbird,service}.nix`,
`services/forgejo.nix`) for deployment as a **Qubes OS 4.x HVM StandaloneVM**
(dom0 is Qubes, the box is a standalone HVM qube).

Method: Qubes docs (4.3: Standalones and HVMs, Managing qube kernels, Firewall,
Volume backup/revert, Resize disk image), Qubes source (`qubes-core-admin`
4.3: `templates/libvirt/xen.xml`, `qubes/vm/{qubesvm,standalonevm,mix/net}.py`,
`qubes/firewall.py`, `qubes/storage/*`), and a live check inside a Qubes 4.3
qube (Debian 12 PVH, Qubes kernel `7.0.6-1.qubes`, NetBird 0.85.1, Docker
Engine rootful). The live qube is PVH, not HVM; HVM-only items are marked
**[verify]**.

---

## 0. Verdict at a glance

| Area | Design assumption | Verdict |
|---|---|---|
| HVM boot, own kernel + GRUB on `/dev/xvda` | GRUB/SeaBIOS, `/boot` partition | **Holds**, but you must set `qvm-prefs kernel ''` + `virt_mode hvm`; Qubes defaults HVM to a dom0-provided kernel, which will not boot NixOS. |
| No grub / no `/boot`, direct kernel boot from dom0 | optional alternative | **Possible but not recommended**: Qubes HVM loads a dom0 kernel via the stubdomain using `modules.img` (copies of `vmlinuz`/`initramfs` at its root) + `default-kernelopts-common.txt`. You still need a *NixOS* kernel/initrd (not Qubes' dom0 kernel), and every kernel update needs a manual copy to dom0 (no qrexec). |
| Qubes tools / qrexec | not mentioned | **Not needed.** Do not install `qubes-guest`; clear `qrexec` feature. Lose `qvm-run`, `qvm-copy`, clipboard, dom0 time sync, ballooning, ResizeDisk events; manage via SSH over NetBird + `qvm-console-dispvm`. |
| Static NIC `eth0`, disks `xvda/xvdb/xvdc` | `eth0`, `/dev/xvda` | **Holds** with `xen-blkfront`/`xen-netfront` in initrd. Qubes HVM has no DHCP for PV netfront; static `/32` + gateway + Qubes DNS is mandatory. |
| Qubes networking / NetBird host-level | DHCP + NetBird | **Changes**: no DHCP; static IP/gateway/DNS; Qubes firewall in netvm (default allow-all); NetBird works inside the qube (kernel WireGuard, TUN, MSS clamp verified). |
| Persistence / stateless tmpfs root | tmpfs `/` + `/boot`, `/persist` | **Holds, but remap**: `/boot` + `/nix` on `root.img` (`xvda`), `/persist` on `private.img` (`xvdb`). `volatile.img` unused. Qubes snapshots/revert/backup are complementary, not conflicting. |
| Nested containers (nspawn + Podman) | needs cgroups/namespaces | **Holds**: no nested virtualization needed; Qubes exposes no `vmx`/`svm` (KVM impossible), but namespaces/cgroups v2/seccomp/overlayfs work in the guest kernel. Fix NixOS-container `DevicePolicy=closed`/`allowedDevices` and `--cgroup-manager=cgroupfs`. |
| Security / policy | wt0-only firewall | **Changes**: Qubes firewall is outside the qube and cannot see inside WireGuard; restrict NixOS firewall on `wt0` explicitly; no qrexec agent (good); inter-qube access needs NetBird client or sys-firewall nft rules. |

---

## 1. Boot, kernel, stubdomain, Qubes tools

### 1.1 How Qubes HVM actually boots

Qubes HVM (`virt_mode=hvm`) uses `hvmloader`/SeaBIOS and a Linux stubdomain
for device emulation (`templates/libvirt/xen.xml`: HVM branch sets
`<loader type="rom">hvmloader</loader>`, `<boot dev="cdrom"/><boot dev="hd"/>`
and never passes `<kernel>`/`<initrd>` to libvirt). Two kernel modes:

1. **Kernel provided by the qube** (`qvm-prefs <vm> kernel ''`): SeaBIOS boots
   the bootloader in `root.img` (`/dev/xvda`). This is the design's GRUB path.
   Qubes docs: "make sure Kernel is set to `(none)`" for HVM installs.
2. **Kernel provided by dom0** (Qubes default for a new HVM): Qubes passes its
   own kernel/initramfs to the stubdomain; for HVM the kernel/initramfs are
   loaded by qemu from `modules.img` in `/var/lib/qubes/vm-kernels/<ver>/`
   (issue #2822: "If vmlinuz is absent, or modules.img not provided at all, no
   direct kernel boot happens; VM boots from bootloader on root.img").
   Kernel dir layout: `vmlinuz`, `initramfs`, `modules.img` (ext4 containing
   copies of `vmlinuz` + `initramfs` at its root), optional
   `default-kernelopts-common.txt`.

**Verdict:** keep the design's GRUB-on-`xvda` path and set
`qvm-prefs nixos-server kernel ''` + `virt_mode hvm`. Qubes' default
dom0 kernel is **not** usable: the Qubes initramfs expects `/dev/mapper/dmroot`
and Qubes' own module set; a NixOS initrd built for a different kernel version
fails module vermagic checks. If you want direct kernel boot, use the NixOS
`kernel`+`initrd`, not the Qubes dom0 kernel:

```sh
# dom0, as root — only if you really want no grub inside the guest
mkdir -p /var/lib/qubes/vm-kernels/nixos-server
# copy NixOS /run/current-system/kernel and initrd into this dir (see transfer caveat below)
cp kernel vmlinuz; cp initrd initramfs
# modules.img MUST contain vmlinuz + initramfs at its root for stubdomain qemu
mkdir -p /tmp/km && cp vmlinuz initramfs /tmp/km/
mke2fs -t ext4 -d /tmp/km -F modules.img 64M
# override Qubes default root=/dev/mapper/dmroot ro nomodeset console=hvc0 ...
printf '%s\n' 'console=hvc0 nomodeset' > default-kernelopts-common.txt
qvm-prefs nixos-server kernel nixos-server
qvm-prefs nixos-server kernelopts 'console=hvc0 nomodeset'
```

Caveat: every NixOS kernel/initrd update must be re-copied to dom0 and
`modules.img` rebuilt. Without a qrexec agent in the qube, transferring files
from the qube to dom0 is awkward (dom0 has no network; `qvm-run --pass-io`
needs qrexec; mounting qube volumes in dom0 is discouraged). Prefer qube-provided
kernel + GRUB.

### 1.2 GRUB and boot partition

With `kernel=''`, NixOS `boot.loader.grub.device = "/dev/xvda"` works: Qubes
`root.img` is a raw block device attached as `xvda`; SeaBIOS boots the MBR.
Keep `efiSupport = false` (Qubes HVM uses SeaBIOS unless the `uefi` feature is
set). GPT + `bios_grub` (README layout) should work, but MBR/msdos is the
simplest SeaBIOS path — use it for a fresh install unless you need GPT.
**[verify]** GRUB BIOS on GPT/`bios_grub` under Qubes HVM SeaBIOS.

The design's `/boot` partition stays inside `root.img` (there is no separate
Qubes boot volume). GRUB's serial terminal config is useless: Qubes HVM does
not expose an emulated serial port to Linux HVM guests by default (Qubes issue
#5899); only the Xen PV console `hvc0` is available. Set `boot.loader.timeout = 1`
(the menu is invisible on the headless console).

### 1.3 Kernel cmdline, console, video

Qubes HVM has the Xen PV console (`<console type="pty"><target type="xen"
port="0"/></console>`), which Linux exposes as `hvc0` (`hvc_xen` is built into
the NixOS kernel: `common-config.nix` has `HVC_XEN = yes`). Qubes' own default
kernelopts use `console=hvc0`, so this is the supported console. Serial output
lands in dom0 `/var/log/xen/console/guest-<vm>.log`; `qvm-console-dispvm <vm>`
(Qubes 4.3: `qvm-console <vm>`) connects to it through dom0's
`admin.vm.Console`, independent of guest qrexec. **[verify]** on HVM without
qrexec agent.

Required deltas (currently `hosts/server/default.nix` only has commented
`kernelParams`, no initrd `xen-blkfront`):

```nix
boot.initrd.kernelModules = [ "xen-blkfront" "xen-netfront" ];   # MUST: find xvda/xvdb before stage 2
boot.kernelModules = [ "xen-blkfront" "xen-netfront" "xenfs" ];
boot.kernelParams = [ "console=hvc0" "nomodeset" "random.trust_cpu=on" ];
boot.blacklistedKernelModules = [ "xen_fbfront" "bochs_drm" ];   # Qubes HVM VGA soft-lockup workaround
systemd.services."serial-getty@hvc0".enable = true;              # or rely on systemd-getty-generator
```

Current config has `xen_blkfront`/`xen_netfront` only in
`boot.initrd.availableKernelModules` (underscores) and `boot.kernelModules`.
`availableKernelModules` relies on udev modalias autoload and is not reliable
for Xen bus devices in initrd; explicitly load them in `initrd.kernelModules`
with hyphen names (matching nixpkgs `xen-domU.nix` / `amazon-image.nix`).

Headless video: Qubes HVM emulates VGA (bochs) in the stubdomain; `bochs_drm`
can soft-lockup (Qubes HVM troubleshooting). Blacklist it and set
`nomodeset`. After install you can also set `qvm-features nixos-server
video-model none` to drop emulated VGA and save stubdomain memory; keep VGA
during ISO install. **[verify]** console/`hvc0` still works with video-model
none.

### 1.4 Stubdomain

Qubes HVM always runs a device-model stubdomain (`linux-stubdom` feature
default true; ~128 MiB + 16 MiB video overhead, `qubesvm.py`). It only emulates
devices; it does not constrain guest syscalls, cgroups, namespaces or mounts.
`stubdom-qrexec` is for Windows QWT, not needed. No action required; size dom0
memory accordingly and note guest `memory` is separate from stubdomain memory.

### 1.5 Qubes tools (qubes-guest / qrexec)

Not needed for a headless server; nixpkgs 25.11 has no full `qubes-guest`
package (only `qubes-core-vchan-xen`; the `qubes-nixos-template` project is
out-of-tree). Without the agent:

- no `qvm-run`, `qvm-copy`, clipboard, GUI agent, Qubes updates proxy;
- no `qubes.SetDateTime` from dom0 → keep `services.timesyncd` enabled
  (NixOS default true on non-containers) and allow outbound UDP 123 if you
  restrict the Qubes firewall;
- no memory ballooning → set static `memory` and `maxmem 0`;
- no `qubes.ResizeDisk` → grow partitions/filesystems manually after
  `qvm-volume extend`;
- Qubes does not wait for qrexec if the feature is unset; make it explicit:
  `qvm-features nixos-server qrexec ''`;
- `qvm-shutdown` relies on ACPI poweroff via the stubdomain. NixOS systemd
  handles the ACPI power button, but container/Podman stop can exceed 60 s:
  set `qvm-prefs nixos-server shutdown_timeout 180`; test clean shutdown
  **[verify]** (fallback `qvm-kill`).

---

## 2. Qubes networking, NetBird, DNS, firewall

### 2.1 Qubes networking model (no DHCP for PV netfront)

Qubes assigns each qube a static IP (`10.137.<netvm-subnet>.<qid>`, shown as
`/32`), a gateway (the net qube's visible IP — **not** necessarily `10.137.x.1`;
in the live Qubes 4.3 qube it was `10.138.10.87`), and virtual DNS
`10.139.1.1` / `10.139.1.2` (QubesDB keys `/qubes-ip`, `/qubes-gateway`,
`/qubes-netmask`, `/qubes-primary-dns`, `/qubes-secondary-dns`). The stubdomain
DHCP server only serves the emulated NIC; Linux with `xen-netfront` bypasses
it and gets **no DHCP** (Qubes docs, Standalones and HVMs). Therefore:

- `networking.useDHCP = false` (currently `lib.mkDefault true` in
  `hosts/server/default.nix`);
- static address with `prefixLength = 32` (as Qubes sets it), gateway via
  `networking.defaultGateway = { address = "<gateway>"; interface = "eth0"; }`.
  NixOS scripted networking first adds a host route to the gateway, then the
  default route, which is exactly Qubes' `onlink` setup (`/usr/lib/qubes/setup-ip`).
  Do not use `prefixLength = 16`/`24`: the gateway can be outside the IP subnet.
- `networking.nameservers = [ "10.139.1.1" "10.139.1.2" ];` — mandatory: with
  no DHCP there is no DNS before NetBird enrollment, and enrollment itself
  needs DNS.
- interface name: Xen netfront is a xenbus device, not PCI; Linux names it
  `eth0` (confirmed in Qubes qube). If NixOS predictable names rename it,
  set `networking.usePredictableInterfaceNames = false` **[verify]**.

Recommended `modules/qubes.nix`:

```nix
{ config, lib, pkgs, ... }:
let cfg = config.server.qubes; in
{
  options.server.qubes = {
    enable = lib.mkEnableOption "Qubes OS HVM guest";
    ip = lib.mkOption { type = lib.types.str; example = "10.137.0.50"; };
    gateway = lib.mkOption { type = lib.types.str; example = "10.138.10.87"; };
    nameservers = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "10.139.1.1" "10.139.1.2" ];
    };
  };
  config = lib.mkIf cfg.enable {
    networking.useDHCP = lib.mkForce false;
    networking.interfaces.eth0.ipv4.addresses = [
      { address = cfg.ip; prefixLength = 32; }
    ];
    networking.defaultGateway = { address = cfg.gateway; interface = "eth0"; };
    networking.nameservers = cfg.nameservers;

    boot.initrd.kernelModules = [ "xen-blkfront" "xen-netfront" ];
    boot.kernelModules = [ "xen-blkfront" "xen-netfront" "xenfs" ];
    boot.kernelParams = [ "console=hvc0" "nomodeset" "random.trust_cpu=on" ];
    boot.blacklistedKernelModules = [ "xen_fbfront" "bochs_drm" ];
    systemd.services."serial-getty@hvc0".enable = true;

    boot.loader.grub = {
      enable = true;
      device = lib.mkForce "/dev/xvda";
      efiSupport = false;
    };
    boot.loader.timeout = lib.mkDefault 1;

    # NetBird + NAT + containers: asymmetric routes via wt0/eth0
    networking.firewall.checkReversePath = lib.mkDefault "loose";
  };
}
```

Import it in `hosts/server/default.nix` and set
`server.qubes = { enable = true; ip = "..."; gateway = "..."; };`.

### 2.2 DNS / resolved

Implementation currently does **not** enable `services.resolved` (design's
`base.nix` did), and `modules/service.nix` containers do not configure
`useHostResolvConf = false` / resolved either. In Qubes:

- Host: enable `services.resolved = true` with Qubes DNS as upstream
  (`networking.nameservers = [ "10.139.1.1" "10.139.1.2" ]`); NetBird then
  configures MagicDNS per-link on `wt0` via resolved D-Bus (the NixOS NetBird
  module installs the polkit rules; `hardened=false` runs as root anyway).
  If resolved is disabled, NetBird overwrites `/etc/resolv.conf` with its own
  resolver (observed in the live qube: `nameserver 100.79.169.30`, `search
  netbird.selfhosted`); it still forwards non-MagicDNS queries to upstream, so
  it works, but resolved is cleaner and matches the design.
- Containers: must **not** inherit the host stub or NetBird-only
  `resolv.conf` (the host `wt0` IP `100.x` is not reachable from the
  container netns, and host firewall drops DNS on `ve-*`). Add to the
  container config in `modules/service.nix`:

```nix
networking.useHostResolvConf = false;      # required by resolved assertion
services.resolved.enable = true;
services.resolved.extraConfig = "DNS=10.139.1.1 10.139.1.2";
services.resolved.fallbackDns = [ "10.139.1.1" "10.139.1.2" ];
```

Qubes' netvm redirects `10.139.1.1/2:53` to upstream DNS; NAT from
`10.233.x.2` to host `eth0` passes Qubes anti-spoofing. If you restrict
`qvm-firewall`, use Qubes DNS (`specialtarget=dns`), not `1.1.1.1`.
Containers still cannot resolve MagicDNS names (optional: make host resolved
listen on the host-side veth `10.233.<idx>.1` with `DNSStubListenerExtra` and
point container DNS there — **[verify]**).

### 2.3 NetBird inside a Qubes qube

Verified in the live Qubes qube (PVH, same kernel/NetBird path as HVM):

- kernel WireGuard works (`Interface type: Kernel`, `wt0` MTU 1280,
  NetBird IP `100.x/16`, peers connected);
- `/dev/net/tun` and `/dev/fuse` exist; `tun`/`wireguard` modules load in
  guest kernel (`modules/netbird.nix` already loads them);
- NetBird installs its own nftables/iptables rules (masquerade marks,
  `netbird-mangle-forward` TCP MSS clamp `maxseg set 1240` for `wt0`), which
  handles the `eth0` MTU 1500 vs `wt0` MTU 1280 gap for NATed container
  traffic; coexist with Qubes' `table ip qubes` (outside the qube) and NixOS
  firewall (inside);
- NetBird's TUN/WireGuard do not need any Qubes feature; the Qubes firewall
  only sees outbound UDP from the qube (`eth0`), not inside the tunnel.

Qubes firewall in dom0/netvm: default rules are **accept all**
(`qubes/firewall.py: load_defaults`), so NetBird works out of the box. If you
tighten it, allow: DNS (`specialtarget=dns`), UDP 51820 (WireGuard), UDP 3478
(STUN), UDP/TCP 443 (management/signal/relay; self-hosted relay port may
differ), UDP 123 (NTP), and TCP 443/80 for Nix cache, Forgejo webhooks/avatars
and image pulls. `qvm-firewall` rules are outbound-only; inbound NetBird peer
traffic rides the established outbound UDP flow / relay. **[verify]** with
restricted rules and relay-only fallback.

### 2.4 Containers and NAT

Keep `networking.nat.enable = true`, `externalInterface = "eth0"`,
`internalIPs = [ "10.233.0.0/16" ]`. Qubes' antispoof (`table ip qubes`) drops
packets on `eth0` whose source IP is not the qube's assigned IP, so NAT is
**required** (not optional) — current design already NATs, good. Double NAT
(container `10.233` → qube `eth0 10.137.x` → sys-net) is fine; NetBird's MSS
clamp covers container→wt0 TCP. `ip_forward=1` is set by `networking.nat`
(confirmed `1` in live qube). If you later use `networking.nftables.enable`,
keep `internalInterfaces = [ "ve-*" ]`; NixOS firewall default iptables works
with NetBird's iptables rules.

### 2.5 Inter-qube access to Forgejo / NetBird

Qubes blocks traffic between qubes by default (netvm `custom-forward`). To
reach Forgejo/NetBird on the server qube from another local qube:

1. **Recommended:** run a NetBird client in the client qube and use the
   server's NetBird IP/hostname (`http://<netbird-ip>:3000`,
   `ssh://git@<netbird-ip>:2222`). Same NAT/relay path as any peer.
2. **Qubes-local (no NetBird in client):** add an nft rule in `sys-firewall`
   (persisted in `/rw/config/qubes-firewall-user-script`):

```
nft add rule ip qubes custom-forward ip saddr <client-10.137-ip> ip daddr <server-10.137-ip> tcp dport { 3000, 2222 } ct state new,established,related counter accept
```

   and allow the ports on the server's `eth0` in the NixOS firewall
   (`networking.firewall.interfaces.eth0.allowedTCPPorts = [ 3000 2222 ];`,
   optionally restricted by source). Note `exposePublicly = true` in
   `modules/service.nix` opens the ports on **all** interfaces including
   `eth0`; with Qubes that exposes them to the netvm/other qubes unless the
   sys-firewall rule/source filter is in place.
3. `qubes.ConnectTCP` is **not available** (needs qrexec agent in the server
   qube).

---

## 3. Persistence, volumes, stateless root, snapshots, resize

### 3.1 Qubes HVM volumes

A Qubes StandaloneVM has (`qubes/vm/standalonevm.py`, `qubes/config.py`):

| Qubes volume | Guest device | Default size | Persistence |
|---|---|---|---|
| `root` (`root.img`) | `/dev/xvda` | 10 GiB | persistent (`save_on_stop=True`), snapshotted |
| `private` (`private.img`) | `/dev/xvdb` | 2 GiB | persistent, snapshotted, backed up |
| `volatile` | `/dev/xvdc` | 10 GiB | ephemeral (`save_on_stop=False`), discarded on stop |
| `kernel` (`modules.img`) | `/dev/xvdd` | — | only when `qvm-prefs kernel` is set; absent with `kernel=''` |

Live qube confirms device naming (`xvda` root, `xvdb` private/`/rw`, `xvdc`
volatile, `xvdd` modules). Qubes does **not** format/auto-grow HVM volumes
without Qubes tools; format inside the guest, resize manually.

### 3.2 Verdict on stateless tmpfs root

Compatible and **not** redundant: a StandaloneVM `root.img` is persistent
across reboots (Qubes does not reset it), so tmpfs `/` still gives a clean
`/etc`/`/var`/`/run` every boot. Qubes' snapshots/revert are on-demand
volume-level rollback, a different property. `volatile.img` is already an
ephemeral scratch disk; you do not need it for statelessness (leave unused, or
use as swap with `mkswap` each boot — not recommended).

### 3.3 Recommended Qubes disk layout

Use Qubes volumes instead of a 3rd partition on `root.img`:

| Device | Contents | Mount | Size (extend in dom0) |
|---|---|---|---|
| `xvda` (`root.img`) | MBR: `xvda1` ext4 label `boot`; `xvda2` ext4 label `nix` | `/boot`, `/nix` | 40 GiB (`qvm-volume extend <vm>:root 40G`) |
| `xvdb` (`private.img`) | whole-disk ext4 label `persist` (no partition table) | `/persist` (`/home/user`, `/var`, `/etc/ssh`) | 100 GiB (`qvm-volume extend <vm>:private 100G`) |
| `xvdc` (`volatile.img`) | unused | — | default |

Why: `/nix` is the system store and belongs with `/boot` on the system volume
so `qvm-volume revert <vm>:root` rolls back system+kernel+store together;
`/persist` on `private.img` means `qvm-volume revert <vm>:private` rolls back
data only and Qubes backups capture data in the private volume. (Alternative:
leave `stateless.nix`'s `/nix` bind from `/persist/nix`; then `root.img` only
holds `/boot` and wastes ~9 GiB unless you shrink it, and reverting private
rolls back store+data. Both work; the table is preferred.)

Exact `modules/stateless.nix` delta:

```nix
# new option
nixDevice = lib.mkOption { type = lib.types.str; default = "/dev/disk/by-label/nix"; };

fileSystems."/boot" = {
  device = cfg.bootDevice; fsType = "ext4"; options = [ "defaults" ];
  neededForBoot = true;
};
fileSystems."/nix" = {
  device = cfg.nixDevice; fsType = "ext4"; options = [ "defaults" ];
  neededForBoot = true;
};
# remove the old bind: fileSystems."/nix" = { device = "/persist/nix"; ... };
# keep /persist, /home/user bind from /persist/home/user, /var bind from /persist/var
```

Ensure `/persist/etc/ssh` exists before first boot (sshd-keygen writes
`/persist/etc/ssh/ssh_host_ed25519_key`; add a tmpfiles rule
`d /persist/etc/ssh 0700 root root -` or create it at install). Keep
`users.mutableUsers = false`; `/home/user` (service.env, Forgejo data, NixOS
repo) persists on `private.img` via `/persist/home/user`.

Installer partitioning (after extending volumes in dom0; MBR for SeaBIOS):

```sh
parted -s /dev/xvda -- mklabel msdos
parted -s /dev/xvda -- mkpart primary ext4 1MiB 1025MiB
parted -s /dev/xvda -- mkpart primary ext4 1025MiB 100%
mkfs.ext4 -L boot /dev/xvda1
mkfs.ext4 -L nix  /dev/xvda2
mkfs.ext4 -L persist /dev/xvdb
```

(README's GPT `bios_grub` + `boot` + `nixos` layout also works if you prefer
GPT; labels must match `stateless.nix`: `boot`, `nix`, `persist`.)

### 3.4 Snapshots, revert, backup, resize

- `revisions_to_keep` default is 1 (`qubes/storage` pool default); a revision
  is created before start for `save_on_stop` volumes (`root`, `private`).
  `qvm-volume revert <vm>:private|root <rev>` only while stopped. Set
  `qvm-volume config <vm>:private revisions_to_keep 2` if you want more history;
  large volumes + revisions can fill the pool (Qubes docs).
- Qubes backup includes `root` + `private` by default (`include_in_backups`
  default true). With `/nix` on `root.img`, backups include the Nix store
  (several GiB). For data-only backups, use Borg/restic inside the guest over
  NetBird; Qubes backup remains the qube-level snapshot (includes
  `service.env`, Forgejo data, NetBird state, NixOS repo).
- Resize without Qubes tools: `qvm-volume extend <vm>:root 60G` (stopped),
  then inside guest `growpart /dev/xvda 2` (partition is last) + `resize2fs
  /dev/xvda2`; for private `qvm-volume extend <vm>:private 200G` (stopped)
  then `resize2fs /dev/xvdb` (whole-disk fs, online grow works).
- `qvm-clone <vm> <vm>-bkp` copies root+private (new MAC); useful before
  upgrades.

---

## 4. Nested containerization inside Qubes HVM

**Verdict: works; nested virtualization is neither needed nor available.**
`systemd-nspawn` and rootful Podman use Linux namespaces, cgroup v2,
seccomp, and overlayfs in the guest kernel. Qubes exposes **no** `vmx`/`svm`
to the qube (live qube `/proc/cpuinfo` has only `hypervisor`; Qubes disables
nested virtualization), so KVM-based workloads (KVM VMs, Firecracker, Kata,
Android emulator) cannot run — but `runc`/`crun`/Podman/systemd-nspawn do not
need KVM. The HVM stubdomain only emulates devices; it imposes no syscall,
cgroup, mount, or seccomp restrictions on the guest kernel.

Verified in the live Qubes qube (PVH, Qubes kernel 7.0.6; HVM guest kernel is
the NixOS kernel, same feature set):

- cgroup v2 (`cgroup.controllers`: `cpuset cpu io memory hugetlb pids rdma
  misc dmem`), namespaces (`max_user_namespaces=23225`), seccomp;
- rootful Docker Engine works (`Cgroup Driver: systemd`, `Cgroup Version: 2`,
  `Storage Driver: overlayfs`);
- overlayfs with `upperdir`/`workdir` on tmpfs mounts successfully (matters
  because ephemeral NixOS container rootfs lives in `/run/nixos-containers`
  and Podman storage inside the container `/var/lib/containers` is on that
  tmpfs);
- `/dev/net/tun`, `/dev/fuse`, `ip_forward=1`, nftables + iptables coexist;
- Qubes' netvm/antispoof works with host NAT of `10.233.0.0/16`.

Caveats to fix/verify for the design's nested model:

1. **NixOS container unit `DevicePolicy=closed`**: `nixos-containers.nix` sets
   `DevicePolicy = "closed"` and `DeviceAllow` only from
   `containers.<name>.allowedDevices` (default `[]`). Rootful Podman inside
   needs access to standard device nodes (and `/dev/net/tun`, `/dev/fuse` if
   used). If Podman fails with device errors, add:

```nix
containers.<name>.allowedDevices = [
  { node = "/dev/null";    modifier = "rwm"; }
  { node = "/dev/zero";    modifier = "rwm"; }
  { node = "/dev/full";    modifier = "rwm"; }
  { node = "/dev/random";  modifier = "rwm"; }
  { node = "/dev/urandom"; modifier = "rwm"; }
  { node = "/dev/tty";     modifier = "rwm"; }
  { node = "/dev/net/tun"; modifier = "rwm"; }
  { node = "/dev/fuse";    modifier = "rwm"; }
];
```

   **[verify]** with `nixos-container run forgejo -- podman info` /
   `podman run --rm ...`.
2. **cgroup manager**: `modules/service.nix` forces
   `--cgroup-manager=cgroupfs` while the container runs systemd as PID 1 on
   cgroup v2 (outer unit has `Delegate=true`). On cgroup v2 nested, Podman's
   `systemd` manager (the default when systemd is PID 1) is safer; drop
   `--cgroup-manager=cgroupfs` unless testing shows it is needed. **[verify]**
   with `podman info` and `systemd-run`/container start.
3. **Rootful, not rootless**: rootful Podman inside nspawn is a supported
   pattern; rootless Podman inside a user-namespaced nspawn is not. The design
   already uses rootful Podman (`user = null` for Forgejo) — keep it.
4. **Memory**: root tmpfs (2G cap), ephemeral container rootfs
   (`/run/nixos-containers`), and Podman image storage (container
   `/var/lib/containers`, inside the ephemeral rootfs) are all guest RAM.
   Qubes memory must be static and generous: `memory 8192` (or 12288),
   `maxmem 0`, `vcpus 4`; stubdomain adds ~128 MiB + video. `stateless.nix`'s
   `/var` bind to `/persist/var` does **not** move container rootfs to disk
   (NixOS `ephemeral = true` rootfs is under `/run/nixos-containers`). If RAM
   is tight, persist the Podman graphroot under `/home/user/<svc>/var/lib/...`
   (design §3.4) or set `virtualisation.containers.storage.settings.storage.driver
   = "vfs"` as fallback for overlay-on-tmpfs. Overlay-on-tmpfs works on the
   tested kernel; NixOS 6.12 should also support it. **[verify]** on NixOS HVM.
5. Qubes HVM does not restrict `/proc`, mount propagation, or seccomp inside
   the guest kernel; no Qubes-specific change needed for nspawn.

---

## 5. Qubes security / policy implications

- **Clipboard/GUI:** none. No GUI agent, no Qubes clipboard; headless qube
  with `video-model none`. No policy files needed for GUI.
- **qrexec:** none installed; `qvm-features <vm> qrexec ''`. Dom0 cannot
  execute commands or copy files into the qube; this is a reduced attack
  surface. Management is SSH over NetBird (`wt0`) plus `qvm-console-dispvm`
  serial console. Updates are pulled directly from the internet inside the
  qube (no Qubes updates proxy); `qvm-firewall` must allow HTTPS/DNS.
- **Qubes firewall vs NetBird:** Qubes firewall (`qvm-firewall`, implemented
  in the net qube) only sees the qube's `eth0` traffic. NetBird traffic is
  WireGuard UDP; the Qubes firewall cannot filter individual service ports
  inside the tunnel. Enforce inbound access with **NetBird ACLs** and the
  **NixOS firewall on `wt0`**. Current `modules/netbird.nix` sets
  `networking.firewall.trustedInterfaces = [ "wt0" ]`, which opens **all**
  ports listening on `wt0` (sshd + every service) to any NetBird peer. Replace
  with explicit ports:

```nix
# modules/netbird.nix: remove trustedInterfaces = [ "wt0" ];
# modules/service.nix: publish service ports on wt0 explicitly
networking.firewall.interfaces.${config.server.netbird.interface}.allowedTCPPorts =
  lib.unique ([ 22 ] ++ lib.concatMap (item:
    map (p: p.hostPort) (lib.filter (p: p.proto == "tcp") (map parsePort item.svc.ports))
  ) items);
networking.firewall.interfaces.${config.server.netbird.interface}.allowedUDPPorts =
  lib.unique (lib.concatMap (item:
    map (p: p.hostPort) (lib.filter (p: p.proto == "udp") (map parsePort item.svc.ports))
  ) items);
```

  Also set `networking.firewall.checkReversePath = "loose"` (as in §2.1) for
  asymmetric wt0/eth0 + NAT forwarding.
- **Qubes firewall (outbound) default:** accept all; if restricting, add rules
  (see §2.3) and remember `specialtarget=dns`; the last default policy becomes
  drop when any rule exists. Example dom0:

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

- **Inter-qube:** default blocked; see §2.5. `qubes.ConnectTCP` unavailable.
- **Qubes protections:** no PCI devices assigned to this qube, no nested virt,
  no qrexec agent; label it untrusted (red). Qubes protects dom0 from a
  compromised server qube; the netvm enforces outbound policy and antispoofing
  (requires the container NAT to stay enabled). Since the qube is
  internet-facing (Forgejo), keep NetBird ACLs tight and the NixOS `wt0`
  firewall minimal.
- **Time:** no dom0 `SetDateTime`; `systemd-timesyncd` (NixOS default) needs
  outbound UDP 123 if Qubes firewall is restricted. `time.timeZone = "UTC"`.
- **Backups:** `include_in_backups` default true; Qubes backup covers root +
  private (Forgejo data, `service.env`, NetBird state, NixOS repo). Test
  restore once. Note Qubes backup does not include `volatile`.
- **Shutdown:** ACPI poweroff via stubdomain; increase `shutdown_timeout`
  (e.g. 180) because nspawn + Podman stop can be slow; verify clean
  `qvm-shutdown` **[verify]**.

---

## 6. Concrete change list

### 6.1 dom0 (once)

```sh
qvm-create --class StandaloneVM --label red --property virt_mode=hvm --property kernel='' nixos-server
qvm-volume extend nixos-server:root 40G
qvm-volume extend nixos-server:private 100G
qvm-prefs nixos-server memory 8192
qvm-prefs nixos-server maxmem 0          # disable balancing for HVM w/ own kernel
qvm-prefs nixos-server vcpus 4
qvm-prefs nixos-server netvm sys-firewall
qvm-prefs nixos-server autostart true
qvm-prefs nixos-server shutdown_timeout 180
qvm-prefs nixos-server ip 10.137.0.50    # optional; or use auto IP from qvm-ls -n
qvm-features nixos-server qrexec ''      # no Qubes agent in guest
qvm-ls -n nixos-server                   # record IP and GATEWAY for server.qubes.*
# after install (keeps headless; keep VGA during ISO install):
qvm-features nixos-server video-model none
# optional snapshot history:
qvm-volume config nixos-server:private revisions_to_keep 2
```

Install: boot NixOS minimal ISO from another qube (never copy untrusted data to
dom0):

```sh
qvm-start nixos-server --cdrom=work:/home/user/nixos-minimal.iso
```

In the installer shell (stock NixOS ISO initrd does **not** include
`xen-blkfront`/`xen-netfront` — `all-hardware.nix` has no Xen frontends):

```sh
modprobe xen-blkfront xen-netfront        # disks appear as /dev/xvda /dev/xvdb
ip addr add 10.137.0.50/32 dev eth0
ip route add <gateway> dev eth0
ip route add default via <gateway>
echo 'nameserver 10.139.1.1' > /etc/resolv.conf
# partition/mkfs/install as in §3.3 and README
```

After install: `qvm-shutdown nixos-server; qvm-start nixos-server` (no
`--cdrom`; SeaBIOS boots GRUB on `xvda`). Alternative to ISO: build a custom
NixOS raw image with this layout in a build qube and
`qvm-create --root-move-from /path/root.img ...` (Qubes docs pattern); avoids
installer module/network fiddling.

### 6.2 Guest config (repo)

| File | Change |
|---|---|
| `hosts/server/default.nix` | import `modules/qubes.nix`; set `server.qubes = { enable = true; ip = "..."; gateway = "..."; }`; remove/override `networking.useDHCP = true`; enable `services.resolved.enable = true` (or accept NetBird openresolv); keep `server.externalInterface = "eth0"`. |
| `modules/qubes.nix` (new) | static `/32` IP + defaultGateway with `interface = "eth0"`; nameservers `10.139.1.1/2`; `initrd.kernelModules = [ "xen-blkfront" "xen-netfront" ]`; `kernelParams = [ "console=hvc0" "nomodeset" "random.trust_cpu=on" ]`; blacklist `xen_fbfront`/`bochs_drm`; grub `/dev/xvda`, `efiSupport=false`, `timeout=1`; hvc0 getty; `checkReversePath = "loose"`. |
| `modules/stateless.nix` | `/nix` on `/dev/disk/by-label/nix` (`xvda2`) instead of bind from `/persist/nix`; `/boot` label `boot` (`xvda1`); `/persist` label `persist` on whole-disk `xvdb`; add `neededForBoot = true` to `/boot`; tmpfiles `d /persist/etc/ssh 0700 root root -`. |
| `modules/netbird.nix` | remove `networking.firewall.trustedInterfaces = [ "wt0" ]`; keep `tun`/`wireguard`; enrollment works after static net + DNS; state on `/persist/var/lib/netbird`. |
| `modules/service.nix` | container: `useHostResolvConf = false` + `services.resolved.enable = true` with `DNS=10.139.1.1 10.139.1.2`; publish ports on `wt0` explicitly (22 + service ports); drop forced `--cgroup-manager=cgroupfs` (or test); add `allowedDevices` if Podman needs them; keep NAT `externalInterface = "eth0"` (required by Qubes antispoof). |
| `services/forgejo.nix` | no Qubes-specific change; `ROOT_URL`/`DOMAIN` in `service.env` should use the NetBird IP/hostname (`100.x` / `*.netbird.selfhosted`), not the Qubes `10.137.x` address. |

### 6.3 Direct kernel boot from dom0 (alternative, not recommended)

If you insist on no GRUB/`/boot` inside the guest: create
`/var/lib/qubes/vm-kernels/nixos-server/{vmlinuz,initramfs,modules.img,
default-kernelopts-common.txt}` with NixOS's own kernel/initrd (extracted from
`/run/current-system/{kernel,initrd}`), `modules.img` ext4 containing
`vmlinuz` + `initramfs` at its root, and
`default-kernelopts-common.txt` = `console=hvc0 nomodeset` (Qubes appends
`kernelopts`, default `swiotlb=2048`; NixOS does not need `root=` because
stage-1 mounts `fileSystems` from the initrd fstab, and `/init` in the toplevel
is the stage-2 default). Set `qvm-prefs nixos-server kernel nixos-server`.
Do **not** use Qubes' dom0 kernel with a NixOS initrd. Expect a manual
kernel/initrd sync to dom0 on every NixOS kernel update (no qrexec).

---

## 7. Open [verify] items

1. Qubes HVM (not just PVH) with NixOS kernel: `xen-blkfront`/`xen-netfront`
   in initrd, `eth0` naming, `xvda/xvdb/xvdc` enumeration.
2. `qvm-features <vm> video-model none` + `console=hvc0` / `qvm-console-dispvm`
   works without guest qrexec agent; GRUB BIOS on MBR vs GPT/`bios_grub` under
   Qubes HVM SeaBIOS.
3. `qvm-shutdown` ACPI poweroff cleanly stops NixOS containers + Podman within
   `shutdown_timeout`.
4. Nested Podman inside NixOS container: `--cgroup-manager=cgroupfs` vs
   default systemd on cgroup v2; `DevicePolicy=closed` / `allowedDevices`;
   overlayfs-on-tmpfs on NixOS 6.12 kernel.
5. Qubes firewall restricted rules with NetBird relay-only fallback and
   self-hosted relay ports; Qubes DNS `specialtarget=dns` with containers.
6. NetBird MagicDNS from containers (host resolved on veth via
   `DNSStubListenerExtra`) if needed.
7. Qubes 4.2 vs 4.3 differences: `qvm-console` vs `qvm-console-dispvm`, new
   devices API for `--cdrom`, `qvm-prefs ip` writability.
8. Installer ISO seeing Xen disks/NIC (stock ISO initrd lacks
   `xen-blkfront`/`xen-netfront`; `modprobe` workaround vs custom ISO/imported
   disk image).
9. Memory sizing: root tmpfs 2G + ephemeral container rootfs + Podman image
   store in RAM; Qubes stubdomain overhead; static `memory`/`maxmem 0`.
10. Container `ROOT_URL`/clone URLs over NetBird and Forgejo outbound
    (webhooks/avatars) through Qubes firewall.
