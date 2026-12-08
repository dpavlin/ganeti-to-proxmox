# Ganeti VM Kernel Migration, Proxmox Evacuation & Distribution Upgrade Tooling

This repository provides automated scripts and documentation for:
1. Migrating Ganeti KVM instances (`libng` / `oscar`) to Proxmox VE (`proxmox-cluster`) with minimized downtime, automatic cluster balancing, mandatory isolated `testboot`, strict fail-fast verification, and continuous `zamd` rsync-to-ZFS backups.
2. Migrating Ganeti KVM instances from legacy host-provided kernels to self-contained internal kernels with GRUB bootloaders.
3. Executing verified multi-stage Debian distribution upgrades.

> **Operator & Agent Steering Rules:** See [`AGENTS.md`](AGENTS.md) and [`OSCAR-TO-PROXMOX-PLAN.md`](OSCAR-TO-PROXMOX-PLAN.md) for the mandatory one-VM-at-a-time, fail-fast (`set -euo pipefail`, no `|| true`), isolated-`testboot` + console verification workflow.

---

## Tooling Inventory

| Script | Purpose | Execution Context |
| :--- | :--- | :--- |
| [`migrate-ganeti-to-pve.sh`](migrate-ganeti-to-pve.sh) | End-to-end 2-pass Ganeti &rarr; Proxmox VE VM migration orchestrator (1x/4x-SSH ZVOL push, Path-A GRUB/e2fsck/auto-expand, PCI slot pinning, `pvesr`, rollback) | Workstation |
| [`verify-migrated-vm.sh`](verify-migrated-vm.sh) | Strict fail-fast per-VM verifier (`testboot` console/VGA, ICMP `0%` loss, ARP MAC, `tap*i0 rx_packets > 0`, `pvesr`, zero split-brain) | Workstation |
| [`verify-cluster-migration.sh`](verify-cluster-migration.sh) | Cluster-wide post-migration audit across Proxmox nodes, `pvesr`, and Ganeti rollback holds | Workstation |
| [`pve-place.py`](pve-place.py) | Usage-aware automatic Proxmox node/replica placement & VMID allocator (`infosl`/`library`/`archive`/`dept`, LXC-aware, anti-affinity) | Workstation |
| [`blocksync-zvol.py`](blocksync-zvol.py) | Zero-dependency Python 3.5+ pipelined 1- or 4-stripe sequential ZVOL streamer & 4-worker SHA-256 delta sync | Ganeti / PVE nodes |
| [`inventory-migration.sh`](inventory-migration.sh) | Read-only Ganeti + Proxmox + LVM snapshot inventory collector (`remote/migration-inventory/`) | Workstation |
| [`pve-zvol-snap-shell.sh`](pve-zvol-snap-shell.sh) | Proxmox ZFS-clone backup mount helper compatible with `zamd:/srv/zfs-tools/rsync-ganeti.sh` (Linux VMs) | `zamd` backup server |
| [`pve-zvol-zfs-backup.sh`](pve-zvol-zfs-backup.sh) | Pure ZFS-native incremental ZVOL backup (`pvesh` dynamic node lookup + `@zamd-YYYY-MM-DD` + `zfs send -c -i` -> `zamd/pve-zvol/*`, Windows VMs) | `zamd` backup server |
| [`safeq-cashdesk-logout.py`](safeq-cashdesk-logout.py) | SafeQ 6 web UI helper to inspect/logout stuck cashdesk (`blagajna`) sessions (`--list`, `--logout`, `.git/safeq` fallback) | Workstation |
| [`test-migration-tools.sh`](test-migration-tools.sh) | Local automated regression test suite (`blocksync-zvol.py`, `pve-place.py`, `safeq-cashdesk-logout.py`, script syntax) | Workstation |
| [`migrate-to-kernel.sh`](migrate-to-kernel.sh) | End-to-end Ganeti VM migration orchestrator from host kernel to internal kernel | Cluster master / Workstation |
| [`lv-insert-part.sh`](file:///home/dpavlin/ganeti/lv-insert-part.sh) | Injects MBR partition table into unpartitioned ext4 logical volumes at a 1 MiB offset | Ganeti Primary Node (LVM LV host) |
| [`test-ovpn-services.sh`](file:///home/dpavlin/ganeti/test-ovpn-services.sh) | 32-point non-destructive test suite verifying OpenVPN services, networking, NAT, and backends | Target instance or Workstation |
| [`upgrade-ovpn.sh`](file:///home/dpavlin/ganeti/upgrade-ovpn.sh) | Multi-stage Debian distribution upgrade (Debian 9 Stretch &rarr; 10 Buster &rarr; 11 Bullseye &rarr; 12 Bookworm &rarr; 13 Trixie) | Cluster master / Workstation |
| [`test-dot1x-services.sh`](file:///home/dpavlin/ganeti/test-dot1x-services.sh) | 30-point diagnostic test suite verifying FreeRADIUS, edge network interfaces, and live proxy authentication | Target instance or Workstation |
| [`upgrade-dot1x.sh`](file:///home/dpavlin/ganeti/upgrade-dot1x.sh) | 6-stage distribution upgrade orchestrator for `dot1x` (Wheezy 7 &rarr; Jessie 8 &rarr; Stretch 9 &rarr; Buster 10 &rarr; Bullseye 11 &rarr; Bookworm 12 &rarr; Trixie 13) | Cluster master / Workstation |

---

## Architectural Background

### 1. The Host Kernel Problem
Historically, Ganeti KVM instances at FFZG were launched using host-provided kernels specified via hypervisor parameters:
```bash
kernel_path: /boot/vmlinuz-3.16.0-5-amd64
initrd_path: /boot/initrd.img-3.16.0-5-amd64
root_path: /dev/vda
```
In this configuration:
- The VM disk (`/dev/vda`) contains a raw ext4 filesystem starting at byte 0, without a partition table (no MBR or GPT).
- VMs cannot upgrade their own kernels, install out-of-tree kernel modules, or boot modern systemd kernels independently.
- Updating cluster node kernels risks incompatibility with legacy guest userlands.

### 2. The Partition Injection Solution
Standard partition tools (`fdisk`, `parted`) cannot simply add an MBR partition to an existing filesystem starting at byte 0 without shifting or destroying filesystem structures. 

The [`lv-insert-part.sh`](file:///home/dpavlin/ganeti/lv-insert-part.sh) script solves this by:
1. Writing an MBR partition table with an entry starting at sector 2048 (1 MiB offset) spanning the remaining disk space.
2. Preserving the exact filesystem UUID and volume label.
3. Invoking `mkfs.ext4 -S -E offset=1048576 -U <UUID> -L <LABEL> <DEV>` to rewrite ext4 superblocks and group descriptor tables at the 1 MiB offset, without zeroing data blocks or inode tables.
4. Updating guest `/etc/fstab` to reference `/dev/vda1` (or filesystem UUID).
5. Installing `grub-pc` into the 1 MiB MBR gap.

---

## Quick Start Workflows

### A. Migrating a Ganeti VM to Internal Kernel

```bash
# Non-destructive dry-run: inspects live VM via temporary read-only LVM snapshot
# (no VM downtime, no guest SSH needed; checks packages, GRUB, fstab, QEMU cpu_type, serial_speed)
./migrate-to-kernel.sh <instance-name> --dry-run

# Standard migration (with root SSH access to the VM)
./migrate-to-kernel.sh <instance-name>

# Offline chroot migration (NO account/SSH on target VM required;
# requires grub-pc, grub-pc-bin, and linux-image-* already installed in guest)
./migrate-to-kernel.sh <instance-name> --chroot
```

Low-level primary-node script ([`lv-insert-part.sh`](file:///home/dpavlin/ganeti/lv-insert-part.sh)) flags:
- `--dry-run [--snap-size 2G]`: read-only LVM snapshot inspection of the target LV.
- `--install-grub`: after partitioning, attaches LV via `losetup -P`, runs `grub-install --target=i386-pc` and `update-grub` inside chroot, and verifies `core.img` + `insmod part_msdos`.
- `--grub-only`: runs chroot GRUB installation only on an already-partitioned LV.

For manual step-by-step instructions or troubleshooting, refer to [`GANETI-KERNEL-MIGRATION.md`](file:///home/dpavlin/ganeti/GANETI-KERNEL-MIGRATION.md).

### B. Running the Diagnostic Test Suite

The test suite checks 32 distinct system components across 9 diagnostic categories:

```bash
# Run tests directly on the instance:
./test-ovpn-services.sh

# Or run remotely over SSH:
./test-ovpn-services.sh ovpn
```

Verification categories:
1. **Systemd Services**: `openvpn@*`, `openvpn2influx`, `nginx`, `netfilter-persistent`, `ssh`
2. **Network Interfaces**: `tun0` (LDAP), `tun1` (Guest), `eth0` (Primary), `eth0:0`/`eth0:1` (SNAT pools), `eth2` (Internal)
3. **Listening Sockets**: UDP 11941, UDP 11943, TCP 80, TCP 443
4. **Kernel Routing**: `net.ipv4.ip_forward = 1`
5. **IPTables & NAT**: Forwarding rules and SNAT mappings
6. **Backend Connectivity**: LDAPS (`ldap.ffzg.hr:636`), InfluxDB (`influx.ffzg.hr:8086`), ICMP default gateway
7. **Nginx Web Profiles**: HTTPS client `.ovpn` configuration downloads
8. **Authentication Modules**: `openvpn-auth-ldap.so`, `openvpn-auth-file.pl`, `Apache::Htpasswd` execution
9. **Active Sessions**: Connection counts and log parsing

### C. Upgrading Debian Distributions

To upgrade an instance across Debian releases while maintaining disk headroom (e.g., 5.0 GB disk constraint):

```bash
# Run full staged upgrade (Stretch -> Buster -> Bullseye -> Bookworm -> Trixie):
./upgrade-ovpn.sh all

# Or run individual stages sequentially:
./upgrade-ovpn.sh 1    # Stretch (9) -> Buster (10)
./upgrade-ovpn.sh 2    # Buster (10) -> Bullseye (11)
./upgrade-ovpn.sh 3    # Bullseye (11) -> Bookworm (12)
./upgrade-ovpn.sh 4    # Bookworm (12) -> Trixie (13)
```

Each stage automatically runs `./test-ovpn-services.sh` after rebooting into the new kernel before progressing.

### D. Migrating a Ganeti VM to Proxmox VE

```bash
# Preview cluster-wide placement & projected post-migration balance
./pve-place.py --pve-host r1u36 --plan-all remote/migration-inventory/ganeti-lib30/instances-table.txt

# Non-destructive dry-run for a target instance
./migrate-ganeti-to-pve.sh <instance-fqdn> --dry-run --debug

# Zero-downtime Pass 1 (4x-SSH sequential ZVOL push + @pass1 + Path-A GRUB if needed)
./migrate-ganeti-to-pve.sh <instance-fqdn> --phase pass1 --debug

# Zero-downtime isolated boot test (all NICs link_down=1)
./migrate-ganeti-to-pve.sh <instance-fqdn> --phase testboot --skip-inspect
./migrate-ganeti-to-pve.sh <instance-fqdn> --phase testboot-clean --skip-inspect

# Minimized-downtime cutover (shutdown -> 4 MiB SHA-256 delta -> start PVE + pvesr)
./migrate-ganeti-to-pve.sh <instance-fqdn> --phase cutover --skip-inspect --debug

# Local automated regression suite
./test-migration-tools.sh
```

For full architecture, VLAN rules (`br0002 -> tag=1`), Path-A GRUB handling, rollback, and `zamd` rsync-to-ZFS backup integration, see [`GANETI-TO-PROXMOX-GUIDE.md`](GANETI-TO-PROXMOX-GUIDE.md).

---

## Documentation Index

- [`AGENTS.md`](AGENTS.md): Mandatory operator & agent steering rules (1-VM fail-fast workflow, isolated `testboot`, strict verification gates, auto-handled platform traps).
- [`OSCAR-TO-PROXMOX-PLAN.md`](OSCAR-TO-PROXMOX-PLAN.md): Active `oscar.gnt.ffzg.hr` &rarr; `proxmox-cluster` migration plan, live execution tracker (Waves 0–4), and `mudrac2` ZFS shrink runbook.
- [`GANETI-TO-PROXMOX-GUIDE.md`](GANETI-TO-PROXMOX-GUIDE.md): Operational runbook and architecture reference for Ganeti &rarr; Proxmox VE evacuation and `zamd` rsync-to-ZFS backups.
- [`GANETI-TO-PROXMOX-PLAN.md`](GANETI-TO-PROXMOX-PLAN.md): Completed `libng` migration plan, cluster inventory analysis, VMID/pool/tag conventions, placement model, and 5-wave roadmap.
- [`GANETI-KERNEL-MIGRATION.md`](GANETI-KERNEL-MIGRATION.md): Deep-dive technical guide for partition insertion, DRBD unbinding/rebinding, and GRUB setup.
- [`OVPN-UPGRADE-GUIDE.md`](OVPN-UPGRADE-GUIDE.md): Staged distribution upgrade procedures, repository configurations, Perl/LDAP authentication changes, and disk space management.
- [`DOT1X-UPGRADE-PLAN.md`](DOT1X-UPGRADE-PLAN.md): Edge 802.1X RADIUS operational guide, maintenance constraints, and staged upgrade roadmap.
- [`remote/`](remote/): Archived infrastructure state, configuration backups, and post-migration/post-upgrade verification captures.
