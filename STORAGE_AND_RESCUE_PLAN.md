# Disk Partitioning And Rescue Existing OpenWrt

Date: 2026-08-15.

Status: the first sizing/rescue iteration is complete. The second iteration of storage
profiles, data partitions, fail-closed upgrade guard, and Hellforge Safe Upgrade
has been merged into `v1.0-beta.1` and passed the available fast/QEMU gates. The beta is published for
VM and cautious hardware evaluation with an explicit warning: the physical SATA/NVMe
schema 4 gate is not yet completed and bare-metal storage acceptance is not claimed.
The same applies to `v1.0-beta.3` and `v1.0-beta.4` (2026-12-24): installation, two standard upgrades, Safe Upgrade
on the same SSD, rescue, and a power-off before the erase passed on one physical machine with a
SATA SSD, but there was no NVMe disk and there is no schema 4 report.

Base version of the storage iteration: published prerelease `v1.0-alpha.10`.

## Approved Second Iteration

This section replaces the constraints of the first iteration where they contradict
the new storage contract.

### Profiles

1. `OpenWrt-compatible (recommended)` preserves the exact geometry of payload
   partitions 1 and 2, does not use `owut rootfs_size`, creates partition 3
   `ext4` on 80% of the remaining usable space, and leaves the last 20%
   unallocated.
2. `Expanded OpenWrt` preserves the presets and custom size of partition 2 and can
   create data partitions, but displays a warning about the incompatible
   geometry of the standard x86 `sysupgrade`.
3. `OpenWrt on entire disk` expands partition 2 to the usable end and displays
   the same warning.
4. `Custom partitioning` allows the creation of multiple data partitions with
   size, ext4 label, and mount point. The standard `sysupgrade` for this profile
   is not considered safe.

### Compatible Geometry

All calculations are performed in 512-byte sectors with an alignment of 2048 sectors:

```text
p3_start = align_up(p2_end + 1, 2048)
remaining = usable_end - p3_start + 1
p3_size = align_down(floor(remaining * 80 / 100), 2048)
p3_end = p3_start + p3_size - 1
reserved = usable_end - p3_end
```

The `usable_end` already excludes the backup GPT. Partition 3 receives the GPT Linux
filesystem type or MBR type `0x83`, ext4 label `owrt-data`, and mount point
`/mnt/data`. The target saves the profile, exact system geometry, filesystem UUID, and
reserved sectors in UCI metadata; `/etc/config/fstab` uses the filesystem UUID.

### Upgrade Contract

- The compatible profile allows the standard x86 partition-preserving upgrade
  only if candidate partitions 1/2 exactly match in number/start/size.
- The candidate cannot contain data partition 3+, otherwise the partition-wise
  `sysupgrade` will overwrite local data. Only the known GPT
  auxiliary partition 128 is allowed.
- A geometry mismatch, unsupported table, or `sysupgrade -p` must fail-closed
  before the first write.
- Expanded/fill/custom profiles recommend the Hellforge Safe Upgrade or a
  system-only image with exactly matching partitions 1/2 and no data partition.
- Hellforge Safe Upgrade preserves the partition table and data partitions, writes
  the payload only to existing partitions 1/2, verifies and expands ext4,
  restores the validated RAM configuration, and re-verifies the boot/data
  geometry.

### SSD Reserve

The unallocated tail is called `SSD reserve`, not guaranteed
overprovisioning. After destructive confirmation, the installer can perform a
full-device discard only for an unmounted target with confirmed discard
support; in case of absence or failure of discard, the tail remains unallocated with
the note `discard not verified`. Reading zeros is not used as a check for
discard. A periodic `fstrim` is preferred for the data filesystem.

### Implementation And Gates

1. Storage profile state, exact 80/20 arithmetic, and multi-partition model.
2. Partition creation, ext4, target UCI metadata, UUID fstab, and review UI.
3. Persistent fail-closed upgrade guard and validation of its restoration after a
   sequential standard upgrade.
