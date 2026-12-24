# Foreign Firewall Configuration Import Plan

Status (2026-12-24): phases 0 to 3 (items 3.0-3.8) implemented and accepted
in the QEMU lab, and published in `v1.0-beta.3` and, with many corrections, in
`v1.0-beta.4`. Item 3.9 (CARP clusters) is not implemented. pfSense imports ran on
one physical machine without network cables; the OPNsense import has not been
tested on hardware.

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
- Package-specific configuration (Suricata, Squid, captive portal, and similar)
  beyond a report entry. HAProxy and pfBlockerNG of pfSense were on this list
  first and are converted since `v1.0-beta.4`.
- IPsec in the first phases.
- Writing anything to the pfSense/OPNsense source disk.
- Fetching configurations from a running firewall over the network.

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
| exact | Boot log of the old system on its disk (`dmesg.boot`): MAC per FreeBSD name (phase 3, item 3.2) | Apply after normal review |
| inferred | Same hardware without a readable old disk: predicted FreeBSD name per Linux NIC (5.4, 5.5) | Show mapping, require explicit confirmation |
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
| Multi-WAN, gateway groups, policy routing | dl12345/mwan3 (nftables) | 3 |
| User passwords and password hashes | never imported | - |
| IPsec site-to-site | strongswan-swanctl UCI | 3 |
| Uplink bandwidth limits | SQM (cake) | 3 |
| Virtual IPs, Kea DHCPv4 | addresses, dnsmasq | 3 |
| CARP | keepalived via openwrt-ha-feed (optional) | 3 |
| Captive portal, queues and classes | report only | - |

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

### Phase 3: encrypted backups, addresses, multi-WAN, IPsec, shaping, services

Decisions (2026-11-19):

- Multi-WAN uses dl12345/mwan3 from its newest branch `openwrt-25.12-beta`
  (version 3.7_beta2, commit `60d073a`) with dl12345/luci-app-mwan3 from the
  same branch (commit `2f2d77c`). The beta is the stable 3.6.12 line plus
  `src_mac` rule matching and IPv6 multi-WAN (source-derived routing,
  stateful source translation, 1:1 prefix translation, prefix-deprecation
  failover). Stable `v3.6.12-1` stays the fallback pin.
- Evaluation behind the decision, on OpenWrt 25.12.6 in the lab (profile
  `mwan`: LAN plus two internet uplinks, identical mwan3-format
  configuration and test script for both candidates):
  - dl12345/mwan3 3.6.12 balanced 30:20 for weights 3:2, kept a destination
    policy rule and sticky connections, failed over on tracking loss
    (17 s with interval 2 and down 3) and on link loss, recovered in 5 s,
    survived `fw4 reload` and reboot, and its LuCI backends answered over
    HTTP. It runs in its own `inet mwan3` table, keeps foreign mark bits,
    and needs no iptables.
  - mossdef-org/mwan4 0.1.1 (release and `main`) does not route: its mwan3
    migration leaves `member`/`policy` section types unchanged,
    `foreach_family()` calls `call(cb, null, iface, ...)` so the callbacks
    never run in ucode (the interface is taken as the scope argument), and
    the code behind them then fails with an undeclared
    `delete_iface_rules_family`. No per-interface ip rules are created. Its
    ubus status is also broken and luci-app-mwan4 needs backend methods
    that upstream mwan4 lacks.
  - Code review findings for dl12345/mwan3 that the converter must
    respect: several UCI values (bypass networks, ports, protocols,
    weights, set names, timeouts) go into the nft batch unvalidated, one
    bad value rejects the whole batch, names are limited to 15 characters,
    rules have no negation, ranges, or DSCP, and `stop` flushes routing
    tables 1-60.
- Packages that are not in the official feeds are built by the project from
  pinned sources with the OpenWrt SDK of the embedded release, and their
  sources are kept for license compliance.

Work items, in order. Estimates are working days including lab acceptance.

**3.0 Foundation (2-3 days)**

- `scripts/build-external-packages.sh`: fetch pinned source archives
  (repository, commit, SHA-256) of dl12345/mwan3 and dl12345/luci-app-mwan3,
  build them with SDK 25.12.6 (pattern of `build-mouse-packages.sh`), and
  keep the source archives next to the packages (`PKG_LICENSE` GPL-2.0; the
  repositories have no LICENSE file).
- Catalog: `external` entries gain `source` and `build` fields; feature
  `multiwan` lists the official dependencies and the external packages.
- Offline bundle: an `external/` directory with the built packages and a
  SHA-256 manifest generated at build time. The installer installs official
  packages from the signed indexes as now and external packages with
  `--allow-untrusted` only after checking them against the manifest.
- Converter validation helpers for third-party configurations: names
  `[A-Za-z0-9_]{1,15}` with deterministic shortening and de-duplication,
  bounded integers, IP and CIDR literals, port lists and ranges.
- Lab profile `mixed-c`: `mixed-b` plus two virtio NICs on new root ports
  (`00:14.0` second internet uplink, `00:15.0` transit network shared by the
  firewall VMs through a QEMU multicast socket). FreeBSD names them
  `vtnet1` and `vtnet2`; existing names do not change.
- Lab enrichment of both products: gateway groups (failover and weighted),
  monitoring thresholds, default gateway group, a rule with a gateway,
  virtual IPs (IP alias, proxy ARP, CARP on a single node), Kea DHCPv4 on
  OPNsense, an IPsec tunnel between the two products over the transit
  network, limiters/pipes, SNMP, LLDP, Wake-on-LAN entries, remote syslog,
  NTP server, and mDNS reflection. New `mixed-c` fixtures; the scrubber also
  replaces pre-shared keys and SNMP communities with dummy values.
- Result (2026-11-20): done.
  - `scripts/build-external-packages.sh` builds `mwan3-3.7_beta2-r1.apk`
    (x86_64) and `luci-app-mwan3-26.999.3.7_beta2-r1.apk` with SDK 25.12.6
    from the pinned archives (SHA-256 checked before the build) and fetches
    `luci-app-kea-0.8.0-r1.apk` by its pinned SHA-256; the source archives
    are kept in `build/external-packages/sources/`. The LuCI version is
    pinned with `PKG_SRC_PREFIX=26.999` because upstream derives it from the
    build year.
  - The offline bundle (features wireguard, openvpn, bonding, ddns,
    ddns-cloudflare, upnp, lldp, iperf, wol, multiwan, kea, unbound) has 129
    packages, 15 MiB, and resolves offline against the signed indexes with
    and without the external packages. `external/manifest.txt` lists each
    external package with its SHA-256 and its official dependencies, which
    the installer adds to the signed transaction.
  - Both lab firewalls are configured as listed (lab scripts
    `enrich-pfsense-phase3.py`, `enrich-opnsense-phase3.py`, capture with
    `capture-phase3.sh`). The IPsec tunnel between them is established with
    an installed CHILD_SA and LAN-to-LAN traffic (`10.70.0.1` <->
    `10.71.0.1`) passes: `evidence/phase3-baseline/ipsec-sas.txt`. Lab
    findings: OPNsense adds no automatic IPsec rules for Swanctl connections
    (a pass rule for the peer on TRANSIT is needed), and pfSense names the
    phase 2 key length field `keylen_aes`.
  - Fixtures `*-mixed-c.xml` and the three `mixed-c` NIC inventories; the
    converter maps all ten ports on both products.

