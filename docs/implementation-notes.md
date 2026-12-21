# Implementation notes — merge of design + Qubes review

This file records what was merged into the implementation, deviations from
`docs/design.md`, bugs found/fixed during review, validation performed, and
remaining `[verify]` items. `docs/design.md` and `docs/qubes-review.md` are
inputs and were not modified.

## 1. Coherent approach chosen

- **Qubes HVM guest** (`modules/qubes.nix`): own NixOS kernel + GRUB on
  `/dev/xvda` (MBR/SeaBIOS, `efiSupport = false`), `console=hvc0`,
  `nomodeset`, `random.trust_cpu=on`, blacklist `xen_fbfront`/`bochs_drm`,
  explicit `xen-blkfront`/`xen-netfront` in `initrd.kernelModules` and
  `boot.kernelModules`, `serial-getty@hvc0`. Static `/32` IPv4, gateway with
  interface, `useDHCP = false`, `networking.nameservers = [10.139.1.1
  10.139.1.2]`, `services.resolved.enable = true`,
  `networking.firewall.checkReversePath = "loose"`, `usePredictableInterfaceNames
  = false` (`eth0`).
- **Stateless layout** (`modules/stateless.nix`, enabled by default):
  tmpfs `/`; `/boot` on label `boot` (`xvda1`); `/nix` on label `nix`
  (`xvda2`, **not** bind-mounted from `/persist/nix`); `/persist` on whole-disk
  label `persist` (`xvdb`/private.img); `/home/user` and `/var` bind-mounted
  from `/persist`. Stage-1 `postDeviceCommands` creates
  `/persist/{home/user,var,etc/ssh}` and `machine-id` on first boot so a
  freshly formatted private.img cannot fail the binds. SSH host key and
  `/etc/machine-id` persisted under `/persist/etc`.
- **NetBird** (`modules/netbird.nix`): host-level, interface `wt0`,
  `hardened = false`, `ui.enable = false`, `openFirewall = true` (UDP 51820).
  `trustedInterfaces = [ "wt0" ]` removed; only TCP 22 is opened on `wt0` here
  and service ports are added explicitly by `modules/service.nix`. Enrollment
  uses the module's wrapper (correct daemon socket/state env) and
  `/home/user/netbird/setup-key`.
- **Service interface** (`modules/service.nix`): `services.server.<name>`
  matching the design interface (`index`, `image`, `imageFile`, `imageStream`,
  `mounts`, `ports`, `envFile`, `environment`, `user`, `cmd`, `extraOptions`),
  plus `autoStart`, `exposePublicly`, `dataUser`, `dataGroup`,
  `hostAddress`, `localAddress`. `lib/mounts.nix` implements the exact mount
  mirror rule `P -> /home/user/<svc>P`.
- **Container**: `ephemeral = true`, `privateNetwork = true`,
  `10.233.<index>.1/24 <-> .2/24`, host folder bind-mounted at the same path,
  own `systemd-resolved` with Qubes DNS (`useHostResolvConf = false`,
  `networking.nameservers = 10.139.1.1/2`), firewall off inside, rootful
  Podman via `virtualisation.podman.enable`, `allowedDevices` opened for the
  standard nodes plus `/dev/net/tun` and `/dev/fuse` (NixOS container
  `DevicePolicy=closed`). Podman runs via `virtualisation.oci-containers`
  (`podman-<name>.service`) with `networks = [ "host" ]` and
  `environmentFiles = [ envFile ]`; outer `forwardPorts` publishes ports.
- **Host NAT/firewall**: `networking.nat` enabled with
  `internalIPs = [ "10.233.0.0/16" ]` and `externalInterface = null`
  (masquerade on all egress, eth0 and wt0). `wt0` allows 22 + service TCP/UDP
  ports explicitly. Extra FORWARD rules drop new inbound connections to
  `10.233.0.0/16` arriving on any interface other than `wt0` unless a service
  sets `exposePublicly = true` (systemd-nspawn DNATs on all interfaces).