4. Hellforge Safe Upgrade without writing the partition table or data partitions.
5. Unit/smoke tests, QEMU BIOS/UEFI and AHCI/NVMe matrix, then physical SATA/NVMe
   install/upgrade gate.
6. README/work summary, clean hybrid ISO, and new immutable release candidate;
   the frozen `v1.0-alpha.11` is not modified.

## Short Summary

The second iteration consists of four connected features:

1. The recommended compatible profile preserves payload partitions 1/2, creates
   ext4 p3 on 80% of the remainder, and leaves 20% as unallocated SSD reserve.
2. Expanded, fill, and custom profiles provide a managed root and multiple ext4
   data partitions with an explicit warning regarding standard `sysupgrade`.
3. An installed compatible system receives a persistent fail-closed wrapper,
   allowing only a local image with exactly matching partitions 1/2.
4. For a validated existing Hellforge layout, Safe Upgrade preserves the
   partition table and data partitions, replaces only p1/p2, and restores the
   verified RAM configuration. Destructive rescue/reinstall remains a
   separate option.

RAID, kernel modification, custom MD/initramfs, and modification of the upstream
`sysupgrade`/`platform.sh` are excluded from this plan.

Standard `sysupgrade` is still not launched from the live ISO or via
`chroot`: it runs inside the actually booted installed OpenWrt with its
`procd`, `ubus`, kernel cmdline, and boot device. The live ISO only executes its
own Safe Upgrade with a different write contract: validated p1/p2 write,
preservation of the table/data, and subsequent verification.

## Original Behavior Before Implementation

- The embedded target was an official x86/64 `ext4-combined-efi` image.
- In the current payload, partition 1 takes 16 MiB, partition 2 contains the ext4 rootfs
  with a size of 256 MiB.
- Prior to this iteration, after writing, `owrt-install` always executed
  `parted -s -f "$target" resizepart 2 100%`, then `e2fsck` and `resize2fs`.
- Therefore, the previous installation occupied the entire remaining disk with partition 2.
- The GRUB ISO already detects a partition with the label `kernel` and makes the boot menu entry
  of the installed OpenWrt the default option.
- Import OpenWrt backup already knows how to safely copy the archive into private RAM,
  verify the tar, limit the size and number of files, choose `config-only` or
  `full`, and apply only the verified `etc/` tree.
- The official x86 `sysupgrade` uses platform-specific code of the currently
  booted system. It cannot be correctly directed to the selected disk of the live
  installer via a simple `chroot`.

## Solution Boundaries

The first implementation supports:

- a single target SSD, SATA, NVMe, or virtual disk;
- ext4 target image;
- MBR `ext4-combined` and GPT `ext4-combined-efi` layout;
- selecting the size of the OpenWrt rootfs partition only;
- unallocated space after OpenWrt;
- automatic rescue of an existing OpenWrt ext4 rootfs;
- config-only and full `/etc` rescue policy;
- transition to booting the existing OpenWrt for a standard upgrade.

Not supported in this iteration:

- RAID of any level;
- automatic creation of a data partition;
- preservation of already existing additional partitions during reinstallation;
- LVM, LUKS, ZFS, Btrfs, or dual boot;
- automatic rescue of a squashfs/overlay installation;
- launching the installed `sysupgrade` from the live ISO or via `chroot`;
- modifying the upstream OpenWrt kernel, `sysupgrade`, or `platform.sh`.

This is an important contract: the disk selected for reinstallation is still considered
entirely a destructive target. The unallocated tail is created for subsequent
manual use, but the first version of the installer does not promise to preserve
partitions created there later during the next reinstallation.

## New Wizard Flow

### Disk Without Detected OpenWrt

```text
Select target disk
  -> Inspect selected payload and disk geometry
  -> Select installation type
       Clean installation
       Import OpenWrt backup from USB
       Back
  -> Select OpenWrt partition size
  -> Import or LAN/WAN wizard
  -> Review layout and configuration
  -> Exact ERASE confirmation
  -> Install
```