**3.1 Encrypted backups (1 day)**

- pfSense: `---- BEGIN config.xml ----` envelope, base64 of
  `openssl enc -aes-256-cbc -salt -md sha256 -pbkdf2 -iter 500000`, with the
  fallbacks the product itself tries (10000 iterations, legacy MD5 without
  PBKDF2). OPNsense: the same envelope with `Version`, `Cipher`, `PBKDF2`,
  and `Hash` header lines (`OPNsense/Backup/Base.php`).
- `openssl-util` in the installer image, hidden password prompt with
  retries, CLI `--import-foreign-password-file FILE` (never a password on
  the command line). Decryption happens in the private RAM workspace; the
  password is never logged or stored.
- Tests encrypt fixtures with every parameter set at run time; lab exports
  of both products with a lab password.
- Acceptance: GUI-exported encrypted backups of both products convert
  exactly like the plaintext ones; a wrong password gives a clear message.
- Result (2026-11-20): done.
  - `openssl-util` is in the installer image. The installer recognises the
    envelope, uses the OPNsense header parameters when present and otherwise
    the pfSense order (PBKDF2 500000, 10000, legacy MD5), and accepts a
    result only when it is pfSense/OPNsense XML. The password goes to openssl
    through a 0600 file in the RAM workspace (`-pass file:`), which is
    removed right after; the interactive prompt is hidden and allows five
    attempts. CLI: `--import-foreign-password-file FILE` (first line).
  - Smoke tests encrypt the fixtures at run time with all five parameter
    sets, check byte-identical decryption, a CRLF password file, the wrong
    password, a missing password file, a truncated envelope, the interactive
    retry, and that the password appears in no output, log, or openssl
    command line.
  - Lab: the GUI exports of both products (lab password) decrypt and convert
    like the plaintext configurations (`evidence/phase3-3.1/acceptance.txt`):
    the OPNsense export decrypts byte-identically to `/conf/config.xml`; the
    pfSense export also carries `<sshdata>` (host keys that pfSense adds to
    every GUI backup and the converter ignores), and summary, mapping,
    packages, plan, and report match apart from the file name and SHA-256.
    The interactive prompt on a booted installer was checked in run C of
    the phase 3 lab acceptance (below).

**3.2 Read the configuration from the old firewall disk (4-6 days)**

When OpenWrt replaces pfSense or OPNsense on the same machine, the installer
finds the installed firewall on the local disks, reads its configuration and
the MAC addresses of its ports without writing anything, and offers the
import before any disk is erased. No USB media is needed.

Proof of concept (2026-11-19, raw copies of the lab disks):

- OPNsense 26.7 installs on UFS2 by default (GPT type `freebsd-ufs`). The
  userspace UFS2 driver of GRUB (`grub-fstest IMAGE cp
  '(loop0,gpt3)/conf/config.xml' DEST`) read `/conf/config.xml` (same size as
  the live file) and `/var/log/dmesg.today`.
- pfSense 2.7.2 installs on ZFS by default (pool `pfSense`, GPT type
  `freebsd-zfs`; `/cf` is dataset `pfSense/ROOT/default/cf`, `/var/log` is
  `pfSense/var/log`). GRUB 2.12, also Ubuntu's full build, does not read this
  pool. The OpenZFS userspace tool `zdb -e -p DIR -r DATASET PATH DEST`
  (no kernel module, no pool import) copied `conf/config.xml` and
  `dmesg.boot`. The copy of a running system needed `-X` (rewind to the last
  consistent transaction group); a cleanly shut down disk should not.
- Both boot logs contain `igb0: Ethernet address: 52:54:00:0b:00:01` lines,
  so ports map by MAC (level `exact`) from the old system's own record. This
  replaces the planned migration bundle script.

Implementation:

- Detection: all local disks, including the selected target, are searched
  for `freebsd-ufs` and `freebsd-zfs` partitions; the product is recognised
  by `/cf/conf/config.xml` (pfSense) or `/conf/config.xml` (OPNsense) and the
  existing `detect` step.
- Readers in the installer image, built with the project SDK: OpenZFS
  userspace (`zdb` with its libraries, CDDL, about 4-5 MiB; the musl build is
  the main risk) and a userspace UFS2 reader (`grub-fstest` built for the
  target, or the kernel `ufs` module read-only as a fallback; `CONFIG_UFS_FS`
  is off in 25.12).
- Read-only by construction: partitions are set read-only (`blockdev
  --setro`) while they are read, pools are never imported, nothing is
  mounted, and files are copied into the private RAM workspace with the
  existing size limits.
- Exact mapping: `Ethernet address` lines from `/var/log/dmesg.boot`
  (pfSense) or `/var/log/dmesg.today` (OPNsense) are matched with the Linux
  inventory; ports without such a line fall back to inference.
- Configuration history: the newest files of `/cf/conf/backup` or
  `/conf/backup` are offered as alternatives.
- UI: after target selection, "pfSense 2.7.2 (host fw-lab, configuration
  from DATE) found on /dev/sda. Import it?" before the storage and erase
  steps; CLI `--import-foreign-disk [DEVICE]`.
- Not supported and reported with the USB path as the alternative:
  GELI-encrypted disks, ZFS native encryption, pools damaged beyond a `-X`
  rewind.
- Acceptance: installation over the cleanly shut down lab disks of both
  products, mapping level `exact` for every port, and a plan identical to
  the USB import of the same file.
