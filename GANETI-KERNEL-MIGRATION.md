# Ganeti VM Kernel Migration: Host Kernel to Internal GRUB

This guide details the technical procedures for migrating Ganeti KVM virtual machines from host-provided kernels to internal, self-contained kernels booted via GRUB in an MBR partition.

---

## 1. Architectural Problem & Solution

### Problem
Historically, Ganeti instances were created with unpartitioned disks (`/dev/vda` formatted directly as `ext4` from byte 0). The host KVM hypervisor passed kernel, initrd, and root path directly:
- `kernel_path: /boot/vmlinuz-3.16.0-5-amd64`
- `initrd_path: /boot/initrd.img-3.16.0-5-amd64`
- `root_path: /dev/vda`

Under this architecture:
1. Guest operating systems cannot update their kernels or boot into newly installed distribution kernels.
2. Kernel module loading fails if guest `/lib/modules/<version>` does not match host kernel version.
3. Distribution upgrades (e.g., Debian 9 &rarr; 10 &rarr; 11 &rarr; 12) stall because modern systemd releases require newer kernel features (cgroups v2, timerfd, modern epoll).

### Solution: Partition Injection
To transition to an internal GRUB bootloader, the disk must have:
1. An MBR partition table and a 1 MiB gap (sectors 0 to 2047) for the GRUB stage 1.5/2 bootloader (`core.img`).
2. A partition entry starting at sector 2048 (byte offset `1,048,576`) spanning the remainder of the volume.
3. The existing `ext4` filesystem superblocks and group descriptor tables re-aligned to start at byte offset `1,048,576` while preserving all inode tables and data blocks.

---

## 2. Low-Level Partition Injection Technique