### Disk With Detected OpenWrt ext4

```text
Select target disk
  -> Read-only existing-system probe
  -> Existing OpenWrt detected: version, revision, root partition
  -> Select action
       Rescue and upgrade (recommended)
       Boot existing OpenWrt for standard upgrade
       Clean installation
       Import backup from USB
       Back
```

For `Rescue and upgrade`:

```text
Select rescue scope
  -> Copy bounded snapshot to private RAM
  -> Unmount old root
  -> Validate RAM snapshot with existing importer
  -> Select OpenWrt partition size
  -> Keep rescued network or run LAN/WAN wizard
  -> Review source version, target version, layout and snapshot hash
  -> Exact ERASE confirmation
  -> Reinstall and restore
```

For `Boot existing OpenWrt for standard upgrade` the installer writes nothing to the
disk. It shows that the standard upgrade should be executed from the booted
OpenWrt, and suggests a reboot. With the ISO attached, the existing GRUB path is already
the default if the label `kernel` is found.

## OpenWrt Size Wizard

### Menu Items

Order of options:

1. `Use entire disk` - current behavior and default for backward compatibility.
2. `4 GiB OpenWrt, leave the rest unallocated` - clear safe preset.
3. `8 GiB OpenWrt, leave the rest unallocated`.
4. `16 GiB OpenWrt, leave the rest unallocated`.
5. `32 GiB OpenWrt, leave the rest unallocated`.
6. `Keep original image size` - advanced, usually 256 MiB.
7. `Custom size` - integer MiB or GiB.
8. `Back`.

Only presets that fit on the selected disk are shown. Custom
input accepts the strict format `NNNM`, `NNNG`, `NNN MiB`, or `NNN GiB`, after
which it is immediately normalized into an integer number of MiB. Percentages are not needed in the first version:
they are less predictable and make exact boundary verification difficult.

### Preview

Before confirmation, the wizard shows a stable text preview:

```text
Disk:       /dev/nvme0n1, 238.5 GiB
Boot:       existing image partition, 16 MiB
OpenWrt:    partition 2, 8 GiB ext4
Unallocated: approximately 230.5 GiB
Update path: Rescue and upgrade; standard image upgrades may reset geometry
```

Whiptail/ANSI/line backends use the same values. In TUI, this is a menu,
inputbox, and review, not a pseudo-graphical editor with draggable boundaries.
This preserves the keyboard, mouse, and serial fallback without a separate partition GUI.

### Minimum And Maximum

- The installer never shrinks the filesystem from the payload.
- The technical minimum size equals the actual size of partition 2 in the
  selected payload, rounded up to a MiB.
- Values less than 1 GiB are only accessible via `Keep original image size` or
  custom input with a separate warning.
- The size is aligned to 1 MiB.
- For GPT, space is reserved for the backup partition table.
- For MBR, the last sector does not exceed the physical disk.
- All calculations are performed in integer sectors/bytes, not using the rounded string
  from `disk_size()`.

## State Model

New installer variables:

```text
STORAGE_LAYOUT=fill|bounded|image
ROOTFS_TARGET_MIB=<integer>
ROOTFS_START_SECTOR=<integer>
ROOTFS_IMAGE_SECTORS=<integer>
ROOTFS_TARGET_END_SECTOR=<integer>
TARGET_DISK_SECTORS=<integer>
TARGET_LOGICAL_SECTOR_SIZE=<integer>
UNALLOCATED_MIB=<integer>

EXISTING_OPENWRT=0|1
EXISTING_ROOT_PART=<device>
EXISTING_BOOT_PART=<device>
EXISTING_VERSION=<string>
EXISTING_REVISION=<string>
EXISTING_TARGET=<string>
EXISTING_FSTYPE=ext4
EXISTING_PROBE_REASON=<string>

INSTALL_MODE=clean|import|rescue
RESCUE_SCOPE=config-only|full
RESCUE_SOURCE_VERSION=<string>
RESCUE_SNAPSHOT_SHA256=<hex>
```

