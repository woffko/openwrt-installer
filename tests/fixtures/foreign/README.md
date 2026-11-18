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
