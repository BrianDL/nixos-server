# Reading and investigating disk usage on Qubes OS 4.2 (LVM thin)

Scope: Qubes OS 4.2, default LVM-thin install. On this machine the VG is `qubes_dom0`
with two thin pools: `root-pool` (dom0 root) and `vm-pool` (~396 GiB, 256 KiB chunks,
backing all qube volumes). Commands run in **dom0** unless marked "guest". Sections 1-3
and 6 are read-only; section 5 has the state-changing options. Qubes 4.3 differences are
noted. **[check locally]** marks items that depend on the install.

## TL;DR

- `df`, `du` and `qvm-volume info ... usage` do **not** show how much of `vm-pool` is
  used. The authoritative number is `Data%` of the pool LV: pool used = `Data% x pool LSize`.
  Per-volume `Data%` counts shared blocks in each snapshot/revision, so sums over-count;
  rank with it, total with pool `Data%`. `Meta%` is a separate, small, hard limit.
- Deleting files returns space only if freed blocks cover whole 256 KiB chunks and no
  snapshot/revision still references them. While a qube runs, its old committed volume is
  frozen and keeps its blocks. `fstrim` printing the same amount every run is normal
  (ext4 forgets trimmed extents across mounts); compare pool `Data%` before/after.
- The "reached threshold" error is a guard: once pool data is above
  `thin_pool_autoextend_threshold` (Qubes default 90%) or metadata is nearly full, LVM
  refuses to create **new** thin volumes/snapshots. Existing qubes can still write.

## 1. Mental model

```
SSD/HDD
└─ LUKS (dm-crypt) → PV → VG qubes_dom0     /dev/mapper/luks-<uuid>; vgs -o vg_size,vg_free
   ├─ root-pool (thin pool: tdata+tmeta+pmspare) → qubes_dom0/root → dom0 ext4 /
   └─ vm-pool (thin pool: tdata+tmeta+pmspare)
      ├─ vm-<qube>-root / -private            current committed state
      ├─ vm-<qube>-*-snap                     live layer while the qube runs
      ├─ vm-<qube>-private-<unixtime>-back    old revisions
      └─ vm-<qube>-volatile                   fresh volume per start (DispVM)
         └─ block device given to the qube → ext4: / (root) and /rw (private)
```

A thin pool is **not a filesystem**: `tdata` holds fixed-size chunks (256 KiB here), `tmeta`
maps each thin LV's blocks to chunks. The pool LV has `tdata`'s size; `[vm-pool_tdata]`,
`[vm-pool_tmeta]`, `[lvol0_pmspare]` are hidden components.

| Layer | Read with | Meaning |
|---|---|---|
| VG `qubes_dom0` | `vgs -o vg_size,vg_free` | `vg_free` = extents allocatable to a pool or `tmeta` |
| Pool `vm-pool` | `lvs -o lv_size,data_percent` | `lv_size` = tdata size; `Data%` = chunks in use / total |
| `[vm-pool_tmeta]` | `lvs -o lv_metadata_size,metadata_percent` | Mapping table; `Meta%` independent of `Data%` |
| Thin LV `vm-q-private` | `lvs -o lv_size,data_percent` | `lv_size` = **virtual** max; `Data%` = chunks referenced / virtual size |
| ext4 in guest | `df`, `dumpe2fs`, `du` | Blocks inside the virtual disk; unaware of pool or snapshots |

Names (`qubes/storage/lvm.py`): `vm-<qube>-<vol>` = committed state; `-snap` = live thin
snapshot of it (or of template root) used by the running qube; `-<unixtime>-back` = old
revisions (one per stop, pruned to `revisions_to_keep`); `-import` = temporary restore
volume. `qvm-volume list` hides `-snap`/`-import`/`-back`; only `lvs` shows them.

| Qube / volume | While running | On stop | Default `revisions_to_keep` |
|---|---|---|---|
| AppVM `private` | plain + `-snap` (writes go to `-snap`) | `-snap` becomes plain; old plain becomes `-back` | pool default (2) |
| AppVM `root` | `-snap` snapshot of template root; no plain LV | `-snap` removed, writes discarded | none |
| Template / Standalone | plain + `-snap` | committed like AppVM `private` | pool default (2); template `private` is 0 in source |
| DispVM `volatile` | fresh thin LV each start | removed | none |