CLI parity is added after the interactive flow:

```text
--root-size fill|image|<MiB|GiB>
--rescue-existing
--rescue-scope config-only|full
```

`--target` without `--root-size` preserves the current `fill` behavior. Rescue in
non-interactive mode requires both explicit flags and an existing valid
OpenWrt root; silent fallback to clean install is forbidden.

## Payload Layout Inspector

The current `validate_downloaded_layout()` already creates a sparse probe and checks
the partition table. It should be extracted into a common `inspect_payload_layout()` for
embedded and downloaded payload.

The inspector must determine:

- uncompressed image size;
- MBR or GPT;
- logical sector size expected by the image;
- partition 1 start/end;
- partition 2 start/end and size;
- lack of overlap;
- the last allowable sector of the target disk;
- supported layout `root partition = 2`.

For machine-readable output, use `parted -m -s ... unit s print` or
a strictly limited parser of the current `fdisk -l` report. Do not parse
localized human-readable sizes.

Unknown layout is blocked until a destructive action is selected. The installer must not
guess the root partition number by the filename alone.

## Partition Size Implementation

The current `resize_rootfs(target, rootpart)` is replaced by a function with a calculated
end:

```text
resize_rootfs(target, rootpart, target_end_sector)
```

Sequence:

1. Before ERASE, verify the payload layout and the capacity of the target disk.
2. Write the payload using the existing verified stream path.
3. Re-read the partition table.
4. For `image`, leave partition 2 unchanged.
5. For `fill`, calculate the last usable sector.
6. For `bounded`, calculate
   `end = start + root_size_sectors - 1`.
7. Execute `parted -s -f "$target" unit s resizepart 2 "${end}s"`.
8. Re-read the table and verify the actual start/end sectors.
9. Verify `TYPE=ext4` via `blkid`.
10. Execute `e2fsck -f -y`, `resize2fs`, a repeated `e2fsck`, and `sync`.
11. Verify the filesystem block count and the final partition size.

If the table or filesystem after resize does not match the calculation, the installation
terminates with a failure screen and does not proceed to write the configuration.

## Existing OpenWrt Probe

The probe runs only after whole disk selection and before any write.

### Detection Rules

1. List only the partitions of the selected disk.
2. Find a boot partition with the filesystem label `kernel`.
3. First verify partition 2, then other ext4 partitions as a fallback.
4. Mount the candidate only with
   `ro,noload,nosuid,nodev,noexec` to a private mount directory.
5. Do not execute or source any file from the target disk.
6. Read values from `/etc/openwrt_release` with a limited parser:
   `DISTRIB_ID`, `DISTRIB_RELEASE`, `DISTRIB_REVISION`, `DISTRIB_TARGET`.
7. Accept only `DISTRIB_ID=OpenWrt` and an x86 target.
8. Verify the presence of `/etc/config` and common regular files.
9. Always unmount before showing the action menu.

If ext4 is dirty and `ro,noload` does not allow retrieving the configuration, rescue is not
offered as a ready action. The UI displays the reason and leaves the clean,
USB-import, and boot-existing options. An automatic `e2fsck -y` of the old disk
before the RAM snapshot is forbidden.

A squashfs/overlay installation can be recognized for the informational screen,
but automatic rescue is blocked until a separate implementation of the merged overlay mount.

## Rescue Snapshot In RAM

### Policies

`Configuration only (recommended)`:

- copies only regular files and directories from `/etc/config`;
- is better portable between versions;
- after restore, offers the LAN/WAN wizard or keeping the rescued network.

`Full /etc rescue (advanced)`:

- copies regular files and directories from `/etc`;
- can recover the root password, SSH keys, custom scripts, and package settings;
- excludes symlinks, sockets, devices, and FIFOs; regular hardlinks are copied
  as independent regular files without preserving the link relationship;
