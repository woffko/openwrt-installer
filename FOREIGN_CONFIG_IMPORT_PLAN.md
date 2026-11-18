# Foreign Firewall Configuration Import Plan

Status: phase 0 complete; phase 1 implemented and accepted in the QEMU lab
on 2026-11-18. Phases 2 and 3 are planned.

Date: 2026-11-18.

Baseline: `main` at `43be446` (`v1.0-beta.3-dev`).

## 1. Goal

Allow the installer to import a pfSense or OPNsense configuration and produce
an equivalent OpenWrt configuration on the installed system. When the
installer runs on the same hardware that previously ran pfSense or OPNsense,
it should detect which Linux network device corresponds to each FreeBSD
interface name (`igb0`, `em1`, `vtnet0`, ...) and assign roles (WAN, LAN,
OPTn, VLANs) without manual work wherever the evidence is strong enough.

## 2. Non-goals

- Bit-exact firewall semantics. pfSense/OPNsense rules are first-match,
  per-ingress-interface rules; fw4 is zone based. Rules are converted
  conservatively and every approximation is reported.
- Package-specific configuration (pfBlockerNG, Suricata, HAProxy, Squid,
  captive portal, and similar) beyond a report entry.
- IPsec in the first phases.
- Writing anything to the pfSense/OPNsense source disk.
- Reading ZFS pools in the first phases.

## 3. Baseline analysis

### 3.1 Reusable pieces

- `files-installer/usr/libexec/owrt-installer-config-import` already provides
  USB discovery (vfat, exfat, ntfs3, ext4, iso9660), read-only mounts, a
  private RAM workspace, compressed/unpacked/member/RAM limits, strict archive
  auditing, policy staging, and `config_import_apply_to_target`.
- The installer review screen, `ERASE` confirmation, provenance metadata in
  `/etc/openwrt-installer-release`, and the `edit_staged_configuration` loop
  already support staged imported configuration.
- Interface selection is stored by MAC address and resolved to the current
  Linux device name on first boot by `98-installer-network`. This is the right
  model for foreign import as well.

### 3.2 Limitations to remove

- The network model is fixed to one LAN and one WAN: global `LAN_MAC` and
  `WAN_MAC`, `select_network`, two firewall zones, and a single `br-lan` in
  `files-target/etc/uci-defaults/98-installer-network`.
- `/etc/owrt-installer/interface-map` is a shell fragment that is sourced.
  A multi-port map should be a data file that is parsed, not executed.
- `refresh_nics` records only name and MAC. Mapping needs the PCI address,
  PCI vendor/device ID, Linux driver, permanent MAC (`ethtool -P`), and
  carrier state.

### 3.3 Runtime tooling in the installer image

Verified on the beta.3-dev installer rootfs:

| Present | Missing |
| --- | --- |
| `ucode` with `fs`, `uci`, `math`, `html`, `log`, `ubus`, `uloop` | `openssl` |
| `jsonfilter` | `xmllint` |
| `ethtool` | `lua` |
| `/usr/share/ucode/luci/zoneinfo.uc` | |

Decision proposal: implement XML parsing, the normalized model, interface
mapping, and UCI emission in `ucode`. Shell/awk XML parsing is too fragile,
and `ucode` is already present in both installer and target images through
LuCI. Encrypted backups require adding `openssl-util` to the installer image
only.

## 4. Source formats

| Format | Detection | Phase |
| --- | --- | --- |
| Plain pfSense `config.xml` | root element `<pfsense>` | 1 |
| Plain OPNsense `config.xml` | root element `<opnsense>` | 1 |
| Encrypted pfSense backup | `---- BEGIN config.xml ----` text wrapper | 2 |
| Encrypted OPNsense backup | wrapper with `Version:`, `Cipher:`, `PBKDF2:`, `Hash:` headers | 2 |
| Migration bundle `owrt-migrate-*.tar.gz` | bundle manifest plus `config.xml`, `ifconfig -a`, `pciconf -l` output | 2 |
| Config read from the old disk | FreeBSD GPT types / UFS2 superblock on the target disk | 3 |

Backup file names from both products typically look like
`config-<host>.<domain>-<timestamp>.xml`. Discovery should accept any `*.xml`
up to the size limit and classify it by content, not by name.

The exact encryption parameters of each product and version must be confirmed
against real fixtures before implementation.

## 5. Interface mapping

### 5.1 Naming model