- **Forgejo** (`services/forgejo.nix`): `services.server.forgejo`, image
  `codeberg.org/forgejo/forgejo:17`, mounts `/data` and `/etc/ssh`, ports
  3000->3000 and 2222->22, plumbing env via `environment` (UID/GID 1000,
  built-in SSH on 22 advertised on 2222), host-specific config via
  `/home/user/forgejo/service.env`.
- **OCI images** (`lib/oci.nix`): `mkOciImage` = `dockerTools.buildLayeredImage`
  tarball (`imageFile`), `mkOciImageStream` = `dockerTools.streamLayeredImage`
  (`imageStream`). Example image builds with `nix build .#example-oci-image`.

## 2. Deviations from `docs/design.md` (justified)

1. **Nixpkgs/stateVersion**: pinned to the existing flake lock
   `nixos-25.05` rev `ac62194c3917d5f474c1a844b6fd6da2db95077d` and
   `system.stateVersion = "25.05"`, not 25.11. The pin is deterministic; bump
   flake.lock and stateVersion deliberately at deploy time if desired.
2. **Impermanence**: kept the custom `modules/stateless.nix` (no extra flake
   input) instead of `nix-community/impermanence`. It persists the same paths
   plus `/etc/machine-id`; directory creation happens in stage-1.
3. **NAT `externalInterface = null`** (design §3.3) instead of Qubes review
   §2.4's `externalInterface = "eth0"`. Masquerading on all egress lets
   containers reach NetBird peers as well as the internet, and still rewrites
   container source addresses to the qube IP on `eth0` (Qubes antispoof).
4. **Service module path/name**: implementation stays in `modules/service.nix`
   (rather than `modules/services/server/default.nix`) but exposes the design's
   `services.server.<name>` option interface. Forgejo stays in
   `services/forgejo.nix`.
5. **Forgejo image tag**: kept `:17` (design/review value). A minor tag or
   digest pin was not verifiable offline; pin it at deploy time.
6. **Podman `--network=host` + `oci-containers`**: replaces the earlier custom
   `podman run -p` systemd unit; ports are published only by the outer NixOS
   container `forwardPorts`, and `service.env` is read through
   `environmentFiles`.
7. **Extra hardening beyond review**: FORWARD drop for non-`wt0` inbound to the
   container subnet (unless `exposePublicly`), and explicit `/home/user`
   ownership tmpfiles rule.

## 3. Bugs found and fixed in the implementation

- `hosts/server/default.nix` had Xen modules only as `xen_blkfront`/
  `xen_netfront` (underscores) in `availableKernelModules`; fixed to explicit
  hyphenated `initrd.kernelModules`/`kernelModules` in `modules/qubes.nix`.
- Host had `networking.useDHCP = true` (no DHCP on Qubes PV netfront), no
  static `/32`/gateway/DNS, no `services.resolved`; fixed in `modules/qubes.nix`
  and host base.
- `services.openssh.openFirewall` defaulted to `true`, exposing 22 on all
  interfaces; fixed `openFirewall = false` and opened 22 on `wt0` in
  `modules/netbird.nix`.
- NetBird had `trustedInterfaces = [ "wt0" ]` (all ports open to any peer);
  removed and replaced with explicit `wt0` port lists in netbird/service
  modules.
- NetBird enrollment invoked `pkgs.netbird` directly (wrong daemon socket /
  state env); now uses `config.services.netbird.clients.default.wrapper`.
- NixOS containers lacked `/24` prefixes on `hostAddress`/`localAddress`, were
  not `ephemeral`, had no container DNS config, no `allowedDevices`, and forced
  `--cgroup-manager=cgroupfs`; all fixed.
- Stateless module bind-mounted `/nix` from `/persist/nix`, lacked
  `neededForBoot` on `/boot`, and did not persist `/etc/machine-id` or create
  `/persist` source dirs; fixed to `boot`/`nix`/`persist` labels, stage-1
  directory creation, and persisted machine-id.
- Service module passed `podman run -p` while not using host networking, did
  not create/read `service.env` through `environmentFiles`, and used the old
  `server.services`/`dataDirs` interface; rewritten to the design interface
  with `lib/mounts.nix`.