- excludes stale installer-owned state:
  `/etc/owrt-installer`, `/etc/openwrt-installer-release`, and
  `/etc/uci-defaults/98-installer-network`;
- requires a separate warning about cross-version incompatibility.

Packages are not automatically reinstalled. If the package database is available,
rescue saves a sanitized package inventory as metadata and shows it in the
review, but does not add packages to the new image without a separate decision.

### RAM And Filesystem Safety

Before copying, the following are calculated:

- number of regular files;
- sum of `st_size`;
- maximum size of a single file;
- available RAM;
- reserve for the live installer, downloaded payload, and extraction staging.

Defaults use the existing importer limits: 64 MiB compressed,
128 MiB unpacked, 32 MiB single member, 8192 members, and a separate RAM reserve.
Before reading the source tree, rescue requires a conservative peak budget of 576 MiB
free RAM: source stage/archive, repeated import copy/extraction,
filtered apply tree, and reserve must fit simultaneously before ERASE.

The collector creates a private directory with `umask 077`, transfers only verified
regular files, creates the `etc/...` archive, calculates the SHA-256, and passes the archive
through the existing `config_import_validate_ram_archive()`. The source partition
is unmounted immediately after the bounded copy and before archive creation/verification; the snapshot
receives the `ready` state only after successful re-validation.

Before ERASE, the review explicitly states:

```text
The old configuration is currently stored only in RAM.
A power loss after disk erase can destroy both the old installation and this copy.
```

As a separate subsequent improvement, `Export rescue snapshot to USB` can be added
before erase. It does not block the RAM-only MVP, but is recommended for the physical release.

## Restore And Network Policy

Rescue reuses the current `config_import_apply_to_target()` instead of a second
restore engine.

After the snapshot, the user selects:

- `Keep rescued network configuration`;
- `Configure LAN/WAN for this machine`.

If `/etc/config/network` is missing, the LAN/WAN
wizard automatically launches. If the selected payload is older than the source OpenWrt, rescue is blocked by
default and suggests a clean install or an explicit advanced downgrade warning.

Installed metadata is appended with:

```text
install_mode=rescue
rescue_source_disk=/dev/...
rescue_source_version=...
rescue_source_revision=...
rescue_scope=config-only|full
rescue_snapshot_sha256=...
storage_layout=fill|bounded|image
rootfs_target_mib=...
unallocated_mib=...
```

## Standard Sysupgrade

### What Not To Do

- Do not launch the live ISO `/sbin/sysupgrade` for the selected target disk.
- Do not launch the installed `/sbin/sysupgrade` via `chroot`.
- Do not replace `/lib/upgrade/platform.sh`.
- Do not promise to preserve custom partition geometry with a standard combined image.
- Do not allow `sysupgrade -p`, `sysupgrade -n`, remote URL, or an image with
  mismatched partitions 1/2 in the presence of managed data partitions.

### Supported Path

For compatible installation, the installed persistent wrapper:

1. Verifies the current boot/root/data geometry, filesystem UUID/label, and metadata.
2. Accepts only a readable local image; URL is rejected.
3. Verifies the table type, exact number/start/size of partitions 1/2, the absence
   of candidate data partitions, and the ext4 superblock candidate root.
4. Blocks `-p` and `-n` so that data and the guard itself cannot be lost.
5. Passes the valid image to the original `/sbin/sysupgrade.openwrt`.
6. An init service restores the wrapper after the first boot.

This path is proven by two sequential real `sysupgrade` cycles in a single
QEMU process with an autonomous warm reboot. After each cycle, it verifies
config, p3 data/mount/UUID, geometry, guard restore, and kernel errors; the full GPT
dump before and after matches.

The action `Boot existing OpenWrt for standard upgrade` remains a zero-write
handoff for any detected existing installation. Expanded/fill/custom
without an exact system-only image use Safe Upgrade if the managed metadata
is valid, or reinstall/rescue.

