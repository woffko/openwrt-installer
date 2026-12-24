# pfSense and OPNsense Package Map

This table is the human-readable view of
`files-installer/usr/share/owrt-installer/foreign/catalog.json`, which the
converter uses to decide which OpenWrt packages an imported configuration
needs. It covers every package in the pfSense CE 2.7.2 package repository and
every plugin in the OPNsense 26.7 plugin repository, as listed in the lab on
2026-11-18. All OpenWrt package names were checked against the OpenWrt
25.12.7 x86_64 package indexes.

Status values:

- **settings converted**: the converter translates the settings, and the
  installer installs the OpenWrt packages offline when the imported
  configuration uses them.
- **package recommended**: an OpenWrt equivalent exists, but its settings are
  not converted. The packages are listed in the import report and are not
  installed automatically.
- **packages installed**: the settings are not converted, but the installer
  installs the packages offline, disabled, so that the function can be set
  up by hand without a network.
- **built in**: OpenWrt provides the function in the base system.
- **no equivalent**: nothing comparable is packaged for OpenWrt; the item is
  only reported.

Only the packages needed by converted settings, or by a feature with
packages installed, are installed. The installer
image carries an offline bundle for these features: `wireguard`, `openvpn`, `bonding`, `ddns`, `ddns-cloudflare`, `upnp`, `lldp`, `iperf`, `wol`, `multiwan`, `kea`, `kea-luci`, `unbound`, `ipsec`, `shaper`, `snmp`, `mdns`, `adblock`, `banip`, `haproxy`, `acme`, `ha`, `ha-kea`.
The bundle consists of the official signed feed indexes and package files of
the embedded OpenWrt release (`scripts/build-foreign-bundle.sh`), so apk
verifies them with the OpenWrt release key of the installed system.

## External packages from woffko repositories

These packages are not in the official feeds. A package with a build or
release pin (`scripts/build-external-packages.sh`) is in the offline bundle:
the installer installs it, after its SHA-256 matched the bundle manifest,
when a bundled feature needs it. The others are listed in the report as
recommendations with their source. A release marked "with project patches" is
built with the files of `packages/external-patches/`.