On start Qubes creates `-snap` as a thin snapshot of the plain volume (or template root);
the guest's device is `-snap`, the plain volume is frozen. On stop with `save_on_stop`,
plain → `-<ts>-back`, `-snap` → plain, then revisions beyond `revisions_to_keep` are
removed. So `df` describes `-snap`, `qvm-volume info q:private` reports `usage` of the
**plain** volume only, and files present at start stay referenced by plain/`-back` until
the plain volume is replaced and those revisions are pruned.

## 2. Where to look

### 2.1 dom0: LVM and Qubes metadata (read-only, safe)

```bash
# Pool, hidden components, chunk size, monitoring, discard mode
sudo lvs -a -o lv_name,lv_size,data_percent,metadata_percent,chunksize,seg_monitor,discards,kernel_discards qubes_dom0
# VG free space; thresholds in force; config file
sudo vgs -o vg_name,vg_size,vg_free,vg_free_count qubes_dom0
sudo lvmconfig --type current activation/thin_pool_autoextend_threshold activation/thin_pool_autoextend_percent
grep -nE 'thin_pool_autoextend|issue_discards' /etc/lvm/lvm.conf
# Qubes' view (bytes; cached up to ~30 s)
qvm-pool list; qvm-pool info vm-pool; qvm-volume list --full
qvm-volume info work:private               # your qube name; add "revisions" for -back list
```

- Read `Data%`/`Meta%` from the pool line (`twi-aotz--`), not from `[vm-pool_tdata]`.
  Thin volumes start with `Vwi-...`; `o` in the attribute means open/in use; `origin`
  shows what a `-snap` came from; `-back` has no origin.
- `qvm-pool info` (4.2): `name`, `driver lvm_thin`, `volume_group`, `thin_pool`,
  `revisions_to_keep`, `ephemeral_volatile`, `size`, `usage`.
- `qvm-volume info`: `pool`, `vid`, `rw`, `source`, `save_on_stop`, `snap_on_start`, `size`
  (virtual), `usage` (allocated bytes of the plain/current LV only), `revisions_to_keep`,
  `ephemeral`, `is_outdated`, plus revisions. `usage` = `lv_size * data_percent / 100` for
  the current LV; 0/unhelpful for AppVM `root` (no plain LV). Both `qvm-* info` commands
  are cached up to ~30 s.

```bash
sudo dmsetup ls --tree | grep -E 'qubes_dom0|vm--pool'
sudo dmsetup table  qubes_dom0-vm--pool-tpool   # chunk size (512-byte sectors) + feature args
sudo dmsetup status qubes_dom0-vm--pool-tpool   # used/total data blocks, passdown, ro/rw, error|queue
```

`-tpool` is the real thin-pool device. Table data block size = chunk size in 512-byte
sectors (256 KiB = 512); feature args may show `skip_block_zeroing`, `ignore_discard`,
`no_discard_passdown`, `error_if_no_space`. Status shows used/total data blocks,
`discard_passdown|no_discard_passdown`, and `ro|rw|out_of_data_space`.

```bash
sudo journalctl -b -u qubesd --no-pager | grep -iE 'thin|threshold|failed' | tail -30
sudo journalctl -b -t lvm --no-pager | tail -30     # dmeventd/lvm, syslog tag "lvm" on Fedora dom0
sudo dmesg | grep -iE 'device-mapper|thin' | tail -20
```

Look for `Cannot create new thin volume, free space in thin pool ... reached threshold.`;
`WARNING: Remaining free space in metadata of thin pool ... is too low (100.00% >= 94.44%)`;
`Insufficient free space: N extents needed, but only M available` + `Failed command for
qubes_dom0-vm--pool-tpool` (autoextend failed); `needs check` / `read-only metadata` / `out
of data space` (pool in trouble).

