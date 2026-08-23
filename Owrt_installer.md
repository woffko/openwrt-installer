# OpenWrt x86_64 Installer — task for Codex

## TASK

Create an MVP OpenWrt x86_64 installer, conceptually similar to the pfSense installer, but minimal.

## Project Goal

Create a repository `openwrt-x86-installer` that builds a bootable OpenWrt-based USB/ISO installer for x86_64.

This installer must:

1. Boot from USB/ISO.
2. Show a shell wizard.
3. Allow selecting the target disk.
4. Allow selecting LAN and WAN interfaces from a list of discovered network cards.
5. Install a pre-built OpenWrt x86_64 image onto the target disk.

User package selection is **not needed** at this time. Packages are fixed.

## Main architecture

1. There is an `installer image` — a live OpenWrt that boots from USB/ISO.
2. Inside the `installer image` lies a `payload image` — a ready-to-use OpenWrt x86_64 target image.
3. The shell installer writes the `payload image` to the selected SSD/NVMe/SATA disk.
4. The installer expands the rootfs to the entire disk.
5. The installer records the selected LAN/WAN interfaces by MAC addresses into the installed system.
6. The installed OpenWrt on the first boot independently finds the real interface names by MAC and applies the UCI configuration.
7. After reboot, the user receives a minimally working router:
   - LAN via `br-lan`.
   - LAN IP `192.168.1.1/24`.
   - DHCP server on LAN.
   - WAN DHCP client.
   - WAN6 DHCPv6 client.
   - Firewall LAN → WAN.
   - NAT on WAN.
   - LuCI is accessible from LAN.

## Important principle

Do not rely on `eth0`/`eth1` directly.

In the live installer, interface names may differ from names after installation. Therefore, the LAN/WAN selection must be saved by MAC addresses.

Main principle:

```text
The installer selects LAN/WAN in the live system,
but the installed system applies the configuration by MAC addresses on the first boot.
```

Creating `br-lan` is mandatory.

---

# 1. Required repository structure

Create the structure:

```text
openwrt-x86-installer/
├── README.md
├── Makefile
├── scripts/
│   ├── build-all.sh
│   ├── build-target.sh
│   ├── build-installer.sh
│   ├── download-openwrt.sh
│   ├── test-qemu-bios.sh
│   └── test-qemu-uefi.sh
├── profiles/
│   ├── packages-target.txt
│   ├── packages-installer.txt
│   └── optional-packages.txt
├── files-target/
│   └── etc/
│       ├── owrt-installer/
│       │   └── README
│       └── uci-defaults/
│           └── 98-installer-network
├── files-installer/
│   ├── etc/
│   │   ├── banner
│   │   ├── inittab
│   │   └── rc.local
│   └── usr/
│       ├── libexec/
│       │   └── owrt-installer-autostart
│       ├── sbin/
│       │   └── owrt-install
│       └── share/
│           └── owrt-installer/
│               ├── manifest.json
│               └── target.img.gz
└── tests/
    ├── qemu/
    └── shellcheck/
```

---

# 2. Build artifacts

After building, you should get:

```text
output/
├── openwrt-x86-64-installer.img.gz
├── openwrt-x86-64-installer.iso        optional, if easy to implement
├── openwrt-x86-64-target.img.gz
├── manifest.json
└── sha256sums.txt
```

MVP target image:

```text
x86/64
generic
ext4-combined-efi
```

Reason: `ext4` is easier to expand to the entire disk using `parted` + `e2fsck` + `resize2fs`.

Later you can add `squashfs-combined-efi`, but not in the MVP.

---

# 3. Makefile

Create a `Makefile`:

```makefile
.PHONY: all target installer clean test shellcheck

all: target installer

target:
	./scripts/build-target.sh

installer:
	./scripts/build-installer.sh

test:
	./scripts/test-qemu-uefi.sh
	./scripts/test-qemu-bios.sh

shellcheck:
	shellcheck files-installer/usr/sbin/owrt-install files-target/etc/uci-defaults/98-installer-network

clean:
	rm -rf build/ output/
```