- Implementation (2026-11-20):
  - `scripts/build-foreign-readers.sh` builds `grub2-fstest` (GRUB 2.12 with
    the feed's patches and options, 347 KiB package) and `openzfs-zdb`
    (OpenZFS 2.4.4 user space, static OpenZFS libraries, 1.25 MiB package;
    SHA-256 of the release archive matches the signed checksum file) with
    the SDK; both are in the installer image with `blockdev`.
  - The installer scans `freebsd-ufs`/`freebsd-zfs` partitions once after
    target selection, reads `/cf/conf/config.xml` or `/conf/config.xml`
    (ZFS: `POOL/ROOT/<be>/cf` or `POOL/ROOT/<be>`, newest `<revision><time>`
    wins), and collects `Ethernet address` lines from `dmesg.yesterday`,
    `dmesg.today`, the system log, and `dmesg.boot`, oldest first. Lab
    finding: OPNsense writes `dmesg.today` once a day, so it may predate the
    last boot; the system log (`/var/log/system/latest.log`) has the boot
    lines with a syslog prefix. Partitions are set read-only with
    `blockdev --setro` while they are read (restored afterwards).
  - The converter accepts `--source-macs` (port|mac); level `exact` when
    every port matches. The interactive menu lists each found firewall as
    the first installation type; CLI `--import-foreign-disk [DEVICE]`.
    Non-interactive imports now require `--accept-inferred-mapping` when any
    port is inferred (previously one `--nic-map` was enough).
  - Configuration history: the ten newest `config-EPOCH.xml` files of
    `conf/backup` (UFS: `grub-fstest ls`; ZFS: `zdb -vvvv -O` directory
    listing) are offered in a menu before the import; the current
    configuration is the default.
  - Host check with the real readers on the cleanly shut down lab disks
    (`evidence/phase3-3.2/host-disk-read.txt`): pfSense on ZFS read without
    rewind, OPNsense on UFS2; with the firewall MAC addresses all ten ports
    map `exact` on both products, and the plan operations equal those of
    the USB import of the same file.

**3.3 Writable configuration partition on the installer media (1-1.5 days)**

- The hybrid ISO and the raw installer image get an extra FAT32 partition
  (32-64 MiB, label `OWRT_CONFIG`, GPT type Microsoft basic data) with a
  `foreign-config/` folder and a short README.
- After the image is written (dd, Etcher, Rufus in DD mode), Windows and
  macOS show this partition and the user copies `config.xml` into it. The
  existing USB scan already reads FAT partitions; the installer lists this
  folder first.
- Already working without changes, to be documented: Ventoy (file next to
  the ISO) and Rufus in ISO mode (FAT32 stick).
- Acceptance: BIOS and UEFI boot unchanged in QEMU, the partition mounts in
  Windows (VHD test) and Linux, a file placed there is found and imported,
  and the ISO, release-gate, and checksum tooling still pass.
- Implementation (2026-11-20): `make_config_partition_image` in
  `scripts/common.sh` creates a 40 MiB FAT32 image (512-byte clusters,
  label `OWRT_CONFIG`, `foreign-config/` with README files from
  `files-media/owrt-config/`); the hybrid ISO appends it as GPT partition 3
  (basic data type), the raw image gets it as partition 3 after the root
  partition (`sgdisk`, backup GPT moved, verified). The raw image grows by
  41 MiB uncompressed and 43 KiB compressed; the ISO by 40 MiB. The USB
  scan lists `foreign-config/` files of an `OWRT_CONFIG` partition first.
- Lab notes (2026-11-20): `blkid` reports the partition as FAT32 with label
  `OWRT_CONFIG`, and files are placed into it with mtools. Attaching the raw
  image as a VHD in Windows (`Mount-DiskImage`) needs administrator rights
  ("A required privilege is not held by the client") and was not done; the
  VHD is kept as `D:\debug\owrt_inst\owrt-config-test.vhd` for a manual
  check. In this QEMU setup SeaBIOS boots neither the new nor the phase 2
  ISO from `usb-storage` or a SATA disk, so the lab boots the ISO as a
  CD-ROM and attaches the image with the files as a USB disk.

**3.4 Virtual IPs and Kea (1-2 days)**

- IP alias VIPs become additional addresses: CIDR `list ipaddr` on static
  interfaces, an alias interface on the same device for DHCP/PPPoE
  uplinks. Proxy ARP and "other" VIPs become /32 addresses or routes with a
  report entry. CARP VIPs on a single node become plain addresses with a
  report that high availability is not converted (see 3.9).
- 1:1 NAT and port forwards to converted VIPs lose their manual-step note.
- DHCP follows the source backend (decided 2026-11-20):
  - ISC dhcpd (pfSense default) and dnsmasq (OPNsense) go to dnsmasq and
    odhcpd without a question: native to OpenWrt, smallest, and DHCP host
    names resolve in local DNS.
  - When the source explicitly used Kea, the user chooses on the review
    screen: Kea as in the source with luci-app-kea (default), Kea without
    luci-app-kea, or dnsmasq (the report lists what dnsmasq cannot keep).
    CLI: `--foreign-dhcp kea|dnsmasq` and `--foreign-luci-kea yes|no`.
  - Kea sources are OPNsense Kea DHCPv4/DHCPv6 and pfSense with
    `dhcpbackend` set to `kea`, whose pools still live in the `dhcpd`
    sections.
    Kea 3.0.4 is in the 25.12.6 feeds; `kea-uci` only switches the daemons,
    so the converter writes `/etc/kea/kea-dhcp4.conf` (and `kea-dhcp6.conf`)
    directly. This keeps what dnsmasq's UCI cannot express: several pools
    per subnet, per-subnet and global options, reservations by client ID or
    DUID, DHCPv6 prefix delegation pools, and a later path to `kea-hook-ha`
    for 3.9.
  - The generated JSON leaves `lease-database.name` unset: Kea 3.0 accepts
    lease files only under `/var/lib/kea` (a non-default path passes
    `kea-dhcp4 -t` but fails at start), and on OpenWrt that directory is in
    RAM, so leases do not survive a reboot (as with dnsmasq). Provenance
    goes into `user-context`, not JSON comments, because luci-app-kea
    removes comments when it saves.
  - Lab check (2026-11-19, OpenWrt 25.12.6, Kea 3.0.4, luci-app-kea 0.7.0):
    a converter-style configuration (two pools, options, a MAC
    reservation) served the reserved address and a pool address with the
    options, and the luci-app-kea backend (status, services, configuration,
    validation, leases) answered over a LuCI session. About 14.5 MiB of
    root file system for kea-dhcp4 and luci-app-kea.
  - Generated Kea JSON (constraints confirmed with the luci-app-kea project,
    2026-11-19):
    - Kea 3.0.4 checks some paths only at start (`-t` and `-T` accept them):
      lease files outside `/var/lib/kea` and logger outputs outside
      `/var/log/kea`. Loggers use `"output": "syslog"`: the packaged configs
      log to `/var/log/kea`, which does not exist on OpenWrt, and the
      luci-app-kea Overview page reads Kea messages from the system log.
    - Every subnet carries `"interface"` with its OpenWrt device (for
      example `br-lan` or a VLAN device), so luci-app-kea shows it on that
      interface's tab. Device names that depend on port mapping are
      resolved by the first-boot applier, which therefore writes the Kea
      files (placeholder substitution in file content, `/etc/kea/` on the
      allowlist).
    - Provenance lives under an own key in `user-context` (not the
      app's `luci-app-kea` key).
    - Fixtures do not use documentation prefixes without `"interface"`;
      luci-app-kea treats such subnets as stock examples.
    - High availability (3.9) needs `kea-hook-ha` and
      `kea-hook-lease-cmds`, full hook paths under `/usr/lib/kea/hooks`, and
      peer URLs with IP addresses.
    - Kea compares the directory part of a lease or log file name
      literally: only a bare file name or `/var/lib/kea/NAME` starts
      (`/var/lib/kea/sub/x`, `./x`, or `/var/lib/kea//x` pass `-t` and fail at
      start). The converter sets no file names at all.
    - Only `dhcp4` and `dhcp6` are enabled through kea-uci. The packaged
      `kea-ctrl-agent.conf` fails its check until `/etc/kea/kea-api-password`
      exists, which the init script does not create, and `kea-dhcp-ddns`
      checks its log path at `-t` already; neither daemon is needed.
    - odhcpd `maindhcp` stays at the default `0`, so dnsmasq and
      luci-app-kea agree on who serves DHCPv4.
  - With Kea: dnsmasq DHCP is disabled on the converted interfaces with
    `dhcpv4 'disabled'` (dnsmasq then adds no `dhcp-range` there; `ignore
    '1'` would also stop router advertisements); when the source used Kea for
    all pools, dnsmasq gets no DHCP range at all and does not compete for
    port 67. DNS stays on dnsmasq, odhcpd keeps router advertisements and stops serving
    DHCPv6 where Kea serves it, and reservation host names become dnsmasq
    host records. Names of dynamic Kea leases do not reach local DNS
    (reported; a lease-to-hosts sync is a possible follow-up: the 25.12
    feeds have no Kea run-script hook, and dnsmasq accepts no DDNS updates).
  - The import report says that dnsmasq still serves DNS and odhcpd router
    advertisements: luci-app-kea 0.7.0 lists both as "Potential Conflicts"
    with Stop buttons, and stopping dnsmasq there removes DNS. The pinned
    luci-app-kea 0.8.0 shows what each service still serves and asks before
    stopping it, so the report line stays short.
  - Router advertisement flags for clients that use Kea DHCPv6 next to
    odhcpd are verified in the lab before DHCPv6 is converted to Kea.
- DNS role (decided 2026-11-20): both products resolve with
  Unbound by default, recursively and, on pfSense, with DNSSEC (both lab
  configurations; OPNsense 26.7 runs dnsmasq on port 53053 for DHCP only).
  Today the converter writes dnsmasq, which forwards instead of resolving.
  - Source DNS is dnsmasq (DNS Forwarder): dnsmasq, no question.
  - Source DNS is Unbound: the user chooses Unbound as in the source
    (`unbound-daemon`, `luci-app-unbound`; recursion, DNSSEC, host overrides
    as local data, domain overrides and DNS over TLS as forward zones) or
    dnsmasq (forwarder, the report lists what changes).
  - Resulting stacks: dnsmasq for DHCP and DNS (OpenWrt default); Kea DHCP
    with dnsmasq DNS; dnsmasq DHCP with Unbound DNS (OpenWrt's
    `dhcp_link 'dnsmasq'`, the OPNsense 26 layout); Kea DHCP with Unbound
    DNS (dnsmasq disabled).
  - DHCP host names reach DNS only where the source registered them
    (`regdhcp`/`regdhcpstatic`; off by default in both products). With Kea
    this needs a lease-to-DNS sync (not in the 25.12 feeds), otherwise it is
    reported.
- Packages for Kea imports: `kea-dhcp4` and/or `kea-dhcp6`, `kea-uci`,
  `kea-lfc`
  (about 7.4 MiB of packages with dependencies), added to the offline
  bundle. woffko/luci-app-kea (alpha) as an external package, installed
  when the user keeps the default choice, pinned by version and SHA-256:
  v0.8.0 (`luci-app-kea-0.8.0-r1.apk`, SHA-256
  `63787ff157b5508bc9537a718b9927c9f2046f66c493324fee6dc095a146c19b`,
  published 2026-11-20); v0.15.2 since 2026-11-29 (see "Package update"
  below).
  The installer does not use the `luci.kea` ubus API; its replies change
  between 0.x versions.
- Acceptance: VIPs answer on the migrated system; a Kea source keeps
  serving its pools and reservations with Kea, a dnsmasq/ISC source with
  dnsmasq.
- Implementation (2026-11-20, `dhcpdns.uc`, VIPs in `translate.uc`):
  - VIPs: static interfaces get CIDR `list ipaddr`; DHCP/PPPoE uplinks an
    alias interface (`device '@wan'`) in the uplink zone; proxy ARP and
    "other" /32 VIPs become addresses (networks are reported); CARP VIPs
    plain addresses with a report. 1:1 NAT on a converted VIP is reported
    as converted.
  - Stacks: summary fields `dhcp_source`, `dhcp_backend`, `luci_kea`,
    `dns_source`, `dns_backend`; converter options `--dhcp`, `--luci-kea`,
    `--dns`; installer review entries and CLI `--foreign-dhcp`,
    `--foreign-luci-kea`, `--foreign-dns`. Kea writes
    `/etc/kea/kea-dhcp4.conf` (device placeholders resolved by the
    first-boot applier, which now substitutes them in file content) and
    enables `kea.dhcp4`; dnsmasq gets `dhcpv4 'disabled'` (with IPv6) or
    `ignore '1'` per interface. Unbound gets `ub_main` settings, forward
    zones (DoT with `tls_index`/`tls_port`), and host records as local data
    in `/etc/unbound/unbound_srv.conf`; dnsmasq moves to port 1053 when it
    must answer for DHCP names (source registered them), to port 0
    otherwise, and is disabled (new plan operation `service`) with Kea.
  - The catalog splits `kea` (packages) and `kea-luci` (luci-app-kea).

**3.5 Multi-WAN with dl12345/mwan3 (3-4 days)**

- Gateways (`gateways/gateway_item`, `OPNsense/Gateways/gateway_item`) used
  by a group, a default gateway, or a rule become mwan3 `interface`
  sections named after the OpenWrt interface: `track_ip` from the monitor
  address (or the gateway address; `track_gateway` for dynamic and PPP
  gateways), `family`, interval converted from milliseconds, and
  `check_quality` with failure/recovery latency and loss when the group
  trigger uses loss or latency. Disabled monitoring is reported.
- Gateway groups become policies: tier becomes member metric, gateway
  weight becomes member weight.
- The default IPv4/IPv6 gateway group becomes the default rules.
- Filter rules with a `gateway` become mwan3 rules ahead of the defaults:
  `src_iface` of the rule's interface, source and destination addresses,
  protocol, and ports, using a policy with `last_resort default` (the
  pfSense fallback) or `unreachable` when "skip rules when gateway is down"
  is set. Aliases become mwan3 `ipset` sections or expanded lists.
- IPv6 gateway groups use the beta IPv6 options only after they pass lab
  acceptance; until then IPv6 groups are reported.
- Acceptance on `mixed-c`: failover group switches on upstream failure and
  on link loss and switches back, weighted group distributes by weight, a
  rule pins traffic to its gateway, behaviour after reboot and
  `fw4 reload`, LuCI pages load. Watch upstream issue #35 (missing
  unreachable rule at boot).
- Implementation (2026-11-20, `mwan.uc`): pfSense `gateway_group` items
  (`GW|tier|vip`) and OPNsense `item`/`itemN` tiers; monitoring, weights,
  priorities, quality thresholds, `defaultgw4`, OPNsense
  `gw_switch_default` (policy by priority), `skip_rules_gw_down`, and
  `lb_use_sticky` are read. fw.uc hands pass rules with a gateway to mwan3
  (addresses and ports already expanded; mwan3 sets live in another nft
  table, so aliases are written as address lists) and keeps the filtering
  rule. The applier clears the package's example sections.

**3.6 IPsec site-to-site (3-4 days)**

- pfSense `ipsec/phase1` and `phase2`, OPNsense legacy IPsec and Swanctl
  connections, children, locals, remotes, and pre-shared keys become
  strongswan-swanctl UCI (`/etc/config/ipsec`): `remote` (gateway,
  identifiers, PSK or certificates, IKE version, DPD, MOBIKE,
  fragmentation), `tunnel` (local and remote subnets, start/close actions,
  rekey), and `crypto_proposal` (encryption, integrity, DH group, PRF).
  Route-based (VTI) tunnels use `if_id` and an XFRM interface.
- Firewall: a zone for the remote subnets with the rules of the source
  `IPsec` interface, the implicit UDP 500/4500 and ESP rules on uplinks, and
  no-NAT for local-to-remote traffic.
- Mobile clients with EAP are reported (their secrets are user passwords).
- Packages: `strongswan-swanctl` and only the charon plugins the converted
  proposals need, added to the offline bundle.
- Acceptance: a tunnel between pfSense and OPNsense over the transit
  network re-establishes after one side is migrated, and LAN-to-LAN
  traffic passes.
- Implementation (2026-11-20, `ipsec.uc`): pfSense phase 1/2 (and OPNsense
  legacy IPsec) and OPNsense Swanctl connections with their pre-shared keys;
  proposals in strongSwan keywords; tunnels with traffic selectors
  (interface networks resolved). Lab finding: the swanctl init script writes
  the pre-shared key unquoted, so the converter writes it as `0x` hex. The
  firewall zone `ipsec` matches the remote subnets and is declared first;
  rules of the source `enc0` interface apply to it. Packages:
  `strongswan-swanctl`, `strongswan-charon`, `strongswan-mod-openssl`,
  kernel-netlink, socket-default, random, updown, the SHA-2/GCM/ChaCha
  kernel modules, and `luci-app-strongswan-swanctl`.

**3.7 Traffic shaping (1-2 days)**

- Only uplink bandwidth is converted: pfSense limiters and ALTQ root queues
  on uplinks, OPNsense pipes used by uplink rules become an SQM queue
  (`cake`, `piece_of_cake.qos`) with the source download/upload rates.
  Queues, classes, and per-host limiters are reported; cake-autorate-rs is
  recommended for variable links.
- Packages: `sqm-scripts`, `luci-app-sqm`, `kmod-sched-cake`. sqm-scripts
  1.7.2 depends on `iptables` and `iptables-mod-ipopt` (open question).
- Acceptance: `tc` shows cake with the converted rates on the uplink.
- Implementation (2026-11-20, `shaper.uc`): limiter direction follows the
  interface (in on an internal interface = upload, in on an uplink =
  download); ALTQ root queues on uplinks are upload, on internal
  interfaces download for the primary uplink. One `sqm` queue per uplink
  (device placeholder; `pppoe-<if>` for PPPoE). The open question is
  answered: sqm-scripts 1.7.2 hard-depends on `iptables` and
  `iptables-mod-ipopt`; they are installed with it, and `piece_of_cake.qos`
  does not use them. `cake-autorate-rs` moved to its own recommended
  feature `autorate`.

**3.8 Simple services (2 days)**

- SNMP (pfSense `snmpd`, OPNsense `os-net-snmp`) to snmpd UCI: read-only
  community, location, contact, bind address and port.
- LLDP (pfSense `lldpd`/`LADVD`, OPNsense `os-lldpd`) to lldpd interfaces.
- Wake-on-LAN entries to etherwake targets for `luci-app-wol`.
- Remote syslog servers to `system.log_ip`, `log_port`, `log_proto`.
- NTP server interfaces to `system.ntp.enable_server` and its interface.
- mDNS reflection (pfSense Avahi, OPNsense `os-mdns-repeater`) to Avahi
  `enable-reflector` with the allowed interfaces.
- Each converted item moves from `package` to `converted` in the catalog.
- Implementation (2026-11-20, `svc.uc`): SNMP to snmpd (`com2sec`
  public/public6, `agent` address, `system`), LLDP to lldpd (`interface`
  list and protocol switches), WoL entries to etherwake targets (one send
  interface), the first plain UDP/TCP syslog server to `system.log_*`, NTP
  server to `system.ntp.enable_server` (`interface` only when one interface
  is listed), mDNS reflection to `/etc/avahi/avahi-daemon.conf` with
  `allow-interfaces` (device placeholders) and an mDNS input rule per
  reflected zone. Values written to daemon files are validated (community
  as a single word, no control characters or quotes).

**Phase 3 lab acceptance (2026-11-20)**

Evidence under `/mnt/wsl/owrt-lab/evidence/phase3-*`. The installer ISO is
booted as a CD-ROM on the migrate VMs, which have the MAC addresses of the
firewall they replace and an overlay on that firewall's cleanly shut down
disk (`media/phase3-disks/*-clean.qcow2`); the installer is driven over the
serial console by `lab/bin/phase3-install.py`, and the migrated router is
probed by `lab/bin/phase3-verify.sh` (LAN client in a network namespace).

- Run A, pfSense on ZFS, default choices (Kea with luci-app-kea, Unbound),
  `evidence/phase3-run-a/`: the installer offered "Import pfSense on
  /dev/sda (host fw-lab, saved ...)" first, read the disk without a rewind,
  mapped all ten ports `exact` (`OWRT_INSTALLER_FOREIGN_MAPPING=exact:0`),
  installed every package including mwan3, luci-app-mwan3, and
  luci-app-kea with nothing pending, and `fw4 check` passed.
  - VIPs: `br-lan` carries `192.168.1.230/24` and `192.168.1.231/32`, the
    WAN alias `10.0.2.100/24`; both LAN VIPs answer a LAN client.
  - Kea: a LAN client got `192.168.1.100` from the pool and the reserved
    `192.168.1.50` for `52:54:00:aa:bb:01` (LAN NIC cut off from the lab's
    user-mode DHCP); dnsmasq disabled and not running; `luci.kea` on ubus.
    Finding: Kea started before netifd created `br-lan` and exited
    ("interface name br-lan ... is not present"); the import now installs
    `/etc/hotplug.d/iface/90-owrt-foreign-kea`, which starts Kea again on
    `ifup`; verified across a reboot.
  - Unbound: host override `printer.lab.example`, registered static name
    `nas.lab.example`, and recursion resolve; DNSSEC validator on.
  - mwan3: weights 3:2 gave 30:20 connections to `1.1.1.1`; the rule with
    gateway `WAN2_DHCP` pinned `1.0.0.1` to WAN2 (12/12); default traffic
    used WAN; WAN link loss and an upstream failure (probe replies dropped,
    detected in 8 s) moved default traffic to WAN2 (12/12) and back after
    recovery (3 s); unchanged after `fw4 reload` (18:12, pin 8/8) and after
    a reboot; LuCI mwan3 page and `mwan3` ubus object answer.
  - IPsec: the migrated pfSense side re-established the tunnel with the
    original OPNsense (IKE ESTABLISHED, CHILD_SA INSTALLED) and
    `10.70.0.1` -> `10.71.0.1` passes, also after a reboot.
  - SQM: `tc` shows CAKE `bandwidth 10Mbit` on the WAN device and
    `50Mbit` on its ingress IFB.
  - Services: snmpd on `192.168.1.1:161` with the source community and
    location, lldpd on `br-lan` and `bond0`, the WoL target wakes with
    etherwake, logd forwards to `192.168.1.60:514`, sysntpd serves time to
    a LAN client, Avahi runs with the reflector on `br-lan,eth5.10`; LuCI
    pages of Kea, Unbound, strongSwan, SQM, LLDP, and WoL load.

- Run B, OPNsense on UFS2, review choices "Kea without luci-app-kea" and
  "dnsmasq" DNS, `evidence/phase3-run-b/`: the configuration version menu
  listed the saved configurations, all ten ports mapped `exact`, nothing
  pending; luci-app-kea and Unbound not installed. Kea (started by the new
  hotplug script) served `192.168.1.100` and the reservation
  `192.168.1.50` while dnsmasq answered DNS only (host override resolves;
  `nas` does not, because OPNsense did not register static names). The
  migrated OPNsense side re-established IPsec with the original pfSense,
  `10.71.0.1` -> `10.70.0.1` passes. VIPs, SQM (10/50 Mbit), SNMP on all
  addresses, LLDP, WoL, syslog, NTP, and Avahi as in run A. mwan3: the
  Quad1 rule pinned 12/12 to WAN2 and default traffic used WAN; OPNsense
  enables sticky connections (`lb_use_sticky`), so the balancing rule kept
  one client on one uplink (49/0), while 20 client addresses split 12:8.
- Run C, OPNsense backup encrypted by the product's GUI on the
  `OWRT_CONFIG` partition of a written image (attached as a USB disk),
  review choice "dnsmasq" DHCP with Unbound kept, `evidence/phase3-run-c/`:
  the USB list showed `config-phase3-encrypted.xml [/dev/sdb3 vfat
  OWRT_CONFIG]`, a wrong password gave "The password is wrong, or the backup
  is damaged. Attempt 1 of 5 failed.", the right one decrypted it, and the
  report names the source as `/dev/sdb3 (OWRT_CONFIG) ::
  /foreign-config/config-phase3-encrypted.xml (encrypted)`. Mapping
  `inferred` (no boot log on USB), all ports correct. Unbound answers on
  port 53 (host override, recursion), dnsmasq runs with `port '0'` for DHCP
  only (`dhcp_link 'none'`: OPNsense did not register names); Kea not
  installed. dnsmasq served `192.168.1.125` from the pool and the
  reservation `192.168.1.50` (`nas`); in the lab dnsmasq must be restarted
  while the LAN NIC is cut off, because it refuses to serve a segment with
  another DHCP server (the QEMU user network). IPsec re-established.
  Finding: the installer image has no `stty`, so the line-mode password
  prompt echoed the input on the serial console; the UI now falls back to
  BusyBox ash `read -s` (checked under a pseudo terminal).
- Run D, pfSense on ZFS, review choices "dnsmasq" for DHCP and DNS (the
  OpenWrt default stack), `evidence/phase3-run-d/`: all ports `exact`,
  Kea and Unbound not installed, dnsmasq serves DHCP (`192.168.1.125`,
  reservation `192.168.1.50`, 12 h default lease) and DNS with the domain
  override and upstream server; IPsec, VIPs, SQM, mwan3 (30:20, pin 12/12,
  default 12/0), and the services as in run A. Finding: pfSense registers
  static mappings in DNS (`regdhcpstatic`), but dnsmasq adds a static host
  name only while the host holds a lease; the converter now sets
  `dns '1'` on static leases when the source registered them, and
  `nas.lab.example` resolved after that change.
- Kea socket retries (2026-11-21, `evidence/phase3-kea-retries/`): a Kea
  DHCPv4 server started at boot before its interfaces are ready can keep
  running without a socket (reported by the luci-app-kea project for
  OpenWrt 25.12.6 with Kea 3.0.4: no socket after 2 of 7 boots without
  retries), and the hotplug restart then sees a running process. The
  generated `kea-dhcp4.conf` now sets `service-sockets-max-retries` 60 and
  `service-sockets-retry-wait-time` 2000. Run A repeated from the
  v1.0-beta.3 ISO: in six consecutive boots kea-dhcp4 held its packet
  sockets and `kea-dhcp4 -t` accepted the file; the LAN client got
  `192.168.1.100` from the pool and the reservation `192.168.1.50`.
  Superseded on 2026-12-24, see the hardware status below: the retries no
  longer end.
- Finding from run B (first attempt): OpenWrt's BusyBox `tr` has no
  character classes (`[:upper:]`, `[:blank:]` are taken literally), which
  broke the configuration history listing on UFS and would have broken the
  lower-casing of OPNsense encryption headers. The installer uses `awk`
  instead, and the smoke suite runs these helpers with the ImageBuilder's
  BusyBox when it is available.

- Image size: the hybrid ISO grows from 59,457,536 bytes (phase 2) to
  114,159,616 bytes (40 MiB `OWRT_CONFIG` partition, about 13 MB of
  installer root file system), the raw `openwrt-x86-64-installer.img.gz`
  from 56,372,601 to 69,157,578 bytes. The offline bundle now holds 201
  packages (18 MiB) for the features wireguard, openvpn, bonding, ddns,
  ddns-cloudflare, upnp, lldp, iperf, wol, multiwan, kea, kea-luci,
  unbound, ipsec, shaper, snmp, and mdns.
- Release tooling: `scripts/release-candidate-lib.sh` rejected the files of
  the offline package bundle (added in phase 2) as unexpected ignored
  runtime files, so no candidate could be frozen from a build that carries
  the bundle. The allowlist now accepts the bundle index, its manifests,
  package indexes, and package files, and still rejects any other file in
  the bundle directory (`make release-gate-smoke`). On the clean phase 3
  ISO, the candidate checks that do not depend on frozen metadata pass with
  the library functions of the gate: repository and runtime trees clean,
  `output/sha256sums.txt`, manifest commit equal to `HEAD` with
  `build_dirty=false`, matching version strings, the manifest embedded in
  the ISO, and runtime files unchanged since the build. `make
  freeze-candidate` and `make release-gate` themselves refuse the
  development version `v1.0-beta.3-dev` by design and need the physical
  hardware report, which remains pending; no candidate metadata is written
  under `release/`.
- Not done: attaching the image as a VHD in Windows needs administrator
  rights (see 3.3); 3.9 (CARP) is out of scope for this phase.

**Package update (2026-11-29)**

- Checked against upstream on 2026-11-29: OpenWrt 25.12.6 is still the
  latest stable release, so the embedded image, ImageBuilder, and SDK stay;
  the official packages of the bundle are fetched from the 25.12.6 feeds
  at build time. dl12345/mwan3 and luci-app-mwan3 are pinned to the head
  of `openwrt-25.12-beta` (3.7_beta2, unchanged since 2026-08-11);
  cake-autorate-rs (r323/r131) and mqtt-metrics (v0.1.0) are the latest
  releases.
- luci-app-kea v0.8.0 -> v0.15.2 (`luci-app-kea-0.15.2-r1.apk`, SHA-256
  `98059f0f6c7c8b2c0e8f934335ae62f00695650ab7f457d917e1bb4fa3ccd2e9`,
  equal to the GitHub release digest and the downloaded file). It depends
  on `ucode-mod-socket` (0.9.0) and reads the daemon state over the control
  socket the converter configures; it no longer stops or disables dnsmasq
  or odhcpd (0.14.0), which the converter's applier does itself; its
  setup-from-dnsmasq leaves a converter-written `kea-dhcp4.conf` alone
  (0.15.0); and it warns for subnet interfaces that Kea does not listen
  on, which the converter avoids.
- Kea listening: luci-app-kea 0.15.1 found that a device listed alone in
  `interfaces-config` gets one raw socket per IPv4 address, so that a
  device with virtual IPs answers a request once per address
  (`DHCPSRV_MULTIPLE_RAW_SOCKETS_PER_IFACE`). The converter turns IP alias,
  proxy ARP, and CARP VIPs into extra addresses, so it now lists each device
  with the router's own address of the interface (`br-lan/192.168.1.1`,
  `${port:igb1}.10/10.10.10.1` before port resolution).
