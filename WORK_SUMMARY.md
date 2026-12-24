# Work Summary

Record date: 2026-08-22.

## Beta.3-dev Graphics And Single-Owner Serial

- Classic OpenWrt logo is fixed to block alignment: all lines use
  the same X-coordinate, calculated by the maximum width of the ASCII-art. The block
  itself now character-by-character matches the stock OpenWrt `25.12.5` banner after one
  common left shift; exactly `__` remains above the last `t`.
- GRUB includes ASCII PF2 font and BIOS VBE/UEFI GOP modules; normal entry
  prefers `1024x768`, then `800x600`, `auto` and console fallback. QEMU
  BIOS and UEFI actually selected `1280x800`, which is above the minimum gate.
- Added a fourth GRUB entry `OpenWrt x86 Installer (serial 115200 8N1)`.
- `tty1`, `ttyS0` and `hvc0` use an atomic boot-lifetime owner lock. In
  normal mode the first Enter gets the installer; without input after 10 seconds
  the owner becomes `tty1`. The losing TTY shows a read-only log mirror.
- The serial owner always uses a line UI without GPM. A separate serial entry
  immediately assigns `ttyS0`; a second installer after crash/respawn is forbidden.
- Fast broker fixtures, BIOS/UEFI graphics QEMU, headless serial dry-run with
  whole-disk hash, forced serial GRUB entry, BIOS/UEFI CUSTOM_BUILD and mouse
  matrix passed on clean artifact commit `0db5282`. Full ISO regression with
  install/layout/Safe Upgrade/two-cycle sysupgrade/rescue/import also passed
  before the final two-character branding-only edit.
- VMware BIOS VM confirmed the fixed logo and safe Cancel before writing
  to disk. It does not provide `fb0` and uses the correct `720x400` text
  fallback; QEMU BIOS VBE and UEFI GOP actually selected `1280x800`.
- Final development ISO SHA-256: `dec9e1234cddb397a026d3d95171e9bff78d2413b1411284505f1b03760c0576`.
  Release was not published.

## Beta.2-dev CUSTOM_BUILD And Classic OpenWrt Banner

- Runtime `v1.0-beta.2-dev` adds `/CUSTOM_BUILD` to the raw installer and hybrid
  ISO, as well as searching for direct `.img.gz` on removable USB/Ventoy and remastered ISO.
- Custom image is fully and bounded copied into a private size-limited tmpfs;
  source unmount is executed prior to checksum/gzip/layout validation.
- Validates optional sidecar SHA-256, full gzip stream, bounded true
  decompressed size, exact BIOS/UEFI MBR/GPT mode and ext4 combined geometry.
  Custom source always remains unauthenticated and requires a separate warning.
- Local `whiptail 0.52.24-r4` supports multiline backtitle, reserves
  logo rows and displays the classic OpenWrt ASCII banner with `WIRELESS FREEDOM`.
- Passed fast smoke, full ISO QEMU gate, separate BIOS/UEFI CUSTOM_BUILD
  install/boot, mouse matrix and VMware `90x25` visual check. A GitHub release for
  this development iteration was not published.

## Beta.1 Storage Profiles And Upgrade Safety

- Prerelease of this iteration: `v1.0-beta.1`,
  `https://github.com/woffko/openwrt-installer/releases/tag/v1.0-beta.1`.
- Frozen `v1.0-alpha.11` is preserved unchanged as an unpublished
  candidate of the first storage/rescue iteration.
- Release runtime: `v1.0-beta.1`. It is published as a VM/QEMU-validated
  beta without any claim of passing the physical schema 4 storage gate.
- Recommended `compatible` preserves payload p1/p2, creates ext4 p3 on 80%
  of the remainder and leaves 20% unallocated SSD reserve. `expanded`, `fill` and
  `custom` preserve root size selection; custom supports multiple ext4 data
  partitions with label/mount point.
- MBR/GPT payload inspector counts exact 512-byte sectors and before `ERASE`
  validates the ext4 superblock/partition invariant. 4 KiB logical-sector disks
  are intentionally rejected.
- Target saves UCI metadata, UUID fstab and mode `0600` layout snapshot;
  the installer tries full-device discard only with confirmed support,
  the target includes `fstrim`.