---

# 4. `packages-target.txt`

The target image — is the installed OpenWrt system.

Minimal list of packages:

```text
luci
luci-ssl
uhttpd
rpcd
dropbear
firewall4
nftables
dnsmasq
odhcpd-ipv6only
odhcp6c
ppp
ppp-mod-pppoe
kmod-pppoe
kmod-nft-offload
irqbalance
ethtool
pciutils
usbutils
nano
htop
ca-bundle
curl
wget-ssl
```

Network drivers:

```text
kmod-e1000
kmod-e1000e
kmod-igb
kmod-igc
kmod-ixgbe
kmod-i40e
kmod-ice
kmod-r8169
kmod-tg3
kmod-bnx2
kmod-bnx2x
kmod-atlantic
```

Storage/USB/NVMe:

```text
kmod-nvme
kmod-ahci
kmod-usb-storage
kmod-usb3
kmod-scsi-core
block-mount
e2fsprogs
resize2fs
parted
fdisk
lsblk
blkid
```

Important:

Some `kmod`-packages might be missing in a specific OpenWrt version. Implement optional package handling:

- mandatory packages break the build if missing;
- optional packages are logged as missing and skipped.

---

# 5. `packages-installer.txt`

The installer image — is the live-system from which the installation is launched.

Packages:

```text
luci
luci-ssl
dropbear
uhttpd
rpcd
firewall4
dnsmasq
odhcpd-ipv6only
odhcp6c

kmod-e1000
kmod-e1000e
kmod-igb
kmod-igc
kmod-ixgbe
kmod-i40e
kmod-ice
kmod-r8169
kmod-tg3
kmod-bnx2
kmod-bnx2x
kmod-atlantic

kmod-nvme
kmod-ahci
kmod-usb-storage
kmod-usb3
kmod-scsi-core

parted
fdisk
e2fsprogs
resize2fs
blkid
lsblk
block-mount
coreutils
coreutils-dd
coreutils-sync
gzip
tar
pciutils
usbutils
ethtool
smartmontools
nano
htop
curl
wget-ssl
ca-bundle
```

Optional:

```text
dialog
bash
tmux
screen
```

Write the installer script itself in POSIX/BusyBox `ash`, do not require `bash`/`dialog`.

---

# 6. `build-target.sh`

The script must:

1. Prepare the OpenWrt ImageBuilder or OpenWrt buildroot.
2. Build the x86/64 generic `ext4-combined-efi` image.
3. Use `files-target/` as the `FILES` overlay.
4. Use `packages-target.txt`.
5. Put the result in `output/openwrt-x86-64-target.img.gz`.
6. Generate sha256.

Example logic:

```sh
TARGET="x86/64"
PROFILE="generic"
IMAGE_TYPE="ext4-combined-efi"
```

The script must be robust:

- `set -eu`
- clear errors
- logging of steps
- check for the presence of required commands
- `output` directory is created automatically

---

# 7. `build-installer.sh`

The script must:

1. Check that the target image is already built.
2. Copy the target image to:

```text
files-installer/usr/share/owrt-installer/target.img.gz
```

3. Generate:

```text
files-installer/usr/share/owrt-installer/manifest.json
```

4. `manifest.json` must contain:
   - `build_date`
   - `openwrt_version`
   - `target_arch`
   - `target_profile`
   - `image_type`
   - `payload_filename`
   - `payload_sha256`
   - `installer_version`

5. Build the installer image.
6. Put the result in `output/openwrt-x86-64-installer.img.gz`.
7. If convenient, optionally build an ISO, but this is optional.

Example `manifest.json`:

```json
{
  "installer_version": "0.1.0",
  "build_date": "2026-06-02T00:00:00Z",
  "openwrt_version": "snapshot-or-release",
  "target_arch": "x86_64",
  "target_profile": "generic",
  "image_type": "ext4-combined-efi",
  "payload_filename": "target.img.gz",
  "payload_sha256": "..."
}
```

