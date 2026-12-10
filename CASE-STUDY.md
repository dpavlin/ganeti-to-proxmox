# Case Study: Migrating 72 Production VMs from Ganeti to Proxmox VE at FFZG

Over 10+ years, the Faculty of Humanities and Social Sciences, University of Zagreb (**FFZG**) ran production Linux and Windows workloads on **Ganeti** (KVM + DRBD + LVM), documented in earlier talks (*"Ganeti – oblak za po doma"*) and public repositories ([`ffzg/ganeti-salt`](https://github.com/ffzg/ganeti-salt), [`ffzg/gnt-info`](https://github.com/ffzg/gnt-info), [`ffzg/zfs-tools`](https://github.com/ffzg/zfs-tools)).

In December 2026, all **72 production VMs** across both remaining Ganeti clusters were evacuated onto a 3-node **Proxmox VE 8.2.4** cluster (identical Intel Xeon Gold 6130 nodes, local ZFS RAIDZ1 SSD pools, 15-minute `pvesr` ZFS replication) with **zero split-brain**, minimized per-VM downtime, and continuous daily backups on `zamd.ffzg.hr` (without Proxmox Backup Server or `syncoid`).

---

## 1. Scope & Verified Outcome

| Metric | Cluster 1 (Nested Ganeti `lib28`/`lib30`) | Cluster 2 (Physical Ganeti `oscar`) | Combined |
| :--- | :---: | :---: | :---: |
| **VMs Migrated** | `37 / 37` (`34` running, `3` stopped) | `35 / 35` (`34` running, `1` stopped) | **`72 / 72`** |
| **Path-A Host-Kernel Conversions** | `9` (incl. unpartitioned raw ext4) | `10` (incl. `e2fsck` repair & `+3G` expand) | **`19`** |
| **Windows Guests** | `2` (Win2003 R2, Win2012 R2) | `1` (Windows 7) | **`3`** |
| **Post-Migration `pvesr` Health** | `37 / 37` `OK` (`FailCount=0`) | `35 / 35` `OK` (`FailCount=0`) | **`72 / 72` `OK`** |
| **Ganeti Running After Cutover** | `0` (retiring hosts purged: `+3.46 TiB` ZFS) | `0` (physical `r1u28`/`r1u30`/`r1u32` powered off) | **`0`** |
| **Post-Soak Snapshot Prune** | Migration snaps pruned (`~540+ GiB` cluster-wide) | All temporary `@pass1`/`@cutover`/`@pre-grub` cleared | **`0` left** |

---

## 2. Measured Performance Breakthroughs

1. **4-Stripe Sequential ZVOL Reassembly (`blocksync-zvol.py`):**
   - Legacy QEMU `2.8.1` on Debian 9 Ganeti nodes cannot live-migrate RAM to QEMU `9.0`, and single-stream OpenSSH `7.4` (`aes128-gcm`) plateaued at **`121 MiB/s`** on one CPU core.
   - Pushing 4 concurrent SSH stripes from Ganeti into a single sequential ZVOL writer (`recv-sparse-multi`) raised sustained throughput to **`271–302 MiB/s`** over 10 GbE while avoiding random-write ZFS metaslab fragmentation.
   - Multi-threaded 4 MiB SHA-256 delta scans ran at **`~407 MiB/s`**, keeping most Pass-2 cutovers between **`30s` and `4m`**.
2. **1 GbE LACP Microburst Trap (`--streams 1` vs `--streams 4`):**
   - On the physical `oscar` cluster (1 GbE LACP `bond0`, `layer3+4`), 4 parallel TCP streams caused microburst queue drops (**155k TCP retransmits**, collapsing throughput to **`33 MiB/s`**).
   - Switching to **`--streams 1`** hit **`~103 MiB/s`** wire speed with zero retransmits.
3. **CPU Model (`kvm64` vs `x86-64-v2-AES` / `x86-64-v3`):**
   - Default `kvm64` omits AES-NI, bottlenecking single-stream SSH/TLS inside guests at **`~87 MiB/s`** on 100% vCPU.
   - Moving Linux VMs to **`x86-64-v2-AES`** (and compression-heavy `mudrac` to **`x86-64-v3`** with AVX2/BMI2) unlocked full hardware crypto/compression across the homogeneous Xeon Gold 6130 cluster.

---

## 3. Flagship Public Workload Migrations

### `koha.ffzg.hr` (Library ILS — 402,678 Bibliographic Records)
- **Challenge:** High-visibility library production server backed by a dedicated `ssd` LVM VG, MySQL, Zebra, SIP2, LDAP, and NFS backup mounts; required after-hours cutover window with zero cataloguing disruption.
- **Result:** Placed on a distinct node from `koha-dev` and `koha-test` (3-node anti-affinity), **`310s`** total cutover downtime, **`2.75x`** ZFS compression ratio, OPAC/Staff HTTP `200`, Zebra/SIP2/LDAP/NFS verified immediately, and live librarian cataloguing confirmed the next morning.

### `mudrac` (1.5 TB Nested-ZFS Mail Archive & `systemd-nspawn` Container)
- **Challenge:** Source VM carried a `3.2 TB` raw disk containing an `ashift=9`, `zstd-12` ZFS pool (`511 GiB` allocated / `910 GiB` logical, `1.78x` ratio) with years of daily incremental snapshots replicated to `zamd.ffzg.hr`. Re-sending the full dataset to `zamd` would have consumed half a terabyte and broken snapshot continuity.
- **Trap discovered:** Creating or importing an `ashift=9` (512B) guest ZFS pool directly from the Proxmox host on a `16 KiB`-`volblocksize` ZVOL immediately faults/suspends the nested pool on the host kernel (`512B configured, 16384B native`).
- **Solution:** Attached a **`1.5 TB` sparse `virtio-scsi-single` (`scsi1`, `discard=on`, host `compression=off`)** ZVOL, booted the target VM in isolated staging mode (temporary management MAC, service NIC `link_down=1`, container masked), created the native `ashift=9` / `zstd-12` / `autoexpand=on` / `autotrim=on` pool inside the guest kernel, streamed the base snapshot + warm incremental preserving the exact **`@2026-12-08` snapshot GUID**, and cut over with a `1s` final delta (`9.23 MiB` via `zfs recv -uF`).
- **Result:** **`~59s` total downtime**, `0%` pool fragmentation (`33%` cap), future online growth via `qm resize` + `zpool online -e`, automatic host block reclamation via `autotrim=on`, and the next night's `02:25` `zamd` incremental succeeded seamlessly (`455 MiB` written).

### `pauk.ffzg.hr` & `ws1–ws3` (Reverse Proxy + WordPress Fleet)
- **Result:** Spread 1-per-node across the 3-node Proxmox cluster via `pve-place.py` anti-affinity (`pauk` + `ws1`/`ws2`/`ws3`), pinned `ens5`/`ens6` PCI slots (`-set device.net0.addr=0x5 -set device.net1.addr=0x6`), and later demonstrated zero-downtime online expansion (`qm resize +40G` -> `growpart` -> `resize2fs` -> `5.36s` `pvesr` replica resize) when `ws3` hit `100%` disk usage.

### `zamd.ffzg.hr` (Backup Continuity Without PBS or `syncoid`)
- **Linux VMs:** [`pve-zvol-snap-shell.sh`](pve-zvol-snap-shell.sh) plugs straight into `ffzg/zfs-tools`'s existing `rsync-ganeti.sh` (auto-detecting migrated VMs via `pvesh`, mounting a disposable ZFS clone, selecting the largest Linux partition to handle GPT BIOS-boot/EFI VMs, and cleaning up cleanly).
- **Windows ZVOLs:** Replaced `diskrsync` with pure-ZFS [`pve-zvol-zfs-backup.sh`](pve-zvol-zfs-backup.sh) (`pvesh` node lookup -> `@zamd-YYYY-MM-DD` -> `zfs send -c [-i @common]`), reclaiming **`+518 GiB`** on `zamd`. Because `pvesr` replicates custom `@zamd-*` snapshots automatically to the peer Proxmox node, live VM migrations keep daily ZFS incrementals unbroken (verified Day-2 nightly incrementals: `376–609 MiB` in `<2 min`).

---

## 4. Notable Edge Cases Solved Along the Way

- **Unpartitioned raw-ext4 legacy Linux guest (Debian 5):** Cloned ZVOL, wiped raw superblock, created 1 MiB-aligned MBR (`sfdisk`), formatted legacy-compatible ext4 (`-O ^metadata_csum,^orphan_file,^64bit`) preserving UUID/LABEL, synced via `rsync -aHAX`, staged a `3.16` kernel, and installed GRUB `2.06` via Proxmox host `grub-install.real`.
- **Legacy Debian 8 guest missing `part_msdos` in chroot GRUB:** Auto-fell back to Proxmox host `/usr/sbin/grub-install.real`.
- **Corrupt ext4 inodes & 99%-full roots on legacy guests:** Added automatic `e2fsck -f -y` on the disposable Proxmox ZFS clone before `rsync`, plus automatic `+3G` ZVOL expansion when source `/` exceeds `95%` (with `qm rescan` run strictly *after* clone destruction so no `unused0` disk breaks `pvesr`).
- **Legacy Windows Server 2003 & Windows 7 guests:** Preserved `ostype`, `machine=pc-i440fx-2.8`, `smbios1 uuid`, `vmgenid=0`, and original Ganeti PCI slots (`-set device.virtio0.addr=0x4 -set device.net0.addr=0x5`) so `viostor.sys` and `netkvm.sys` kept their exact driver and static IP bindings.
- **19-NIC DNS/DHCP VM:** `qm start` took 44s to create 19 VLAN tap/bridge ports and timed out at 30s; fixed by passing `--timeout 120`.
- **AI-assisted operator workflow:** Every script bug discovered during migration was treated as fatal (`set -euo pipefail`, zero `|| true`), fixed in code, verified with `./test-migration-tools.sh`, committed atomically, and codified into [`AGENTS.md`](AGENTS.md) and [`.agents/skills/proxmox-admin/`](.agents/skills/proxmox-admin/SKILL.md).