FreeBSD names interfaces `<driver><unit>`. `config.xml` references these names
in `<interfaces>/<x>/<if>` and in VLAN, LAGG, bridge, and PPP sections. It does
not record hardware MAC addresses, except an optional `<spoofmac>`. Linux on
OpenWrt names devices `ethN` in probe order. The mapping therefore has to be
inferred from hardware evidence.

### 5.2 Port graph

Logical interfaces are resolved to physical ports before mapping:

- `<ppps>/<ppp>` with `<if>pppoe0</if>` and `<ports>igb0</ports>`;
- `<vlans>/<vlan>` with `<if>` (parent) and `<vlanif>` (pfSense style
  `igb1.10`, OPNsense style names in recent versions); never parse VLAN
  names, always resolve through the `<vlans>` section;
- `<laggs>/<lagg>` with `<members>` and `<laggif>`;
- `<bridges>/<bridged>` with `<members>` referencing logical interfaces.

The result is the set of physical FreeBSD ports that must be mapped.

### 5.3 Evidence levels

| Level | Evidence | Behavior |
| --- | --- | --- |
| exact | Migration bundle: MAC from `ifconfig -a` and PCI selector from `pciconf -l` (`igb0@pci0:3:0:0` is `0000:03:00.0`) | Apply after normal review |
| inferred | Same hardware, no bundle: predicted FreeBSD name per Linux NIC (5.4, 5.5) | Show mapping, require explicit confirmation |
| identified | User-assisted: carrier change while plugging/unplugging a cable, optional `ethtool -p` LED blink | Treated as exact for that port |
| manual | User selection from the NIC list | Require explicit confirmation |

The review screen shows the level for every port. Nothing below `exact` is
applied without the user confirming the mapping screen.

### 5.4 Driver correspondence (initial, to be verified)

| FreeBSD | Linux | Notes |
| --- | --- | --- |
| `em` | `e1000`, `e1000e` | One FreeBSD unit sequence covers both Linux drivers |
| `igb` | `igb` | 82575/82576/82580/I210/I211/I350/I354 |
| `igc` | `igc` | I225/I226 |
| `ix` | `ixgbe` | `ixv` for VFs (`ixgbevf`) |
| `ixl` | `i40e` | `iavf` for VFs |
| `ice` | `ice` | |
| `re` / `rge` | `r8169` | RTL8125/8126 naming depends on version and vendor kmod; low confidence |
| `bge` | `tg3` | |
| `bce` | `bnx2` | |
| `bxe` | `bnx2x` | |
| `bnxt` | `bnxt_en` | |
| `mce` / `mlxen` | `mlx5_core` / `mlx4_en` | |
| `cxgbe` / `cxl` / `cc` | `cxgb4` | Name depends on chip generation |
| `aq` | `atlantic` | |
| `axgbe` / `ax` | `amd-xgbe` | |
| `vtnet` | `virtio_net` | |
| `vmx` | `vmxnet3` | |
| `hn` | `hv_netvsc` | |
| `ena` | `ena` | |
| `rl` | `8139too` | |
| `fxp` | `e100` | |
| `ue` | `asix`, `ax88179_178a`, `r8152`, `cdc_ether`, ... | USB attach order; low confidence |

A small PCI ID table resolves the cases where the Linux driver alone is
ambiguous.

### 5.5 Unit-order rule

For each FreeBSD driver family, order the matching Linux NICs depth-first
along the PCI topology and assign units `0..n-1` in that order. In Linux this
is the sysfs device path compared component by component:
`/sys/devices/pci0000:00/0000:00:10.1/0000:02:00.0` sorts before
`/sys/devices/pci0000:00/0000:00:1e.0`, because FreeBSD newbus attaches the
children of the bridge at slot `10.1` before it reaches slot `1e.0` on the
root bus. For virtio devices, use the PCI parent of the `virtioN` node.

Sorting by bus number (`domain:bus:device.function`) is wrong. Lab evidence
from 2026-11-18 (profile `mixed-a`, pfSense CE 2.7.2 on FreeBSD 14.0 and
OPNsense 26.7 on FreeBSD 15.1): the depth-first rule matched 12 of 12
interfaces, while bus-number order swapped `em0` and `em1`.

Still to validate before enabling the `inferred` level: multi-function
multi-port cards, multiple PCI domains, and `igc`, `re`, `ix`, `ixl` on
physical hardware.

### 5.6 Corroboration