- Existing x86 ext4 OpenWrt is detected only on the selected disk,
  mounted as `ro,noload,nosuid,nodev,noexec`, and a config-only/full snapshot
  is fully copied and re-verified in RAM before target write.
- Full rescue deletes stale installer state, preserves regular files and modes,
  copies hardlinks as independent files and leaves the package inventory only
  informational.
- Persistent fail-closed wrapper blocks `-p`, `-n`, URL, corrupted
  installed geometry and a candidate with mismatched p1/p2. Two consecutive
  standard `sysupgrade` warm-reboot cycles passed in QEMU preserving p3,
  config, GPT and wrapper restoration.
- Hellforge Safe Upgrade preserves partition table/data, writes only p1/p2,
  expands ext4 to the existing boundary, fixes GRUB PARTUUID and
  restores validated RAM configuration. Before the first write, the entire payload
  is extracted into a private RAM file checking `MemAvailable`, gzip status and
  exact manifest size; p1/p2 ranges are read only from a regular file with
  `iflag=fullblock`. Chunked gzip regression and the full QEMU install/upgrade/
  reboot scenario passed.
- Passed full fast smoke, UEFI compatible/expanded/fill/custom, rescue,
  config import and QEMU AHCI `/dev/sda` + NVMe `/dev/nvme0n1` compatible matrix
  with exact 80/20 geometry, guard, unchanged second disk and pre-ERASE zero-write.
- Hardware report and verifier updated to schema 4. For the beta to be considered
  bare-metal storage validated, a real SATA+NVMe,
  standard/Safe Upgrade, rescue and power-cycle report via
  `PHYSICAL_X86_STORAGE_RESCUE_TEST.md` is still required.

## Current Status

- Local project folder: `/home/w0w/owrt_installer`.
- GitHub repository: `https://github.com/woffko/openwrt-installer`.
- Git remote: `origin https://github.com/woffko/openwrt-installer.git`.
- Main branch: `main`.
- Current commit: see `git log -1 --oneline`.
- Last published release: `v1.0-beta.3` (2026-12-24), with OpenWrt 25.12.7 and
  the pfSense/OPNsense import. Notes: `docs/releases/v1.0-beta.3.md`.
- Release URL: `https://github.com/woffko/openwrt-installer/releases/tag/v1.0-beta.3`.
- Physical status: on 2026-12-24 the SATA steps of the schema 4 procedure and a
  pfSense import ran on an ASRock Rack E3C226D2I; see the partial run in
  `PHYSICAL_X86_STORAGE_RESCUE_TEST.md`. NVMe, the mouse check, the OPNsense
  import, and traffic over cables are missing, so the physical schema 4 gate is
  not closed.
- Fixed on `main` after `v1.0-beta.3`, not released: booting the hybrid ISO from
  a USB drive, equal partition GUIDs of the raw installer image and the target,
  the pfSense/OPNsense import for a disk with OpenWrt, and Kea after a boot
  without a link. These change runtime paths, so the candidate metadata of
  `v1.0-beta.3` no longer matches `main`.
- Current local checksums are always read from `output/sha256sums.txt`;
  they are not pinned in tracked documentation until an immutable candidate freeze.
- The `v1.0-alpha.9` candidate and its metadata are preserved as historical and are not
  the basis for a new release.
