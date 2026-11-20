OpenWrt x86 installer - configuration partition (OWRT_CONFIG)

This small FAT32 partition is part of the installer image so that files can
be added after the image has been written to a USB stick (dd, balenaEtcher,
or Rufus in DD mode). Windows, macOS, and Linux show it as a normal drive.

foreign-config/
    Copy a pfSense or OPNsense configuration backup (config.xml) here,
    unencrypted or encrypted. Choose "Import pfSense/OPNsense configuration
    from USB" in the installer; files in this folder are listed first.
    Encrypted backups ask for their password, which is used only in RAM.

The installer only reads this partition. Remove the backup from the stick
when the migration is done: it contains your firewall configuration.
