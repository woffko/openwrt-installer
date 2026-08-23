# OpenWrt Hellforge Installer UI Plan

Date: 2026-08-12.

Goal: make the shell installer less boring without turning it into a heavy live distribution. Visual direction: dark console, strict ASCII frames, red-amber warning sections, neat DOS-installer style progress bars, and clear IPFire-level logic. Do not use Doom branding, names, graphics, or assets.

## Short Summary

Implemented path: mandatory `whiptail`/newt backend for the local Linux console, ANSI/POSIX shell backend with native SGR mouse for SSH/xterm-compatible terminals, line fallback for serial/pipe, and optional `dialog` backend where the package is available. Unified candidate entry includes local VGA mouse via the standard Linux `mousedev` aggregate `/dev/input/mice` and GPM `imps2`, without a project-owned parser for `EV_REL`/`EV_ABS`; publication remains blocked by the physical gate.

Mouse support is not mandatory for completing the wizard. On the local Linux console `tty1`, the mouse typically does not work as a terminal event without `gpm` or direct processing of `/dev/input/event*`. In SSH/xterm-like terminals, SGR mouse reporting works without additional packages. Therefore, the base UX model remains keyboard-first, and the mouse duplicates the same safe actions.

## Principles

- Safety over beauty: do not weaken the destructive flow, `ERASE /dev/...`, payload SHA-256 verification, and disk guards.
- The non-interactive CLI must remain stable: `--target`, `--lan-mac`, `--wan-mac`, `--lan-ip`, `--skip-network-wizard`, `--yes-i-know-this-will-erase-data`.
- Serial/pipe fallback is mandatory: if there is no proper TTY, simple numbered prompts remain.
- Use the small official `whiptail` package as the mandatory local-console backend. Leave `dialog` as an optional backend, and do not remove the ANSI/line fallback.
- ASCII default. UTF-8 box drawing can be added later as an option, but should not be the base due to VGA/serial/font risks.
- All raw terminal modes must be restored via `trap`: cursor visible, mouse off, `stty` restored.
- Enable native mouse tracking only during the ANSI menu and only for known xterm-compatible `TERM`; do not enable for `TERM=linux` and serial.

## Visual Specification

Working interface name: `OpenWrt Hellforge Installer`.

Palette:

- background: black or almost black;
- primary text: bright gray/white;
- frames: cyan/steel;
- active item: amber/yellow on a dark background or reverse video;
- dangerous actions: red + bold;
- success: green;
- secondary text: dim gray.

Base layout for 80x25:

```text
+------------------------------------------------------------------------------+
| OPENWRT HELLFORGE INSTALLER                                      v1.0-alpha.7 |
+------------------------------------------------------------------------------+
| Steps: [1 Disk] -> [2 LAN] -> [3 WAN] -> [4 Review] -> [5 Install]            |
+------------------------------------------------------------------------------+
| Select Target Disk                                                            |
|                                                                              |
|  > /dev/sda    119.2G  Samsung SSD  removable=no  live=no                    |
|    /dev/nvme0n1 476.9G  NVMe Disk    removable=no  live=no                    |
|                                                                              |
| WARNING: selected disk will be erased after final confirmation.               |
+------------------------------------------------------------------------------+
| Up/Down Move  Enter Select  Esc Back  F10 Shell/Reboot                         |
+------------------------------------------------------------------------------+
```

No decorative ASCII-art screens on important steps. The style should help scan the selection, not hide information.

## UI Architecture

The current `files-installer/usr/sbin/owrt-install` already has entry points:

- `menu_reset`, `menu_note`, `menu_add`;
- `render_numbered_menu`, `render_arrow_menu`;
- `select_from_menu`;
- `prompt_default`;
- `show_summary`;
- `confirm_erase`;
- `write_payload`, `resize_rootfs`, `post_install_menu`.

Planned layer:

```text
owrt-install
  |
  +-- ui backend selector
      |
      +-- line backend       current numbered prompts / CI / non-TTY
      +-- ansi backend       SSH/xterm TUI with native SGR mouse
      +-- whiptail backend   packaged local Linux-console curses UI
      +-- dialog backend     optional mouse-capable backend when dialog exists
```

Proposed shell functions:

```text
ui_detect
ui_enter
ui_leave
ui_clear
ui_frame
ui_header
ui_steps
ui_footer
ui_menu
ui_input
ui_password
ui_warning
ui_summary
ui_progress
ui_post_install_menu
```

Environment switches:

```text
OWRT_UI_MODE=auto|line|ansi|whiptail|curses|dialog
OWRT_UI_THEME=hellforge
OWRT_UI_FORCE_ASCII=1
OWRT_UI_NO_MOUSE=1
OWRT_UI_DEBUG=1
```

## Phase 0: Preparation Without Behavior Change

Goal: prepare the project so that the UI can be changed without risking the installation flow breaking.

Tasks:

- Move UI helpers to a separate shell file, e.g., `files-installer/usr/libexec/owrt-installer-ui`.
- Leave business logic in `owrt-install`: disk discovery, network selection, validation, write/resize/config.
- Add source for the new UI file with a fallback if the file is not found.
- Keep the current functions as a line backend.
- Add `OWRT_UI_MODE=line` for tests.
- Extend `make shellcheck` to check the new UI file.

Acceptance Criteria:

- `make syntax-check` passes.
- `make shellcheck` passes.
- With `OWRT_UI_MODE=line`, menu behavior matches the current one.
- Non-interactive arguments are not affected.

## Phase 1: ANSI Hellforge TUI

Goal: create the first modern full-screen TUI without new packages.

Tasks:

- Implement the `ansi` backend:
  - screen clearing;
  - hide cursor during the menu;
  - header bar;
  - step bar;
  - main frame;
  - footer hotkeys;
  - warning block;
  - highlighted selection.
- Convert the following screens:
  - welcome/system check;
  - disk selection;
  - LAN selection;
  - auto WAN selected notice;
  - WAN selection;
  - LAN IP form;
  - WAN IPv4 mode/form;
  - WAN IPv6 mode;
  - review screen;
  - final erase confirmation;
  - post-install action screen.
- Add `Esc` as controlled cancel/back where safe.
- For narrow terminals smaller than 80x24, enable the line backend or compact layout.

Acceptance Criteria:

- On `tty1` in QEMU BIOS and UEFI, the TUI fits on the screen.
- Kernel/info messages do not break the prompt after autostart.
- On the serial console, there is no endless flickering and escape garbage.
- `Ctrl+C` does not leave the terminal in raw mode.

## Phase 2: Forms And Review

Goal: make IP/WAN input clear and verifiable before disk writing.

Current status as of 2026-08-12: structured forms and full form-level Back are implemented without new dependencies. `prompt_default` and `prompt_secret` show context, example, current/default, and error zone. In the ANSI form, `Esc` returns to the previous step, `dialog` Cancel does the same, and the line fallback uses `!back` with escape `!!back` for a literal value. WAN mode and WAN6 menus contain explicit Back items. The PPPoE/static state machine returns field-by-field, retains already entered values during editing, and clears credentials/settings of the unselected protocol before review. Validation errors only return to the current field; the PPPoE password is not shown in the review and is erased from the shell variable on cleanup.

Update as of 2026-08-12: a safe review action loop has been added before the final `ERASE`. The user can proceed to the exact destructive confirmation, restart the LAN/WAN and network settings selection, or cancel the installation. This does not trigger disk writing directly from the review screen.

Tasks:

- Replace separate prompts with structured form screens:
  - LAN IPv4/CIDR;
  - WAN mode;
  - PPPoE username/password;
  - static WAN IPv4/CIDR, gateway, DNS;
  - WAN IPv6 mode.
- Show on each form screen:
  - current default;
  - correct format example;
  - the error in a separate red warning zone;
  - ability to go back.
- The review screen must show:
  - target disk model/size;
  - LAN/WAN device and MAC;
  - LAN IP;
  - WAN IPv4;
  - WAN IPv6;
  - NAT status;
  - exact confirmation string.

Acceptance Criteria:

- Validation errors do not reset the entire wizard.
- The PPPoE password is not displayed in the summary.
- PPPoE + WAN6 DHCPv6/PD is explained with a short note, without a separate invalid PPPoE IPv6 selection.

## Phase 3: Progress And Install Log

Goal: replace bare `dd status=progress` with a calm progress screen.

Current status as of 2026-08-12: a stage-based progress screen for disk installation has been implemented. Runtime output of utility commands goes to `/tmp/owrt-installer.log`; the TUI shows the current stage, a DOS-style progress bar, and a compact 3-5 line log pane. Errors are handled through a separate failure screen with the log path and log tail. `manifest.json` contains `payload_uncompressed_size`, and the mandatory official `pv 1.9.31` provides an accurate byte-percent during payload writing. Native curses uses gauge; the ANSI and line backends render the same numeric stream. Without an exact size or `pv`, it falls back to a stage-only mode.

Update for `v1.0-alpha.7`: the official `pv 1.9.31` package from the OpenWrt `25.12` x86_64 feed replaces the static `Write image` screen with an accurate byte-percent. `gzip`, `pv`, and `dd` run as three separately tracked processes via data FIFOs; numeric progress is fed through a separate FIFO to the native curses gauge or ANSI/line renderer. This makes it possible to retrieve the status of each process via `wait PID`, terminate all child processes on interrupt, and eliminate reliance on the missing POSIX `pipefail`.

Tasks:

- Add a progress screen with stages:
  1. verify payload;
  2. unmount target partitions;
  3. write image;
  4. reread partition table;
  5. grow partition;
  6. e2fsck;
  7. resize2fs;
  8. write installed config;
  9. sync.
- For `write image` add a more accurate progress:
  - preferred: add uncompressed payload size to `manifest.json` on the build host;
  - fallback: show a spinner/log if the exact percentage is unavailable;
  - do not rely solely on `dd status=progress` because the output format may vary.