### 2.2 Inside the guest

```bash
df -hT / /rw /home                      # /home is a bind of /rw/home in AppVMs
findmnt -no SOURCE,OPTIONS / /rw        # device and discard mount option
sudo dumpe2fs -h /dev/xvdb | grep -iE 'block count|block size|free blocks|reserved'
sudo e2freefrag /dev/xvdb               # free-extent histogram (see 4.4)
sudo fstrim -v / /rw                    # or: sudo fstrim -av
```

`/rw` is `/dev/xvdb` in AppVMs, `/` is `/dev/mapper/dmroot`; confirm with `findmnt`.
Qubes 4.2 templates mount `/` and `/rw` with `discard` by default
(`qubes-core-agent-linux/filesystem/fstab`), so ext4 discards on delete; `fstrim` forces
a full scan. Swap has no `discard` by default.

### 2.3 Security rule

Never mount a guest volume in dom0 (not even read-only), and do not run guest-filesystem
tools (`fsck`, `dumpe2fs`, `e2freefrag`, `debugfs`, `fstrim`, `resize2fs`) against a guest
LV from dom0: the image is controlled by the qube, and parsing it in dom0 exposes dom0's
kernel. To read a volume whose qube will not start, attach the LV to a **disposable VM**
(`qubesdb-write` + `qvm-block attach`, Qubes doc "How to mount LVM images"), or use
`qvm-console-dispvm <qube>` once it starts. LVM metadata tools (`lvs`, `vgs`, `dmsetup`,
`lvmconfig`) only read dom0-owned metadata and are fine.

## 3. What actually consumes pool space

| Name | Read with | Meaning |
|---|---|---|
| Virtual size | `lvs -o lv_size`, `qvm-volume info ... size` | Max block-device size; allocated on write |
| Allocated by one LV | `lv_size * data_percent / 100` | Chunks **referenced** by this LV, including shared ones |
| Filesystem used | guest `df` / `du` | Blocks inside ext4; excludes reserved, ignores snapshots; deleted-open files count |
| Pool used (truth) | `pool_lv_size * pool_data_percent / 100` | Unique chunks in `tdata` across all thin LVs, snapshots, revisions |
| VG free | `vgs -o vg_free` | Extents not allocated to any LV; needed to extend pool or `tmeta` |

```
pool_used = pool_lv_size * pool_Data% / 100       pool_free = pool_lv_size - pool_used
lv_allocated = lv_size * lv_Data% / 100           meta_used = lv_metadata_size * Meta% / 100
headroom_to_threshold = pool_lv_size * threshold / 100 - pool_used
autoextend_step = pool_lv_size * autoextend_percent / 100
```

`pool_used` is not the sum of `lv_allocated`: a snapshot reports its whole logical content
too, but adds ~0 until written (same for template roots shared by AppVMs).

**Seeing pinned deleted data:**

```bash
sudo lvs -a -o lv_name,lv_size,data_percent,origin qubes_dom0 | grep -E 'vm-q-|vm-pool'
```

| LV | LSize | Data% | Interpretation |
|---|---|---|---|
| `vm-q-private` | 20g | 38% | Frozen committed state; ~7.6 GiB referenced |
| `vm-q-private-snap` | 20g | 12% | Live session; `df` in the qube sees roughly this (~2.4 GiB) |
| `vm-q-private-<ts>-back` | 20g | 36% | Old revision; ~7.2 GiB referenced, mostly shared with current |

Delete 5 GiB in the running qube and trim: `-snap` drops to ~12%, but the pool stays
because the frozen plain volume still references the deleted blocks. After stop with
`revisions_to_keep = 2`, the old plain becomes a `-back` and its blocks stay pinned until
it leaves the keep window (two more commits) or is removed. `lvs` does not show unique
blocks; compare pool `Data%` before/after removing a revision while stopped.

**Headroom and thresholds.** Qubes sets `thin_pool_autoextend_threshold = 90` and keeps
`thin_pool_autoextend_percent = 20` (LVM default). `lvmconfig --type current` is
authoritative. dom0 package updates rewrite `100` back to `90` and restart `lvm2-monitor`
(`core-dom0-linux.spec.in`), so the "threshold = 100" hack does not survive updates.

