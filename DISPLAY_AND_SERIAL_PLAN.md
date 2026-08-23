# Display, Logo, And Serial Console Plan

Date: 2026-08-22.

Base: `v1.0-beta.2-dev`. This iteration becomes `v1.0-beta.3-dev` and does not modify the published `v1.0-beta.1` release.

## Requirements

1. Fix the classic OpenWrt ASCII logo: the entire block is centered once based on its maximum width, and each row maintains its original column offset and spacing.
2. The main BIOS/UEFI GRUB entry prefers `1024x768`, then `800x600`, `auto`, and finally a text fallback. The Linux framebuffer preserves the selected mode.
3. Failsafe remains text-oriented and is independent of the graphics mode.
4. Only a single installer process can own the disk. VGA, `ttyS0`, and `hvc0` never launch independent concurrent installer sessions.
5. The normal entry utilizes first-input arbitration: pressing Enter on VGA/serial/hvc claims ownership; without any input, VGA automatically becomes the owner after 10 seconds.
6. A distinct GRUB serial entry immediately assigns ownership to `ttyS0`, launches the framebuffer-independent line UI without GPM, and retains `115200 8N1`.
7. Losing TTYs display the owner and a bounded mirror of `/tmp/owrt-installer.log`. They do not accept destructive input and transition to a login prompt upon completion.
8. The owner is determined via an atomic `mkdir`; the lock persists until a reboot even after the installer exits, ensuring a respawn cannot initiate a second installation.
9. The kernel console remains dual (`tty1` + `ttyS0`). Installer markers are available on the serial port regardless of the selected UI owner.

## Graphics Contract

- A tracked ASCII-only PF2 font, generated from DejaVu Sans Mono, is included in the ISO.
- The GRUB core contains `font`, `gfxterm`, `all_video`, `video`, BIOS VBE, and UEFI GOP modules.
- Preferred list: `1024x768x32,1024x768,800x600x32,800x600,auto`.
- If the font or graphics terminal are unavailable, GRUB gracefully continues with `terminal_output console serial`; the boot process is not blocked.
- A runtime serial marker records the actual `/sys/class/graphics/fb0/virtual_size` or `text`, allowing QEMU to verify the outcome rather than just the GRUB config.

## Broker Contract

- State directory: `/tmp/owrt-installer-owner.lock`.
- Data-only files: `tty`, `pid`, `state`, `exit-status`.
- States: `claiming`, `settling`, `running`, `finished`.
- Exact owner values: `tty1`, `ttyS0`, `hvc0`.
- `owrt.console=ttyS0|hvc0|tty1` forces a single owner.
- The normal dual mode accepts only an empty Enter line or literal `INSTALL`; arbitrary serial noise does not claim ownership.
- The mirror loop checks the owner PID and state. A dead owner does not release a second install; the loser reports the failure and drops to a login shell.
- `OWRT_INSTALL_NO_AUTOSTART=1` bypasses arbitration and opens a login shell.

## Acceptance

1. A fast fixture proves atomic single winner, VGA timeout, serial Enter, forced serial, noise rejection, persistent lock, and loser mirror behavior.
2. The logo patch applies and compiles; the block width and common X origin are asserted.
3. BIOS QEMU verifies the preferred framebuffer or documented text fallback.
4. UEFI QEMU verifies the GOP framebuffer or documented text fallback.
5. The `-nographic` forced-serial QEMU drives the actual line wizard through a hardware-test dry-run and verifies target disk immutability.
6. Dual-console QEMU proves there is only one owner marker and no duplicate installer instance.
7. The full mouse and ISO regression matrices pass.
8. A VMware screenshot confirms the corrected logo alignment and negotiated display size; no target write is performed.

## Result

The plan is executed on `v1.0-beta.3-dev`, commit `0db5282`.

- The logo was verified character-by-character against the standard OpenWrt `25.12.5` banner; the common X origin and multiline backtitle were verified by the fast fixture and a real QEMU framebuffer.
- BIOS VBE and UEFI GOP QEMU selected `1280x800`; the backend was `whiptail`, and the owner was `tty1`. The focused graphics, serial, CUSTOM_BUILD, mouse, and fast smoke job `067b03be65604a0289b427c739eded7b` concluded with exit `0`.
- The full ISO regression job `e7f98c18bffc4b1ca145d0cdffe4d1df` concluded with exit `0` prior to the final two-character branding-only modification.
- A VMware BIOS VM `10.0.77.3:5900` does not create an `fb0` and correctly utilizes the `90x25`/`720x400` text fallback. A fresh ISO was booted, the canonical logo was confirmed, and the installation was cancelled prior to any write to `/dev/sda`.
- Final clean ISO SHA-256: `dec9e1234cddb397a026d3d95171e9bff78d2413b1411284505f1b03760c0576`.