- High availability packages from woffko/openwrt-ha-feed, pinned to
  `master` at `45c87f76fccd7cf2d96cd8533002eb080f674a25` (source archive
  SHA-256 `8bf0981e5431e181dd0ef65aa58b4751ebef16669373acebdc43d39dde68e0cd`)
  and built with the 25.12.6 SDK: `ha-cluster` 2.0.0-r32, `owsync`
  1.3.0-r8, `luci-app-ha-cluster` 2.0.0-r20. The feed publishes no package
  repository, so the offline bundle is the only way to get them onto a
  router without a build host. A source with CARP VIPs now gets the new
  catalog status "packages installed": keepalived, ha-cluster, owsync, and
  luci-app-ha-cluster (and `kea-hook-ha`, `kea-hook-lease-cmds` when Kea
  serves DHCP) are installed, ha-cluster stays disabled (`enabled '0'`, its
  init script then writes no firewall rules and starts no keepalived), and
  the CARP VIPs stay plain addresses. `lease-sync` and `dnsmasq-ha` are not
  bundled: dnsmasq-ha replaces the stock dnsmasq. `kea-dnsmasq-hosts` needs
  `kea-hook-run-script`, which the 25.12.6 feeds do not have. Converting
  CARP settings into a cluster remains 3.9.
