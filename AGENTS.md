# Agent & Operator Steering Instructions

Mandatory workflow rules for running Ganeti -> Proxmox VE migrations with this repository (designed for both human operators and AI coding agents).

## 1. Plan & Commit First
- Draft or update your migration plan before executing cutovers or destructive cleanup (`qm destroy`).
- Test every script modification with `./test-migration-tools.sh` (`FAIL=0`) and commit atomically before using it on production VMs.
- Keep local archives of remote state under `remote/` (gitignored) and **never** commit credentials, SSH keys, or Ganeti `config.data` (contains DRBD/cluster secrets).

## 2. Small Steps — One VM at a Time
- Migrate **one VM per step** (avoid opaque multi-VM cutover loops).
- Report full per-VM verification results (`testboot` console check, cutover downtime, IP, ARP MAC, ports, `tap*i0 rx_packets`, `pvesr`, Ganeti `ADMIN_down`) and wait for operator confirmation before starting the next VM unless explicitly authorized for a named batch.

## 3. Every Error Is Fatal (Fail-Fast)
- Always run migration and verification sequences under `set -euo pipefail`.
- **Never** append `|| true` to `./verify-migrated-vm.sh`, `./migrate-ganeti-to-pve.sh`, or inspection commands.
- Stop immediately on any `[FAIL]` or non-zero exit code, diagnose the root cause on both the live VM and the script, fix + test + commit the script, re-verify the VM to `FAIL=0`, and only then continue.

## 4. Mandatory Per-VM Sequence
```bash
set -euo pipefail
VM="<instance>"
MASTER="${GANETI_MASTER:?set GANETI_MASTER}"
PVE="${PVE_API_HOST:?set PVE_API_HOST}"

# 1. Non-destructive inspect
./migrate-ganeti-to-pve.sh "$VM" --ganeti "$MASTER" --pve "$PVE" --dry-run

# 2. Pass 1 (zero downtime: live LVM snapshot -> sparse PVE ZVOL + @pass1 + Path-A)
./migrate-ganeti-to-pve.sh "$VM" --ganeti "$MASTER" --pve "$PVE" --phase pass1 --skip-inspect

# 3. Isolated testboot (ALL NICs link_down=1) + mandatory console verification
./migrate-ganeti-to-pve.sh "$VM" --ganeti "$MASTER" --pve "$PVE" --phase testboot --skip-inspect
sleep 25
./verify-migrated-vm.sh "$VM" --ganeti "$MASTER" --mode testboot
./migrate-ganeti-to-pve.sh "$VM" --ganeti "$MASTER" --pve "$PVE" --phase testboot-clean --skip-inspect

# 4. Cutover (Ganeti shutdown -> 4 MiB SHA-256 delta sync -> Path-A -> PVE start + pvesr)
./migrate-ganeti-to-pve.sh "$VM" --ganeti "$MASTER" --pve "$PVE" --phase cutover --skip-inspect

# 5. Strict post-cutover verification (all 6 checks must PASS, FAIL=0)
sleep 18
./verify-migrated-vm.sh "$VM" --ganeti "$MASTER" --run-pvesr
```

## 5. Mandatory Verification Gates (`verify-migrated-vm.sh`)
Every running VM must finish with **`FAIL=0`** across all 6 checks:
1. **Isolated `testboot` console (`--mode testboot`):** `status: running` AND guest OS boot output on `ttyS0` or VGA `0xb8000` (`login:`, `EXT[34]-fs`, `systemd`, `syslog`, `Raise network`, `Starting `, `A start job is running`, `Job <unit>/start running`, distro banner). For framebuffer/Windows guests, capture `printf "screendump /tmp/vga-<id>.ppm\nquit\n" | qm monitor <id>` and verify visually before cutover.
2. **ICMP reachability:** Strictly `0% packet loss` (regex `(^|[^0-9])0% packet loss` — never substring-match `100%`).
3. **ARP MAC verification:** Exact Ganeti MAC observed in `--- ARP ---` (never self-match `EXPECTED_MAC=`). Resolve IP via `--ip` -> static `INSPECT_NET_IP` -> MAC-matched ARP -> optional `DHCP_HOST` `dhcpd.leases` -> DNS.
4. **Live guest NIC traffic:** `tap<vmid>i0` `rx_packets > 0` (catches silent `eth0 -> ens18` or `ens5 -> ens18` renames immediately).
5. **Replication:** `pvesr` job `<vmid>-0` `State=OK`, `FailCount=0` after `--run-pvesr` (verify waits up to 20m while an initial sync holds `pvesr.lck`).
6. **Zero split-brain:** Source Ganeti instance is `ADMIN_down` (kept untouched as an instant rollback hold).

## 6. Known Platform Traps (Auto-Handled by Scripts)
- **Debian 9+ `ens5`/`ens6` guests:** Auto-pins `--args '-set device.netN.addr=0x<slot>'`.
- **Host-kernel `eth*` guests:** Auto-injects `net.ifnames=0 biosdevname=0` into GRUB.
- **Modern ext4 (`orphan_file`) on Debian 9 Ganeti hosts:** Falls back to read-only inspection on the Proxmox ZVOL (kernel `6.8`); aborts if both fail.
- **Already-partitioned host-kernel VMs:** Uses `grub-only`, never `partition-and-grub` (`lv-insert-part.sh` checks for actual `${LOOP_DEV}p1`).
- **Legacy chroot GRUB missing `part_msdos`:** Auto-falls back to Proxmox host `grub-install.real`.
- **Corrupt ext4 inodes / full (`>=95%`) roots:** Runs `e2fsck -f -y` on the disposable Proxmox ZFS clone before `rsync`, auto-expands target ZVOL by `+3G`, and runs `qm rescan` strictly *after* destroying temp clones so no `unused0` breaks `pvesr`.
- **1 GbE LACP links (`layer3+4`):** Pass `--streams 1` to avoid 4-stream TCP microburst retransmits.
- **Windows `snf-image` guests:** Match `ostype`, `machine=pc-i440fx-2.8`, `smbios1 uuid`, `vmgenid=0`, and PCI slots (`-set device.virtio0.addr=0x4 -set device.net0.addr=0x5`); verify via VGA `screendump` + ARP MAC.
- **Nested ZFS-on-ZVOL:** Never create/import an `ashift=9` guest ZFS pool directly on a `16K` Proxmox host ZVOL; boot target VM in isolated staging mode and create/receive inside the guest kernel over `scsi1` (`virtio-scsi-single`, `discard=on`, host `compression=off`).
- **CPU model:** Default to `x86-64-v2-AES` (or `x86-64-v3` for crypto/compression-heavy VMs) on homogeneous AES-NI clusters rather than `kvm64`.