| Package | Repository | Release | Asset | Maturity | Bundled |
| --- | --- | --- | --- | --- | --- |
| `mwan3` | [dl12345/mwan3](https://github.com/dl12345/mwan3) | openwrt-25.12-beta at `60d073ab9d39` with project patches | `mwan3-3.7_beta2-r6.apk` | beta | yes |
| `luci-app-mwan3` | [dl12345/luci-app-mwan3](https://github.com/dl12345/luci-app-mwan3) | openwrt-25.12-beta at `2f2d77c59bff` with project patches | `luci-app-mwan3-26.999.3.7_beta2-r3.apk` | beta | yes |
| `luci-app-kea` | [woffko/luci-app-kea](https://github.com/woffko/luci-app-kea) | v0.16.0 | `luci-app-kea-0.16.0-r1.apk` | alpha | yes |
| `ha-cluster` | [woffko/openwrt-ha-feed](https://github.com/woffko/openwrt-ha-feed) | master at `86a1f5aae263` | `ha-cluster-2.0.0-r33.apk` | beta | yes |
| `owsync` | [woffko/openwrt-ha-feed](https://github.com/woffko/openwrt-ha-feed) | master at `86a1f5aae263` | `owsync-1.3.0-r8.apk` | beta | yes |
| `luci-app-ha-cluster` | [woffko/openwrt-ha-feed](https://github.com/woffko/openwrt-ha-feed) | master at `86a1f5aae263` | `luci-app-ha-cluster-2.0.0-r21.apk` | beta | yes |
| `speedtest-go` | [woffko/cake-autorate-rs-owrt](https://github.com/woffko/cake-autorate-rs-owrt) | v1.0-rc27-r323-r131 | `speedtest-go-1.7.10-r7_openwrt-25.12_x86_64.apk` | rc | no |
| `cake-autorate-rs` | [woffko/cake-autorate-rs-owrt](https://github.com/woffko/cake-autorate-rs-owrt) | v1.0-rc27-r323-r131 | `cake-autorate-rs-1.0_rc27-r323_openwrt-25.12_x86_64.apk` | rc | no |
| `luci-app-cake-autorate-rs` | [woffko/cake-autorate-rs-owrt](https://github.com/woffko/cake-autorate-rs-owrt) | v1.0-rc27-r323-r131 | `luci-app-cake-autorate-rs-1.0_rc27-r131.apk` | rc | no |
| `mqtt-metrics` | [woffko/mqtt-base-owrt-rs](https://github.com/woffko/mqtt-base-owrt-rs) | v0.1.0 | `mqtt-metrics_0.1.0-r10_x86_64.apk` | release | no |
| `luci-app-mqtt-metrics` | [woffko/mqtt-base-owrt-rs](https://github.com/woffko/mqtt-base-owrt-rs) | v0.1.0 | `luci-app-mqtt-metrics_0.1.0-r8_all.apk` | release | no |
| `haproxy-advanced` | [woffko/luci-app-haproxy-advanced](https://github.com/woffko/luci-app-haproxy-advanced) | v0.2.0 | `haproxy-advanced-0.2.0-r1.apk` | release | yes |
| `luci-app-haproxy-advanced` | [woffko/luci-app-haproxy-advanced](https://github.com/woffko/luci-app-haproxy-advanced) | v0.2.0 | `luci-app-haproxy-advanced-0.2.0-r1.apk` | release | yes |

## Core features

Features that both products configure without an add-on package.

| Feature | Status | OpenWrt packages | Notes |
| --- | --- | --- | --- |
| OpenVPN servers and clients | settings converted | `openvpn-openssl`, `luci-app-openvpn` |  |
| WireGuard | settings converted | `wireguard-tools`, `kmod-wireguard`, `luci-proto-wireguard` |  |
| IPsec | settings converted | `strongswan-swanctl`, `strongswan-charon`, `strongswan-mod-openssl`, `strongswan-mod-kernel-netlink`, `strongswan-mod-socket-default`, `strongswan-mod-random`, `strongswan-mod-updown`, `kmod-crypto-sha256`, `kmod-crypto-sha512`, `kmod-crypto-gcm`, `kmod-crypto-seqiv`, `kmod-crypto-chacha20poly1305`, `luci-app-strongswan-swanctl` | Site-to-site tunnels with pre-shared keys become strongswan-swanctl remotes and tunnels with a firewall zone for the remote subnets; mobile clients, certificates, and route-based tunnels are reported. |
| Dynamic DNS | settings converted | `ddns-scripts`, `ddns-scripts-services`, `luci-app-ddns` |  |
| UPnP and NAT-PMP | settings converted | `miniupnpd-nftables`, `luci-app-upnp` |  |
| SNMP daemon | settings converted | `snmpd-nossl`, `luci-app-snmpd` | Read-only community, location, contact, and bind address become snmpd settings. |
| LAGG interfaces | settings converted | `kmod-bonding` |  |
| Traffic shaper and limiters | settings converted | `sqm-scripts`, `luci-app-sqm`, `kmod-sched-cake` | Uplink bandwidth limits become an SQM CAKE queue on the uplink; queues, classes, and per-host limiters are reported; cake-autorate-rs is recommended for variable links. |
| Gateway groups | settings converted | `mwan3` (external), `luci-app-mwan3` (external) | Gateway groups, monitoring, the default gateway group, and rules with a gateway become mwan3 interfaces, members, policies, and rules; IPv6 groups are reported. |
| CARP / high availability | packages installed | `keepalived`, `ha-cluster` (external), `owsync` (external), `luci-app-ha-cluster` (external) | CARP addresses become plain addresses; the high availability packages are installed for a cluster set up by hand. |
| Kea DHCP | settings converted | `kea-dhcp4`, `kea-dhcp6`, `kea-uci`, `kea-lfc` | Kea DHCPv4 subnets, pools, options, and reservations stay on Kea (or move to dnsmasq on request); DHCPv6 subnets are reported. |
| Captive portal | no equivalent |  | Consider opennds or nodogsplash; settings are not converted. |
| Wake-on-LAN entries | settings converted | `etherwake`, `luci-app-wol` | Entries become etherwake targets for LuCI Wake on LAN. |

## pfSense CE 2.7.2 packages

| Package | Status | OpenWrt packages | Notes |
| --- | --- | --- | --- |
| `acme` | packages installed | `acme-acmesh`, `acme-acmesh-dnsapi`, `luci-app-acme` | Issue the certificates again under Services > ACME certificates; account keys and validation settings are not imported. |
| `apcupsd` | package recommended | `apcupsd` |  |
| `arping` | package recommended | `iputils-arping` |  |
| `arpwatch` | package recommended | `addrwatch` |  |
| `Avahi` | settings converted | `avahi-nodbus-daemon` | Reflection becomes the Avahi reflector on the same interfaces. |
| `Backup` | built in |  | Use sysupgrade -b or the LuCI backup page. |
| `bandwidthd` | package recommended | `nlbwmon`, `luci-app-nlbwmon` |  |
| `bind` | package recommended | `bind-server` |  |
| `cellular` | package recommended | `modemmanager`, `luci-proto-modemmanager` |  |
| `Cron` | built in |  | BusyBox crond (/etc/crontabs/root); FreeBSD commands are not converted. |
| `darkstat` | package recommended | `darkstat` |  |
| `Filer` | no equivalent |  |  |
| `freeradius3` | package recommended | `freeradius3` |  |
| `frr` | package recommended | `frr`, `frr-zebra`, `frr-bgpd`, `frr-ospfd` |  |
| `FTP_Client_Proxy` | built in |  | The fw4 conntrack helpers handle FTP. |
| `haproxy` | settings converted | `haproxy`, `haproxy-advanced` (external), `luci-app-haproxy-advanced` (external) | HTTP and HTTPS frontends become services of HAProxy Advanced with their servers, certificates, and access rules; a service with a restriction that has no equivalent is created disabled. Passwords are not imported. |
| `haproxy-devel` | settings converted | `haproxy`, `haproxy-advanced` (external), `luci-app-haproxy-advanced` (external) | HTTP and HTTPS frontends become services of HAProxy Advanced with their servers, certificates, and access rules; a service with a restriction that has no equivalent is created disabled. Passwords are not imported. |
| `iperf` | package recommended | `iperf3` |  |
| `LADVD` | package recommended | `lldpd`, `luci-app-lldpd` |  |
| `LCDproc` | package recommended | `lcdproc-server` |  |
| `Lightsquid` | no equivalent |  |  |
| `lldpd` | settings converted | `lldpd`, `luci-app-lldpd` | Interfaces and protocols become lldpd settings. |
| `mailreport` | no equivalent |  |  |
| `mtr-nox11` | package recommended | `mtr-nojson` |  |
| `net-snmp` | settings converted | `snmpd-nossl`, `luci-app-snmpd` | Read-only community, location, contact, and bind address become snmpd settings. |
| `Netgate_Firmware_Upgrade` | no equivalent |  |  |
| `nmap` | package recommended | `nmap` |  |
| `node_exporter` | package recommended | `prometheus-node-exporter-lua` |  |
| `Notes` | no equivalent |  |  |
| `nrpe` | no equivalent |  |  |
| `ntopng` | package recommended | `nlbwmon`, `luci-app-nlbwmon` | ntopng is not packaged; nlbwmon provides per-host accounting. |
| `nut` | package recommended | `nut-server`, `luci-app-nut` |  |
| `Open-VM-Tools` | package recommended | `open-vm-tools` |  |
| `openvpn-client-export` | no equivalent |  | Export client profiles before migrating. |
| `pfBlockerNG` | settings converted | `banip`, `luci-app-banip`, `adblock`, `luci-app-adblock` | Block lists become adblock (DNS) and banIP (addresses) feeds, with the user's own entries; lists without a feed and blocking by country are reported. |
| `pfBlockerNG-devel` | settings converted | `banip`, `luci-app-banip`, `adblock`, `luci-app-adblock` | Block lists become adblock (DNS) and banIP (addresses) feeds, with the user's own entries; lists without a feed and blocking by country are reported. |
| `pimd` | package recommended | `pimbd` |  |
| `RRD_Summary` | package recommended | `luci-app-statistics` |  |
| `Service_Watchdog` | built in |  | procd restarts services; see also watchcat. |
| `Shellcmd` | built in |  | Use /etc/rc.local; FreeBSD commands are not converted. |
| `siproxd` | package recommended | `siproxd` |  |
| `snmptt` | no equivalent |  |  |
| `snort` | package recommended | `snort3` | Rules and policies are not converted. |
| `softflowd` | package recommended | `softflowd` |  |
| `squid` | package recommended | `squid`, `luci-app-squid` |  |
| `squidGuard` | no equivalent |  |  |
| `Status_Traffic_Totals` | package recommended | `vnstat2`, `luci-app-vnstat2` |  |
| `stunnel` | package recommended | `stunnel` |  |
| `sudo` | package recommended | `sudo` |  |
| `suricata` | package recommended | `snort3` | Suricata is not packaged; Snort 3 is the recommended replacement. |
| `syslog-ng` | package recommended | `syslog-ng` |  |
| `System_Patches` | no equivalent |  |  |
| `Tailscale` | package recommended | `tailscale`, `luci-app-tailscale-community` | Log in again; node keys are not migrated. |
| `Telegraf` | package recommended | `telegraf`, `mqtt-metrics` (external), `luci-app-mqtt-metrics` (external) |  |
| `tftpd` | package recommended | `atftpd` |  |
| `tinc` | package recommended | `tinc` |  |
| `udpbroadcastrelay` | no equivalent |  |  |
| `WireGuard` | settings converted | `wireguard-tools`, `kmod-wireguard`, `luci-proto-wireguard` |  |
| `zabbix-agent4` | package recommended | `zabbix-agentd` |  |
| `zabbix-agent5` | package recommended | `zabbix-agentd` |  |
| `zabbix-agent6` | package recommended | `zabbix-agentd` |  |
| `zabbix-agent64` | package recommended | `zabbix-agentd` |  |
| `zabbix-proxy4` | package recommended | `zabbix-proxy` |  |
| `zabbix-proxy5` | package recommended | `zabbix-proxy` |  |
| `zabbix-proxy6` | package recommended | `zabbix-proxy` |  |
| `zabbix-proxy64` | package recommended | `zabbix-proxy` |  |
| `zeek` | no equivalent |  |  |

## OPNsense 26.7 plugins

| Package | Status | OpenWrt packages | Notes |
| --- | --- | --- | --- |
| `os-acme-client` | packages installed | `acme-acmesh`, `acme-acmesh-dnsapi`, `luci-app-acme` | Issue the certificates again under Services > ACME certificates; account keys and validation settings are not imported. |
| `os-apcupsd` | package recommended | `apcupsd` |  |
| `os-beats` | no equivalent |  |  |
| `os-bind` | package recommended | `bind-server` |  |
| `os-c-icap` | no equivalent |  |  |
| `os-cache` | no equivalent |  |  |
| `os-caddy` | package recommended | `haproxy`, `haproxy-advanced` (external), `luci-app-haproxy-advanced` (external) | Caddy is not packaged; HAProxy is the recommended reverse proxy. |
| `os-chrony` | package recommended | `chrony` |  |
| `os-clamav` | package recommended | `clamav` |  |
| `os-cloudflared` | package recommended | `cloudflared` |  |
| `os-collectd` | package recommended | `collectd`, `luci-app-statistics` |  |
| `os-cpu-microcode-amd` | package recommended | `amd64-microcode`, `intel-microcode` |  |
| `os-cpu-microcode-intel` | package recommended | `amd64-microcode`, `intel-microcode` |  |
| `os-crowdsec` | package recommended | `crowdsec`, `crowdsec-firewall-bouncer`, `luci-app-crowdsec-firewall-bouncer` |  |
| `os-ddclient` | settings converted | `ddns-scripts`, `ddns-scripts-services`, `luci-app-ddns` |  |
| `os-debug` | no equivalent |  |  |
| `os-dec-hw` | no equivalent |  |  |
| `os-dmidecode` | package recommended | `dmidecode` |  |
| `os-dnscrypt-proxy` | package recommended | `dnscrypt-proxy2` |  |
| `os-etpro-telemetry` | no equivalent |  |  |
| `os-firewall-legacy` | built in |  | Firewall rules are converted to fw4. |
| `os-freeradius` | package recommended | `freeradius3` |  |
| `os-frr` | package recommended | `frr`, `frr-zebra`, `frr-bgpd`, `frr-ospfd` |  |
| `os-ftp-proxy` | built in |  | The fw4 conntrack helpers handle FTP. |
| `os-gdrive-backup` | no equivalent |  |  |
| `os-git-backup` | no equivalent |  |  |
| `os-google-cloud-sdk` | no equivalent |  |  |
| `os-grid_example` | no equivalent |  |  |
| `os-haproxy` | package recommended | `haproxy`, `haproxy-advanced` (external), `luci-app-haproxy-advanced` (external) |  |
| `os-helloworld` | no equivalent |  |  |
| `os-hw-probe` | no equivalent |  |  |
| `os-igmp-proxy` | package recommended | `igmpproxy` |  |
| `os-intrusion-detection-content-at-antiphishing` | no equivalent |  | Suricata rule sets are not converted. |
| `os-intrusion-detection-content-et-open` | no equivalent |  | Suricata rule sets are not converted. |
| `os-intrusion-detection-content-et-pro` | no equivalent |  | Suricata rule sets are not converted. |
| `os-intrusion-detection-content-ptopen` | no equivalent |  | Suricata rule sets are not converted. |
| `os-intrusion-detection-content-snort-vrt` | no equivalent |  | Suricata rule sets are not converted. |
| `os-iperf` | package recommended | `iperf3` |  |
| `os-isc-dhcp` | built in |  | DHCP pools and leases are converted to dnsmasq. |
| `os-lcdproc-sdeclcd` | package recommended | `lcdproc-server` |  |
| `os-lldpd` | settings converted | `lldpd`, `luci-app-lldpd` | Interfaces and protocols become lldpd settings. |
| `os-maltrail` | no equivalent |  |  |
| `os-mdns-repeater` | settings converted | `avahi-nodbus-daemon` | Reflection becomes the Avahi reflector on the same interfaces. |
| `os-munin-node` | no equivalent |  |  |
| `os-ndp-proxy-go` | package recommended | `ndppd` |  |
| `os-net-snmp` | settings converted | `snmpd-nossl`, `luci-app-snmpd` | Read-only community, location, contact, and bind address become snmpd settings. |
| `os-netbird` | package recommended | `netbird` |  |
| `os-netdata` | package recommended | `netdata` |  |
| `os-netflector` | no equivalent |  |  |
| `os-nextcloud-backup` | no equivalent |  |  |
| `os-nginx` | package recommended | `nginx-full` |  |
| `os-node_exporter` | package recommended | `prometheus-node-exporter-lua` |  |
| `os-nrpe` | no equivalent |  |  |
| `os-ntopng` | package recommended | `nlbwmon`, `luci-app-nlbwmon` | ntopng is not packaged; nlbwmon provides per-host accounting. |
| `os-nut` | package recommended | `nut-server`, `luci-app-nut` |  |
| `os-openconnect` | package recommended | `openconnect`, `luci-proto-openconnect` |  |
| `os-openvpn-legacy` | settings converted | `openvpn-openssl`, `luci-app-openvpn` |  |
| `os-OPNProxy` | no equivalent |  |  |
| `os-postfix` | package recommended | `postfix` |  |
| `os-puppet-agent` | no equivalent |  |  |
| `os-q-feeds-connector` | no equivalent |  |  |
| `os-qemu-guest-agent` | package recommended | `qemu-ga` |  |
| `os-radsecproxy` | package recommended | `radsecproxy` |  |
| `os-realtek-re` | built in |  | The Linux r8169 driver supports these adapters. |
| `os-redis` | package recommended | `redis-server` |  |
| `os-relayd` | no equivalent |  |  |
| `os-rfc2136` | package recommended | `ddns-scripts`, `ddns-scripts-nsupdate`, `luci-app-ddns` |  |
| `os-rspamd` | no equivalent |  |  |
| `os-sftp-backup` | no equivalent |  |  |
| `os-shadowsocks` | no equivalent |  |  |
| `os-siproxd` | package recommended | `siproxd` |  |
| `os-smart` | package recommended | `smartmontools` |  |
| `os-squid` | package recommended | `squid`, `luci-app-squid` |  |
| `os-sslh` | package recommended | `sslh` |  |
| `os-strongswan-legacy` | package recommended | `strongswan-swanctl`, `strongswan-charon`, `strongswan-mod-openssl`, `strongswan-mod-kernel-netlink`, `strongswan-mod-socket-default`, `strongswan-mod-random`, `strongswan-mod-updown`, `kmod-crypto-sha256`, `kmod-crypto-sha512`, `kmod-crypto-gcm`, `kmod-crypto-seqiv`, `kmod-crypto-chacha20poly1305`, `luci-app-strongswan-swanctl` |  |
| `os-stunnel` | package recommended | `stunnel` |  |
| `os-sunnyvalley` | no equivalent |  |  |
| `os-tailscale` | package recommended | `tailscale`, `luci-app-tailscale-community` | Log in again; node keys are not migrated. |
| `os-tayga` | package recommended | `tayga` |  |
| `os-telegraf` | package recommended | `telegraf`, `mqtt-metrics` (external), `luci-app-mqtt-metrics` (external) |  |
| `os-tftp` | package recommended | `atftpd` |  |
| `os-theme-advanced` | no equivalent |  |  |
| `os-theme-cicada` | no equivalent |  |  |
| `os-theme-flexcolor` | no equivalent |  |  |
| `os-theme-rebellion` | no equivalent |  |  |
| `os-theme-tukan` | no equivalent |  |  |
| `os-theme-vicuna` | no equivalent |  |  |
| `os-tinc` | package recommended | `tinc` |  |
| `os-tor` | package recommended | `tor`, `luci-app-tor` |  |
| `os-turnserver` | package recommended | `coturn` |  |
| `os-udpbroadcastrelay` | no equivalent |  |  |
| `os-upnp` | settings converted | `miniupnpd-nftables`, `luci-app-upnp` |  |
| `os-virtualbox` | no equivalent |  |  |
| `os-vmware` | package recommended | `open-vm-tools` |  |
| `os-vnstat` | package recommended | `vnstat2`, `luci-app-vnstat2` |  |
| `os-wazuh-agent` | no equivalent |  |  |
| `os-web-proxy-sso` | no equivalent |  |  |
| `os-wol` | settings converted | `etherwake`, `luci-app-wol` | Entries become etherwake targets for LuCI Wake on LAN. |
| `os-xen` | built in |  | Xen guest drivers are part of the x86 kernel. |
| `os-zabbix6-agent` | package recommended | `zabbix-agentd` |  |
| `os-zabbix6-proxy` | package recommended | `zabbix-proxy` |  |
| `os-zabbix7-agent` | package recommended | `zabbix-agentd` |  |
| `os-zabbix7-proxy` | package recommended | `zabbix-proxy` |  |
| `os-zabbix74-agent` | package recommended | `zabbix-agentd` |  |
| `os-zabbix74-proxy` | package recommended | `zabbix-proxy` |  |
| `os-zerotier` | package recommended | `zerotier` |  |
