# Foreign configuration fixtures

Product-generated configurations captured in the QEMU lab described in
`FOREIGN_CONFIG_IMPORT_PLAN.md` (hardware profile `mixed-a`). The settings
were entered through each product's own web GUI or API so the XML layout is
authentic. Private keys, certificates, password hashes, and SSH keys are
replaced with `REDACTED`. The PPPoE password `lab-secret-1` is a lab value.

| File | Source |
| --- | --- |
| `pfsense-2.7.2-mixed-a.xml` | pfSense CE 2.7.2: WAN DHCP, LAN, PPPoE OPT1, DMZ OPT2, VLAN 10 OPT5, gateway, route, DHCP, overrides, port forward |
| `opnsense-26.7-mixed-a.xml` | OPNsense 26.7 (FreeBSD 15.1) with the same settings |
| `*-factory-assigned.xml` | The same systems right after console interface assignment |
| `*-mixed-a-sysctl-nics.txt` | FreeBSD `name|mac|parent|location` from `sysctl dev.<driver>.<unit>` |
| `openwrt-25.12.5-mixed-a-sysfs-nics.txt` | Linux `name|mac|driver|pci|ids|sysfs path` on the same VM hardware |
| `openwrt-defaults/` | Default OpenWrt 25.12.5 `network`, `dhcp`, `firewall`, `system` |

FreeBSD and Linux names on profile `mixed-a`:

| FreeBSD | Linux | Driver | PCI |
| --- | --- | --- | --- |
| igb0 | eth2 | igb | 00:03.0 |
| igb1 | eth3 | igb | 01:00.0 (root port 00:10.0) |
| em0 | eth4 | e1000e | 02:00.0 (root port 00:10.1) |
| vtnet0 | eth0 | virtio_net | 03:00.0 (root port 00:11.0) |
| em1 | eth5 | e1000 | 00:1e.0 |
| vmx0 | eth1 | vmxnet3 | 04:00.0 (root port 00:12.0) |

Depth-first PCI order predicts all twelve FreeBSD names on both products;
plain bus-number order swaps `em0` and `em1`.

## Profile `mixed-b` (phase 2)

Profile `mixed-b` is `mixed-a` plus a dual-port `igb` card as one
multi-function PCI device (`05:00.0` and `05:00.1` behind root port
`00:13.0`). QEMU's `igb` advertises ARI with next function 0, so Linux would
stop after `05:00.0`; the lab sets `x-pcie-ari-nextfn-1=on` as a real
dual-port 82576 behaves. FreeBSD sees both functions either way.

| File | Source |
| --- | --- |
| `pfsense-2.7.2-mixed-b.xml` | `mixed-a` settings plus LAGG `lagg0` (failover, igb2+igb3), bridge `bridge0` (opt3+opt4), host/network/port aliases, filter rules on LAN/IOT/WAN/TRUNK, hybrid outbound NAT with static-port and no-NAT rules, 1:1 NAT, Cloudflare DDNS, UPnP/NAT-PMP, WireGuard tunnel with one peer, OpenVPN TLS server, and an administrator `netops` with an SSH key |
| `opnsense-26.7-mixed-b.xml` | OPNsense 26.7.9 with the same settings (MVC rules, `os-ddclient`, `os-upnp`, core WireGuard, OpenVPN instance with a tls-crypt key) and plugins `os-acme-client`, `os-haproxy`, `os-iperf`, `os-lldpd` |
| `*-mixed-b-sysctl-nics.txt` | FreeBSD NIC inventory on `mixed-b` |
| `openwrt-25.12.5-mixed-b-sysfs-nics.txt` | Linux NIC inventory on the same hardware |

FreeBSD and Linux names for the added card:

| FreeBSD | Linux | Driver | PCI |
| --- | --- | --- | --- |
| igb2 | eth4 | igb | 05:00.0 (root port 00:13.0) |
| igb3 | eth5 | igb | 05:00.1 (same device) |