- Every physical port referenced by `config.xml` must exist in the prediction.
- Per-family counts should match; mismatch downgrades the result to `manual`.
- Carrier state: when cables remain connected as they were under
  pfSense/OPNsense, assigned ports normally have carrier and unassigned ports
  normally do not. A mismatch is shown as a warning, not as an automatic
  remap.

### 5.7 Applying the mapping on the target

- The converter writes UCI with the device names observed in the installer
  and a data file `/etc/owrt-installer/port-map` with one line per port:
  logical port, observed device name, permanent MAC, PCI address.
- A new first-boot script generalizes `98-installer-network`: it resolves
  every MAC to the current device name and rewrites `device`, `ports`, and
  related options when names differ.
- If any mapped MAC is missing, the script configures a rescue LAN
  (`192.168.1.1/24` on the first available port), logs the failure, and leaves
  a marker in `/etc/owrt-installer/`. The device must never become
  unreachable from every port.

## 6. Architecture

```text
USB *.xml | encrypted *.xml | owrt-migrate-*.tar.gz
  -> RAM copy and limits (reuse config-import)
  -> safe XML parser (ucode)
  -> product adapter: pfsense.uc | opnsense.uc
  -> normalized model (JSON, vendor neutral)
  -> port graph and NIC mapping (nicmap.uc)
  -> UCI emitters: network, dhcp, firewall, system, dropbear
  -> migration report
  -> existing review, ERASE, write, config_import_apply_to_target
  -> first boot: MAC-based device remap
```

Proposed files:

- `files-installer/usr/libexec/owrt-installer-foreign-import` (shell glue,
  discovery, UI, policy);
- `files-installer/usr/share/owrt-installer/foreign/xml.uc`;
- `files-installer/usr/share/owrt-installer/foreign/pfsense.uc` and
  `opnsense.uc`, sharing a common m0n0wall-derived core;
- `files-installer/usr/share/owrt-installer/foreign/nicmap.uc`;
- `files-installer/usr/share/owrt-installer/foreign/emit-uci.uc`;
- a generalized first-boot remap script in `files-target/etc/uci-defaults/`.

Installer integration:

- new installation type: "Import pfSense/OPNsense configuration from USB";
- CLI: `--import-foreign FILE`, `--foreign-password-file FILE`,
  `--nic-map NAME=MAC` (repeatable, for automation and tests);
- release metadata: `config_import_format`, source product and version,
  mapping level per port, report path;
- report on target: `/etc/owrt-installer/migration-report.txt` with converted,
  approximated, and skipped items.

## 7. Conversion matrix

| Source | OpenWrt | Phase |
| --- | --- | --- |
| Interfaces WAN/LAN/OPTn: static IPv4, DHCP, PPPoE | `network` interfaces and devices | 1 |
| IPv6: static, DHCPv6, track6 | `wan6`, `ip6assign` | 1 |
| MTU, spoofed MAC | device `mtu`, `macaddr` | 1 |
| 802.1Q VLANs | `8021q` devices | 1 |
| Gateways, default gateway, static routes | `gateway`, `route` sections | 1 |
| Hostname, domain, timezone, DNS, NTP | `system`, `dhcp` | 1 |
| DHCP ranges, lease time, static mappings | `dhcp` pools and `host` entries | 1 |
| DNS host and domain overrides | `dnsmasq` `domain`/`address`/`server` | 1 |
| Interface roles | one fw4 zone per interface, LAN-to-WAN forwarding, WAN masquerade | 1 |
| NAT port forwards | fw4 `redirect` | 1 |
| Filter rules and aliases | fw4 `rule` and `ipset` with report | 2 |
| Manual outbound NAT, 1:1 NAT | fw4 `nat`/`redirect` | 2 |
| LAGG | netifd `bonding` device, `kmod-bonding` | 2 |
| Bridges | bridge devices | 2 |
| WireGuard, OpenVPN | protocol configuration, packages from the offline bundle | 2 |
| Dynamic DNS, UPnP/NAT-PMP | `ddns`, `upnpd` | 2 |
| SSH authorized keys | `/etc/dropbear/authorized_keys` | 2 |
| Administrator and shell users | system account and LuCI login, no password | 2 |
| Installed packages and plugins | OpenWrt equivalents in the report (`FOREIGN_PACKAGE_MAP.md`) | 2 |
| Multi-WAN, policy routing | `mwan3` or `pbr` | 3 |
| User passwords and password hashes | never imported | - |
| Captive portal, IPsec, shaper, CARP | report only, packages recommended | - |