The live ISO Safe Upgrade does not invoke the installed `sysupgrade`: after the RAM snapshot and
exact `UPGRADE /dev/...` it preserves the table, writes p1/p2 separately, expands
ext4 to the existing p2 boundary, fixes the GRUB PARTUUID, verifies data before and
after restore, and installs a new persistent guard. Before the first write, the entire
extracted payload is created as a private file in RAM; it verifies the exit status
of gzip, the exact manifest size, and the presence of `payload size + 128 MiB` of free memory.
Only the regular file is used as a source for byte-exact p1/p2 ranges, therefore
short pipe reads cannot shift the sector offset. A staging error terminates
the operation before p1 modification.

## Review And Destructive Confirmation

The review for reinstallation must include:

- exact target disk, model and serial;
- source and target OpenWrt versions;
- clean/import/rescue mode;
- payload filename, source, boot mode and SHA-256;
- current root size, requested root size and unallocated remainder;
- rescue scope, file count, compressed/unpacked size and snapshot SHA-256;
- network source;
- warning about the full erase of the selected disk;
- warning about the RAM-only rescue copy.

From the review, safe edit actions are added:

- edit storage size;
- edit rescue/import scope;
- edit network;
- cancel.

The exact phrase remains keyboard-only:

```text
ERASE /dev/...
```

Neither a mouse click nor `--yes` in the interactive path replaces the exact phrase.

## Test Plan

### Fast Smoke

- parser `fill`, `image`, MiB and GiB;
- zero, negative, overflow, malformed units and whitespace rejection;
- 1 MiB alignment;
- GPT and MBR last usable sector;
- payload root larger than requested;
- requested root larger than disk;
- presets filtered by capacity;
- Back preserves selected disk/action and does not write to the disk;
- CLI requires explicit rescue flags;
- unknown payload layout rejected before ERASE.

### Rescue Smoke Without QEMU

- valid ext4-like fixture detection;
- forged `openwrt_release` rejected;
- no shell sourcing from target;
- `ro,noload,nosuid,nodev,noexec` mount arguments;
- config-only snapshot;
- full snapshot;
- symlink, FIFO, device and newline path rejection/skipping, plus safe regular
  copies of hardlinked files;
- member count, single-file, total-size and low-RAM gates;
- stale installer metadata removal;
- source unmounted before `write_payload`;
- cleanup on Cancel, INT, TERM, validation failure and mount failure.

### QEMU Storage Matrix

- GPT/UEFI target: image, 4 GiB, custom and fill;
- MBR/BIOS online target: image, 4 GiB, custom and fill;
- disks smaller and larger than presets;
- verify partition start/end sectors after install;
- verify ext4 size with `dumpe2fs`/`resize2fs` data;
- verify expected unallocated tail;
- boot installed system after every layout;
- confirm no write before exact ERASE;
- compare checksum of an unrelated third disk before/after.

### QEMU Rescue Matrix

- install alpha baseline, change UCI config, reboot installer, detect and rescue;
- same-version reinstall;
- upgrade older source to newer payload;
- config-only and full `/etc` restore;
- keep rescued network and replace through wizard;
- downloaded and embedded payload;
- dirty ext4 mounted only with `ro,noload` or rejected;
- insufficient RAM before erase;
- corrupted ext4 and missing `/etc/config`;
- squashfs detected but rescue disabled with clear reason;
- restored system boots and exposes expected UCI values;
- stale installer metadata does not survive;
- package inventory is informational only.

### Standard Upgrade Handoff

- action performs zero target writes;
- reboot with ISO attached selects local disk by default;
- missing `kernel` label returns a clear error;
- custom-size warning is visible;
- no `sysupgrade` process starts in live ISO.

### Physical Gate

- SATA SSD and NVMe target;
- mouse and keyboard navigation through storage/rescue screens;
- rescue actual OpenWrt ext4 installation with changed LAN/WAN config;
- power-cycle after successful snapshot but before ERASE changes nothing;
- installed system boots with requested root size;
- rescue-upgraded system restores configuration and remains reachable.

