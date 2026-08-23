# CUSTOM_BUILD and OpenWrt Logo Plan

Date: 2026-08-22.

Base: published `v1.0-beta.1`. New work is proceeding as the next development iteration and does not modify the existing tag or release assets.

Status: implemented in runtime commit `ff4fbdbe94bcb3ac8f95c334f1fc5bdd041323ef`; mouse-test calibration completed in `db1bd08`. A clean development ISO was built and passed the fast smoke test, the full QEMU ISO gate, standalone BIOS/UEFI CUSTOM_BUILD install/boot, the full mouse matrix, and VMware `90x25` visual acceptance. A new GitHub release has not been published.

## Goal

1. Add the classic OpenWrt ASCII banner above the Hellforge dialog UI without losing keyboard/mouse controls and without overlapping windows at `80x24`.
2. Add a `/CUSTOM_BUILD` directory to the installer media and provide a secure method for selecting a custom OpenWrt x86 image prior to selecting the target disk.

## CUSTOM_BUILD Contract

- Only regular non-symlink `CUSTOM_BUILD/*.img.gz` files placed directly in the directory root are supported, up to a maximum of 64 entries.
- Only the `x86/64 generic ext4 combined` layout is accepted, as strictly validated by the existing MBR/GPT/ext4 inspector. The filename is not considered proof of the format.
- The boot mode must match the current installer session: BIOS accepts MBR combined, UEFI accepts GPT combined-efi. Ambiguous layouts are rejected.
- Sources: the current `/CUSTOM_BUILD`, optical `iso9660`, and the root `/CUSTOM_BUILD` directory on USB/removable FAT32, exFAT, NTFS3, or ext4 partitions.
- External filesystems are always mounted `ro,nosuid,nodev,noexec`; ext4 additionally uses `noload`.
- Prior to copying, the regular-file type, absence of symlinks, size, and `MemAvailable` are validated. The copy operation is strictly bounded to the checked size plus a maximum of one overhead byte; a subsequent `stat` must match.
- The image and any discovered checksum sidecar are copied into a private `0700` mode RAM workspace before unmounting the source. Following the unmount, the exact copied size, SHA-256, and optional sidecar are verified.
- The sidecar can be `<image>.sha256` or the root `sha256sums`; an ambiguous, malformed, or mismatched checksum rejects the image. Missing sidecars are permitted only after an explicit unsigned custom warning.
- `gzip -t` is mandatory. The true uncompressed size is calculated via bounded streaming decompression, rather than relying on a spoofable gzip ISIZE footer. Upper limits: `4 GiB` uncompressed, `1 GiB` compressed image.
- The internal manifest consistently marks the source as `custom-build`, the version as `custom-<filename-version>` or `custom-unsigned`, and the URL as the local source label. A custom image is never designated as officially signed.
- Following validation, the existing target/review/ERASE/write flow is executed. The review screen always displays the custom source, SHA-256 hash, and unsigned/checksum status.
- If no custom images are found, the current automatic latest/embedded flow proceeds without an additional screen.

## Media Layout

- `files-installer/CUSTOM_BUILD/README.txt` creates the directory in the raw installer image.
- The hybrid builder copies this directory into the ISO root.
- Custom images from the source tree are excluded from the hybrid initramfs and remain exclusively in the ISO root to avoid doubling the ISO size.
- For a finalized read-only ISO, Ventoy/a separate USB partition or remastering are available options. The raw ext4 installer image can be populated from Linux prior to booting.

## Logo Contract

- The canonical OpenWrt ASCII banner is utilized as a multiline backtitle.
- A local patched `whiptail` parses escaped newlines, draws multiple root rows, and reserves them when calculating/positioning the window.
- The ANSI backend renders the same banner above the frame.
- The `line`, serial, and narrow fallbacks remain without a fullscreen logo.
- At `80x24`, the banner must not overlap the menu/input/password/review windows; excessively tall windows receive bounded viewport/scroll behavior.
- The GPM mouse pointer, click targets, and keyboard controls are unchanged.

## Phases

1. [x] Add the plan and bump the development version.
2. [x] Implement/test the multiline `whiptail` backtitle and ANSI banner.
3. [x] Implement the custom-build library, source selection, and CLI parity via `--custom-build FILE`.
4. [x] Add the media folder, build wiring, cleanup, and checksum provenance.
5. [x] Add deterministic fast tests: discovery, bounded copy, sidecar, gzip/size/layout/boot mode, unsigned confirmation, source cleanup, and UI.
6. [x] Pass syntax, ShellCheck, and a full `make smoke`.
7. [x] Build new mouse packages and a clean hybrid ISO.
8. [x] Pass BIOS/UEFI custom-image QEMU install/boot, mouse QEMU, and VMware VNC visual acceptance without writing to a physical disk.

## Not Included In This Iteration

- Squashfs images, non-x86 targets, raw uncompressed `.img` files, arbitrary nested directories, package feeds, and trust in arbitrary custom manifests.
- Writing files inside an already published read-only ISO without remastering.
- Publishing a new GitHub release prior to a distinct request and release gate.