- Leave a compact log pane of 3-5 lines at the bottom.

Acceptance Criteria:

- The user sees the current stage and understands that the system is not frozen.
- An error at any stage is shown on a separate failure screen.
- The failure screen has `Return to shell` and a short hint on where to check the log.

## Phase 4: Curses Backend And Mouse

Goal: add a mouse-friendly backend without creating a dependency on it.

Current status as of 2026-08-12: the official `whiptail 0.52.24` has been added to the installer image as a mandatory package and acts as the standard backend on the local `TERM=linux` console. A shared curses abstraction safely passes menu arguments without `eval`, checks command viability via `--version`, and supports menu/input/password/message/progress widgets. `OWRT_UI_MODE=curses` selects `dialog`, then `whiptail`, then ANSI; forced `whiptail` and `dialog` modes are also available. In auto mode, `dialog` takes priority, the local Linux console uses `whiptail`, and SSH/xterm stays on ANSI for the sake of native SGR mouse. The `dialog` package is missing in the current OpenWrt `25.12.5` feed and remains optional.

Update as of 2026-08-12: native SGR mouse has been implemented in the ANSI backend without new dependencies. In SSH/xterm-compatible terminals, a direct left click selects a visible menu item, the wheel changes the selection, and keyboard Up/Down/Enter continue to work at all times. Tracking `1000`/`1006` is enabled only inside the menu loop and disabled upon selection, cancellation, `Ctrl+C`, and general cleanup. `OWRT_UI_NO_MOUSE=1`, local `TERM=linux`, and serial preserve a keyboard-only flow.

Update as of 2026-08-13 for local VGA mouse: QEMU probe of the current ISO showed that the USB tablet is recognized by the input core but receives no handler; `/dev/input` is not created. The standard `kmod-input-evdev` is available in ImageBuilder, so kernel rebuilding is not required. The official OpenWrt package `newt 0.52.24` is explicitly built with `--without-gpm-support`, even though upstream newt contains a GPM protocol client and coordinate-aware mouse handling. The selected prototype path is:

- add `kmod-input-evdev` only to the installer image;
- build drop-in `libnewt`/`whiptail` packages with GPM support via the official OpenWrt `25.12.5` SDK, without replacing host binaries;
- build a daemon-only variant of upstream `gpm 1.20.7`: without legacy clients, kernel selection/paste objects, and world-writable control socket; musl/GCC compatibility patches remain local and reproducible;
- a project-owned shell helper selects only evdev devices with `REL_X` and `REL_Y`, starts GPM on local `tty1`, and checks the socket mode for `0600`;
- do not use `TIOCSTI`, `uinput`, key injection, or shell parsing of binary input events;
- run the daemon only on local `tty1`, keeping SSH/serial and the keyboard flow independent.

Update as of 2026-08-14 following VMware retest: direct selection of `/dev/input/event*`, the downstream `EV_ABS` decoder, and custom routing for VMware twin devices have been removed. The installer now compiles the standard `mousedev.ko` from exact Linux `6.12.87` source, gets a unified PS/2-compatible stream via `/dev/input/mice`, and starts GPM with type `imps2`. Newt draws a visible selection-cell pointer via standard `TIOCLINUX`; the blinking text caret does not move. This path passed the USB relative, PS/2, absolute USB tablet, and exact-confirmation QEMU matrix, after which movement and selection were manually confirmed in VMware. The path is included in the unified candidate entry according to the decision for a three-item GRUB, but is not considered release-ready prior to a bare-metal gate.

Local mouse threat model:

- mouse events are treated as untrusted local navigation input equivalent to arrows/Enter, and cannot input the mandatory `ERASE /dev/...` string;
- the daemon opens only the fixed kernel aggregate `/dev/input/mice`; the helper does not select `eventX`, decode binary input events, or accept device paths from network/user input;
- `/dev/gpmctl` is forcefully created with mode `0600` and re-verified by the helper after startup;
- GPM is fully stopped after exiting the preceding Newt widget and prior to keyboard-only input of the exact destructive phrase `ERASE /dev/...`;
- the daemon terminates and removes the socket upon installer exit; mouse failure does not interrupt the keyboard UX;
- the unified GRUB entry passes `owrt.mouse=1`, and manual start uses `OWRT_LOCAL_MOUSE_ENABLE=1`; QEMU/VMware gates have passed, but do not declare the feature supported or publish the candidate before a separate test on a physical x86 machine.

Tasks:

- If `OWRT_UI_MODE=dialog` or `OWRT_UI_MODE=auto` and `dialog` is available:
  - generate `/tmp/owrt-installer.dialogrc`;
  - set `DIALOGRC`;
  - use `dialog --menu`, `--radiolist`, `--inputbox`, `--passwordbox`, `--yesno`, `--gauge`;
  - include `--mouse` unless `OWRT_UI_NO_MOUSE=1` is specified.