- `headroom_to_threshold` = space until new thin volumes/snapshots are refused; negative
  means you are over. **Existing** thin volumes still write above the threshold and can
  consume `pool_free` to 100%.
- Metadata gate: LVM refuses new thin volumes when metadata usage >= `100% - 4 MiB /
  meta_size` (or 75% if `tmeta` < 16 MiB; 94.44% for a 72 MiB `tmeta`). At 100% metadata
  the pool goes read-only/error and needs an offline check/repair, with data-loss risk.
- `autoextend_step` is 20% of the pool's current size in one go. If `vg_free` is smaller,
  dmeventd's `lvextend --use-policies` fails (`Insufficient free space ...`), the pool
  stays above 90%, and the next `qvm-start` fails. This is the usual reason autoextend
  "does not work" on default installs: the installer creates `vm-pool` with
  `lvcreate -l 90%FREE` (~10% of the VG left), while autoextend asks for 20% of the pool.

### Copy-pasteable dom0 scripts (read-only)

**A. Pool status, threshold and headroom:**

```bash
#!/bin/bash
VG=qubes_dom0; POOL=vm-pool
T=$(sudo lvmconfig --type current activation/thin_pool_autoextend_threshold 2>/dev/null | cut -d= -f2); T=${T:-90}
sudo lvs -a -o lv_name,lv_size,data_percent,metadata_percent,chunksize,seg_monitor "$VG/$POOL"
sudo vgs -o vg_name,vg_size,vg_free --units g "$VG"
sudo lvs --noheadings --nosuffix --units b --separator ' ' \
     -o lv_size,data_percent,metadata_percent,lv_metadata_size "$VG/$POOL" |
awk -v th="$T" '{ size=$1; used=size*$2/100; msize=$4; mused=msize*$3/100
  printf "pool data: %.1f GiB used of %.1f GiB (%.2f%%), threshold %s%%, headroom: %.1f GiB\n",
         used/2^30, size/2^30, $2, th, (size*th/100-used)/2^30
  printf "pool meta: %.1f MiB used of %.1f MiB (%.2f%%), ~%.1f MiB before the 4 MiB free limit\n",
         mused/2^20, msize/2^20, $3, (msize-4*2^20-mused)/2^20 }'
```

**B. Top consumers by referenced bytes (includes `-snap`, `-back`, `-import`):**

```bash
sudo lvs --noheadings --nosuffix --units b --separator '|' \
     -o lv_name,lv_size,data_percent,origin,pool_lv qubes_dom0 |
awk -F'|' -v pool=vm-pool '$5==pool && $1 !~ /^\[/ {
  printf "%10.2f GiB  %6.2f%%  %-42s  %s\n", $2*$3/100/2^30, $3, $1, ($4==""?"-":"origin=" $4) }' |
sort -rn | head -25
```

To attribute space to a qube, map the `vid` from `qvm-volume list --full`
(`vm-pool:qubes_dom0/vm-q-private`) to the `vm-q-*` LVs in B, adding `-snap`, `-import`
and `-<digits>-back`; the sum over-counts shared chunks, so use it only for ranking.

## 4. Pitfalls and myths

1. **"`df` says 20% used, so the pool is fine."** `df` is inside the virtual disk and knows
   nothing about the pool, shared chunks or revisions; every qube can show free space
   while the pool is 92% full.
2. **"Deleted files free space immediately."** While running, only blocks written this
   session (in `-snap`) can be freed, and only as whole chunks. Blocks present at start
   are pinned by the frozen plain volume and `-back` revisions until commit/prune.
   Deleted-but-open files (`lsof +L1`) also keep blocks.
3. **"fstrim is broken, it trims the same 371 MiB every time."** Normal: ext4 forgets
   trimmed extents across mounts and re-issues discards for all free space each run;
   compare pool `Data%` before/after.