---

# 8. `/etc/banner` for installer

In `files-installer/etc/banner` add clear text:

```text
OpenWrt x86 Installer

Run:

  owrt-install

This installer will erase the selected target disk.
```

---

# 9. Autostart installer

In `files-installer/etc/inittab` the installer starts automatically on `tty1`:

```text
tty1::respawn:/usr/libexec/owrt-installer-autostart
```

The wrapper `files-installer/usr/libexec/owrt-installer-autostart` runs once:

```text
owrt-install --autostart
```

Before launching the wrapper:

- sets `TERM=linux` if the terminal is not set;
- lowers the kernel console loglevel to errors;
- waits until the list of block/net devices stops changing;
- clears `tty1` so the first installer screen doesn't scroll out of view.

After exiting the installer, a normal login opens on `tty1`. Serial consoles remain manual entry.

---

# 10. Main installer script: `/usr/sbin/owrt-install`

Implement shell script:

```text
files-installer/usr/sbin/owrt-install
```

Commands:

```text
owrt-install
owrt-install --help
owrt-install --list-disks
owrt-install --list-nics
owrt-install --target /dev/nvme0n1
owrt-install --target /dev/nvme0n1 --lan-mac xx:xx:xx:xx:xx:xx --wan-mac yy:yy:yy:yy:yy:yy
owrt-install --target /dev/nvme0n1 --skip-network-wizard
owrt-install --target /dev/nvme0n1 --allow-removable
owrt-install --target /dev/nvme0n1 --yes-i-know-this-will-erase-data
owrt-install --dry-run
```

---

# 11. `owrt-install`: general workflow

Interactive mode:

1. Show the header and warning.
2. Check the payload image.
3. Check the payload sha256 against `manifest.json`.
4. Show the list of target disks.
5. Let select a target disk.
6. Show the list of network interfaces.
7. Let select a LAN interface.
8. Let select a WAN interface.
9. Forbid selecting the same interface for LAN and WAN.
10. Show a summary:
    - target disk
    - LAN interface name
    - LAN MAC
    - WAN interface name
    - WAN MAC
    - LAN IP `192.168.1.1/24`
    - WAN DHCP
    - WAN6 DHCPv6
    - NAT enabled
11. Request exact confirmation:

```text
ERASE /dev/xxx
```

12. Disable swap.
13. Unmount all partitions of the selected target disk.
14. Write the payload to the disk.
15. Reread partition table.
16. Find the root partition.
17. Expand partition 2 to 100%.
18. Run `e2fsck` and `resize2fs`.
19. Mount the root partition.
20. Create `/etc/owrt-installer/interface-map`.
21. Create `/etc/openwrt-installer-release`.
22. Unmount.
23. `sync`.
24. Offer:

```text
[1] Reboot now
[2] Shutdown
[3] Return to shell
```

---

# 12. `owrt-install`: safety requirements

Critical:

- Do not allow installation without explicit confirmation.
- The confirmation phrase must be exact:

```text
ERASE /dev/nvme0n1
```

- By default, do not allow removable disks.
- If disk `removable=1`, install only with `--allow-removable`.
- Do not show partitions as target disks:
  - show `/dev/sda`, but not `/dev/sda1`
  - show `/dev/nvme0n1`, but not `/dev/nvme0n1p1`
- Do not allow selecting the current boot USB as a target, if it can be determined.
- Before `dd`, execute:

```sh
swapoff -a || true
```

- Unmount all mountpoints belonging to the target disk.
- If the checksum does not match, abort installation.
- If LAN MAC or WAN MAC is empty, abort.
- If LAN MAC = WAN MAC, abort.

---

# 13. Disk discovery

Search for disks:

```text
/dev/sd[a-z]
/dev/nvme[0-9]n[0-9]
/dev/vd[a-z]
/dev/xvd[a-z]
/dev/mmcblk[0-9]
```

For each disk, show:

- number
- path
- size
- model
- serial, if available
- removable
- rotational
- transport, if available

Take information from:

```text
/sys/block/<disk>/size
/sys/block/<disk>/device/model
/sys/block/<disk>/device/serial
/sys/block/<disk>/removable
/sys/block/<disk>/queue/rotational
```

You can use `lsblk` if available, but the script must have a fallback through `/sys`.

Example output:

```text
Available target disks:

[1] /dev/nvme0n1  238G  Samsung SSD 970 EVO  removable=0  rotational=0
[2] /dev/sda       29G  SanDisk USB           removable=1  rotational=0
[3] /dev/sdb      120G  Intel SSD             removable=0  rotational=0
```

---

# 14. Network interface discovery

Search for interfaces through:

```text
/sys/class/net/
```

Exclude:

```text
lo
br-*
docker*
veth*
tun*
tap*
wg*
ppp*
ifb*
gre*
erspan*
ip6tnl*
sit*
```

For each interface, show:

- number
- name
- MAC
- driver
- link state
- speed
- PCI path, if possible

Functions:

```sh
get_nic_mac() {
    dev="$1"
    cat "/sys/class/net/$dev/address" 2>/dev/null
}

get_nic_driver() {
    dev="$1"
    basename "$(readlink -f "/sys/class/net/$dev/device/driver" 2>/dev/null)" 2>/dev/null || echo "unknown"
}

get_nic_speed() {
    dev="$1"
    cat "/sys/class/net/$dev/speed" 2>/dev/null || echo "unknown"
}

get_nic_link() {
    dev="$1"
    carrier="$(cat "/sys/class/net/$dev/carrier" 2>/dev/null || echo 0)"
    [ "$carrier" = "1" ] && echo "up" || echo "down"
}
```

Example output:

```text
Available network interfaces:

[1] eth0  00:e0:67:12:34:01  driver=igb    link=up    speed=1000
[2] eth1  00:e0:67:12:34:02  driver=igb    link=down  speed=unknown
[3] eth2  a0:36:9f:aa:bb:cc  driver=ixgbe  link=up    speed=10000
```

Interactive prompts:

```text
Select LAN interface:
Select WAN interface:
```

Rules:

- LAN and WAN cannot be the same interface.
- If only one interface is found, the network wizard is impossible; show an error or suggest `--skip-network-wizard`.
- First, show the list of interfaces for selecting LAN.
- If exactly two interfaces are found, after selecting LAN, automatically assign the remaining interface as WAN.
- If more than two interfaces are found, show the remaining interfaces and request WAN selection.
- Request LAN IPv4/CIDR.
- Request WAN mode: DHCP, PPPoE, static IPv4, or disabled.
- For PPPoE, request username/password.
- For static WAN, request IPv4/CIDR, gateway, and DNS.
- If `--skip-network-wizard`, the target remains with the default network config.

---

# 15. Writing payload image

Payload path:

```text
/usr/share/owrt-installer/target.img.gz
```

Manifest path:

```text
/usr/share/owrt-installer/manifest.json
```

Writing:

```sh
gzip -dc "$PAYLOAD" | dd of="$TARGET" bs=16M conv=fsync status=progress
sync
blockdev --rereadpt "$TARGET" || true
partprobe "$TARGET" || true
sleep 2
```

If `status=progress` is not supported, do a fallback:

```sh
gzip -dc "$PAYLOAD" | dd of="$TARGET" bs=16M conv=fsync
```

---

# 16. Determining root partition

For `ext4-combined-efi`, assume root partition = partition 2.

Names must be handled correctly:

```text
disk=/dev/sda       root=/dev/sda2
disk=/dev/vda       root=/dev/vda2
disk=/dev/xvda      root=/dev/xvda2
disk=/dev/nvme0n1   root=/dev/nvme0n1p2
disk=/dev/mmcblk0   root=/dev/mmcblk0p2
```

Make a helper:

```text
get_partition_path "$disk" 2
```