The low-level mechanics are implemented in [`lv-insert-part.sh`](file:///home/dpavlin/ganeti/lv-insert-part.sh).

### Step 1: Wipe the MBR Gap
Clear the first 1 MiB (2048 sectors &times; 512 bytes):
```bash
dd if=/dev/zero of="$DEV" bs=512 count=2048 conv=notrunc
```

### Step 2: Write MBR Partition Table
Using `sfdisk`, write an MBR partition entry starting at sector 2048:
```bash
echo '2048,,L,*' | sfdisk "$DEV"
```
Verification with `fdisk -l "$DEV"` confirms:
- Disk identifier: MBR
- Device: `${DEV}1` (or partition 1)
- Start sector: `2048`
- Type: `83 Linux (bootable)`

### Step 3: Extract Existing Filesystem UUID and Label
Before rewriting superblocks, extract the filesystem UUID and volume label:
```bash
UUID=$(dumpe2fs -h "$DEV" 2>/dev/null | grep 'Filesystem UUID:' | awk '{print $3}')
LABEL=$(dumpe2fs -h "$DEV" 2>/dev/null | grep 'Filesystem volume name:' | awk '{print $4}')
```

### Step 4: Re-align ext4 Metadata without Data Loss (`mkfs.ext4 -S`)
Run `mkfs.ext4` with the `-S` flag:
```bash
mkfs.ext4 -S -E offset=1048576 -U "$UUID" -L "$LABEL" "$DEV"
```
> [!IMPORTANT]
> The `-S` flag writes **only** the superblock and group descriptor tables. It does **not** touch or zero inode tables or data blocks. By specifying `-E offset=1048576`, the metadata structures are placed at the 1 MiB offset expected by partition 1 (`/dev/vda1`), leaving existing file contents intact.

### Step 5: Adjust `/etc/fstab`
Mount the newly aligned partition using `kpartx` or a loop device with offset:
```bash
kpartx -av "$DEV"
# or
mount -o loop,offset=1048576 "$DEV" /mnt
```
Update `/mnt/etc/fstab` to point the root mount to `/dev/vda1` or `UUID=<UUID>`:
```bash
sed -i -E 's#^(/dev/vda)([[:space:]]+)#\11\2#' /mnt/etc/fstab
```
Unmount and synchronize disks:
```bash
umount /mnt
kpartx -d "$DEV"
sync
```

---

## 3. End-to-End Migration Procedure

The entire workflow is automated via [`migrate-to-kernel.sh`](file:///home/dpavlin/ganeti/migrate-to-kernel.sh). Below is the operational sequence:

```mermaid
flowchart TD
    A["1. Query Instance Info<br/>(gnt-instance info)"] --> B["2. Detach DRBD<br/>(modify -t plain)"]
    B --> C["3. Stop Instance<br/>(gnt-instance stop)"]
    C --> D["4. Run lv-insert-part.sh<br/>on Primary Node LV"]
    D --> E["5. Set root_path=/dev/vda1<br/>(gnt-instance modify)"]
    E --> F["6. Start Instance with Host Kernel<br/>(gnt-instance start)"]
    F --> G["7. Install linux-image & grub-pc<br/>via SSH inside VM"]
    G --> H["8. Clear kernel_path & initrd_path<br/>(gnt-instance modify)"]
    H --> I["9. Reboot VM & Verify GRUB<br/>(gnt-instance reboot)"]
    I --> J["10. Stop VM & Restore DRBD<br/>(modify -t drbd -n secondary)"]
    J --> K["11. Start VM & Verify DRBD Sync<br/>(in sync, status ok)"]
```

### Detailed Command Walkthrough

#### 1. Cluster Information Gathering
On the cluster master (`r1u32`):
```bash
INSTANCE="ovpn.ffzg.hr"
INFO=$(gnt-instance info "$INSTANCE")
PRIMARY_NODE=$(echo "$INFO" | awk -F'primary: ' '{print $2}' | awk '{print $1}')
SECONDARY_NODE=$(echo "$INFO" | awk -F'secondary: ' '{print $2}' | awk '{print $1}')
LV_DEV=$(echo "$INFO" | grep -o '/dev/oscarvg/[^ ]*_data' | head -1)
```

#### 2. Convert DRBD to Plain Storage & Stop Instance
DRBD must be detached so the underlying LVM logical volume on the primary node can be directly manipulated:
```bash
gnt-instance modify -t plain "$INSTANCE"
gnt-instance stop "$INSTANCE"
```

#### 3. Inject Partition Table on Primary Node
On the primary node hosting the LVM logical volume (e.g., `r1u30`):
```bash
/srv/gnt-info/lv-insert-part.sh "$LV_DEV"
```

#### 4. Update Root Path & Boot Instance
On the master node (`r1u32`):
```bash
gnt-instance modify -H root_path=/dev/vda1 "$INSTANCE"
gnt-instance start "$INSTANCE"
```

#### 5. Install Kernel & GRUB Inside the Instance
Connect to the instance via SSH (`kssh root@ovpn`):
```bash
# Ensure root is mounted read-write
mount -o remount,rw /

# Install kernel and GRUB
apt-get update
apt-get install -y linux-image-amd64 grub-pc

# Configure serial console in /etc/default/grub
cat << 'EOF' > /etc/default/grub
GRUB_DEFAULT=0
GRUB_TIMEOUT=5
GRUB_DISTRIBUTOR=`lsb_release -i -s 2> /dev/null || echo Debian`
GRUB_CMDLINE_LINUX_DEFAULT="console=ttyS0,38400"
GRUB_CMDLINE_LINUX=""
GRUB_TERMINAL=serial
GRUB_SERIAL_COMMAND="serial --unit=0 --speed=38400 --word=8 --parity=no --stop=1"
EOF

# Install GRUB to MBR of /dev/vda
grub-install /dev/vda
update-grub
```

#### 6. Detach Host Kernel & Reboot
On the master node (`r1u32`), clear the hypervisor kernel parameters:
```bash
gnt-instance modify -H kernel_path=,initrd_path= "$INSTANCE"
gnt-instance reboot "$INSTANCE"
```
Verify the instance booted into its internal kernel:
```bash
ssh root@ovpn "uname -a"
```

#### 7. Re-enable DRBD Replication
Stop the instance, re-attach the secondary node (`r1u28`), and start the instance:
```bash
gnt-instance stop "$INSTANCE"
gnt-instance modify -t drbd -n "$SECONDARY_NODE" "$INSTANCE"
gnt-instance start "$INSTANCE"
```
Verify DRBD synchronization status:
```bash
gnt-instance info "$INSTANCE" | grep -E 'drbd|in sync'
# Expected:
#   on primary: /dev/drbd10 (147:10) in sync, status ok
#   on secondary: /dev/drbd19 (147:19) in sync, status ok
```

---

## 4. Troubleshooting & Gotchas

1. **Sed Backreference Syntax**:
   In older versions of `lv-insert-part.sh`, `sed -i -e 's#^(/dev/vda)[ ]\+#\11\2#'` failed because the second group was not captured. The corrected syntax is:
   ```bash
   sed -i -E 's#^(/dev/vda)([[:space:]]+)#\11\2#' /mnt/etc/fstab
   ```

2. **Shell Arithmetic Expansion over SSH**:
   When invoking commands through wrappers like `/home/dpavlin/bin/kssh`, unquoted `$(( 2048 * 512 ))` causes the shell to expand `*` against current directory filenames. Always precompute constant offsets (`1048576`) or pass scripts via `sh << 'EOF'` blocks.

3. **Disk Space Headroom on Small Disks (5.0 GB)**:
   Do not grow the disk unless authorized. On instances with 5.0 GB virtual disks, prune legacy kernel packages (`linux-image-3.16*`, `linux-image-4.9*`, `linux-image-4.19*`, `linux-image-5.10*`) and clean package caches (`apt-get clean`) after each upgrade step to retain &gt;2.5 GB free.