4. **"fstrim frees all free space."** Only whole, aligned chunks (256 KiB here) whose every
   block is discarded are freed; scattered free extents never become a free chunk.
   `e2freefrag /dev/xvdb` shows the histogram; free blocks in extents >= 256 KiB are the
   reclaimable potential. Copying data to a fresh volume compacts it.
5. **"Discards reach the SSD, so the pool shrinks."** dm-thin frees chunks internally in
   `passdown` mode even if LUKS refuses discards; `dmsetup status` then shows
   `no_discard_passdown`, normal on Qubes because LUKS does not pass discards by default.
   SSD TRIM needs opting in (`discard` in `/etc/crypttab`, `rd.luks.options=discard` on
   the kernel command line) with security/performance trade-offs; pool reclaim works
   without it. `lvs -o discards,kernel_discards` shows configured vs kernel-effective mode.
6. **"Set `revisions_to_keep` and old revisions disappear."** It is only stored in
   `qubes.xml`; pruning happens in `_commit()` at the volume's next stop, and pool-level
   values affect only volumes created afterwards. `0` = no old revisions; `1` = keep the
   previous state; `2` (Qubes default for `vm-pool`) = keep two previous states, so deleted
   data can stay pinned for up to two further commits. `-1` (disable snapshotting entirely;
   volume used directly; qube must be halted) exists in **Qubes 4.3+**; Qubes 4.2's admin
   API rejects negative values. Set per volume with
   `qvm-volume config <qube>:private revisions_to_keep N`.
7. **"`qvm-volume info` shows how much my qube uses."** It shows `usage` of the plain
   current LV only (no `-snap`, no `-back`), cached up to ~30 s; while running, live data
   is in `-snap`. `size` is the virtual maximum.
8. **"Stopping a qube frees its session writes."** Stop commits: `-snap` becomes plain,
   old plain becomes a new `-back`, and only revisions beyond `revisions_to_keep` are
   removed. With the default 2 the pre-stop state (including files you just deleted) stays
   for two more stop cycles; with `revisions_to_keep = 0` it is removed at that stop.
9. **"Deleting a VM frees its space."** `qvm-remove` removes its LVs and revisions (Qubes
   runs `blkdiscard` before `lvremove`), but blocks shared with a template root remain and
   a template cannot be removed while qubes use it. Also look for leftover `-snap`
   (crash), `-import` (failed restore) and old `-back` LVs, none of which appear in
   `qvm-volume list`.
10. **"The threshold is the pool filling up; VG free is pool free."** The threshold blocks
    *creating* thin volumes/snapshots; existing thin volumes keep writing above 90%.
    `threshold = 100` disables autoextend and the guard, lets the pool reach 100% (I/O
    queues or errors, metadata risk), and is reverted to 90 by the next dom0 update.
    `pool_free` is unused space inside `vm-pool`; `vg_free` is unallocated VG space that
    can extend `vm-pool` or `tmeta`. Pools cannot be shrunk; `tmeta` can only grow from
    `vg_free`.
11. **"Autoextend will handle it."** It needs dmeventd monitoring (`lvs -o+seg_monitor`
    shows `monitored`, `lvm2-monitor` enabled), threshold < 100, and
    `vg_free >= autoextend_step` (20% of pool size). Fast writes can race past the
    threshold. Qubes' default layout (pool takes 90% of free extents) often leaves less
    than the 20% step.
