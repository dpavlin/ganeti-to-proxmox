# Agent & Operator Steering Instructions (`/home/dpavlin/ganeti`)

Mandatory workflow rules for Ganeti -> Proxmox VE migrations and helper scripts in this repository. Follow these in every session without waiting for the operator to repeat them.

## 1. Plan & Commit First
- Always draft or update the migration plan (`OSCAR-TO-PROXMOX-PLAN.md`, etc.) and commit it cleanly **before** executing migrations or destructive cleanup (`qm destroy`, cutovers).
- Test every script modification with `./test-migration-tools.sh` (`FAIL=0`) and commit atomically before using it on production VMs.
- Keep local archives of remote state under `remote/`, but **never** commit credentials or secrets (`.git/safeq`, Ganeti `config.data` with DRBD/cluster secrets).

## 2. Small Steps — One VM at a Time
- Migrate **one VM per step** (do not launch opaque multi-VM cutover loops).
- Report the full per-VM verification results (`testboot` console check, cutover downtime, IP, ARP MAC, ports, `tap*i0 rx_packets`, `pvesr`, Ganeti `ADMIN_down`) and wait for operator confirmation before starting the next VM unless explicitly authorized to run a named mini-batch.

## 3. Every Error Is Fatal (Fail-Fast)
- Always run migration and verification sequences under `set -euo pipefail`.
- **Never** append `|| true` to `./verify-migrated-vm.sh`, `./migrate-ganeti-to-pve.sh`, or inspection commands.
- Stop immediately on any `[FAIL]` or non-zero exit code, diagnose the root cause on both the live VM and the script, fix + test + commit the script, re-verify the VM to `FAIL=0`, and only then continue.

## 4. Mandatory Per-VM Sequence
For every running VM (internal-kernel or Path-A host-kernel):

```bash
set -euo pipefail
VM="<instance>"
MASTER="r1u32"   # oscar master

# 1. Inspect (dry-run) if not already cached in remote/migrations/<short>/lvm-inspect-disk0.txt
./migrate-ganeti-to-pve.sh "$VM" --ganeti "$MASTER" --dry-run

# 2. Pass 1 (zero downtime: live LVM snapshot -> sparse PVE ZVOL + @pass1 + PVE ZVOL fallback inspect + Path-A)
./migrate-ganeti-to-pve.sh "$VM" --ganeti "$MASTER" --phase pass1 --skip-inspect

# 3. Isolated testboot (ALL NICs link_down=1) + mandatory console verification (ttyS0 / VGA 0xb8000)
./migrate-ganeti-to-pve.sh "$VM" --ganeti "$MASTER" --phase testboot --skip-inspect
sleep 25
./verify-migrated-vm.sh "$VM" --ganeti "$MASTER" --mode testboot
./migrate-ganeti-to-pve.sh "$VM" --ganeti "$MASTER" --phase testboot-clean --skip-inspect

# 4. Cutover (Ganeti shutdown -> 4 MiB SHA-256 delta sync -> Path-A -> PVE start + pvesr)
./migrate-ganeti-to-pve.sh "$VM" --ganeti "$MASTER" --phase cutover --skip-inspect

# 5. Strict post-cutover verification (all 6 checks must PASS, FAIL=0)
sleep 18
./verify-migrated-vm.sh "$VM" --ganeti "$MASTER" --run-pvesr
```

## 5. Mandatory Verification Gates (`verify-migrated-vm.sh`)
Every running VM must finish with **`FAIL=0`** across all checks:
1. **Isolated `testboot` console (`--mode testboot`):** `status: running` AND guest OS boot output on `ttyS0` or VGA `0xb8000` (`login:`, `EXT[34]-fs`, `systemd`, `syslog`, `Raise network`, `Starting `, `A start job is running`, `Job <unit>/start running`, `Debian GNU/Linux`). For framebuffer-only guests (`bochs_drm`), capture `printf "screendump /tmp/vga-<id>.ppm\nquit\n" | qm monitor <id>` and verify visually before cutover.
2. **ICMP reachability:** Strictly `0% packet loss` (regex `(^|[^0-9])0% packet loss` — never substring-match `100%`).
3. **ARP MAC verification:** Exact Ganeti MAC observed in `--- ARP ---` (never self-match `EXPECTED_MAC=`). IP resolution priority: `--ip` -> static `INSPECT_NET_IP` -> MAC lookup in `r1u34`/`deenes` ARP -> `deenes:/var/lib/dhcp/dhcpd.leases` by MAC -> `<vm>.dhcp.ffzg.hr` -> `<vm>` -> `<vm>.ffzg.hr`. (For multi-NIC VMs where `eth0` is DHCP and `eth1` is static RFC1918, pass `--ip <eth0-ip>` explicitly.)
4. **Live guest NIC traffic:** `tap<vmid>i0` `rx_packets > 0` (catches silent `eth0 -> ens18` or `ens5 -> ens18` renames immediately).
5. **Replication:** `pvesr` job `<vmid>-0` `State=OK`, `FailCount=0` after `--run-pvesr` (verify waits up to 20 min while a large initial sync is `SYNCING` and holds `pvesr.lck`).
6. **Zero split-brain:** Source Ganeti instance is `ADMIN_down` (kept untouched as instant rollback hold).