Scrubbing for `mixed-b`: certificates, private keys, and password hashes are
`REDACTED`; WireGuard private and preshared keys and OpenVPN static keys are
replaced by obviously fake but well-formed values (for example the base64 of
`owrt-installer-fixture-wg-key-01`); SSH public keys are replaced by one dummy
key. The smoke test generates a throwaway CA and server certificate with
`openssl` and inserts them into the `LabCA` and `LabServer` entries before
converting. The DDNS token `lab-ddns-token` is a lab value.

## Profile `mixed-c` (phase 3)

Profile `mixed-c` is `mixed-b` plus two `virtio-net` ports on new root ports:
`00:14.0` is a second internet uplink (QEMU user network `10.9.0.0/24`) and
`00:15.0` is a transit network shared by the pfSense and OPNsense VMs
through a QEMU UDP socket. FreeBSD names them `vtnet1` and `vtnet2`; the
existing names do not change. Linux numbers the virtio ports first, so the
`ethN` names of the other ports move up by two.

| File | Source |
| --- | --- |
| `pfsense-2.7.2-mixed-c.xml` | `mixed-b` settings plus WAN2 (DHCP, `vtnet1`) and TRANSIT (`172.31.255.1/30`, `vtnet2`), gateway monitoring and weights, gateway groups `WANFAILOVER` (tiers) and `WANBALANCE` (weighted), default gateway `WANFAILOVER`, rules with a gateway (`IOT via WAN2`, `Cloudflare via balance`, `Quad1 via WAN2`), virtual IPs (IP alias, proxy ARP, CARP), DHCP backend Kea, Unbound with DNSSEC and static DHCP registration, IPsec IKEv2 to OPNsense (`10.70.0.0/24` to `10.71.0.0/24`), limiters `WANDown`/`WANUp` on the LAN rule, SNMP, LLDP, a Wake-on-LAN entry, remote syslog, NTP server interfaces, and Avahi reflection |
| `opnsense-26.7-mixed-c.xml` | OPNsense 26.7.9 with the same settings (gateway monitoring enabled on both uplinks; OPNsense disables it by default, default gateway switching by priority): TRUNK and BRIDGE renumbered to `10.61.0.1/24` and `10.71.0.1/24` so the tunnel networks differ, MVC gateway groups and rules, Kea DHCPv4 with two subnets and a reservation (dnsmasq disabled), a DNS over TLS forward in Unbound, a Swanctl connection with a pre-shared key, shaper pipes and rules on WAN, `os-net-snmp`, `os-lldpd`, `os-wol`, remote syslog, NTP, and `os-mdns-repeater` |
| `*-mixed-c-sysctl-nics.txt` | FreeBSD NIC inventory on `mixed-c` |
| `openwrt-25.12.5-mixed-c-sysfs-nics.txt` | Linux NIC inventory on the same hardware |

| FreeBSD | Linux | Driver | PCI |
| --- | --- | --- | --- |
| vtnet0 | eth0 | virtio_net | 03:00.0 (root port 00:11.0) |
| vtnet1 | eth1 | virtio_net | 06:00.0 (root port 00:14.0) |
| vtnet2 | eth2 | virtio_net | 07:00.0 (root port 00:15.0) |
| vmx0 | eth3 | vmxnet3 | 04:00.0 (root port 00:12.0) |
| igb0 | eth4 | igb | 00:03.0 |
| igb1 | eth5 | igb | 01:00.0 (root port 00:10.0) |
| igb2 | eth6 | igb | 05:00.0 (root port 00:13.0) |
| igb3 | eth7 | igb | 05:00.1 (same device) |
| em0 | eth8 | e1000e | 02:00.0 (root port 00:10.1) |
| em1 | eth9 | e1000 | 00:1e.0 |

Scrubbing for `mixed-c` additionally replaces IPsec pre-shared keys with
`fixture-psk-not-secret`, SNMP communities with `fixture-community`, and the
CARP password with `fixture-carp`. Encrypted backups are not stored as
fixtures: the smoke test encrypts the plaintext fixtures at run time with
every parameter set that the products use.