12. **"Metadata exhaustion is unlikely; I can shrink to reclaim."** `tmeta` is small (~100
    MiB for a ~400 GiB pool; Qubes doubles the blivet default, issue #3243); many
    snapshots/revisions and small scattered writes grow it. The 4 MiB-free limit is
    hard-coded in LVM, not tunable in `lvm.conf`. At 100% the pool errors and needs
    `thin_check`/`thin_repair` offline (may be impossible while dom0/qubes use it). Thin
    pools cannot be reduced, and Qubes refuses to shrink volumes via `qvm-volume resize`
    (needs `--force`; shrinking ext4 is risky) - copy data to a new qube instead.

## 5. Playbook: a qube fails to start with the threshold error

Symptom: `Qube ... has failed to start: Cannot create new thin volume, free space in thin
pool qubes_dom0/vm-pool reached threshold.` Starting a qube creates `-snap` volumes (and a
volatile volume), so it needs data below the threshold **and** metadata headroom. dom0
lives in `root-pool` and usually keeps working; use a dom0 terminal (`Ctrl+Alt+F2`).

**Step 1 - read-only triage (always first):**

```bash
sudo lvs -a -o lv_name,lv_size,data_percent,metadata_percent,chunksize,seg_monitor qubes_dom0/vm-pool
sudo vgs -o vg_name,vg_size,vg_free qubes_dom0
sudo lvmconfig --type current activation/thin_pool_autoextend_threshold activation/thin_pool_autoextend_percent
qvm-pool info vm-pool
sudo journalctl -b -t lvm --no-pager | tail -30
sudo journalctl -b -u qubesd --no-pager | grep -iE 'thin|threshold|failed' | tail -20
```

Classify: **data over threshold** (`Data%` > 90, `Meta%` low) - common case; headroom is
negative, existing qubes can still write, so act before 100%. **Metadata near limit**
(`Meta%` >= ~94% for ~72 MiB `tmeta`) - new volumes are refused even with low `Data%`;
prune or extend `tmeta`. **`needs_check` / `read-only` / `out of data space`** - pool
damaged/exhausted; stop creating volumes, do not `thin_repair` a live pool, get expert
help or work from a live USB on an inactive pool.

**Step 2 - safe reclaim, least risk first:**

1. **Trim/delete inside qubes that still start:** `sudo fstrim -v / /rw`, remove junk,
   `sudo lsof +L1`. Only frees session-new blocks while running; old blocks need a
   commit/prune.
2. **Stop a spare qube with its revisions disabled:**
   ```bash
   Q=work
   qvm-volume config "$Q":private revisions_to_keep 0
   qvm-shutdown "$Q"
   ```
   The stop commits, replaces the plain volume, and immediately removes the `-back` it
   created. The config alone does nothing until that stop. For an already-stopped qube,
   start+stop it (needs headroom) or remove revisions manually (replace the timestamp
   with one from `qvm-volume info "$Q":private revisions`):
   ```bash
   sudo lvremove qubes_dom0/vm-work-private-1720000000-back
   ```
   Do this only with the qube stopped and only for revisions you do not need for
   `qvm-volume revert`. Removing the newest is safe when stopped (plain holds current).
3. **`qvm-volume revert`** (qube stopped) to a smaller revision: deletes the current LV
   and clones the chosen revision, freeing blocks unique to the discarded state. It keeps
   the revisions.
4. **Remove obsolete qubes/templates** with `qvm-remove`. Check `qvm-volume list` for
   dependencies; a template cannot be removed while AppVMs use it. Removing an AppVM does
   not free blocks shared with its template.
5. **Extend the pool (online, non-destructive) if `vg_free > 0`:**
   ```bash
   sudo lvextend -L +10G qubes_dom0/vm-pool                    # or -l +100%FREE
   sudo lvextend --poolmetadatasize +256M qubes_dom0/vm-pool   # metadata only
   sudo lvs -o lv_name,lv_size,data_percent,metadata_percent qubes_dom0/vm-pool
   ```
   A smaller step than autoextend's 20% works with whatever `vg_free` you have. Consider
   lowering `thin_pool_autoextend_percent` (e.g. 5) so the next autoextend fits, or
   lowering the threshold so dmeventd reacts earlier. If `vg_free` is 0, add a disk/PV to
   the VG or move qubes to a second pool.
6. **Threshold stopgap (temporary):** set `thin_pool_autoextend_threshold = 95` (prefer
   over 100) or `100` in `/etc/lvm/lvm.conf`, then `sudo systemctl restart lvm2-monitor`.
   This lets `-snap` be created so a qube can start and you can delete data inside it.
   Risks: autoextend disabled at 100, guard gone, pool can hit 100% (I/O queued/errored),
   and dom0 updates reset `100` to `90`. Revert and fix the consumer afterwards.
7. **Last resort:** attach the volume to a disposable VM (Qubes doc "How to mount LVM
   images") and delete files there - never in dom0 - or move qubes to another pool or add
   a disk to the VG.

**Step 3 - what NOT to do:** do not mount guest volumes or run `fsck`, `dumpe2fs`,
`fstrim`, `resize2fs` on them in dom0 (use a disposable VM); do not `lvreduce` `vm-pool`
or casually shrink thin volumes; do not delete plain `vm-<qube>-private`/`root` LVs or the
newest revision of a qube whose data you need (`qvm-remove`/`qvm-volume revert` are the
controlled ways); do not leave threshold `100` in place; do not run `thin_check`/
`thin_repair` on an active pool (needs deactivation, impossible while in use; back up
first); do not assume `df` or `qvm-* info` numbers are current (re-check `lvs`, allow 30 s).

## 6. Cheat sheet

| Command (dom0 unless noted) | Answers |
|---|---|
| `sudo lvs -a -o lv_name,lv_size,data_percent,metadata_percent,chunksize,seg_monitor qubes_dom0/vm-pool` | Pool data/meta %, chunk size, monitoring |
| `sudo lvs -a -o lv_name,lv_size,data_percent,origin qubes_dom0 \| grep vm-` | Per-LV referenced space, `-snap`/`-back`, origin |
| `sudo vgs -o vg_name,vg_size,vg_free qubes_dom0` | Space to extend pool or `tmeta` |
| `sudo lvmconfig --type current activation/thin_pool_autoextend_threshold activation/thin_pool_autoextend_percent` | Effective autoextend policy |
| `grep -nE 'thin_pool_autoextend\|issue_discards' /etc/lvm/lvm.conf` | Configured values (check after updates) |
| `qvm-pool info vm-pool` | Driver, `revisions_to_keep`, size/usage (bytes) |
| `qvm-volume list --full` | Volumes, owner, revert possible |
| `qvm-volume info q:private [property]` | Virtual size, current-LV usage, `revisions_to_keep`, revisions |
| `qvm-volume config q:private revisions_to_keep 0` | Set revisions (applies at next stop/commit) |
| `qvm-volume revert q:private [REV]` | Roll back current to a revision (qube stopped) |
| `sudo dmsetup table qubes_dom0-vm--pool-tpool` | Chunk size (sectors), discard/zeroing flags |
| `sudo dmsetup status qubes_dom0-vm--pool-tpool` | Used/total blocks, passdown, ro/rw/error/queue |
| `sudo journalctl -b -t lvm --no-pager` | Autoextend failures, "Insufficient free space" |
| `sudo journalctl -b -u qubesd --no-pager \| grep -i thin` | Which qube failed and why |
| `df -hT / /rw` (guest) | Filesystem used/free inside the virtual disk |
| `findmnt -no SOURCE,OPTIONS / /rw` (guest) | Device and whether `discard` is mounted |
| `lsblk -D` (guest) | Discard granularity/max (256 KiB here) |
| `sudo e2freefrag /dev/xvdb` (guest) | Free-extent histogram / fragmentation |
| `sudo fstrim -v / /rw` (guest) | Force discard of free space (whole chunks only) |

## Sources

Qubes docs: [Volume backup and revert](https://doc.qubes-os.org/en/r4.2/user/advanced-topics/volume-backup-revert.html), [Secondary storage](https://doc.qubes-os.org/en/r4.2/user/advanced-topics/secondary-storage.html), [Disk troubleshooting](https://doc.qubes-os.org/en/r4.2/user/troubleshooting/disk-troubleshooting.html), [Resize disk image](https://doc.qubes-os.org/en/r4.2/user/advanced-topics/resize-disk-image.html), [How to mount LVM images](https://github.com/QubesOS/qubes-doc/blob/master/developer/debugging/mount-lvm-image.rst), [`qvm-volume` man page (latest; `-1` is 4.3+)](https://doc.qubes-os.org/projects/core-admin-client/en/latest/manpages/qvm-volume.html).

Qubes source: [`qubes/storage/lvm.py` v4.2.0](https://github.com/QubesOS/qubes-core-admin/blob/v4.2.0/qubes/storage/lvm.py) (naming, `_commit`, `_remove_revisions`, `usage`, `blkdiscard` before `lvremove`, 30 s cache); [`qubes/api/admin.py` release4.2](https://github.com/QubesOS/qubes-core-admin/blob/release4.2/qubes/api/admin.py) (volume info; negative `revisions_to_keep` rejected); [`qubes/storage/__init__.py` main](https://github.com/QubesOS/qubes-core-admin/blob/main/qubes/storage/__init__.py) (4.3 `-1`); [`qvm_volume.py` v4.2.0](https://github.com/QubesOS/qubes-core-admin-client/blob/v4.2.0/qubesadmin/tools/qvm_volume.py); [`core-dom0-linux.spec.in`](https://github.com/QubesOS/qubes-core-admin-linux/blob/release4.2/rpm_spec/core-dom0-linux.spec.in) (sets threshold 90, resets 100 to 90, restarts `lvm2-monitor`); [`75-qubes-dom0.preset`](https://github.com/QubesOS/qubes-core-admin-linux/blob/release4.2/system-config/75-qubes-dom0.preset) (`lvm2-monitor`, `fstrim.timer`); [`filesystem/fstab` release4.2](https://github.com/QubesOS/qubes-core-agent-linux/blob/release4.2/filesystem/fstab) (`discard`); [initial setup tasks](https://github.com/QubesOS/qubes-anaconda-addon/blob/release4.2/org_qubes_os_initial_setup/service/tasks.py) (`lvcreate -l 90%FREE --thinpool vm-pool`, `revisions_to_keep=2`); [`templatevm.py` v4.2.0](https://github.com/QubesOS/qubes-core-admin/blob/v4.2.0/qubes/vm/templatevm.py) (template `private` 0).

LVM/kernel: [`lvmthin(7)`](https://man7.org/linux/man-pages/man7/lvmthin.7.html) (Data%/Meta%, autoextend, discard modes, chunk size, fstrim frees only whole chunks, metadata exhaustion); lvm2 [`thin_manip.c`](https://github.com/lvmteam/lvm2/blob/main/lib/metadata/thin_manip.c) and [`lv_manip.c`](https://github.com/lvmteam/lvm2/blob/main/lib/metadata/lv_manip.c) (threshold check and error); [`columns.h`](https://github.com/lvmteam/lvm2/blob/main/lib/report/columns.h) (`discards`, `kernel_discards`, `chunksize`, `seg_monitor`); [kernel thin-provisioning doc](https://docs.kernel.org/admin-guide/device-mapper/thin-provisioning.html) (`dmsetup table`/`status`).

Issues/forum: [#7124](https://github.com/QubesOS/qubes-issues/issues/7124) (threshold at 90%, autoextend log lines), [#5826](https://github.com/QubesOS/qubes-issues/issues/5826) (autoextend disabled), [#3243](https://github.com/QubesOS/qubes-issues/issues/3243) (small `tmeta`), [#3226](https://github.com/QubesOS/qubes-issues/issues/3226) (dom0 `fstrim.timer`); forum [threshold error](https://forum.qubes-os.org/t/cannot-create-new-thin-volume-free-space-in-thin-pool-qubes-dom0-vm-pool-reached-threshold/11859), [bricked](https://forum.qubes-os.org/t/bricked-cannot-run-any-qube-free-space-in-thin-pool-reached-threshold/10684), [how to free space](https://forum.qubes-os.org/t/how-to-free-space-in-vm-pool/31613), [fstrim not permanent](https://forum.qubes-os.org/t/fstrim-not-permanent-even-if-discard-seems-to-be-enabled-everywhere/35944), [trim in templateVMs](https://forum.qubes-os.org/t/trim-in-templatevms/35135); [Qubes 4.0 256 KiB chunk report](https://groups.google.com/g/qubes-users/c/qq_ElNPdx-g/m/2P8dz1QBBQAJ).