- woffko/luci-app-haproxy-advanced now has releases: v0.2.0 with
  `haproxy-advanced` and `luci-app-haproxy-advanced` (SHA-256 from the
  release) replaces the source-only recommendation; it is still only
  recommended, not bundled.
- Build tooling: `scripts/build-external-packages.sh` takes `subdir` (one
  package of a feed repository with several) and `build_libs` (base feed
  libraries compiled first, here `libjson-c` and `openssl` for owsync);
  `scripts/build-foreign-bundle.sh` takes `dep_providers` for a virtual
  dependency (`ip` -> `ip-full` for ha-cluster), because apk installs no
  virtual name by itself.
- Image size: the offline bundle grows from 201 packages (18 MiB) to 219
  (20 MiB) with the features `ha` and `ha-kea`; the hybrid ISO from
  114,159,616 to 116,209,664 bytes, the raw installer image from
  69,157,578 to 71,206,840 bytes. The target image was rebuilt from the
  current package revisions of the 25.12.6 feeds (for example luci-base
  26.331).
- Lab acceptance (2026-11-29, `evidence/ha-update/`, ISO of `788bebf`,
  `build_dirty=false`): run A again (pfSense mixed-c on ZFS with CARP, IP
  alias, and proxy ARP VIPs, Kea and Unbound kept). Ports mapped `exact`,
  every package installed offline, nothing pending. keepalived 2.3.3,
  ha-cluster 2.0.0-r32, owsync 1.3.0-r8, luci-app-ha-cluster 2.0.0-r20,
  kea-hook-ha and kea-hook-lease-cmds 3.0.4, ip-full, and luci-app-kea
  0.15.2 installed; lease-sync, dnsmasq-ha, and luci-app-keepalived
  absent. ha-cluster `enabled '0'`, keepalived, owsync, and lease-sync not
  running, no cluster or VRRP rules in the firewall, `ubus call ha-cluster
  status` answers `STOPPED`, `fw4 check` passes. Kea listens on
  `br-lan/192.168.1.1` and `eth5.10/10.10.10.1` with 2 packet sockets on
  three boots, where the ISO of `9740e36` had 4 and logged
  `DHCPSRV_MULTIPLE_RAW_SOCKETS_PER_IFACE` on every boot (br-lan carries
  `192.168.1.1/24`, the CARP `192.168.1.230/24`, and the proxy ARP
  `192.168.1.231/32`). The LAN client got `192.168.1.100` from the pool
  and the reservation `192.168.1.50`, with every Kea offer and allocation
  logged once per transaction. luci-app-kea reports its setup state as
  `own` (the converter's file is kept), the daemon reachable over the
  control socket with ready sockets, no warnings, and the HA hooks
  present; the LuCI pages of Kea and High Availability return 200 in about
  20 ms.

**Package update (2026-12-23)**

- Embedded OpenWrt 25.12.6 -> 25.12.7 (kernel 6.12.122, r33553-be3d18fc70),
  with the ImageBuilder and SDK of the same release. External packages,
  rebuilt with that SDK: mwan3 3.7_beta2-r6 and luci-app-mwan3 3.7_beta2-r3
  (security and correctness patches in `packages/external-patches/`),
  ha-cluster 2.0.0-r33, luci-app-ha-cluster 2.0.0-r21, owsync 1.3.0-r8. The
  offline bundle has 221 packages (20 MiB).
- luci-app-kea v0.15.2 -> v0.16.0 (`luci-app-kea-0.16.0-r1.apk`, SHA-256
  `16d8500ad6798e9890dee8359d054c2d6e9e105cc92d3379f177d0354ac91373`), with
  the same dependencies.
- cake-autorate-rs r323 needs `speedtest-go` 1.7.10-r7 or later and the
  feeds have r2, so the catalog now also recommends the `speedtest-go`
  package of that project. None of the three is bundled.
- Build: the external packages did not build in a fresh SDK. The SDK
  toolchain package was not built, so nothing provided `libc.so`, and
  openssl needs the headers of cryptodev-linux. An SDK that had built other
  packages before hid both.
- Defect found and fixed, IPsec: the `IPsec-no-NAT` sections had a list in
  `dest_ip`. fw4 takes one value there and ignored them, so traffic to the
  remote subnets over a masquerading uplink left with the uplink address and
  missed the tunnel policy. The lab tunnel uses a transit network without
  NAT, so run A never showed it. The converter now writes one section per
  uplink and subnet, and the smoke test rejects a list in any fw4 option
  that takes one value. A system imported with an earlier build needs the
  same correction in `/etc/config/firewall`.
- Defect found and fixed, upgrades: sysupgrade dropped the hotplug script
  that restarts Kea when its interfaces appear (Kea then stayed down after
  the boot, because `br-lan` did not exist yet), the SSH keys of imported
  users, and the import report. The applier now names them in
  `/etc/sysupgrade.conf`; the source configuration stays out, because it
  holds password hashes.
- Finding, port names: OpenWrt commit `78ad54e1515d` loads `e1000` in the
  early boot stage. On the lab profile mixed-c (igb, i40e, e1000e, r8169,
  e1000, and others) the `e1000` port moved from eth9 to eth4 and the former
  WAN port from eth4 to eth5, the name of the LAN port in the restored
  configuration. New installations and imports find ports by MAC address and
  are not affected. The upgrade paths do not correct names; the README
  describes the manual check. A correction by the installer is an open
  decision.
- Finding, netifd: a boot occasionally loses a link event (the kernel has
  carrier, netifd reports none), and the WAN stays down. It happened in 1 of
  10 boots of 25.12.6, and on 25.12.7 in 1 of 2 boots of the acceptance and
  0 of 10 boots of the series, all on a heavily loaded lab host. Both
  releases have the same netifd, so this is not a regression of the update.

| Check (2026-12-23, `evidence/owrt-25.12.7/`, ISO of `b61c888`) | Result |
| --- | --- |
| Run A again (pfSense mixed-c) | ports `exact`, every package installed offline, nothing pending |
| Kea, Unbound, VIPs, multi-WAN 30/20 and pins, SQM, SNMP, LLDP, WoL, syslog, NTP, Avahi, fw4 | passed; Kea has 2 packet sockets and no duplicate transactions; the skipped IPsec sections above were found later |
| WAN failover | 12 of 12 connections over the second WAN; the WAN was online 5 s after the link returned, and the probe right after that counted 2 of 12 connections, both over the WAN |
| LuCI pages of Kea, HA, mwan3, Unbound, SQM, and lldpd | 200 |
| dropbear 2026.95 | an imported ssh-rsa key logs in; `authorized_keys` with mode 0664 is imported as 0600 (dropbear refuses 0664) |
| uhttpd | first-boot key P-384, TLS 1.3 |
| haproxy-advanced 0.2.0, mqtt-metrics 0.1.0, cake-autorate-rs r323 with speedtest-go r7 | install and run |
| ha-cluster r33 with the official keepalived 2.3.3-r2, one node | MASTER, virtual IP and VRRP rule present, all removed after disabling; two nodes not tested |
| Safe Upgrade and two sysupgrade cycles, 25.12.6 -> 25.12.7 (two e1000 ports) | passed: partition table, data, settings, and guard kept |
| sysupgrade of the migrated router, 25.12.6 -> 25.12.7 | host keys, certificate, and data kept; port names moved and additional packages gone as described above. After the README procedure all services returned; Kea needed a manual restart, which the fix above removes |
| `config-only` Safe Upgrade of the migrated router | boots; the README reinstall commands restored 72 of 72 packages; the Kea and Unbound files are lost by design, so DHCP and DNS stay down |
| Fixes, ISO of `48ad33b`: run A again, then sysupgrade with the 25.12.7 target image and the README reinstall commands | fw4 skips no section and has one no-NAT rule per uplink; the hotplug script, the keys of the imported user, and the import report are kept; Kea, Unbound, mwan3, strongSwan, SNMP, and LLDP start without manual steps |
| IPsec no-NAT, on the migrated router | list form: traffic to the remote subnet is translated to the uplink address; one value per section: source address kept |

**Release and hardware status (2026-12-24)**

- Published as the prerelease `v1.0-beta.3` at the owner's decision, with
  candidate metadata frozen for the ISO of `51b7c49` (`make smoke`, `make
  iso-smoke`, `make storage-device-qemu-smoke`, and checksums passed).
- Hardware (ASRock Rack E3C226D2I, no network cables): a pfSense 2.7.2 disk
  with ZFS, made in a VM with the MAC addresses of the machine, was found and
  read over USB. Both `igb` ports were matched exactly by MAC address beside two
  other network cards. All packages were installed from the ISO, and the fw4
  check passed. A later standard `sysupgrade` kept the settings and the import
  report. The full list is in `PHYSICAL_X86_STORAGE_RESCUE_TEST.md`.
- Finding, Kea does not start: Kea starts before netifd has created the VLAN
  and ends about five seconds later. The hotplug script looked for the process
  at each `ifup` event and still found it. In the VMs a late WAN lease brought
  one more event. The script now watches Kea until it keeps running.
- Finding, no DHCP after a late link: Kea opens no socket on an interface
  without a link and gave up after 60 tries in two minutes. OpenWrt has no
  hotplug event for a new link. The config now retries every five seconds
  without an end, and `kea-dhcp4.dhcpsrv` logs errors only. In a VM with the LAN
  link off for 200 s after boot, both sockets were open 20 s after the link came
  back; with one of two interfaces without a link, the other one served leases.
- Finding, menu: a target disk with OpenWrt had no pfSense/OPNsense entries. It
  has them now.
- Not tested on hardware: the disk of a firewall that ran on the same machine,
  an OPNsense disk, and traffic through the converted services. No schema 4
  report exists, so `make release-gate` has not been run and is not claimed.

**Corrections and additions in `v1.0-beta.4` (2026-12-24)**

- Upgrades: the target image carries the offline bundle, and a boot service
  installs the missing packages of an import again. Safe Upgrade and rescue
  install them in the installer and keep the files of Kea, Unbound, Avahi,
  OpenVPN, adblock, banIP, and HAProxy Advanced.
- Unofficial packages are a choice of the user. With "yes" the embedded image is
  installed, because these packages are made for its release.
- Findings from real configurations: negated networks, aliases whose names start
  with a digit, host names with an underscore, port forwards of all protocols,
  and shared DHCP reservations were lost or kept the DHCP server from starting.
  The bundle had no `ip-tiny`, which some imports need.
- pfBlockerNG becomes adblock and banIP. HAProxy becomes HAProxy Advanced; what it
  cannot express is never opened wider than in the source, and a service that
  would be is created disabled.
- Finding, security: LuCI stayed on port 443. A source with HAProxy on 443 and a
  rule for it opened the web interface of the router to the Internet. LuCI now
  uses the port of the source and never one of its reverse proxy.
- Lab, `evidence/beta4/ecf0943/`: 17 of 17 requests through the imported HAProxy
  (host names, paths, source addresses, client certificate) had the expected
  result, before and after an upgrade the same settings and certificates were in
  place, and with "no" the installation had only official packages.

**3.9 CARP and high availability (optional, 4-6 days)**

- Only when both cluster members are migrated together, because CARP and
  VRRP do not interoperate. CARP VIPs become keepalived VRRP instances
  through woffko/openwrt-ha-feed (`ha-cluster` orchestration, `owsync`
  configuration sync, `lease-sync`): VHID to `virtual_router_id`,
  advskew/advbase to priority and advertisement interval. pfsync state
  sync maps to conntrackd at best.
- Needs a two-node lab. Scope decision required before work starts.

Cross-cutting for every item: report sections for the new objects, strict
validation of every value written to third-party configurations, smoke
tests with lab fixtures, regenerated `FOREIGN_PACKAGE_MAP.md`, README
updates, lab acceptance recorded here, and one commit at the end of the
phase (push only on request).

Total without 3.9: about 20-25 working days.

### Phase 4: later

- Encrypted FreeBSD disks (GELI, ZFS native encryption), if needed.
- Out of scope: fetching a configuration from a running firewall over the
  network, and a migration bundle script for the firewall shell (3.2 covers
  the same machine; new hardware uses the USB path).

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
- Installer image size budget for `openssl-util`: accepted in phase 3
  (the installer image includes it for encrypted backups).
- Minimum supported product versions.
- External packages: decided for phase 3: unsigned project builds are
  installed after a SHA-256 check against the bundle manifest; signing them
  with a project key remains an option.
- dl12345/mwan3 3.7 beta versus stable 3.6.12: the beta passed the phase 3
  acceptance (failover, weights, pinning, `fw4 reload`, reboot); upstream
  issue #35 did not reproduce, so the beta pin stays.
- SQM: decided: the `iptables` dependency of sqm-scripts 1.7.2 is accepted;
  `fw4 check` passed with it installed on all four lab runs.
- High availability (3.9): out of scope for phase 3. Since 2026-11-29 the
  ha-cluster packages are installed (disabled) for CARP sources; their
  settings are not converted.
