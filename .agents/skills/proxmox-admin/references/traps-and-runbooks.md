# Proxmox VE Platform Traps & Diagnostic Runbooks

Field-verified pitfalls encountered across 72 production KVM migrations and day-2 Proxmox VE + ZFS operations.

## 1. Nested ZFS-on-ZVOL (`ashift=9` vs `16K` Host ZVOL)

- **Trap:** Creating or importing an `ashift=9` (512B) guest ZFS pool directly on a Proxmox host ZVOL (`/dev/zvol/zfs/vm-<id>-disk-1`, native `volblocksize=16384`) immediately faults/suspends the nested pool on the Proxmox host kernel (`block size: 512B configured, 16384B native`).
- **Rule:** Always create, import, and `zfs recv` nested guest pools **inside the guest's own kernel** over `virtio-scsi-single` (`scsi1`, `iothread=1,discard=on`, 512B logical sectors, `DISC-MAX=1G`) with **`zfs set compression=off zfs/vm-<id>-disk-1`** on the Proxmox host (avoiding double compression when the guest uses `zstd`) and `autoexpand=on`, `autotrim=on` on the guest pool.
- **Staging pattern:** Boot target VM with a temporary MAC on the management NIC, service NICs `link_down=1`, and production services masked; receive base + warm incremental; at cutover stop services, run final incremental with `zfs recv -uF` (required if staging boot touched mount metadata), restore production MACs/`link_down=0`/`onboot=1`, and start.

## 2. Guest Network Interface Naming Traps

- **Debian 9+ `ens5`/`ens6` guests:** Legacy Ganeti placed `net0` at PCI slot `0x5` (`ens5`); Proxmox defaults to `0x12` (`ens18`). Pin slots in VM config:
  ```text
  args: -set device.net0.addr=0x5 -set device.net1.addr=0x6
  ```
- **Legacy `eth0`/`eth1` guests moving to Debian 9+/12 kernels:** Kernels rename `eth0 -> ens18` unless `/etc/default/grub` and `/boot/grub/grub.cfg` pass `net.ifnames=0 biosdevname=0`.
- **Fast host-side detection:** Check `/sys/class/net/tap<vmid>i0/statistics/rx_packets` after boot. If `0`, inspect `qm terminal <vmid>` for `ip a` vs `/etc/network/interfaces`.

## 3. Windows Guest Hardware Preservation

- Preserve all five hardware identifiers so Windows keeps VirtIO storage/NIC bindings and static IP configuration without triggering driver re-enumeration:
  1. `ostype` (`wxp` for Win2003, `win7` for Win7, `win8` for Win2012R2, `win10`)
  2. `machine: pc-i440fx-2.8`
  3. `smbios1: uuid=<original-uuid>`
  4. `vmgenid: 0` (older Windows lacks `vmgenid` ACPI driver)
  5. `args: -set device.virtio0.addr=0x4 -set device.net0.addr=0x5` (matches original Ganeti PCI slots)
- **Verification:** Windows Firewall often drops ICMP; verify via VGA `screendump`, `tap<vmid>i0 rx_packets > 0`, and fresh ARP entry matching the exact VM MAC.

## 4. Offline ZVOL Inspection, Repair & GRUB Fixes

- **Never repair a live VM ZVOL directly.** Snapshot first and operate on a disposable ZFS clone (or stop the VM and snapshot `@pre-repair` first).
- **Corrupt ext4 inodes:** Run `e2fsck -f -y` on the disposable clone (treat exit code `>= 4` as fatal).
- **Legacy Debian 5–8 chroot GRUB missing `part_msdos`:** Fall back to Proxmox host `/usr/sbin/grub-install.real --target=i386-pc --boot-directory=<mnt>/boot <loop_dev>` (GRUB 2.06).
- **Modern ext4 (`orphan_file`) on older kernels:** Mount read-only on Proxmox (kernel `6.8`) rather than Debian 9 hosts.
- **Clone cleanup order:** Always `umount` -> `losetup -d` -> `udevadm settle` -> retry `zfs destroy -f <clone>` -> destroy `<snap>` -> run `qm rescan` ONLY after clones are gone (otherwise Proxmox attaches the clone as `unused0` and breaks `pvesr`).

## 5. Strict Post-Change Network Verification Rules

- **ICMP loss check:** Match `(^|[^0-9])0% packet loss` (never substring-match `0%` which falsely matches `100%`).
- **ARP MAC check:** Resolve IP by MAC from live ARP and DHCP leases (`DHCP_HOST`) before falling back to DNS, and assert the observed ARP MAC matches `qm config <vmid>` (for multi-NIC VMs where `eth0` is DHCP and `eth1` is RFC1918, pass `--ip <eth0-ip>` explicitly).

## 6. OpenZFS Backup Troubleshooting

- **GPT BIOS-boot / EFI VMs:** `p1` has no filesystem (`BIOS boot`) or `vfat` (`EFI`); `pve-zvol-snap-shell.sh` scans all `${LOOP_DEV}p*` and mounts the largest `ext2|ext3|ext4|xfs|btrfs` partition.
- **Manual backup runs:** Always run backup scripts as `root` on the ZFS backup host so `/dev/shm` lock/status files and `zfs snapshot`/`zfs recv` succeed cleanly.
- **`pve-zvol-zfs-backup.sh` stdin safety:** Uses `ssh -n` in all loops so remote `ssh` never drains outer stdin; confirm only `<= PVE_KEEP_SNAPS` backup snapshots remain on the Proxmox node.