- The old `v1.0-alpha` release is left unchanged and is no longer relevant.
- Old releases `v1.0-alpha.1`...`v1.0-alpha.6` are left unchanged; the current Hellforge ISO is published with a separate alpha tag.
- The published `v1.0-alpha.7` ISO contains mandatory `whiptail` and `pv`; SHA-256: `89f9e2c89df7fe27f882d1d2db7114caefff226ad840b70b92b1205458ddfa7c`.
- The previous frozen `v1.0-alpha.8` release-candidate ISO was built from runtime commit `964fed6`; SHA-256: `f1131d7587d49b5accf0e1e6b96fc378114fd1f9293a7e1e1a0e5dc1772a22e5`. It is preserved as a historical candidate, but does not cover the post-import runtime; for the next release a new physical pass and a new freeze are required.
- Historical frozen `v1.0-alpha.9` hybrid ISO SHA-256: `2b570a2e5747b0a9f2cd46c8252059dd64f101d35c0e14c06fdb69402cffd851`; manifest SHA-256: `2d957a424664e7d6a5f75b0646e226289446d13205c12db83e0a32db4c26bd15`.
- Project Memory is registered with the key `woffko/openwrt-installer`; test secrets are disabled.
- Local cheat sheet with credential paths: `LOCAL_CONTEXT.md`; the file is intentionally added to `.gitignore`.
- TUI redesign plan: `UI_REDESIGN_PLAN.md` (`OpenWrt Hellforge Installer`, packaged `whiptail` on local console, ANSI SGR mouse for terminal emulators, line fallback and optional `dialog`).
- Local VGA mouse prototype: pinned SDK packages `libnewt`/`whiptail`, daemon-only `gpm-daemon`, stock Linux `mousedev` aggregate `/dev/input/mice`, private `0600` socket and a separate `make mouse-qemu-smoke`.
- QEMU local-mouse matrix passed: USB relative click, PS/2, absolute-only QEMU tablet click via QMP, daemon crash keyboard fallback, cleanup of stale runtime files inside OpenWrt and cleanup before exact `ERASE`. USB-relative calibration uses separate small HID reports below the GPM acceleration threshold and isolates USB from PS/2; three repeated USB runs and the full matrix passed before freeze.
- The former direct-evdev/VMMouse twin selector is removed. Stock `mousedev` aggregate and standard Newt console pointer passed the full QEMU mouse matrix and manual re-verification in VMware.
- GRUB is reduced to three entries without the OpenWrt number in the titles: unified installer with keyboard+mouse, boot installed OpenWrt, and keyboard-only failsafe installer.
- `Boot installed OpenWrt from local disk` becomes the default when GRUB finds a `kernel` partition; otherwise the default remains the unified installer. The UEFI early config is pinned to `(cd0)` so that an attached disk does not bypass the ISO menu.
- Unified installer checks official stable before selecting the disk: download is offered only for a strictly newer version, and the absence of a network and equal/older stable automatically leave the embedded image. The forced online CLI/kernel path is preserved for diagnostics and QEMU acceptance.
- Online flow first automatically tries temporary DHCP on Ethernet interfaces, then optionally offers manual DHCP/static/PPPoE; pinned usign signature, exact SHA-256 entry, Content-Length/RAM reserve, gzip integrity and partition layout are required.
- Real QEMU online BIOS and UEFI download/install/installed-boot tests passed on 2026-08-14 with the official stable OpenWrt version `25.12.5`.
- After target disk selection, import of standard OpenWrt `sysupgrade -b` backup from FAT32/exFAT/NTFS3/ext4 USB is implemented: read-only mount, private RAM copy, strict tar validation, config-only/full policy, imported/wizard network choice and repeated post-extract audit.
- USB backup is never extracted directly into the target rootfs; unsafe paths, links, special files, mode/size/member bombs and RAM shortage are rejected before destructive confirmation. The review and installed metadata contain provenance and SHA-256, and stale installer-owned network metadata is removed.
- Netinstall RAM-workspace no longer changes process-wide `umask`, and config-import copies only verified `etc/` contents and normalizes directory modes. QEMU post-import boot confirms accessible `0755` modes for `/` and `/etc`, imported UCI and the absence of stale installer state.
- `scripts/common.sh` pins `umask 022` so that ImageBuilder does not create a rootfs with `0700/0600` when running from a hardened runner; added `make build-env-smoke`.
- For the physical gate, a hidden kernel flag `owrt.hardware-test=1` is preserved: it is temporarily added via GRUB edit to the unified entry, it forcefully enables `--dry-run`, and `owrt-hardware-report` creates a limited report without network and hardware serial identifiers.
- Physical report schema v4 integrates the mouse check (any connection type
  since 2026-12-24; wired USB only before that) with mandatory
  storage/rescue checks for SATA, NVMe, standard/Safe Upgrade, restored boot and
  pre-ERASE power-cycle; old schemas remain historical only.
- The physical report prior to freeze records SHA-256 embedded manifest, runtime
  commit, `build_dirty=false` and payload SHA-256; the verifier links it to
  the exact clean pre-candidate.
- `make freeze-candidate VERSION=...` after the physical report creates metadata
  only from the same clean non-dev commit and unmodified artifact; commit is not
  executed automatically.