## Implementation Stages

### Phase 0: Common Geometry Layer

- [x] Extract shared payload layout inspector.
- [x] Add exact disk byte/sector helpers.
- [x] Add storage state and CLI parser.
- [x] Cover MBR/GPT geometry smoke tests.

### Phase 1: Partition Size Wizard

- [x] Add storage menu after installation action.
- [x] Add presets, custom input and preview.
- [x] Replace unconditional `100%` with calculated end sector.
- [x] Add post-resize partition/filesystem verification.
- [x] Expand review, logs and installed metadata.
- [x] Pass full smoke and QEMU BIOS/UEFI matrix.

### Phase 2: Existing OpenWrt Detection

- [x] Add selected-disk partition probe.
- [x] Implement safe parser for `/etc/openwrt_release`.
- [x] Add strict read-only ext4 mount helper.
- [x] Add existing-system action screen.
- [x] Add boot-existing handoff without target writes.

### Phase 3: RAM Rescue

- [x] Add bounded regular-file collector.
- [x] Reuse import validator and apply path.
- [x] Add rescue scope and network policy.
- [x] Add source/target version gate.
- [x] Add RAM-only warning and metadata.
- [x] Pass rescue smoke and QEMU install-rescue-boot matrix.

### Phase 4: Release Gate

- [x] Update README and CLI help.
- [x] Update hardware report schema for storage/rescue result.
- [x] Build clean hybrid ISO.
- [x] Allow separate VM/QEMU evaluation beta with explicit physical-gate
  disclaimer.
- [ ] Pass physical SATA/NVMe rescue gate.
- [ ] Publish hardware-validated prerelease only after checksums and
  schema 4 report.

### Phase 5: Storage Profiles And Safe Upgrade

- [x] Add compatible/expanded/fill/custom profile state and review UI.
- [x] Implement exact compatible p1/p2, ext4 p3 80% and SSD reserve 20%.
- [x] Implement multiple custom ext4 data partitions with label/mount point.
- [x] Save UCI metadata, UUID fstab and mode `0600` layout snapshot.
- [x] Add full-device discard attempt and target `fstrim` package.
- [x] Add persistent fail-closed standard sysupgrade guard.
- [x] Implement Hellforge Safe Upgrade with RAM restore and data preservation.
- [x] Pass fast smoke, UEFI profile matrix, Safe Upgrade, rescue/import and two
  sequential standard sysupgrade cycles.
- [x] Pass QEMU AHCI/NVMe compatible matrix and pre-ERASE immutability.
- [x] Elevate physical report and release verifier to schema 4.
- [x] Prepare `v1.0-beta.1` runtime and VMware screenshots for evaluation
  prerelease.
- [ ] Build and verify final clean `v1.0-beta.1` artifact.
- [ ] Pass physical SATA/NVMe compatible, standard/Safe Upgrade and rescue
  schema 4 gate.
- [ ] Publish new immutable prerelease after physical report.

## Automated Confirmation

The frozen candidate `v1.0-alpha.11` remains an unmodified historical artifact of
the first sizing/rescue iteration. The runtime, released as `v1.0-beta.1`, on
2026-08-16 passed:

- full `make smoke`, including ShellCheck, profile/geometry/rescue fixtures,
  fail-closed guard cases, schema 4 hardware report and isolated release gate;
- byte-exact Safe Upgrade staging regression with an intentional short first
  read by gzip producer, exact file comparison and low-RAM rejection before write;
- UEFI `fill`, `image`, preset `4 GiB` and custom `5120 MiB` install/reboot with
  multiple data partitions, exact sectors, ext4, UUID fstab, PARTUUID,
  unallocated tail and backup GPT at the end of the target disk;
- compatible install/reboot with p3 `/mnt/data`, exact 80/20 calculation,
  metadata and persistent guard;