## 6. Known Platform Traps (Auto-Handled by Scripts)
- **Debian 9+ `ens5`/`ens6` guests (`INSPECT_NET_IFACES=ens<4..9>`):** Ganeti puts `net0` at PCI `0x5` (`ens5`); Proxmox defaults to `0x12` (`ens18`). `migrate-ganeti-to-pve.sh` auto-pins `--args '-set device.netN.addr=0x<slot>'`.
- **Host-kernel -> internal-kernel `eth0`/`eth1` guests (`INSPECT_NET_IFACES=eth*`):** Debian 9+/12 kernels rename `eth0 -> ens18` unless GRUB passes `net.ifnames=0 biosdevname=0`. `install_grub_on_mnt()` auto-injects `net.ifnames=0 biosdevname=0` into `/etc/default/grub` and `/boot/grub/grub.cfg`.
- **Modern ext4 (`orphan_file`) on Debian 9 Ganeti hosts:** If LVM snapshot mount fails on Debian 9 (`r1u28`/`r1u30`/`r1u32`), `phase_pass1` runs read-only inspection on the Proxmox ZVOL (kernel `6.8`). If both fail on a Linux guest, the script aborts (`die`) rather than proceeding blindly.
- **Already-partitioned host-kernel VMs (`partitioned:dos` + `kernel_path` set):** Uses `grub-only`, never `partition-and-grub`. `lv-insert-part.sh` only reports `partitioned:*` when `${LOOP_DEV}p1` actually exists (ignoring stray `0x55aa` boot signatures on raw ext4).
- **Debian 8 chroot GRUB missing `part_msdos` (`odin.ffzg.hr`):** `install_grub_on_mnt()` auto-falls back to Proxmox host `grub-install.real` (GRUB 2.06) when guest chroot `grub-install`/`update-grub` fails to embed `part_msdos`.
- **Corrupt inodes on legacy ext4 (`webmail2`):** Path-A `partition-and-grub` runs `e2fsck -f -y` on the disposable Proxmox ZFS clone (`migsrc`) before `rsync` (fatal on exit `>=4`), repairing corrupt inodes safely without touching the Ganeti source.
- **Full (`>=95%`) source root filesystem (`static`):** Path-A `partition-and-grub` auto-expands the target ZVOL by `+3G` and runs `qm rescan` *after* destroying the `migsrc` clone so no dangling `unused0` disk breaks `pvesr`.
- **`oscar` 1GbE LACP (`bond0`, `layer3+4`):** Auto-defaults to `--streams 1` (`~103 MiB/s` line rate vs `33 MiB/s` / 155k TCP retransmits at 4 streams).
- **Windows `snf-image` guests (`kappa.ffzg.hr`, `safeq`):** Inspect live Ganeti QEMU cmdline and match `ostype` (`win7`/`wxp`), `machine=pc-i440fx-2.8`, `smbios1 uuid=<ganeti-uuid>`, `vmgenid=0`, `localtime=0`, and PCI slots (`-set device.virtio0.addr=0x4 -set device.net0.addr=0x5`) before `testboot` so Windows preserves VirtIO driver bindings and static IP; verify via VGA `screendump` and fresh ARP MAC (Windows Firewall may drop ICMP).
- **Nested ZFS-on-ZVOL (`mudrac2`):** Never create/import an `ashift=9` guest ZFS pool directly on a Proxmox host ZVOL (`16K` native `volblocksize` suspends the nested pool on the host kernel). Boot the target VM in isolated staging mode (temp MAC on management NIC, service NICs `link_down=1`, containers masked) and create/receive inside the guest's own kernel via `scsi1` (`virtio-scsi-single`, `discard=on`, host `compression=off`).
- **3-node anti-affinity (`pve-place.py`):** Include existing Proxmox counterparts (`ws1.net.ffzg.hr` in `web-ws`, `koha-test` in `koha`) so multi-node stacks stay strictly 1-per-node.
- **CPU model (`x86-64-v2-AES` / `x86-64-v3`, not `kvm64`):** All three Proxmox nodes (`r1u34`, `r1u36`, `r1u38`) have identical `Intel Xeon Gold 6130` CPUs (`aes`, `sse4_2`, `avx`, `avx2`). Generic `kvm64` omits AES-NI (capping single-stream SSH/TLS at `~87 MiB/s` on 100% CPU). `migrate-ganeti-to-pve.sh` defaults to `x86-64-v2-AES`; use `x86-64-v3` for compression/crypto-heavy Linux VMs (`mudrac2`).
- **Pool discipline:** `infosl` (`200–299`) strictly for supporting infrastructure services; `library` (`300–399`) for library/Koha; `archive` (`400–499`) for `ADMIN_down`; `dept` (`500–599`) for departmental/application VMs (including `isvu-potvrde`, `faust`).