If the disk ends with a number, add `p` before the partition number.

---

# 17. Expanding rootfs

For MVP, support ext4 rootfs.

After writing the image:

```sh
parted -s "$TARGET" resizepart 2 100%
partprobe "$TARGET" || true
sleep 2
e2fsck -f -y "$ROOTPART"
resize2fs "$ROOTPART"
sync
```

Before resize, check the filesystem:

```sh
blkid -o value -s TYPE "$ROOTPART"
```

If `TYPE != ext4`:

- do not execute `resize2fs`
- show a warning
- for MVP it's better to abort, because `ext4-combined-efi` is expected

---

# 18. Writing `interface-map` to the installed system

After resize:

```sh
mkdir -p /mnt/target
mount "$ROOTPART" /mnt/target
```

Create:

```text
/mnt/target/etc/owrt-installer/interface-map
```

Content:

```sh
LAN_MAC='xx:xx:xx:xx:xx:xx'
WAN_MAC='yy:yy:yy:yy:yy:yy'
LAN_IP='192.168.1.1'
LAN_NETMASK='255.255.255.0'
WAN_PROTO='dhcp'
WAN6_PROTO='dhcpv6'
```

Write MAC addresses in lowercase.

If `--skip-network-wizard`, do not create `interface-map`.

---

# 19. Install marker

Create file:

```text
/mnt/target/etc/openwrt-installer-release
```

Example content:

```text
installed_by=openwrt-x86-installer
installer_version=0.1.0
install_date=2026-06-02T00:00:00Z
target_disk=/dev/nvme0n1
payload_sha256=...
image_type=ext4-combined-efi
lan_mac=...
wan_mac=...
```

---

# 20. First boot script in target: `98-installer-network`

Create file:

```text
files-target/etc/uci-defaults/98-installer-network
```

Purpose:

On the first boot of the installed OpenWrt, read `/etc/owrt-installer/interface-map`, find the real interface names by MAC addresses, configure `network`/`dhcp`/`firewall` via UCI.

Important: creating `br-lan` is mandatory, even if LAN is only one port.

Script:

```sh
#!/bin/sh

MAP="/etc/owrt-installer/interface-map"

[ -f "$MAP" ] || exit 0

. "$MAP"

lower() {
    echo "$1" | tr 'A-F' 'a-f'
}

find_dev_by_mac() {
    wanted="$(lower "$1")"

    for devpath in /sys/class/net/*; do
        name="$(basename "$devpath")"

        case "$name" in
            lo|br-*|docker*|veth*|tun*|tap*|wg*|ppp*|ifb*|gre*|erspan*|ip6tnl*|sit*)
                continue
                ;;
        esac

        [ -f "$devpath/address" ] || continue

        mac="$(lower "$(cat "$devpath/address" 2>/dev/null)")"

        if [ "$mac" = "$wanted" ]; then
            echo "$name"
            return 0
        fi
    done

    return 1
}

LAN_DEV="$(find_dev_by_mac "$LAN_MAC")"
WAN_DEV="$(find_dev_by_mac "$WAN_MAC")"

if [ -z "$LAN_DEV" ] || [ -z "$WAN_DEV" ]; then
    logger -t owrt-installer "Could not map LAN/WAN MACs to device names"
    exit 1
fi

if [ "$LAN_DEV" = "$WAN_DEV" ]; then
    logger -t owrt-installer "LAN and WAN resolved to the same device, aborting"
    exit 1
fi

logger -t owrt-installer "Mapping complete: LAN=$LAN_DEV WAN=$WAN_DEV"

uci -q batch <<EOF_UCI_NETWORK
delete network.lan
delete network.wan
delete network.wan6
delete network.br_lan

set network.br_lan=device
set network.br_lan.name='br-lan'
set network.br_lan.type='bridge'
add_list network.br_lan.ports='$LAN_DEV'

set network.lan=interface
set network.lan.device='br-lan'
set network.lan.proto='static'
set network.lan.ipaddr='${LAN_IP:-192.168.1.1}'
set network.lan.netmask='${LAN_NETMASK:-255.255.255.0}'

set network.wan=interface
set network.wan.device='$WAN_DEV'
set network.wan.proto='${WAN_PROTO:-dhcp}'

set network.wan6=interface
set network.wan6.device='$WAN_DEV'
set network.wan6.proto='${WAN6_PROTO:-dhcpv6}'

commit network
EOF_UCI_NETWORK

uci -q batch <<EOF_UCI_DHCP
delete dhcp.lan
delete dhcp.wan

set dhcp.lan=dhcp
set dhcp.lan.interface='lan'
set dhcp.lan.start='100'
set dhcp.lan.limit='150'
set dhcp.lan.leasetime='12h'

set dhcp.wan=dhcp
set dhcp.wan.interface='wan'
set dhcp.wan.ignore='1'

commit dhcp
EOF_UCI_DHCP

# Recreate minimal firewall zones.
# Be careful: UCI delete by index can shift entries.
# For MVP, remove known default sections by name where possible.

while uci -q delete firewall.@forwarding[0]; do :; done
while uci -q delete firewall.@zone[0]; do :; done

uci -q batch <<EOF_UCI_FIREWALL
add firewall zone
set firewall.@zone[-1].name='lan'
set firewall.@zone[-1].input='ACCEPT'
set firewall.@zone[-1].output='ACCEPT'
set firewall.@zone[-1].forward='ACCEPT'
add_list firewall.@zone[-1].network='lan'

add firewall zone
set firewall.@zone[-1].name='wan'
set firewall.@zone[-1].input='REJECT'
set firewall.@zone[-1].output='ACCEPT'
set firewall.@zone[-1].forward='REJECT'
set firewall.@zone[-1].masq='1'
set firewall.@zone[-1].mtu_fix='1'
add_list firewall.@zone[-1].network='wan'
add_list firewall.@zone[-1].network='wan6'

add firewall forwarding
set firewall.@forwarding[-1].src='lan'
set firewall.@forwarding[-1].dest='wan'

commit firewall
EOF_UCI_FIREWALL

logger -t owrt-installer "Configured minimal router: br-lan=$LAN_DEV, wan=$WAN_DEV"

exit 0
```

---

# 21. Important note on firewall script

If the default OpenWrt firewall already has the necessary zones, you don't need to delete the entire firewall; you can carefully update the existing zones by name.

It is better to implement helper functions:

```text
ensure_firewall_zone_lan()
ensure_firewall_zone_wan()
ensure_lan_to_wan_forwarding()
```

But for MVP, it is acceptable to recreate the firewall completely if it is a clean target image.

---

# 22. `README.md`

`README.md` must describe:

- What the project does.
- That this is an MVP.
- That only x86_64 is supported.
- That the installation erases the selected disk.
- How to build:

```sh
make all
```

- How to build only the target:

```sh
make target
```

- How to build the installer:

```sh
make installer
```

- How to write the installer USB:

```sh
gzip -dc output/openwrt-x86-64-installer.img.gz | dd of=/dev/sdX bs=16M conv=fsync
```

- How to boot.
- How to run:

```sh
owrt-install
```

- How to check the list of disks:

```sh
owrt-install --list-disks
```

- How to check the list of NICs:

```sh
owrt-install --list-nics
```

- How to do an unattended/minimal install:

```sh
owrt-install --target /dev/nvme0n1 \
  --lan-mac xx:xx:xx:xx:xx:xx \
  --wan-mac yy:yy:yy:yy:yy:yy \
  --yes-i-know-this-will-erase-data
```

`README.md` must explicitly warn:

- the selected disk will be completely destroyed;
- do not select the installer USB as the target;
- removable disks are blocked by default.

---

# 23. QEMU tests

Create `test-qemu-uefi.sh`.

Scenario:

1. Create an empty disk image:

```sh
qemu-img create -f qcow2 build/test-target.qcow2 4G
```