- two sequential real standard `sysupgrade` cycles with a warm reboot,
  partition-wise p1/p2 writes, config/data preservation, guard restore,
  absence of panic/oops and exact GPT comparison;
- Safe Upgrade with initial config/data evidence, unchanged p1/p2/p3 geometry,
  restored configuration and repeated data verification after boot;
- full `/etc` rescue of an existing OpenWrt with stale installer state removal,
  preservation of UCI and directory modes, package inventory and installed reboot;
- zero-write standard-upgrade handoff via byte comparison qcow2;
- official OpenWrt `25.12.5` online BIOS/MBR bounded and UEFI/GPT fill
  download/install/reboot;
- pre-ERASE payload ext4-superblock invariant for embedded and official
  downloaded combined images; any extraneous payload partition is rejected,
  while a standard small GPT auxiliary partition 128 is supported.
- device matrix: QEMU AHCI `/dev/sda` and NVMe `/dev/nvme0n1`, compatible p3,
  UUID fstab, exact 80/20 reserve, guard after boot, unchanged additional
  disk and `qemu-img compare` source after RAM rescue snapshot with a shutdown on
  exact `ERASE` prompt.

Changing checksums of the local artifact and longrun job IDs are recorded in the
ignored `LOCAL_CONTEXT.md`. Evaluation beta does not mean passing the physical
schema 4 gate.

TCG diagnostics separately established that QEMU 8.2 with two vCPUs can slow down
the guest clock after a warm reset regardless of `sysupgrade`; the same simple reboot
with a single vCPU passes. Therefore, the standard-upgrade gate retains a real warm
reboot, but uses a separate `QEMU_STANDARD_UPGRADE_SMP=1` profile.

These results do not close the physical gate. Real SATA and NVMe, two
standard upgrade cycles, Safe Upgrade, physical power-cycle before `ERASE`, schema
4 report and prerelease remain unchecked items in Phase 5.

### Deferred Phase: Export And Assisted Upgrade

- [ ] Export RAM rescue snapshot to the selected USB before ERASE.
- [ ] Investigate read-only detection of squashfs + overlay.

## Definition Of Done

Storage profiles are done when BIOS/UEFI and AHCI/NVMe installations of compatible,
expanded, fill and custom pass the installed boot, and the actual sectors,
filesystems, UUID fstab, data mounts, reserve and review match. These
automated gates have been passed.

Rescue is done when the old ext4 OpenWrt is read strictly read-only, the snapshot
is completely located and re-verified in RAM before ERASE, the source is unmounted before
write, the new system boots and contains the expected configuration.

Standard upgrade is automatically done when the fail-closed wrapper verifies
the installed/candidate geometry, two sequential original OpenWrt
`sysupgrade` operations pass autonomous reboot, data/config are preserved, and the guard
is restored. This QEMU gate has been passed; the physical gate is still open.

Safe Upgrade is automatically done when RAM snapshot, p1/p2-only write,
root resize/PARTUUID patch, data verification and installed boot are proven. This
QEMU gate has been passed; the physical gate is still open.

The full storage release iteration is done only after a clean non-dev build,
schema 4 bare-metal SATA/NVMe/standard/Safe Upgrade/rescue report and immutable
release gate. `v1.0-beta.1`, `v1.0-beta.3`, and `v1.0-beta.4` remain evaluation betas until then, and the physical
storage Goal is not considered fully closed.

## References

- OpenWrt x86 partition layout and warning about combined images:
  <https://openwrt.org/docs/guide-user/installation/openwrt_x86>
- OpenWrt sysupgrade technical reference:
  <https://openwrt.org/docs/techref/sysupgrade>
- OpenWrt backup and restore:
  <https://openwrt.org/docs/guide-user/troubleshooting/backup_restore>
- OpenWrt `owut` and `--rootfs-size`:
  <https://openwrt.org/docs/guide-user/installation/sysupgrade.owut>
