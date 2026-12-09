---
name: proxmox-admin
description: >-
  Administer a 3-node Proxmox VE cluster with local ZFS storage, `pvesr`
  replication, agentless OpenZFS backups (`pve-zvol-snap-shell.sh` and
  `pve-zvol-zfs-backup.sh`), VM sizing, online disk expansion, live migration,
  and console debugging. Use whenever inspecting, provisioning, resizing,
  migrating, troubleshooting, or backing up Proxmox VMs/LXCs.
---

# Proxmox VE + Local ZFS Administration

Operational runbook for managing a multi-node Proxmox VE 8.x / QEMU 9.x cluster with local ZFS RAIDZ1 SSD pools and `pvesr` replication. Follow fail-fast discipline (`set -euo pipefail`; never mask verification failures with `|| true`).

## 1. Cluster Baseline & Conventions

- **Nodes:** Homogeneous Proxmox VE nodes (e.g., `pve1`, `pve2`, `pve3`) accessed via `ssh root@<node>`.
- **Storage:** Local `zfs` pool per node (`compression=zstd`, `sparse 1`, `volblocksize=16K`) + `pvesr` (`*/15`) asynchronous ZFS replication across distinct node pairs.
- **Networking:** VLAN-aware `vmbr0` (`2–4094`, PVID `1` untagged for the default/public bridge).
- **Pools & VMID Ranges (recommended):**
  - `100–199`: native PVE | `200–299`: core infra | `300–399`: services | `400–499`: `archive` (`stopped`) | `500–599`: departmental/application VMs.
- **Anti-Affinity:** Keep paired critical workloads (DNS, Auth, web tiers, mail/DB clusters) on distinct physical nodes when placing (`pve-place.py --config <json>`) or live-migrating.

## 2. Standard VM Defaults

- **CPU model:** Use **`x86-64-v2-AES`** for Linux VMs and **`x86-64-v3`** for compression/crypto-heavy Linux VMs on AVX2-capable homogeneous clusters. Avoid `kvm64` (omits AES-NI and caps single-stream SSH/TLS at `~87 MiB/s`).
- **Disks:** `virtio0` (`iothread=1,discard=on`) for standard guests; `virtio-scsi-single` (`scsi1`, `iothread=1,discard=on`, host ZVOL `compression=off`) for nested-ZFS guests.
- **Special guest flags:**
  - Debian 8 (`3.16`) with `>4 GiB` RAM: set `balloon: 0` (prevents `virtio_balloon` `Bad page state`).
  - High-NIC VMs (10+ NICs): start with `qm start <vmid> --timeout 120`.
  - Legacy Windows guests: preserve `ostype`, `machine=pc-i440fx-2.8`, `smbios1 uuid`, `vmgenid=0`, `localtime`, and PCI slot args (`-set device.virtio0.addr=0x4 -set device.net0.addr=0x5`).

## 3. Core Day-2 Workflows

### A. Cluster Health & Replication Sweep
```bash
set -euo pipefail
for n in pve1 pve2 pve3; do
  echo "=== $n ==="
  ssh root@$n 'zpool list -H -o name,size,alloc,free,cap,health zfs; pvesr status | awk "NR>1 && (\$7!=0 || \$8!=\"OK\")"'
done
```
- **CLI flag quirk:** `pvesr run --id <vmid>-0` uses `--id`, while `pvesr status --guest <vmid>` uses `--guest`.
- **Lock contention:** If a large initial sync holds `/var/lock/pvesr.lck` (`State=SYNCING`), wait for it to finish rather than forcing concurrent runs.
- **Dangling disks break `pvesr`:** Never leave `unused0` disks in `qm config <vmid>` (e.g., from running `qm rescan` before destroying temporary ZFS clones).

### B. Zero-Downtime Online Disk Expansion
1. **Standard Linux ext4 guest:**
   ```bash
   set -euo pipefail
   ssh root@<node> "qm resize <vmid> virtio0 +40G"
   ssh root@<guest> "growpart /dev/vda 1 && resize2fs /dev/vda1 && df -h /"
   ssh root@<node> "pvesr run --id <vmid>-0 && pvesr status --guest <vmid>"
   ssh root@<replica> "zfs list -o name,used,refer,volsize zfs/vm-<vmid>-disk-0"
   ```
2. **Nested ZFS guest (`scsi1`):**
   ```bash
   ssh root@<node> "qm resize <vmid> scsi1 +500G"
   ssh root@<guest> "zpool online -e <pool> /dev/sda && zpool list <pool>"
   ```

### C. Safe Live Migration & Decommissioning
- **Live migrate:** Check anti-affinity and replica target first, then run `qm migrate <vmid> <target> --online`. Verify `pvesr status --guest <vmid>` afterward (Proxmox flips replication direction automatically).
- **Destroy retired VM:** Archive `qm config <vmid>` first, remove `pvesr` jobs if needed, then run:
  ```bash
  qm destroy <vmid> --purge --destroy-unreferenced-disks 1
  ```

### D. Isolated Boot Testing & Console Inspection
- Before booting any cloned/staged/repaired VM, set **`link_down=1`** on every NIC (`net0..N`).
- **Serial console:** `qm terminal <vmid>` (or check `ttyS0` / VGA text buffer `0xb8000`).
- **Framebuffer / Windows guests (`bochs_drm`, Win7/Win2003):** Capture VGA screendump without interrupting the guest:
  ```bash
  printf "screendump /tmp/vga-<vmid>.ppm\nquit\n" | qm monitor <vmid>
  ```
- **Live NIC sanity check on host:** Confirm `/sys/class/net/tap<vmid>i0/statistics/rx_packets` is `> 0`. Zero RX packets on a booted VM almost always means a guest interface rename (`eth0 -> ens18` or `ens5 -> ens18`).

### E. Agentless OpenZFS Backups (No PBS, No `syncoid`)
- **Linux VMs (`pve-zvol-snap-shell.sh`):** Dynamically resolves VM node via `pvesh`, creates zero-copy ZFS snap + disposable `-zamd-mnt` clone, selects largest Linux partition (MBR, GPT BIOS-boot/EFI, or raw), archives `qm config <vmid>`, and cleans up with `udevadm settle` + retry.
- **Windows / raw ZVOLs (`pve-zvol-zfs-backup.sh`):** Dynamically finds the VM's current node via `pvesh`, creates `@<prefix>YYYY-MM-DD` (replicated to peer by `pvesr` so live migration keeps incrementals unbroken), pulls `zfs send -c [-i @common]`, and retains the newest `PVE_KEEP_SNAPS` (default `2`) on Proxmox.
- **Hygiene audit (verify zero leaked clones/snaps):**
  ```bash
  for n in pve1 pve2 pve3; do
    ssh root@$n 'zfs list -t all -o name | grep -E "zamd-mnt|zamd-backup" || echo CLEAN'
  done
  ```

## 4. Deep-Dive References

Read [references/traps-and-runbooks.md](./references/traps-and-runbooks.md) when debugging NIC renames, nested ZFS-on-ZVOL, Windows VirtIO/PCI bindings, offline ZVOL `e2fsck`/GRUB repairs, or strict post-change network verification.