- `make release-gate CANDIDATE=... REPORT=...` uses a data-only parser,
  requires committed metadata, verifies artifact identity against the physical report,
  commit, ISO/sidecar/embedded manifest and rejects
  tracked/staged/untracked/unexpected-ignored runtime. Isolated Git smoke
  covers injection, dirty, checksum, hash and embedded-manifest rejection.
- GitHub Actions smoke gate is published in `main`: the push/PR workflow runs `make smoke` without write permissions to the repository. The first run `31657834111` for commit `9e63814` completed successfully in 43 seconds.
- The real GRUB hardware-test path was tested in QEMU; the full wizard up to exact `ERASE` completed in dry-run, GPM was stopped before confirmation, and SHA-256 of the whole target disk before and after matched.
- On the frozen `v1.0-alpha.9` candidate, `make smoke`, `make mouse-qemu-smoke`, BIOS/UEFI/VGA, local-disk BIOS/UEFI, missing-disk, hardware-test, install-to-disk/installed-system boot and config-import/install/boot passed via `make iso-smoke`.
- Implemented `OWRT_UI_MODE=auto|line|ansi|whiptail|curses|dialog`, a common curses adapter and Hellforge frame/menu/review/confirm/install-stage screens.
- Network wizard now uses form-aware prompt screens for LAN IPv4, PPPoE and static WAN settings: context, example, current/default and error zone are displayed on the screen.
- `whiptail 0.52.24` is added as a mandatory official package; the local `TERM=linux` console uses it automatically. `curses` selects working `dialog`, then `whiptail`, then ANSI.
- The `dialog` package is unavailable in the current OpenWrt `25.12.5` feed and remains optional; SSH/xterm auto mode uses ANSI for native SGR mouse.
- PPPoE now uses separate username/password steps for both installed WAN and temporary online uplink. Back returns to the previous field, values are retained during editing, password is hidden and absent in review. For `whiptail --passwordbox`, height is fixed: the description is confirmed on a real VMware console via VNC `10.0.77.3:5900`.
- Zero-dependency mouse via SGR mouse protocol is added to ANSI menus: direct click selects visible item, wheel changes highlight, and `OWRT_UI_NO_MOUSE=1` disables tracking. The feature is enabled only for SSH/xterm-compatible terminals; serial remains keyboard-only, and `TERM=linux` uses the keyboard by default and enables experimental local mouse only via an explicit flag.
- Network forms now support stepwise Back: ANSI `Esc`, dialog Cancel and line-mode `!back`; WAN/WAN6 menus have explicit Back items. Already entered values are preserved upon return, and credentials/settings of an unselected WAN protocol are cleared before review.
- Before final destructive confirmation, a safe review action menu is added: continue to exact `ERASE /dev/...`, edit LAN/WAN interfaces and network settings, or cancel.
- For disk installation, a stage progress screen with a compact log pane, `/tmp/owrt-installer.log`, quiet `dd` logging and a separate failure screen with the log tail are added.
- `manifest.json` now contains `payload_uncompressed_size`; the installer logs the decompressed payload size before writing.
- `pv 1.9.31` is added as a mandatory package. Payload writing shows numeric percent in a native curses gauge or ANSI/line renderer; `gzip`, `pv` and `dd` are launched via separate FIFOs and checked by separate PIDs/statuses.
- `make iso-smoke` now additionally passes the entire wizard, writes the image to a disposable qcow2, verifies progress up to `100`, boots the installed system and reads `/etc/openwrt-installer-release`.

## What was done

- Created a new OpenWrt installer project in `/home/w0w/owrt_installer`.
- GitHub repository: `https://github.com/woffko/openwrt-installer`.
- Build base: official OpenWrt ImageBuilder `25.12.5` for `x86_64`, kernel `6.12.94`.
- Built target OpenWrt image for disk installation.
- Built live installer image with the `owrt-install` command.
- Added BIOS/UEFI hybrid ISO build with RAM-root initramfs.
- Added local host tools for ISO: `xorriso`, `cpio` and dependencies via `make iso-host-tools`.

## Installer

`owrt-install` does the following:

- verifies SHA-256 and gzip payload before writing;
- displays available disks;
- blocks removable disks without `--allow-removable`;
- blocks the detected live boot disk;
- requires exact confirmation of `ERASE /dev/...`;
- writes the target image to the selected disk;
- applies the selected compatible/expanded/fill/custom storage profile;
- for Safe Upgrade requires exact `UPGRADE /dev/...`, preserves the table and data
  partitions and replaces only OpenWrt partitions 1/2;