2. Boot the installer image via QEMU + OVMF.
3. Attach the empty disk as a virtio disk.
4. If possible, automate the launch:

```sh
owrt-install --target /dev/vda \
  --lan-mac ... \
  --wan-mac ... \
  --yes-i-know-this-will-erase-data
```

5. After installation, boot from `/dev/vda`.
6. Check that OpenWrt booted.
7. Check that `/etc/openwrt-installer-release` exists.
8. Check that the rootfs is expanded.

Create `test-qemu-bios.sh`.

Same thing, but legacy BIOS mode.

If full automation is difficult, make the scripts as semi-manual tests with clear instructions.

---

# 24. Shell quality

Requirements for shell scripts:

- POSIX sh / BusyBox ash compatible.
- `set -eu`, where possible.
- Do not use bash-only features.
- All variables in quotes.
- Careful error handling.
- Clear messages to the user.
- Shellcheck clean, as much as possible.
- Log important events via `logger -t owrt-installer`, if `logger` is available.

---

# 25. What not to do in MVP

Do **not do** for now:

- user package selection
- web installer
- LuCI wizard
- PPPoE credentials wizard
- VLAN wizard
- multiple LAN ports
- bridge all unselected ports
- automatic WAN detection
- static WAN IP
- Wi-Fi setup
- backup import
- config migration
- encrypted install
- Secure Boot
- ZFS/Btrfs
- A/B partitions
- unattended config file on USB

---

# 26. Future version, but not now

Leave the architecture in a way that allows adding later:

```sh
LAN_MACS='mac1 mac2 mac3'
WAN_PROTO='pppoe'
WAN_USERNAME='...'
WAN_PASSWORD='...'
```

Also, later you can add:

- VLAN interfaces
- import backup config from USB
- serial console friendly mode
- web-based LuCI installer
- unattended config file:

```text
/boot/owrt-installer.conf
```

Example future config:

```ini
target=/dev/nvme0n1
resize_rootfs=1
lan_macs='00:11:22:33:44:55 00:11:22:33:44:66'
wan_mac='00:11:22:33:44:77'
lan_ip='192.168.1.1'
wan_proto='dhcp'
confirm_erase='YES'
```

---

# 27. Definition of Done for MVP

The MVP is considered ready if:

1. `make all` creates the target image and the installer image.
2. The installer image boots in QEMU.
3. The `owrt-install` command is available in the installer.
4. `owrt-install --list-disks` shows the disks.
5. `owrt-install --list-nics` shows the network interfaces.
6. Interactive install allows selecting disk, LAN, WAN.
7. The installer does not allow selecting the same interface as LAN and WAN.
8. The installer requires exact confirmation `ERASE /dev/xxx`.
9. The installer writes the target image to the disk.
10. The installer expands the ext4 rootfs to the entire disk.
11. The installer writes `/etc/owrt-installer/interface-map` to the installed system.
12. After reboot, the installed OpenWrt creates `br-lan`.
13. LAN interface is included in `br-lan`.
14. LAN receives `192.168.1.1/24`.
15. DHCP server runs on LAN.
16. WAN works as DHCP client.
17. WAN6 works as DHCPv6 client.
18. Firewall contains `lan zone`, `wan zone`, NAT and forwarding `lan → wan`.
19. LuCI is accessible from LAN.
20. `/etc/openwrt-installer-release` exists.
21. README contains instructions for building, writing to USB, and installation.

---

# Final Summary for Codex

Create a minimal, but safe OpenWrt x86_64 installer.

Most important:

1. The installer live image contains the ready payload image.
2. The installer writes the payload to the selected disk.
3. The installer expands the ext4 rootfs.
4. The installer lets you select LAN/WAN.
5. LAN/WAN selection is saved by MAC addresses.
6. The target OpenWrt on the first boot creates `br-lan`, configures LAN/WAN/DHCP/firewall/NAT.
7. Do not do complex features yet like PPPoE wizard, VLAN, web UI, backup import and package selection.