Phase 1 did not convert filter rules; it applied safe defaults. Since phase 2
the rules are converted in source order (section 9, phase 2), and the default
OpenWrt rules such as `Allow-Ping` are replaced by the implicit rules of the
source product.

DHCP and DNS sections differ between versions (ISC/Kea/dnsmasq on OPNsense,
legacy sections plus newer MVC sections under `<OPNsense>`). Fixtures must
cover each supported layout.

## 8. Security and safety rules

- `config.xml` from USB is untrusted input: bounded size, element depth, and
  element count; reject `DOCTYPE` and entity declarations; drop `<rrddata>` and
  other large binary blobs before parsing.
- Secrets (PPPoE passwords, VPN keys, certificates, password hashes, backup
  passwords) stay in the private RAM workspace, never enter the install log,
  serial markers, or review text, and are redacted in the report.
- The source disk is never written. A future direct-read path uses read-only
  mounts only.
- Conversion and mapping complete before the `ERASE` confirmation; a failure
  leaves the target disk untouched.
- Packages needed by converted features are installed from the offline
  bundle before first boot. If a package cannot be installed, its settings
  are still written, the package is listed as pending in the report and in
  `/etc/owrt-installer/foreign/packages-pending.txt`, and the feature starts
  working once the package is installed.
- User passwords and password hashes are never imported.

## 9. Phases and acceptance criteria

### Phase 0: research and fixtures

- Build the test lab (section 10).
- Collect `config.xml` fixtures from pfSense CE 2.7.2 (and 2.8.x by in-place
  upgrade) and OPNsense 26.x with WAN DHCP/PPPoE/static, LAN, OPT, VLAN, DHCP
  static mappings, port forwards, and track6.
- Capture `ifconfig -a`, `pciconf -l`, and boot NIC lines from each VM, then
  boot the OpenWrt installer on the same VM definition and capture
  `/sys/class/net` evidence.
- Validate the unit-order rule across QEMU NIC models and PCI topologies.
- Decide how to run `ucode` tests on the build host.

Acceptance: anonymized fixtures and evidence tables committed under
`tests/fixtures/foreign/`; unit-order rule confirmed or corrected.

### Phase 1: network MVP

- Plain XML from USB and CLI.
- Interfaces, VLANs, PPPoE, IPv6 basics, routes, system, DHCP, DNS overrides,
  zones, port forwards.
- `inferred`, `identified`, and `manual` mapping with review.
- Generalized first-boot remap with rescue fallback.

Acceptance: smoke tests for parser, adapters, mapping, and emitters; QEMU
acceptance installing over a pfSense VM disk and an OPNsense VM disk with the
same NIC topology, booting OpenWrt, and verifying addresses, DHCP, and LAN
reachability.

Result (2026-11-18):

- Implementation: `files-installer/usr/share/owrt-installer/foreign/`
  (`xml.uc`, `model.uc`, `nicmap.uc`, `translate.uc`, `convert.uc`,
  `apply.uc`, `97-owrt-foreign-import`) and
  `files-installer/usr/libexec/owrt-installer-foreign-import`.
- `make foreign-import-smoke` covers hostile XML, both product fixtures,
  manual overrides, exclusions, duplicate and missing ports, hostile device
  names and credentials, the first-boot applier with renamed devices, the
  rescue path, CLI validation, and the interactive line-mode flow.
- Lab acceptance: the hybrid ISO was booted on the exact VM definition of
  `pfsense-a` and of `opnsense-a` (same MACs and PCI layout) with the
  original installed disk as overlay backing and the exported `config.xml`
  on a FAT32 USB stick. The mapping screen inferred every port correctly
  (5 of 5 and 6 of 6, confirmed by MAC). After installation and reboot the
  applier reported all ports, WAN obtained DHCP with working DNS and HTTP,
  VLAN 10 came up as `eth3.10` with `10.10.10.1/24`, the DMZ static route,
  PPPoE uplink configuration, six or seven fw4 zones, and the DNAT
  `8080 -> 192.168.1.50:80` were active, and LuCI answered over LAN.
- The planned `identified` level is implemented as a cable plug/unplug
  helper on the mapping screen; it has not yet been exercised on hardware.

### Phase 2: rules, VPN, services, and packages

- Filter rules and aliases, outbound/1:1 NAT, LAGG, bridges, WireGuard,
  OpenVPN, Dynamic DNS, UPnP, SSH keys, users without passwords.
