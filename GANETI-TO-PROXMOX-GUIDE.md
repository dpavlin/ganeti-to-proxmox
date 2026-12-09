# Ganeti to Proxmox VE Technical & Edge-Case Guide

Architecture reference and troubleshooting manual for migrating KVM instances from **Ganeti (LVM/DRBD)** to **Proxmox VE (local ZFS + `pvesr`)** with minimal downtime and instant rollback safety.

---

## 1. Architecture & Mapping Rules

| Ganeti Property | Proxmox VE Equivalent | Notes |
| :--- | :--- | :--- |
| `br0002` (`PUBLIC_BRIDGE`) | `bridge=vmbr0,tag=1,firewall=0` | Configurable via `PUBLIC_BRIDGE` / `PUBLIC_BRIDGE_VLAN` (untagged PVID `1` on VLAN-aware `vmbr0`) |
| `brNNNN` (VLAN bridges) | `bridge=vmbr0,tag=<int(NNNN)>,firewall=0` | Direct numeric VLAN tag mapping |
| `nic/0..N` MAC addresses | `net0..N: virtio=<MAC>,...` | Preserves guest udev/DHCP/ARP bindings |
| `disk/0..N` (`paravirtual`) | `virtio0..N: zfs:vm-<id>-disk-<N>,iothread=1,discard=on` | Exact MiB `pvesm alloc`; sparse ZVOL |
| `serial_console: True` | `serial0: socket`, `vga: std` | Enables `qm terminal <vmid>` + noVNC |
| `vcpus` / `maxmem` / `minmem` | `sockets=1,cores=<vcpus>`, `memory=<maxmem>`, `balloon=<minmem>` | Set `balloon=0` on Debian 8 (`3.16`) guests with `>4 GiB` RAM |
| CPU model | `cpu: x86-64-v2-AES` (or `x86-64-v3`) | Avoid `kvm64` (lacks AES-NI; caps single-stream SSH/TLS at `~87 MiB/s`) |
| Metadata & tags | Markdown `description` + `pool` + `tags` | Preserves Ganeti UUID, serial, timestamps, original LVs & tags |

---

## 2. Two-Pass Transfer Engine (`blocksync-zvol.py`)

Because old Ganeti QEMU (`2.x`) cannot live-migrate RAM to Proxmox QEMU (`9.x`), `migrate-ganeti-to-pve.sh` splits disk copy into two verified passes:

1. **Pass 1 — Live Sparse Copy (Zero Downtime):**
   - Takes a read-only LVM snapshot (`lvcreate -p r -s`) on the Ganeti primary node (skipped on `ADMIN_down` VMs).
   - Streams non-zero 4 MiB blocks over 1–4 ephemeral forced-command SSH stripes directly from the Ganeti node to the target Proxmox host.
   - `recv-sparse-multi` hashes stripes in parallel while writing blocks `0, 1, 2, ...` strictly sequentially to `/dev/zvol/zfs/vm-<id>-disk-<N>`, preventing ZFS metaslab fragmentation.
   - **Tuning `--streams`:** Use `--streams 4` over 10 GbE (`~270–300 MiB/s`); use `--streams 1` over 1 GbE LACP `layer3+4` (`~103 MiB/s` without TCP retransmit storms).
   - Snapshots `@pass1` on the Proxmox ZVOL.

2. **Offline Boot Rehearsal (`--phase testboot`, Zero Downtime):**
   - Optionally runs Path-A offline GRUB/MBR conversion on the Proxmox ZVOL copy.
   - Boots the VM with **`link_down=1`** on ALL NICs so it cannot collide with the live Ganeti VM.
   - Verifies guest OS boot output on `ttyS0` / VGA text buffer `0xb8000` (or `qm monitor` `screendump` for framebuffer/Windows guests).
   - Stops the VM and rolls back to `@pass1` (`--phase testboot-clean`).

3. **Pass 2 — Cutover (Minimized Downtime):**
   - Pre-hashes `@pass1` into a 4 MiB SHA-256 block manifest while the source VM is still running.
   - Shuts down the Ganeti VM (`gnt-instance shutdown`).
   - Transfers only changed blocks (`send-delta` / `recv-delta`), verifies the full-disk Merkle root, re-applies Path-A if needed, takes `@cutover`, restores `link_down=0` + `onboot=1`, starts the Proxmox VM, and registers `pvesr` (`*/15`).
   - **Instant Rollback:** The Ganeti LV is never modified (`ADMIN_down`). Rolling back is a single `gnt-instance start` (or `--phase rollback`).

---

## 3. Path-A: Offline Host-Kernel -> Internal GRUB/MBR Conversion

Ganeti VMs booted via external `kernel_path` often have no bootloader — and sometimes no partition table at all (raw ext4 directly on `/dev/vda`). `migrate-ganeti-to-pve.sh` handles both cases offline on the Proxmox ZVOL:

- **Partitioned (`partitioned:dos` + `kernel_path` set):** Uses `grub-only` (mounts `loop0p1`, installs GRUB to MBR, injects `net.ifnames=0 biosdevname=0` for `eth*` guests).
- **Unpartitioned raw ext4 (`lv-insert-part.sh`):**
  1. Only treats a disk as partitioned if `${LOOP_DEV}p1` actually exists (ignores stray `0x55aa` signatures on raw ext4).
  2. Clones `@pre-grub` to a disposable `migsrc` ZFS clone and runs `e2fsck -f -y` on the clone (fatal on exit `>= 4`).
  3. If source root is `>= 95%` full, auto-expands the target ZVOL by `+3G`.
  4. Runs `wipefs -a`, creates a 1 MiB-aligned MBR (`sfdisk`), formats ext4 with legacy-compatible flags (`-O ^metadata_csum,^orphan_file,^64bit`) preserving exact UUID and LABEL, and copies files with `rsync -aHAX`.
  5. Installs GRUB via guest chroot, automatically falling back to Proxmox host `/usr/sbin/grub-install.real` (GRUB 2.06) when legacy Debian 5–8 chroots fail or lack `part_msdos`.
  6. Destroys the temporary `migsrc` clone **before** running `qm rescan` so no dangling `unused0` disk breaks `pvesr`.

---

## 4. Critical Platform Traps

### Predictable NIC Naming (`ens5` vs `ens18`, `eth0` vs `ens18`)
- **Debian 9+ `ens5`/`ens6` guests:** Ganeti puts `net0` at PCI slot `0x5` (`ens5`); Proxmox defaults to `0x12` (`ens18`). `migrate-ganeti-to-pve.sh` auto-pins:
  ```text
  args: -set device.net0.addr=0x5 -set device.net1.addr=0x6
  ```
- **Host-kernel `eth*` guests moving to Debian 9+/12 internal kernels:** Auto-injects `net.ifnames=0 biosdevname=0` into `/etc/default/grub` and `/boot/grub/grub.cfg`.
- **Instant detection:** `verify-migrated-vm.sh` checks `/sys/class/net/tap<vmid>i0/statistics/rx_packets > 0` on the Proxmox host immediately after boot.

### Modern ext4 (`orphan_file`) on Old Ganeti Hosts
- Debian 9 Ganeti nodes cannot mount ext4 filesystems created by Debian 12+ (`orphan_file` feature). When Ganeti LVM inspection fails, `migrate-ganeti-to-pve.sh` falls back to read-only inspection on the Proxmox ZVOL copy (kernel `6.8`). If both fail on a Linux guest, migration aborts rather than guessing.

### Windows `snf-image` Guests
- Preserve all five QEMU hardware attributes so Windows keeps VirtIO storage/NIC drivers and static IP configuration:
  - `ostype` (`wxp` / `win7` / `win8` / `win10`)
  - `machine: pc-i440fx-2.8`
  - `smbios1: uuid=<ganeti-uuid>`
  - `vmgenid: 0` (older Windows lacks the `vmgenid` ACPI driver)
  - `args: -set device.virtio0.addr=0x4 -set device.net0.addr=0x5`
- Verify via `qm monitor` VGA `screendump`, `tap<vmid>i0 rx_packets > 0`, and fresh ARP MAC (Windows Firewall commonly drops ICMP).

### Nested ZFS-on-ZVOL (e.g., Large ZFS Storage VMs)
- **Never** create or import an `ashift=9` (512B) guest ZFS pool directly from the Proxmox host on a `16 KiB` `volblocksize` ZVOL — the host kernel immediately suspends the pool.
- Attach a sparse `virtio-scsi-single` disk (`scsi1`, `iothread=1,discard=on`, host `zfs set compression=off`), boot the target VM in isolated staging mode, create the pool natively inside the guest (`-o ashift=9 -o autoexpand=on -o autotrim=on`), stream base + warm incremental preserving common backup snapshot GUIDs, and cut over with `zfs recv -uF`.

---

## 5. Agentless Proxmox -> OpenZFS Backups (No PBS, No `syncoid`)

- **Linux rsync-to-ZFS ([`pve-zvol-snap-shell.sh`](pve-zvol-snap-shell.sh)):**
  - Resolves VM node & VMID dynamically via `pvesh`, creates a zero-copy ZFS snapshot + disposable read-write clone (`-zamd-mnt`) for clean journal replay, scans all `${LOOP_DEV}p*` partitions to select the largest Linux filesystem (`ext2/3/4/xfs/btrfs` — handles GPT BIOS-boot/EFI, MBR, and raw disks), archives `qm config <vmid>`, and emits `rsync-from` + idempotent cleanup script (`udevadm settle` + retry destroy).
- **Windows / raw ZVOL pure-ZFS ([`pve-zvol-zfs-backup.sh`](pve-zvol-zfs-backup.sh)):**
  - Dynamically locates the VM across `PVE_NODES` via `pvesh`, creates `@<SNAP_PREFIX>YYYY-MM-DD` (replicated to peer node by `pvesr`, so live migrations preserve incrementals), pulls `zfs send -c [-i @common] | zfs recv -uF`, and prunes old snapshots on Proxmox (retaining `PVE_KEEP_SNAPS`, default `2`).