- Service directory `/home/user` ownership was not enforced after the persist
  bind mount; added tmpfiles rule.
- systemd-nspawn `forwardPorts` DNATs on all host interfaces while the NixOS
  firewall does not filter FORWARD by default; added FORWARD guard to prevent
  exposure on `eth0`/other interfaces unless `exposePublicly = true`.
- Container `--network=host` means Podman `-p` is meaningless; ports now flow
  only through outer `forwardPorts` and the service must listen on the mapped
  container port (Forgejo HTTP 3000, SSH 22).

## 4. Validation performed

- `nix fmt` on all `.nix` files (nixfmt-rfc-style).
- `nix flake check --no-build` — passed (server-base, server, example image,
  formatter).
- `nix eval .#nixosConfigurations.server.config.system.build.toplevel.drvPath`
  and `server-base` — evaluated successfully.
- Container toplevel evaluated:
  `nixos-system-forgejo-25.05pre-git.drv`; container config checked:
  `ephemeral = true`, `10.233.1.1/24`/`10.233.1.2/24`, `forwardPorts`
  `3000->3000` and `2222->22`, `useHostResolvConf = false`,
  `nameservers = 10.139.1.1/2`, `resolved.enable = true`,
  `oci-containers` command includes `--env-file
  /home/user/forgejo/service.env`, `-v /home/user/forgejo/data:/data`,
  `-v /home/user/forgejo/etc/ssh:/etc/ssh`, `--network=host`,
  `--pull missing`, and `DeviceAllow` entries for the allowed devices.
- Host config checked: `useDHCP = false`, `/32` address, gateway with
  interface, Qubes DNS, `wt0` firewall ports `[22, 2222, 3000]`, no global
  `allowedTCPPorts`, `initrd.kernelModules = [xen-blkfront xen-netfront dm_mod]`,
  kernel params `console=hvc0 nomodeset random.trust_cpu=on ...`,
  blacklist `xen_fbfront bochs_drm`, filesystem labels/mounts, tmpfiles rules,
  NetBird enrollment script uses the wrapper, NAT `externalInterface = null`,
  `internalIPs = [10.233.0.0/16]`.
- `nix build .#example-oci-image` — succeeded.

## 5. Remaining `[verify]` items (on real Qubes HVM)

1. Qubes HVM boot with NixOS kernel: `xen-blkfront`/`xen-netfront` in initrd,
   `eth0` naming, `xvda/xvdb` enumeration, SeaBIOS GRUB on MBR.
2. `console=hvc0` / `qvm-console-dispvm` without guest qrexec; `video-model
   none` after install.
3. `qvm-shutdown` ACPI poweroff stops NixOS containers + Podman within
   `shutdown_timeout = 180`.
4. Nested rootful Podman inside the NixOS container: cgroup v2 with default
   systemd manager, `DevicePolicy=closed` + `allowedDevices`, overlayfs on
   tmpfs on the pinned 25.05 kernel (fallback `vfs` / persistent graphroot).
5. Container DNS through Qubes `10.139.1.1/2`; MagicDNS names are not resolved
   inside containers (would need host resolved on veth `DNSStubListenerExtra`).
6. NetBird under restricted `qvm-firewall` rules and relay-only fallback;
   container traffic to NetBird peers via NAT on `wt0`; Qubes antispoof with
   container NAT.
7. Forgejo `:17` image tag/digest availability, built-in SSH on container port
   22 vs OpenSSH, first-boot admin flow, outbound webhooks/avatars.
8. Memory sizing: tmpfs root 2G cap + ephemeral container rootfs + Podman image
   store in RAM + Qubes stubdomain overhead (`memory 8192`/`maxmem 0`).
9. Installer ISO path: stock ISO initrd lacks `xen-blkfront`/`xen-netfront`
   (`modprobe` workaround documented) vs custom/imported raw image.
10. Qubes 4.2 vs 4.3 command differences (`qvm-console` vs
    `qvm-console-dispvm`, new devices API for `--cdrom`).