- Package catalog for every pfSense CE 2.7.2 package and OPNsense 26.7
  plugin, including packages from woffko repositories, and offline
  installation of the packages that converted settings need.

Design:

- Domain translators share one context: `fw.uc` (aliases, rules, NAT),
  `vpn.uc` (WireGuard, OpenVPN), `services.uc` (DDNS, UPnP, SSH, users,
  package inventory); `translate.uc` keeps interfaces, devices, DHCP, DNS,
  and system settings.
- A source rule on interface X becomes a fw4 forward rule from zone X (to
  the destination zone or `*`) and, when the destination can be the router
  itself (`any`, "This Firewall", an interface address, or a network that
  contains a router address), an input rule restricted to the matching
  router addresses. pfSense/OPNsense evaluate rules per ingress interface in
  order with first match; fw4 does the same per source zone, so the order is
  kept. Unmatched traffic is dropped on uplinks and rejected on internal
  zones.
- Implicit source rules are added explicitly: anti-lockout, "block private
  networks", DHCP server and client, DHCPv6, and the RFC 4890 ICMPv6 set.
- Bridge member interfaces become bridge ports; rules on members apply to
  the bridge zone. Assigned VPN interfaces keep their source key (for
  example `opt8`), so their rules still match; interface groups such as
  `WireGuard` and `openvpn` expand to the VPN zones.
- Files (certificates, keys, `authorized_keys`) and user accounts are
  written by the first-boot applier after the UCI commit, only to
  allowlisted paths.

Result (2026-11-18):

- `make foreign-import-smoke` additionally covers the `mixed-b` fixtures of
  both products: LAGG on a dual-port multi-function NIC, bridge, aliases,
  rule order, outbound no-NAT and static port, 1:1 NAT, WireGuard, OpenVPN
  with throwaway certificates generated by the test, DDNS, UPnP, users and
  keys, the applier with a temporary root, offline package installation
  with a fake apk, and catalog/document consistency.
- The generated firewall configurations of both products pass `fw4 check`
  on OpenWrt 25.12 without warnings.
- The offline bundle builds 92 packages (7.4 MiB) for the bundled features
  and resolves offline against the signed indexes; installation into the
  extracted 25.12.6 target rootfs enables the services and installs the
  kernel modules.
- Lab acceptance with the 25.12.6 hybrid ISO on the `mixed-b` VM definitions
  of `pfsense-a` and `opnsense-a` (same MACs and PCI layout, the source VM
  disk as installation target, the live `config.xml` on a FAT32 USB stick):
  all 8 ports were inferred correctly, including both functions of the
  multi-function card. The installer installed the 13 required packages
  from the offline bundle without network access; recommended packages such
  as `haproxy` were not installed. After reboot the applier reported every
  port, `bond0` ran active-backup over `igb2`/`igb3`, `br-opt7` bridged
  `em1`/`vmx0`, WireGuard `opt8` came up with the source tunnel's public key
  and peer, the OpenVPN server reached "Initialization Sequence Completed"
  (OPNsense with its tls-crypt key), miniupnpd and ddns-scripts ran, the
  fw4 ruleset passed `fw4 check` with the ipsets, ordered rules, DNAT, 1:1,
  no-NAT and masquerade rules, WAN HTTP worked, `netops` existed with shadow
  `*`, its SSH key, and a LuCI login, the administrator key was added to
  root, and SSH became key-only only for OPNsense, whose source disallowed
  passwords.

### Phase 2b: exact mapping and encrypted backups

- Migration bundle script for pfSense/OPNsense shells (`exact` mapping).
- Encrypted backups with `openssl-util` in the installer image.

### Phase 3: direct read and advanced routing

- Detect FreeBSD installations on the target disk.
- Read-only UFS2 support through a project-built kernel module (same pattern
  as `packages/input-mousedev`).
- ZFS remains a research item.
- Multi-WAN and policy routing.

## 10. Test lab

- Host: WSL2 with KVM (`/dev/kvm` available to the user), QEMU 8.2.
- Storage: a dynamically expanding 1 TiB VHDX (1 MiB blocks) at
  `D:\debug\owrt_inst\owrt-lab.vhdx`, ext4, mounted at `/mnt/wsl/owrt-lab`.
  It holds VM disks, media, evidence, and large build trees. The VHDX is
  created without administrator rights: `mkfs.ext4` on a sparse raw file,
  then `qemu-img convert -O vhdx`. A user-owned VHDX attaches with
  `wsl --mount --vhd` without elevation; an administrator-owned one fails
  with `HCS/E_ACCESSDENIED`. Remount after a WSL restart with
  `D:\debug\owrt_inst\owrt-lab-mount.sh`.