- If the selected curses command is missing or broken, fallback to `ansi`; serial/pipe remains on the line UI.
- For `whiptail`, apply Hellforge `NEWT_COLORS`, full-width buttons, and compact disk labels so the layout fits in `80x24`.
- Consider the mouse on the local VGA console as experimental: test separately, do not promise as a guaranteed feature.
- For the ANSI backend, use SGR mouse reporting only on compatible terminal emulators; click must invoke the same selection path as Enter.

Limitation:

- `dialog --mouse` usually works where the terminal sends mouse events. The standard Linux console `tty1` often does not do this.
- A real mouse on VGA will require `gpm` or a direct evdev parser. This is a separate phase and a separate risk.

Acceptance Criteria:

- The keyboard flow always works.
- Mouse click works in SSH/xterm-like terminals via native ANSI SGR protocol; `dialog --mouse` remains an optional alternative.
- In the absence of a mouse, the UI does not degrade.

## Phase 5: QEMU And Regression Tests

Goal: do not release a beautiful but fragile installer.

Current status as of 2026-08-12: the Hellforge ANSI/whiptail matrix has passed. The new hybrid ISO has been built via `make iso`, `sha256sum -c output/sha256sums.txt` passes; initramfs contains up-to-date `usr/sbin/owrt-install`, `usr/libexec/owrt-installer-ui`, executables `whiptail 0.52.24` and `pv 1.9.31`; runtime `INSTALLER_VERSION=v1.0-alpha.7`. Current local ISO SHA-256: `89f9e2c89df7fe27f882d1d2db7114caefff226ad840b70b92b1205458ddfa7c`; `v1.0-alpha.7` is published as a separate alpha tag, older alpha tags are left intact. BIOS and UEFI QEMU smoke tests verify GRUB, kernel/initramfs, the OpenWrt serial console, backend marker, and autostart of the wizard. VGA smoke waits for the actual target-disk menu, takes a PPM framebuffer dump, and verifies the screen is not blank. Automated install smoke completes the entire wizard, verifies numeric write-progress reaches `100`, installs the image to a disposable qcow2, boots the installed OpenWrt, and validates `/etc/openwrt-installer-release`. `make ui-smoke` additionally drives the actual host `whiptail` via a pseudo-TTY: arrow selection, input editing, Esc/Back, hidden password, shell-metacharacter safety, theme, and backend fallback/precedence. `make install-flow-smoke` tests destructive guards, the network state machine, byte-identical payload write, failure status, and FIFO cleanup, while `make smoke` rolls up quick non-ISO checks.

Update as of 2026-08-14: the former direct-evdev prototype is replaced by the standard Linux `mousedev` aggregate. A full `make mouse-qemu-smoke` verifies USB relative, PS/2, absolute USB tablet, visible console pointer, keyboard flow continuation after forced GPM termination, daemon stopping prior to exact `ERASE`, `0600` mode, and socket/PID/state removal. The manual VMware retest also passed. This mouse-specific `v1.0-alpha.9-dev` build had SHA-256 `4cbde5e14686115df0d3aa9543ec4f79b580b4cbe2e34248d78b2ed2a904c804`. A newer final dev ISO with the unchanged mouse path is pinned in Phase 7; publication/default still await a separate physical x86 gate.

Update on online install: the opt-in GRUB path has fully passed the deterministic failure matrix and actual QEMU download/install/installed-boot acceptance for BIOS and UEFI. In both cases, on 2026-08-14 the official stable version of OpenWrt `25.12.5` was discovered and verified. The baseline `make iso-smoke` also passed entirely after the changes. For reproducible builds, `scripts/common.sh` now explicitly sets `umask 022`; this prevents creating a rootfs with `0700/0600` permissions on runners starting with `umask 077` and is covered by `make build-env-smoke`.

The final frozen `v1.0-alpha.8` release candidate from runtime commit `964fed6` has SHA-256 `f1131d7587d49b5accf0e1e6b96fc378114fd1f9293a7e1e1a0e5dc1772a22e5`. On it, `make smoke`, `make mouse-qemu-smoke`, and a full `make iso-smoke` were re-run and passed: BIOS, UEFI, VGA framebuffer, the entire wizard, writing to a disposable target disk, and booting the installed `v1.0-alpha.8` OpenWrt. The daemon-crash path additionally removes stale socket/PID/state inside the guest OpenWrt and preserves the keyboard flow. Release publication is intentionally deferred until task 37.

Safe preparation for the physical gate is complete: the second GRUB entry forcefully passes `owrt.mouse=1 owrt.hardware-test=1`, autostart translates it to `--dry-run`, the UI explicitly marks all dangerous screens as safe dry-run, and `owrt-hardware-report` collects a privacy-safe result. QEMU selects this entry in the actual ISO, passes exact confirmation, and validates complete target disk immutability via SHA-256. The normal default entry and destructive install-to-disk also passed acceptance again after the modification.

Minimal matrix:

- `make syntax-check`;
- `make shellcheck`;
- smoke tests for `OWRT_UI_MODE=line`;
- smoke tests for `OWRT_UI_MODE=ansi` with synthetic key input;
- QEMU BIOS ISO boot;
- QEMU UEFI ISO boot;
- QEMU serial/headless smoke test;
- verify autostart on `tty1`;
- verify `--skip-network-wizard`;
- verify `--dry-run`;
- verify Ctrl+C cleanup in the interactive menu.
- verify Esc cancel in the interactive menu.

Additionally:

- ANSI snapshot test: render menu in temp TTY or captured output, then strip ANSI and verify key strings.
- Terminal size check: 80x25, 80x24, 80x23, 100x30, screen too narrow.
- Verify packaged whiptail backend in the live image and actual dialog backend when its package becomes available.

## Phase 6: Documentation And Release

Tasks:

- Update `README.md`:
  - indicate that the installer autostarts;
  - describe keyboard controls;
  - honestly specify mouse support as optional/terminal-dependent.
- Update `WORK_SUMMARY.md`.
- Update `LOCAL_CONTEXT.md` without secrets.
- Update SHA-256 after building ISO.
- Make new release as a separate tag, do not move old alpha tags.

## Online Combined Image Install

Status as of 2026-08-15: verified download engine built into the unified installer. The main entry checks for official stable, offers download only for a strictly newer version, and automatically falls back to the embedded image with no network or on an equal/older stable. Forced `owrt.netinstall=1` is retained as a hidden diagnostic/QEMU path:

1. Verify pre-existing route, DNS, and HTTPS access to the official OpenWrt download host. If there is no network, prompt to select an uplink and reuse existing DHCP/static/PPPoE primitives; any refusal falls back to the embedded payload.
2. Fetch signed official stable release metadata. Do not use a snapshot and do not trust just the word `latest` or a checksum obtained from the same URL: manifest/checksum signature is checked by the built-in pinned OpenWrt release key and minimal verifier package.
3. Select strictly the `x86/64 generic ext4` image by current boot mode: `generic-ext4-combined-efi.img.gz` for UEFI and `generic-ext4-combined.img.gz` for BIOS. Do not substitute a wildcard that might pick squashfs/targz: ext4 preserves the expected post-install configuration path.
4. Before downloading, compare `MemAvailable` to the compressed image size plus a fixed installer runtime reserve. The download goes to a separate RAM/tmpfs file bounded by size limit; if memory is insufficient, writing to the target disk does not start and the embedded payload is offered. Direct network-to-disk streaming installation remains a separate future task.
5. Validate TLS, signature, SHA-256, gzip integrity, x86_64 image layout, and the expected combined partition table. Only after all checks pass, hand off the local RAM payload to the existing disk/review/exact `ERASE`/write flow.
6. On review explicitly show source=`downloaded official OpenWrt`, exact version, filename, SHA-256, boot mode, and RAM usage. Any network or validation error must be recoverable and leave no partial payload or modified disk.

Acceptance for this feature: offline fallback, captive portal/DNS/TLS failure, bad signature, checksum mismatch, truncated gzip, wrong architecture/layout, insufficient RAM, BIOS/UEFI selection, successful QEMU download/install/boot, and proof of no disk writes until exact confirmation.

Implementation stages:

1. [done] Add GRUB flag, pinned official OpenWrt usign key, and a general payload-source metadata model.
2. [done] Add existing-connectivity probe and temporary DHCP/static/PPPoE bootstrap with live RAM network config restoration.
3. [done] Implement signed stable metadata, exact x86/64 filename, Content-Length/RAM gate, bounded download, SHA-256, gzip, and partition-layout checks.
4. [done] Show source/version/filename/hash/boot mode/RAM usage on review and reuse the single existing ERASE/write/resize/config path.
5. [done] Add deterministic source-level failure matrix and actual QEMU online download/install/installed-boot acceptance.

## Phase 7: Import OpenWrt Configuration From USB

Status as of 2026-08-15: implemented, fixed and verified in frozen `v1.0-alpha.9`. This phase does not depend on the unclosed physical mouse gate and does not change its status. The candidate hybrid ISO has SHA-256 `2b570a2e5747b0a9f2cd46c8252059dd64f101d35c0e14c06fdb69402cffd851`.

After selecting the target disk, the interactive wizard offers:

1. `Clean installation` — the existing LAN/WAN wizard.
2. `Import OpenWrt backup from USB` — read-only search for a standard `sysupgrade -b` `.tar.gz`/`.tgz` archive and restoration after image write.
3. `Back to target disk selection` — without mount, RAM-copy, or disk write.

Import policy:

- USB partition mounts strictly as `ro,nosuid,nodev,noexec`; ext4 additionally uses `noload`. Supported are FAT32, exFAT, NTFS3, and ext4.
- The selected archive is copied to a private RAM workspace before review, after which USB is immediately unmounted. SHA-256 is computed only from the RAM-copy.
- Limits: no more than 64 MiB compressed, 128 MiB unpacked, 8192 members, and 32 MiB per member. Prior to RAM-copy, `MemAvailable` plus a fixed installer runtime reserve are taken into account.
- Only safe relative ASCII paths under `etc/`, regular files, and directories are permitted. Absolute/traversal paths, `./`, `//`, backslashes, control characters, links, devices, sockets, FIFOs, setuid/setgid, and ambiguous tar listings reject the entire archive.
- Extraction is performed only in an empty `0700` RAM staging directory. Following extraction, actual file types, paths, modes, member count, and sizes are re-verified; tar is never extracted directly into the target rootfs.
- The `Configuration only (recommended)` scope transfers only `etc/config/`. The `Full OpenWrt backup (advanced)` scope transfers all verified `etc/` entries and requires a separate warning as it may restore the root password, SSH keys, and first-boot executable configuration.
- `etc/backup/installed_packages.txt` is displayed as metadata, but package installation from it is not performed automatically.
- If `etc/config/network` is present, the user explicitly chooses whether to keep the imported network or walk through the existing LAN/WAN wizard. In the first case, stale `etc/owrt-installer/interface-map`, `etc/uci-defaults/98-installer-network`, and `etc/openwrt-installer-release` are deleted from the backup, and no new network applier/map is created. In the second case, the wizard-owned network is applied on top of the imported config via the usual first-boot path.
- The review step shows device, archive path, scope, compressed size, member count, and full SHA-256. Exact `ERASE /dev/...` remains the only trigger to start the destructive flow.
- CLI `--config-backup FILE` utilizes the same validator/RAM staging and is intended for automation; it does not loosen the archive policy. Test mode mocks only the enumerate/mount boundaries, not validation or extraction.

Acceptance matrix:

- clean/import/back navigation in all UI backends;
- read-only USB discovery, multiple partitions, and multiple archives;
- valid config-only/full restore and imported-network/wizard-network branches;
- corrupt/truncated gzip, traversal/absolute/newline names, links/hardlinks, device/FIFO/socket, setuid/setgid, size/member-count bombs, and low-memory gate;
- cleanup mount/workspace/staging on Cancel, validation failure, INT/TERM/HUP, and post-copy failure;
- review provenance/hash and installed release metadata;
- QEMU install+boot with synthetic USB backup, validating imported UCI values, and proving the absence of stale installer network map/applier.

Final check: deterministic source matrix passed following post-extract path/type/count/size audit. Fixed leakage of process-wide `umask 077` from the netinstall workspace; import no longer carries over synthetic staging root metadata to the installed `/`, and `/etc` is normalized to `0755`. Full `make iso-smoke` job `27a90c6a290645c4ab277ed50a21fabe` passed BIOS, UEFI, local-disk BIOS/UEFI, missing-disk, hardware menu, VGA, clean install+boot, and USB config-import+install+boot in 613 seconds. Post-import guest boot individually verified accessible modes on `/` and `/etc`. Checksum manifest passes, and `owrt-install`, UI, config-import helper, and manifest within initramfs exactly match current source artifacts.

## Risks

- Escape sequences might look bad on serial or dumb terminals.
- UTF-8 frames might break on the VGA console.
- Local VGA mouse passed QEMU and VMware, but remains experimental and disabled by default until the physical x86 gate.
- Raw mode during a crash may leave the terminal without echo.
- `whiptail` inflates the installer image with newt/slang dependencies; this is accepted for the sake of a clear local-console UX.
- `dialog` will require an extra dependency if it appears in the feed or is built separately.
- Progress percent for the gzip payload demands exact uncompressed size and `pv`; otherwise, only stage-only progress remains.

## Decisions For Now

- v1 uses mandatory `whiptail` on the local console, keeping pure-shell ANSI and line fallback.
- Make ASCII frames the default.
- Use native SGR mouse as a lightweight addition to keyboard-first ANSI; `dialog` remains an optional backend.
- Hide native local mouse via stock `mousedev` + hardened GPM behind an explicit feature flag until the physical x86 check.
- Store the plan in this file and register it in Project Memory.

## Initial Concrete Tasks