- writes `/etc/owrt-installer/interface-map`;
- on the first boot, the installed system configures `br-lan`, WAN, DHCP, DHCPv6, firewall and NAT.

## Network wizard fix

The interface selection logic is fixed:

- LAN is selected explicitly first;
- if there are exactly two interfaces, the second is automatically assigned as WAN;
- if there are more than two interfaces, a list without the selected LAN is shown for WAN;
- fixed the issue where the interface selection prompt was not displayed on the screen;
- added colored wizard sections;
- on interactive TTY, list selection via Up/Down arrows and Enter is added;
- for pipe/scripts, a fallback to number input is preserved.

## New network settings

Questions added to the installer:

- LAN IPv4/CIDR, e.g. `192.168.1.1/24`;
- WAN mode: DHCP, PPPoE, static IPv4 or disabled;
- PPPoE username/password;
- static WAN IPv4/CIDR, gateway and DNS;
- WAN6 DHCPv6 or disabled.

These parameters are saved in `/etc/owrt-installer/interface-map` and applied on the first boot of the installed system.

The latest wizard iteration:

- LAN IPv4/CIDR, PPPoE username/password, static WAN IPv4/gateway/DNS migrated to structured form screens;
- validation errors return only to the current field and do not reset the entire wizard;
- invalid gateway/DNS no longer becomes the new default after an error;
- static WAN DNS is now validated as a list of IPv4 addresses;
- WAN IPv6 menu explicitly shows only `DHCPv6 / Prefix Delegation` and `Disabled / no WAN IPv6`;
- a note is added for PPPoE stating that there is no separate PPPoE IPv6 mode; IPv6 is selected as DHCPv6/PD over the WAN session if supported by the ISP;
- PPPoE password is not displayed on the review screen.

## Autostart

The live installer is started via a single `/etc/inittab` console broker. It
silences informational kernel messages, waits for block/net devices to stabilize
and hands over the installer to exactly one owner: `tty1`, `ttyS0` or `hvc0`. Normal
mode uses first-input arbitration and a VGA timeout; a separate GRUB entry
forces `ttyS0`. The other TTYs receive only a status/log mirror.

## Hybrid ISO

Artifact created:

```text
output/openwrt-x86-64-installer-hybrid.iso
```

The ISO contains:

- BIOS boot via GRUB;
- UEFI boot via EFI System Partition;
- GPT layout;
- RAM-root initramfs with the current `owrt-install`;
- the same target payload as the raw installer.

`make iso` now depends on `installer`, so changes in `files-installer/` always end up in the ISO.

## Final artifacts

```text
output/openwrt-x86-64-target.img.gz
output/openwrt-x86-64-installer.img.gz
output/openwrt-x86-64-installer-hybrid.iso
output/manifest.json
output/sha256sums.txt
```

SHA-256:

```text
d405fde7740fb9e2d761c2687d53f74f76bf3484cc07ca91fc43731f65a62c9a  openwrt-x86-64-target.img.gz
5c1bb9e5e08d1b8f8e4e0a36a115236766c6282ed15ebd0aa352f3517b40ab6e  openwrt-x86-64-installer.img.gz
2b570a2e5747b0a9f2cd46c8252059dd64f101d35c0e14c06fdb69402cffd851  openwrt-x86-64-installer-hybrid.iso
2d957a424664e7d6a5f75b0646e226289446d13205c12db83e0a32db4c26bd15  manifest.json
```

## Checks

Completed:

- `make syntax-check`;
- `make shellcheck`;
- `sha256sums.txt` check;
- rebuilt the current hybrid ISO via `make iso` after the latest UI/runtime changes;
- checked ISO via `fdisk` and `xorriso`;
- verified that `owrt-install` and `owrt-installer-ui` inside the ISO/initramfs match the source files;
- executed the embedded `whiptail` via the OpenWrt musl loader: `whiptail (newt): 0.52.24`;
- smoke-tested LAN/WAN selection logic on 2 and 3 interfaces;
- smoke-tested DHCP/static WAN wizard and CIDR conversion;
- local extraction of QEMU/OVMF into `build/qemu-local`;
- BIOS ISO boot smoke-test in QEMU: OpenWrt booted to serial console;
- UEFI ISO boot smoke-test in QEMU: OpenWrt booted to serial console.

