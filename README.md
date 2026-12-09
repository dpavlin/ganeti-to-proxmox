# ganeti-to-proxmox

Low-downtime **Ganeti (KVM + LVM/DRBD) to Proxmox VE (local ZFS + `pvesr`)** migration toolkit and agentless OpenZFS backup helpers.

Built and battle-tested migrating **72 production VMs** across two Ganeti clusters (Debian 5–13, Ubuntu, Windows Server 2003/2012 R2 & Windows 7, unpartitioned host-kernel guests, 19-NIC routers, and a 1.5 TB nested-ZFS mail server) at the Faculty of Humanities and Social Sciences, University of Zagreb (**FFZG**). Continues the open-source FFZG Ganeti/ZFS lineage alongside [`ffzg/zfs-tools`](https://github.com/ffzg/zfs-tools), [`ffzg/gnt-info`](https://github.com/ffzg/gnt-info), and [`ffzg/ganeti-salt`](https://github.com/ffzg/ganeti-salt).

---

## Highlights

- **Zero-dependency 2-pass sequential ZVOL transfer ([`blocksync-zvol.py`](blocksync-zvol.py)):**
  - **Pass 1 (zero downtime):** Streams a read-only Ganeti LVM snapshot over 1–4 parallel SSH stripes into an in-order sequential ZVOL writer (`recv-sparse-multi`), skipping zero blocks and achieving **`271–302 MiB/s`** sustained over 10 GbE with zero ZFS metaslab fragmentation.
  - **Pass 2 (cutover):** Multi-threaded 4 MiB SHA-256 delta sync transfers only dirty blocks after Ganeti shutdown, with end-to-end Merkle root verification.
- **Offline Path-A conversion (host-kernel -> internal GRUB/MBR):** Converts Ganeti host-kernel (`kernel_path`) and unpartitioned raw-ext4 VMs directly on the Proxmox ZVOL copy — leaving the source Ganeti LV untouched as an instant rollback hold. Handles legacy ext4 flags, `e2fsck` repair on disposable clones, `+3G` auto-expand on full roots, `net.ifnames=0` injection, and Proxmox host GRUB 2.06 fallback for old Debian 5–8 guests.
- **Usage-aware placement & anti-affinity ([`pve-place.py`](pve-place.py)):** Scores target nodes by real CPU/RAM/ZFS load (including `pvesr` replica footprints and unconstrained LXC cgroups), allocates deterministic VMID ranges per pool, and enforces 2/3-node anti-affinity groups.
- **Isolated `testboot` + fail-fast verification ([`verify-migrated-vm.sh`](verify-migrated-vm.sh)):** Boots every VM on Proxmox with **`link_down=1`** on all NICs first, verifies guest OS boot on `ttyS0` / VGA `0xb8000` before cutover, then verifies ICMP `0%` loss, exact ARP MAC match, live `tap<vmid>i0` RX packets, `pvesr` `State=OK`, and Ganeti `ADMIN_down`.
- **Agentless Proxmox -> OpenZFS backups (no PBS, no `syncoid`):**
  - [`pve-zvol-snap-shell.sh`](pve-zvol-snap-shell.sh): Zero-copy ZFS clone mount helper for rsync-to-ZFS backups (drop-in companion to [`ffzg/zfs-tools`](https://github.com/ffzg/zfs-tools); handles MBR, GPT BIOS-boot/EFI, and raw disks).
  - [`pve-zvol-zfs-backup.sh`](pve-zvol-zfs-backup.sh): Pure `zfs send -c [-i @common]` incremental ZVOL backup for Windows / non-ext4 guests that tracks live VM migrations across cluster nodes via `pvesh`.
- **AI-assisted ops artifacts:** Includes [`AGENTS.md`](AGENTS.md) (one-VM-at-a-time, fail-fast operator steering rules) and a reusable Proxmox administration skill in [`.agents/skills/proxmox-admin/`](.agents/skills/proxmox-admin/SKILL.md).

---

## Migration Pipeline

| Step | Phase | Downtime | What Happens |
| :---: | :--- | :---: | :--- |
| **1** | **Inspect** (`--dry-run`) | `0` | Reads Ganeti metadata + non-destructive read-only LVM snapshot inspection |
| **2** | **Pass 1** (`--phase pass1`) | `0` | Streams live LVM snapshot via `blocksync-zvol.py` -> sparse Proxmox ZVOL + `@pass1` (+ Path-A GRUB/MBR if host-kernel) |
| **3** | **Isolated Testboot** (`--phase testboot`) | `0` | Boots target VM with **all NICs `link_down=1`**, verifies `ttyS0` / VGA `0xb8000` console, rolls back to `@pass1` |
| **4** | **Cutover** (`--phase cutover`) | `~30s–5m` | Shuts down Ganeti VM (`ADMIN_down`), syncs 4 MiB SHA-256 delta + Merkle check, starts Proxmox VM, enables `pvesr` |
| **5** | **Strict Verify** (`verify-migrated-vm.sh`) | `0` | Enforces `FAIL=0` across 6 gates: ICMP `0%` loss, ARP MAC match, `tap*i0` RX `>0`, `pvesr` `OK`, Ganeti `ADMIN_down` |

---

## Quick Start

1. **Run the local test suite (no cluster required):**
   ```bash
   ./test-migration-tools.sh
   ```

2. **Configure environment for your clusters** (see [`examples/cluster.env.example`](examples/cluster.env.example) and [`examples/placement-config.example.json`](examples/placement-config.example.json)):
   ```bash
   cp examples/cluster.env.example cluster.env
   # edit GANETI_MASTER, PVE_API_HOST, PVE_NODES, PVE_PLACE_CONFIG, etc.
   source cluster.env
   ```

3. **One-time Proxmox pool setup & read-only inventory:**
   ```bash
   ./migrate-ganeti-to-pve.sh --init-pve --pve "$PVE_API_HOST"
   ./inventory-migration.sh --ganeti "$GANETI_MASTER" --pve "$PVE_API_HOST"
   ```

4. **Migrate a VM (one VM at a time, fail-fast):**
   ```bash
   set -euo pipefail
   VM="app.example.org"

   # 1. Non-destructive inspect
   ./migrate-ganeti-to-pve.sh "$VM" --ganeti "$GANETI_MASTER" --pve "$PVE_API_HOST" --dry-run

   # 2. Pass 1 (live LVM snapshot -> sparse PVE ZVOL, zero downtime)
   ./migrate-ganeti-to-pve.sh "$VM" --ganeti "$GANETI_MASTER" --pve "$PVE_API_HOST" --phase pass1 --skip-inspect

   # 3. Isolated testboot (all NICs link_down=1)
   ./migrate-ganeti-to-pve.sh "$VM" --ganeti "$GANETI_MASTER" --pve "$PVE_API_HOST" --phase testboot --skip-inspect
   sleep 25
   ./verify-migrated-vm.sh "$VM" --ganeti "$GANETI_MASTER" --mode testboot
   ./migrate-ganeti-to-pve.sh "$VM" --ganeti "$GANETI_MASTER" --pve "$PVE_API_HOST" --phase testboot-clean --skip-inspect

   # 4. Cutover (Ganeti shutdown -> delta sync -> PVE start + pvesr)
   ./migrate-ganeti-to-pve.sh "$VM" --ganeti "$GANETI_MASTER" --pve "$PVE_API_HOST" --phase cutover --skip-inspect

   # 5. Strict 6-gate post-cutover verification (FAIL=0)
   sleep 18
   ./verify-migrated-vm.sh "$VM" --ganeti "$GANETI_MASTER" --run-pvesr
   ```

---

## Tool Index

| File | Purpose |
| :--- | :--- |
| [`blocksync-zvol.py`](blocksync-zvol.py) | Zero-dependency Python sparse + 4-stripe sequential + 4 MiB SHA-256 delta ZVOL sync with Merkle verification |
| [`migrate-ganeti-to-pve.sh`](migrate-ganeti-to-pve.sh) | End-to-end 2-pass orchestrator (`--dry-run`, `pass1`, `testboot`, `testboot-clean`, `cutover`, `rollback`) + Path-A GRUB/MBR conversion |
| [`pve-place.py`](pve-place.py) | Usage-aware Proxmox node/replica placement & VMID allocator with JSON anti-affinity config |
| [`verify-migrated-vm.sh`](verify-migrated-vm.sh) | Per-VM `--mode before|testboot|after` verifier (console, ICMP `0%`, ARP MAC, `tap*i0` RX, `pvesr`, `ADMIN_down`) |
| [`verify-cluster-migration.sh`](verify-cluster-migration.sh) | Fleet-wide split-brain, `pvesr`, host clone hygiene, and ZFS backup verifier |
| [`inventory-migration.sh`](inventory-migration.sh) | Read-only Ganeti + Proxmox pre-flight inventory collector |
| [`pve-zvol-snap-shell.sh`](pve-zvol-snap-shell.sh) | Zero-copy ZFS clone mount helper for rsync-to-ZFS backups (MBR/GPT/raw, compatible with `ffzg/zfs-tools`) |
| [`pve-zvol-zfs-backup.sh`](pve-zvol-zfs-backup.sh) | Pure ZFS `zfs send -c [-i]` backup for Windows/raw ZVOLs with dynamic `pvesh` node discovery |
| [`lv-insert-part.sh`](lv-insert-part.sh) | Insert 1 MiB MBR partition table onto unpartitioned raw ext4 LVs/ZVOLs + read-only inspect |
| [`migrate-to-kernel.sh`](migrate-to-kernel.sh) | Standalone Ganeti host-kernel -> internal-kernel/GRUB helper (SSH or offline `--chroot`) |
| [`test-migration-tools.sh`](test-migration-tools.sh) | Automated syntax, `blocksync-zvol.py` integrity/tamper, `pve-place.py` invariant, and skill tests |

---

## Documentation

- [**FFZG 72-VM Case Study (`CASE-STUDY.md`)**](CASE-STUDY.md) — Real-world numbers, benchmarks, flagship migrations (`koha.ffzg.hr`, `mudrac`, `pauk`/`ws1–ws3`, `zamd`), and lessons learned.
- [**Technical & Edge-Case Guide (`GANETI-TO-PROXMOX-GUIDE.md`)**](GANETI-TO-PROXMOX-GUIDE.md) — Deep dive into Path-A GRUB conversion, NIC PCI pinning, Windows VirtIO bindings, nested ZFS-on-ZVOL, and ZFS backups.
- [**Host-Kernel Migration Reference (`GANETI-KERNEL-MIGRATION.md`)**](GANETI-KERNEL-MIGRATION.md) & [**Raw-to-Partitioned Conversion (`INSERT-PARTITION.md`)**](INSERT-PARTITION.md).
- [**AI-Agent Steering Rules (`AGENTS.md`)**](AGENTS.md) & [**Proxmox Admin Skill (`.agents/skills/proxmox-admin/`)**](.agents/skills/proxmox-admin/SKILL.md).

---

## License

Licensed under the **GNU General Public License v3.0** — see [`LICENSE`](LICENSE).