1. [done] Add `owrt-installer-ui` with a line backend and connect it to `owrt-install`.
2. [done] Transition `render_arrow_menu` to the new `ui_menu`.
3. [done] Add Hellforge header/footer/frame for menus, review, confirmation, and install-stage screens.
4. [done] Run syntax-check, shellcheck, and smoke.
5. [done] Run QEMU BIOS/UEFI smoke on the ISO following the next build.
6. [done] After stabilizing, translate network wizard forms deeper.
7. [done] Only pursue `dialog --mouse` after that.
8. [done] Add a safe review-level Edit flow without the risk of an accidental destructive continue.
9. [done] Implement install progress screen, `/tmp/owrt-installer.log`, failure screen, and manifest `payload_uncompressed_size`.
10. [done] Add quick `make ui-smoke` for repeatable validation of line/ANSI/dialog-fallback UI.
11. [done] Add automated `make iso-smoke` for BIOS/UEFI hybrid ISO boot markers.
12. [done] Add terminal-size smoke for `auto` mode: 80x25, 100x30, and the too-small 79x19.
13. [done] Add `make install-flow-smoke` for `--dry-run` and `--skip-network-wizard` without writing to disk.
14. [done] Add Ctrl+C cleanup smoke for the ANSI menu: pseudo-TTY, interrupt byte, exit 130, cursor restore.
15. [done] Add quick `make smoke` aggregate without ISO/QEMU rebuild.
16. [done] Add bare Esc cancel for the ANSI menu and smoke-test: pseudo-TTY, delayed Enter on cancel screen, without accidental selection.
17. [done] Add ANSI snapshot smoke: render menu in pseudo-TTY, strip ANSI/CR, verify header/steps/items/footer without escape garbage.
18. [done] Add `menu_warning` and a red warning section on disk selection, covered by ANSI snapshot smoke.
19. [done] Refine auto-mode threshold to `80x24` and add terminal-size smoke for `80x24`/`80x23`.
20. [done] Rebuild the up-to-date local hybrid ISO following UI/runtime changes and run hash/initramfs/fdisk/xorriso/QEMU smoke checks.
21. [done] Prepare `v1.0-alpha.3` as a separate alpha release tag without shifting old alpha tags.
22. [done] Add GitHub Actions `make smoke` gate on push/PR: workflow published to `main`, OAuth token received the minimal necessary `workflow` scope, and the first push run `31657834111` for commit `9e63814` passed without `SKIP` in 43 seconds.
23. [deferred] Test true `dialog --mouse` within the live image after package availability: official OpenWrt `25.12.5` feed still does not provide `dialog`; do not inject a redundant duplicate artifact as long as GPM-enabled `whiptail` covers the local-console mouse path.
24. [done] Add native SGR mouse to ANSI menus for SSH/xterm-compatible terminals: click selection, wheel navigation, `OWRT_UI_NO_MOUSE=1`, terminal gating, cleanup, and pseudo-TTY smoke.
25. [done] Fix POSIX shell variable collision in `ui_repeat` causing the render to zero out the menu item count; add separate pseudo-TTY regression smoke for Down + Enter.
26. [done] Build and test `v1.0-alpha.4` ISO with native ANSI mouse: checksums, source/initramfs compare, GPT/El Torito, BIOS and UEFI QEMU smoke; publish as a separate tag.
27. [done] Implement genuine form-level Back: ANSI `Esc`, dialog Cancel, line `!back`, WAN/WAN6 Back items, per-field PPPoE/static state machine, retention of entered values, and purging of ghost credentials; cover raw editor, secret, state, and end-to-end line smoke.
28. [done] Build and verify `v1.0-alpha.5` ISO with form-level Back: checksums, source/initramfs compare, GPT/El Torito, BIOS and UEFI QEMU smoke; publish as a separate alpha tag without moving old tags.
29. [done] Add the official `whiptail` package, shared dialog/whiptail curses abstraction without `eval`, Hellforge newt theme, compact disk menu, and real pseudo-TTY regression tests.
30. [done] Add VGA framebuffer smoke with backend/ready markers, build and verify `v1.0-alpha.6` in BIOS/UEFI/VGA, and publish as a separate immutable alpha tag.
31. [done] Add mandatory `pv`, determinate payload write progress via separate data/progress FIFOs, native curses gauge, ANSI/line fallback, and independent exit status verification for `gzip`/`pv`/`dd`.
32. [done] Add regression tests for the progress stream, failure/interrupt cleanup, and execute an actual QEMU installation onto a disposable qcow2 validating progress markers and installed system boot.
33. [done] Build, verify, and publish `v1.0-alpha.7` as a separate immutable prerelease with updated docs/checksums.
34. [done] Research local VGA mouse as an isolated helper/package phase: input stack, threat model, and architecture sans shell parser/TIOCSTI/uinput are locked in.
35. [done] Add pinned OpenWrt SDK-build of GPM-enabled `libnewt`/`whiptail` and hardened daemon-only `gpm-daemon`; bundle input/HID modules and `coreutils-stat` strictly within the installer profile.
36. [done] Add QEMU acceptance: `/dev/input/event*`, PS/2 and USB relative mouse, rejection of USB absolute-only tablet, click selection, daemon crash, exact-confirmation shutdown, socket/process cleanup, and comprehensive keyboard fallback.
37. [pending] Post QEMU gate, test local mouse on a physical x86 machine; prior to that, do not publish it as a supported feature or enable an automated runtime path by default.
38. [done] Prepare safe bare-metal UI and report collector for the physical gate by disabling disk write and network.
39. [done] Extend offline reporting: `evtest`, `/proc/bus/input/devices`, GPM probe output; upon default failure, obtain a second pass on a different platform/input-controller class.
40. [done] Make the physical gate machine-verifiable: report schema v2, safe connection enum, final `physical_flow_result`, `0600` file mode, and host-side verifier accepting the initial alpha gate exclusively for a full wired USB HID pass.
41. [done] Prior to the physical run, lock in the exact `v1.0-alpha.8` release-candidate version, rebuild the ISO, and consider the gate valid only for this unmodified SHA-256; any runtime modification demands a fresh build and a subsequent physical pass.
42. [done] Add unified pre-release gate: tracked candidate metadata, full runtime commit, ISO/manifest SHA-256, manifest version, runtime-diff guard, and a mandatory wired USB physical report verifier.
43. [superseded] Direct-evdev `EV_ABS` decoder and VMMouse twin routing cleared an intermediate QEMU gate, but were axed post VMware diagnosis in favor of the stock kernel multiplexer.
44. [done] Implement boot entry `Download latest OpenWrt x86 image and install` per Online Combined Image Install design: signed official stable metadata, BIOS/UEFI combined image selection, RAM capacity gate, verified local payload, and reuse of the existing destructive confirmation/write flow.
45. [done] Replace project-owned REL/ABS/VMMouse routing with stock Linux `mousedev` `/dev/input/mice`, GPM `imps2`, and the standard Newt console pointer; complete the full QEMU mouse matrix and manual VMware retest.
46. [done] Add payload-source abstraction and pinned official OpenWrt usign key without relaxing embedded payload verification.
47. [done] Add recoverable online network bootstrap: automatic DHCP by default, then manual DHCP/static IPv4/PPPoE, and offline fallback.
48. [done] Add RAM/download/signature/checksum/gzip/layout verification prior to target selection and disk write.
49. [done] Integrate online metadata into review, installed release metadata, and the common write/resize/config path.
50. [done] Add deterministic online-install smoke matrix and real QEMU network install+boot gate.
51. [done] Lock build `umask 022`, add regression smoke, and replay full embedded and online QEMU gates post build via `longrun` using initial `umask 077`.
52. [done] Update embedded build, ImageBuilder/SDK pins, and kernel package to OpenWrt `25.12.5`; reject incomplete ImageBuilder directories and verify the version marker of the target payload.
53. [done] Add GRUB-entry for booting installed OpenWrt, fix UEFI early config to `(cd0)`, and pass BIOS/UEFI/missing-disk QEMU acceptance.
54. [done] Bifurcate PPPoE username/password for embedded and online flows, retain Back/retained state, and correct `whiptail --passwordbox` height; validate the screen on VMware via VNC absent any disk write.
55. [done] Splice Phase 7 USB config-import architecture and threat model into the core plan.
56. [done] Implement read-only USB enumerate/mount, archive picker, RAM-copy, and cleanup lifecycle.
57. [done] Execute strict tar validator, config-only/full staging, and resource limits.
58. [done] Embed clean/import/network choices, review provenance, and CLI/test seams.
59. [done] Apply staging subsequent to image write, shielding installer-owned metadata and imported network against the stale first-boot applier.
60. [done] Tack on deterministic config-import smoke matrix void of block-device privileges.
61. [done] Add QEMU USB backup install/boot acceptance, rebuild ISO, and refresh SHA/docs.
62. [done] Reboot VMware test VM via VNC post final build `62653cac...` and corroborate new boot cycle, autostart, and safe `/dev/sda` selection screen without initiating installation.
63. [done] Commit selected `v1.0-alpha.9` post-import runtime in immutable candidate commit `8e8593c5891ff69f98a9ee3ef5fcdd23444d2b51` and metadata `release/v1.0-alpha.9-candidate.env`, rebuild ISO `2b570a2e...` from a clean commit, and redo `make smoke`, `make mouse-qemu-smoke`, focused config-import, and full `make iso-smoke`; any ensuing runtime tweak invalidates the candidate.
64. [pending] Following a successful wired USB HID report, run `make release-gate`, publish the next immutable alpha tag/assets, and keep old tags as-is; defer default enablement of the mouse path until the second platform/input-controller pass from task 39.
65. [done] Harden candidate freeze/gate: strip shell `source` and historical default, mandate explicit committed metadata path, catch tracked/staged/untracked/unexpected-ignored runtime, bake `build_commit`/`build_dirty` manifest into the ISO root and verify it byte-for-byte; envelop with isolated Git smoke and repeat full QEMU gate.
66. [done] Consolidate GRUB to three items, embed keyboard+mouse in unified installer, automatically check for strictly newer stable with embedded fallback, and make the local-disk entry a conditional default; full QEMU gate repeated prior to freeze.
67. [done] Purge post-import boot hang triggered by `umask 077` leakage and staging-root metadata transfer; introduce source and QEMU regression checks for `/`/`/etc` modes and installed boot.
68. [done] Render USB-relative QEMU mouse acceptance deterministic: discrete small reports beneath the GPM acceleration threshold, homing in on the active `OK` row, USB/PS2 isolation, three repeated USB sweeps, and full mouse matrix.
69. [done] Reboot VMware test VM using frozen ISO `2b570a2e...`: VNC confirmed exactly three GRUB entries, installer default in the absence of a local `kernel` label, and safe autostart right up to `/dev/sda` selection devoid of disk write. Conditional installed-disk default is additionally blanked by the BIOS/UEFI QEMU gate.