For the first Hellforge TUI iteration additionally completed:

- `make syntax-check`;
- `OWRT_UI_MODE=line TERM=dumb owrt-install --help`;
- `OWRT_UI_MODE=line TERM=dumb owrt-install --list-disks`;
- `OWRT_UI_MODE=line TERM=dumb owrt-install --list-nics`;
- `OWRT_UI_MODE=line TERM=dumb owrt-install --dry-run`;
- synthetic TTY smoke for ANSI arrow menu;
- synthetic TTY smoke for ANSI review/confirm/install-stage screens;
- `make shellcheck` via local `build/host-tools/usr/bin/shellcheck`;
- line smoke for LAN form error retry;
- line smoke for static WAN invalid IP/gateway/DNS retry and WAN6 disabled;
- line smoke for PPPoE + DHCPv6/PD verifying that password does not appear in review;
- ANSI pseudo-TTY smoke for LAN form error screen via `script`;
- fake runtime smoke for optional `dialog` backend: verified `mode=dialog`, menu selection, presence of `--mouse` and disabling via `OWRT_UI_NO_MOUSE=1`;
- pseudo-TTY smoke for `OWRT_UI_MODE=dialog` without runtime package: fallback drops to `mode=ansi`;
- line smoke for review action: `Continue -> ERASE` and `Edit network -> repeated review -> Continue -> ERASE`;
- build of new hybrid ISO after Hellforge TUI, structured network forms, optional dialog backend hook and review action loop;
- `sha256sum -c output/sha256sums.txt` check;
- ISO layout check after latest build via `fdisk` and `xorriso -report_el_torito`;
- initramfs check via `cpio` that it contains `usr/sbin/owrt-install` and `usr/libexec/owrt-installer-ui`;
- structured forms strings check inside initramfs: `LAN IPv4 settings`, `Static WAN IPv4 settings`, `Disabled / no WAN IPv6`, note about absence of separate PPPoE IPv6 mode;
- dialog hook strings check inside initramfs: `ui_dialog_active`, `OWRT_UI_NO_MOUSE`, `dialog --stdout`;
- review action loop check inside initramfs: `review_and_confirm`, `Review action`, `No disk write starts`;
- line smoke for new install-stage/failure screen with `/tmp/owrt-installer-ui-smoke.log` tail;
- ANSI pseudo-TTY smoke for new progress bar and compact log pane;
- `payload_uncompressed_size` manifest field check in `output/manifest.json` and initramfs;
- verified that `dd status=progress` is no longer used in runtime installer path;
- added and passed fast `make ui-smoke`: line menu/stage/failure, ANSI stage via pseudo-TTY, dialog fallback mode and terminal-size checks 80x25/100x30/79x19;
- added and passed ANSI snapshot smoke inside `make ui-smoke`: render menu in pseudo-TTY, strip ANSI/CR, verify header/steps/items/footer without escape garbage;
- added `menu_warning` and red warning section on disk selection; snapshot smoke validates the text `WARNING: selected disk will be erased after final confirmation`;
- auto-mode ANSI TUI now turns on only with at least an `80x24` terminal; `make ui-smoke` checks `80x24` as TUI and `80x23` as line fallback;
- added and passed Ctrl+C cleanup smoke inside `make ui-smoke`: ANSI menu in pseudo-TTY receives interrupt byte, exits with code 130 and restores cursor-visible state;
- added and passed Esc cancel smoke inside `make ui-smoke`: single Esc in ANSI menu cancels selection without accidental Enter/selection;
- added and passed native ANSI mouse smoke inside `make ui-smoke`: pseudo-TTY receives SGR click on the second row, selects the second item and verifies enable/disable `1000`/`1006` tracking;
- added and passed safe `make install-flow-smoke`: source-only validation of CLI parsing, `--dry-run`, `--skip-network-wizard` and preventing destructive write path;
- added and passed fast `make smoke`: syntax-check, shellcheck, ui-smoke and install-flow-smoke without rebuilding ISO/QEMU;
- added and passed `hardware-report-smoke`: validation of privacy-safe report, kernel flags, lifecycle markers, relative evdev inventory and cleanup state;
- added automatic `make iso-smoke`: bounded QEMU BIOS/UEFI/VGA boot of current hybrid ISO validating GRUB, kernel/initramfs, OpenWrt console, backend/ready markers and framebuffer;
- `make iso-smoke` selects the second GRUB entry and confirms `owrt.mouse=1`, `owrt.hardware-test=1`, forced dry-run and absence of write-progress marker;
- BIOS ISO boot smoke-test in QEMU: El Torito BIOS -> GRUB -> kernel -> initramfs -> OpenWrt console, log `build/qemu-iso-smoke/bios-iso.log`;
- UEFI ISO boot smoke-test in QEMU: OVMF -> UEFI DVD -> GRUB -> EFI stub -> kernel -> initramfs -> OpenWrt console, log `build/qemu-iso-smoke/uefi-iso.log`;
- VGA QEMU smoke-test waited for target-disk menu on `tty1`, confirmed `OWRT_INSTALLER_UI_BACKEND=whiptail` and saved non-empty framebuffer `build/qemu-iso-smoke/vga-installer.ppm`;
- QEMU install smoke automatically passed disk/LAN/WAN/WAN6/review/erase flow, saw `OWRT_INSTALLER_WRITE_PROGRESS=100`, booted written qcow2 and confirmed `installer_version=v1.0-alpha.9`, `installed_by=openwrt-x86-installer`, `target_disk=/dev/vda`;
- deterministic `make config-import-smoke` validated valid config-only/full restore, imported/wizard network, cleanup and hostile archive/resource-limit matrix without block-device privileges;
- final full `make iso-smoke` job `27a90c6a290645c4ab277ed50a21fabe` passed in 613 seconds on ISO `2b570a2e...`: BIOS/UEFI, local-disk BIOS/UEFI, missing-disk, hardware menu, VGA, clean install+boot and USB config-import+install+boot;
- checksum manifest passed; `/manifest.json` in ISO and initramfs matches sidecar byte-for-byte, provenance contains commit `8e8593c5891ff69f98a9ee3ef5fcdd23444d2b51` and `build_dirty: false`. Build job: `7dc16e75ed8e4aff9730d1fb8739d2df`; fast smoke: `3ab67372c91348c29bdbaf01a54db3cf`; mouse QEMU: `7b4549590cc3470c81379e776716cc7e`; focused config-import: `acec1a31270a4e0ead0a82a5fbb9ccfe`;
- for frozen `v1.0-alpha.9` BIOS/UEFI/VGA, hardware-test GRUB path and full install smoke repassed; installed system confirmed runtime marker, and local-mouse matrix separately validated USB/PS2/absolute tablet/fallback/cleanup/disk immutability;
- online BIOS and UEFI QEMU acceptance downloaded official OpenWrt `25.12.5`, checked payload, installed corresponding combined images and booted both installed systems with correct `/etc/openwrt-installer-release`;
- final `make smoke local-disk-boot-smoke` passed on OpenWrt `25.12.5`: syntax, ShellCheck, UI/PPPoE/online/install-flow and BIOS/UEFI local-disk boot; missing-disk menu path also passed;
- VMware VNC check on 2026-08-14 visually confirmed fixed hidden PPPoE passwordbox. Frozen ISO `2b570a2e...` on 2026-08-15 was booted again on VM `10.0.77.3:5900`: exactly three GRUB entries were visually confirmed, installer default with no local `kernel` label and autostart to `/dev/sda` selection; install and disk write were not launched. Conditional installed-disk default separately passed BIOS/UEFI QEMU acceptance;
- `make smoke` and unified `make iso-smoke` passed before publication; checksum manifest, GPT, BIOS/UEFI El Torito entries, source/initramfs compare and embedded `pv 1.9.31` checked;
- real pseudo-TTY smoke drives a real host `whiptail`: Down/Enter, input edit, Esc/Back, password hiding, theme, shell-metacharacter safety and backend precedence/fallback;
- on serial it is seen that live installer is driven by `/etc/inittab` on `tty1`; serial remains fallback/login channel.

## How to use

Write the ISO to USB via Rufus, balenaEtcher, Ventoy or `dd` and boot from it. On the local console `tty1` the installer starts automatically.

If autostart failed or manual start is needed, run:

```sh
owrt-install
```