- Images: OPNsense from official mirrors (`nano` image boots without an
  installer; `dvd`/`serial` images for installer coverage); pfSense CE 2.7.2
  ISO or serial memstick from the Netgate mirror, upgraded online to 2.8.x
  when needed.
- NIC profiles in QEMU: `e1000`, `e1000e`, `igb`, `virtio-net-pci`, `vmxnet3`,
  `rtl8139`; devices on separate root ports, behind a PCI bridge, and as
  multi-function devices in one slot.
- Networking without root: user-mode networking for WAN with internet access,
  socket/stream back ends for LAN segments between VMs.
- Same-hardware scenario: one VM definition (NIC models, PCI addresses, MACs)
  boots pfSense/OPNsense first and the OpenWrt installer ISO second.
- Hardware not covered by QEMU (`igc`, RTL8125, `ix`, `ixl`) requires
  evidence from physical machines.
- FreeBSD reads USB media on QEMU `qemu-xhci` unreliably (CAM read errors);
  installer media is attached as a second SATA disk with a discarded
  write overlay instead.
- The user-mode LAN network used for host port forwarding runs its own DHCP
  server, so OpenWrt dnsmasq refuses to serve that segment. LAN DHCP
  acceptance needs a separate socket network with a client VM.

### 10.1 Lab findings (2026-11-18)

- Linux on OpenWrt names NICs in driver load order, not PCI order:
  `eth0` virtio_net (built in), `eth1` vmxnet3, `eth2`/`eth3` igb,
  `eth4` e1000e, `eth5` e1000 for the same six devices that FreeBSD names
  `igb0`, `igb1`, `em0`, `vtnet0`, `em1`, `vmx0`.
- `pciconf -l` names the virtio PCI function `virtio_pci0`, not `vtnet0`, and
  the OPNsense `dmesg.boot` did not contain NIC attach lines. The migration
  bundle must record `ifconfig -l ether` plus
  `sysctl dev.<driver>.<unit>.%parent` and `%location` (`dbsf=pciD:B:S:F`).
- `config.xml` differences seen so far: pfSense `<version>` is the
  configuration schema (`23.3` on 2.7.2), not the product version; OPNsense
  has no top-level `<version>`; OPNsense lists `lo0` under `<interfaces>`;
  `enable` is an empty element on pfSense and `1` on OPNsense; default LAN
  IPv6 is `track6` on pfSense and `idassoc6` on OPNsense.
- Factory assignments differ: the pfSense factory configuration used
  `WAN=em0`, `LAN=em1`; the OPNsense installer auto-assigned `LAN=igb0`,
  `WAN=igb1`. A configuration that was never reassigned therefore says
  nothing about cabling.
- Existing installer issue: the installed OpenWrt `network` config contains
  two device sections named `br-lan` (the anonymous board default with
  `eth0`, and `br_lan` from `98-installer-network` with the selected port).
  netifd currently uses the selected port, but the duplicate should be
  removed by the applier.

## 11. Testing strategy

- Fast smoke tests (`make smoke`): XML parser negative cases, adapter output on
  fixtures, mapping on synthetic sysfs trees, UCI emitter golden files.
- QEMU acceptance targets: foreign import per product, mapping profiles, and
  first-boot rescue fallback.
- Physical acceptance remains separate and must not be claimed from VM runs.

## 12. Risks

- A wrong mapping can make the router unreachable. Mitigation: evidence
  levels, mandatory review, and the first-boot rescue LAN.
- Firewall semantics differ. Mitigation: no rule conversion in phase 1 and a
  complete report afterwards.
- Configuration layouts change between product versions. Mitigation:
  versioned fixtures and explicit unsupported-version reporting.
- Product names are used only to describe compatibility.

## 13. Open questions

- Host-side `ucode` for tests: decided. `scripts/bootstrap-ucode-host.sh`
  builds ucode, libubox, and uci from the commits pinned in OpenWrt 25.12.5
  (SHA-256 verified) into `build/host-tools/ucode`.
- Whether lab scripts belong in the repository (`tests/lab/`) or stay local.
- Installer image size budget for `openssl-util`.
- Minimum supported product versions.
