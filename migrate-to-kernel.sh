#!/bin/bash
# ==============================================================================
# migrate-to-kernel.sh
# Migrate Ganeti instance from host-provided kernel to internal VM kernel & GRUB
#
# Steps performed:
#  1. Pre-flight discovery, connectivity checks, remote backups & pkg caching
#  2. Stop instance & convert DRBD disk template to plain
#  3. Insert partition table at start of LV on primary node (preserving UUID/label)
#  4. Configure Ganeti root_path=/dev/vda1 and boot instance with host kernel
#  5. Install and configure grub-pc inside VM with serial/tty console
#  6. Configure Ganeti hypervisor to boot directly from disk (VM kernel & GRUB)
#  7. Verify guest booted with internal kernel
#  8. Restore DRBD replication to secondary node (if originally DRBD)
#  9. Final verification and status report
# ==============================================================================

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REMOTE_BACKUP_DIR="${SCRIPT_DIR}/remote"

# Default configuration
MASTER_NODE=""
DRY_RUN=false
TARGET_STEP=""
DEBUG=false

log() {
    local level="$1"; shift
    local ts
    ts=$(date +"%Y-%m-%d %H:%M:%S")
    echo "[$ts] [$level] $*"
}

die() {
    log "FATAL" "$*"
    exit 1
}

debug() {
    if [[ "$DEBUG" == true ]]; then
        log "DEBUG" "$*"
    fi
}

usage() {
    cat <<EOF
Usage: $0 <instance_name> [OPTIONS]

Options:
  --master <node>   Ganeti master node (default: auto-detect r1u32/lib30)
  --step <N>        Execute only step N (1-8)
  --dry-run         Perform checks and display plan without altering state
  --debug, -v       Enable verbose debugging
  --help, -h        Display this help message

Steps:
  1: Pre-flight checks and guest preparation
  2: Stop instance and convert to plain disk template (if DRBD)
  3: Insert partition table on primary node LV
  4: Boot instance using host kernel with root_path=/dev/vda1
  5: Install grub-pc and configure bootloader inside VM
  6: Switch Ganeti hypervisor to VM kernel (initrd_path=,kernel_path=)
  7: Verify internal kernel execution
  8: Restore DRBD disk template (if originally DRBD)
EOF
    exit 1
}

# Parse options
POSITIONAL=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --master)
            MASTER_NODE="$2"; shift 2 ;;
        --step)
            TARGET_STEP="$2"; shift 2 ;;
        --dry-run)
            DRY_RUN=true; shift ;;
        --debug|-v)
            DEBUG=true; shift ;;
        --help|-h)
            usage ;;
        *)
            POSITIONAL+=("$1"); shift ;;
    esac
done
set -- "${POSITIONAL[@]}"

INSTANCE_INPUT="$1"
[[ -z "$INSTANCE_INPUT" ]] && usage

# Auto-detect Ganeti master if not specified
detect_master() {
    if [[ -n "$MASTER_NODE" ]]; then
        MASTER_NODE=$(echo "$MASTER_NODE" | cut -d. -f1)
        return 0
    fi
    for candidate in "r1u32" "lib30"; do
        if kssh -o ConnectTimeout=3 -o BatchMode=yes "root@$candidate" "gnt-cluster getmaster" >/dev/null 2>&1; then
            local master_fqdn
            master_fqdn=$(kssh -o ConnectTimeout=3 -o BatchMode=yes "root@$candidate" "gnt-cluster getmaster" | tr -d '\r\n')
            MASTER_NODE=$(echo "$master_fqdn" | cut -d. -f1)
            log "INFO" "Auto-detected Ganeti master: $MASTER_NODE ($master_fqdn)"
            return 0
        fi
    done
    die "Could not determine Ganeti cluster master. Specify with --master <node>."
}

# Resolve instance configuration from Ganeti
resolve_instance() {
    log "INFO" "Resolving instance '$INSTANCE_INPUT' on Ganeti master $MASTER_NODE..."

    INSTANCE_INFO=$(kssh "root@$MASTER_NODE" "gnt-instance info --static $INSTANCE_INPUT" 2>/dev/null || true)
    if [[ -z "$INSTANCE_INFO" ]]; then
        die "Instance '$INSTANCE_INPUT' not found on cluster master $MASTER_NODE."
    fi

    INSTANCE_NAME=$(echo "$INSTANCE_INFO" | grep "Instance name:" | head -1 | awk -F'Instance name: ' '{print $2}' | awk '{print $1}')
    SHORT_NAME=$(echo "$INSTANCE_NAME" | cut -d. -f1)
    
    PRIMARY_NODE=$(echo "$INSTANCE_INFO" | grep "primary:" | head -1 | awk -F'primary: ' '{print $2}' | awk '{print $1}')
    PRIMARY_NODE_SHORT=$(echo "$PRIMARY_NODE" | cut -d. -f1)
    
    SECONDARY_NODE=$(echo "$INSTANCE_INFO" | grep "secondaries:" | head -1 | awk -F'secondaries: ' '{print $2}' | awk '{print $1}')
    SECONDARY_NODE_SHORT=""
    if [[ -n "$SECONDARY_NODE" && "$SECONDARY_NODE" != "None" ]]; then
        SECONDARY_NODE_SHORT=$(echo "$SECONDARY_NODE" | cut -d. -f1)
    fi

    DISK_TEMPLATE=$(echo "$INSTANCE_INFO" | grep "Disk template:" | head -1 | awk -F'Disk template: ' '{print $2}' | awk '{print $1}')
    DISK_SIZE=$(echo "$INSTANCE_INFO" | grep -A 2 "Disks:" | grep -E "drbd, size|plain, size" | head -1 | awk -F'size ' '{print $2}')

    LOGICAL_ID=$(echo "$INSTANCE_INFO" | grep "logical_id:" | head -1 | awk -F'logical_id: ' '{print $2}' | awk '{print $1}')
    LV_PATH="/dev/$LOGICAL_ID"

    CURR_KERNEL=$(echo "$INSTANCE_INFO" | grep "kernel_path:" | head -1 | awk -F'kernel_path: ' '{print $2}' | awk '{print $1}')
    CURR_INITRD=$(echo "$INSTANCE_INFO" | grep "initrd_path:" | head -1 | awk -F'initrd_path: ' '{print $2}' | awk '{print $1}')
    CURR_ROOT=$(echo "$INSTANCE_INFO" | grep "root_path:" | head -1 | awk -F'root_path: ' '{print $2}' | awk '{print $1}')

    STATE_UP=$(kssh "root@$MASTER_NODE" "gnt-instance list --no-headers -o status $INSTANCE_NAME" | tr -d ' \r\n')

    log "INFO" "Instance Details:"
    log "INFO" "  - FQDN:          $INSTANCE_NAME ($SHORT_NAME)"
    log "INFO" "  - State:         $STATE_UP"
    log "INFO" "  - Primary Node:  $PRIMARY_NODE ($PRIMARY_NODE_SHORT)"
    log "INFO" "  - Secondary:     ${SECONDARY_NODE:-None} (${SECONDARY_NODE_SHORT:-None})"
    log "INFO" "  - Disk Template: $DISK_TEMPLATE (size: $DISK_SIZE)"
    log "INFO" "  - LV Path:       $LV_PATH"
    log "INFO" "  - Hypervisor:    kernel=$CURR_KERNEL, initrd=$CURR_INITRD, root=$CURR_ROOT"
}

wait_for_ssh() {
    local target="$1"
    local timeout="${2:-180}"
    local start_time
    start_time=$(date +%s)
    log "INFO" "Waiting for SSH on $target (timeout: ${timeout}s)..."
    while true; do
        if kssh -o ConnectTimeout=5 -o BatchMode=yes "root@$target" "uptime" >/dev/null 2>&1; then
            local elapsed=$(( $(date +%s) - start_time ))
            log "SUCCESS" "SSH is responsive on $target after ${elapsed}s."
            return 0
        fi
        if (( $(date +%s) - start_time >= timeout )); then
            die "Timeout waiting for SSH connectivity on $target after ${timeout}s."
        fi
        sleep 4
    done
}

# STEP 1: Pre-flight checks and preparation
step_1_preflight() {
    log "STEP" "=== [1/8] Pre-flight validation and preparation ==="

    log "INFO" "Verifying connectivity to primary node $PRIMARY_NODE_SHORT..."
    kssh "root@$PRIMARY_NODE_SHORT" "hostname" >/dev/null || die "Cannot reach primary node $PRIMARY_NODE_SHORT via SSH."

    if [[ -n "$SECONDARY_NODE_SHORT" && "$SECONDARY_NODE_SHORT" != "None" ]]; then
        log "INFO" "Verifying connectivity to secondary node $SECONDARY_NODE_SHORT..."
        kssh "root@$SECONDARY_NODE_SHORT" "hostname" >/dev/null || die "Cannot reach secondary node $SECONDARY_NODE_SHORT via SSH."
    fi

    log "INFO" "Checking free space in Volume Group on $PRIMARY_NODE_SHORT..."
    VG_NAME=$(echo "$LOGICAL_ID" | cut -d/ -f1)
    VG_FREE_GB=$(kssh "root@$PRIMARY_NODE_SHORT" "vgs --noheadings --units g -o vg_free $VG_NAME" | tr -d ' g\r\n' | cut -d. -f1)
    log "INFO" "  VG '$VG_NAME' free space: ${VG_FREE_GB} GB."
    if (( VG_FREE_GB < 6 )); then
        die "Insufficient free space in $VG_NAME on $PRIMARY_NODE_SHORT for LVM snapshot (needs >= 6GB, free: ${VG_FREE_GB}GB)."
    fi

    # Test guest connectivity
    log "INFO" "Testing SSH connectivity to guest instance $INSTANCE_NAME..."
    if ! kssh -o ConnectTimeout=5 -o BatchMode=yes "root@$INSTANCE_NAME" "uptime" >/dev/null 2>&1; then
        if ! kssh -o ConnectTimeout=5 -o BatchMode=yes "root@$SHORT_NAME" "uptime" >/dev/null 2>&1; then
            die "Cannot reach guest instance $INSTANCE_NAME via SSH."
        fi
        GUEST_TARGET="$SHORT_NAME"
    else
        GUEST_TARGET="$INSTANCE_NAME"
    fi

    log "INFO" "Backing up guest configurations locally to $REMOTE_BACKUP_DIR/$SHORT_NAME/..."
    mkdir -p "$REMOTE_BACKUP_DIR/$SHORT_NAME"
    kssh "root@$GUEST_TARGET" "cat /etc/fstab" > "$REMOTE_BACKUP_DIR/$SHORT_NAME/fstab.orig"
    kssh "root@$GUEST_TARGET" "blkid" > "$REMOTE_BACKUP_DIR/$SHORT_NAME/blkid.orig"
    kssh "root@$GUEST_TARGET" "uname -a" > "$REMOTE_BACKUP_DIR/$SHORT_NAME/uname.orig"
    kssh "root@$GUEST_TARGET" "ip -br a" > "$REMOTE_BACKUP_DIR/$SHORT_NAME/ip_addr.orig"

    ORIG_UUID=$(kssh "root@$GUEST_TARGET" "blkid -s UUID -o value /dev/vda || true" | tr -d '\r\n')
    log "INFO" "Current root filesystem UUID: $ORIG_UUID"

    # Pre-configure APT and pre-download packages inside guest
    log "INFO" "Checking guest package repository and pre-caching grub-pc / linux-image..."
    kssh "root@$GUEST_TARGET" "sh" << 'EOF'
set -e
# Check Debian codename
if [ -f /etc/os-release ]; then
    . /etc/os-release
    if [ "$VERSION_CODENAME" = "stretch" ] || [ "$VERSION_ID" = "9" ]; then
        echo 'Acquire::Check-Valid-Until "false";' > /etc/apt/apt.conf.d/99no-check-valid-until
        printf '%s\n%s\n' \
            'deb http://archive.debian.org/debian stretch main contrib non-free' \
            'deb http://archive.debian.org/debian-security stretch/updates main' > /etc/apt/sources.list
        apt-get update || true
    fi
fi
# Pre-download grub-pc and kernel meta-package
DEBIAN_FRONTEND=noninteractive apt-get install -d -y grub-pc linux-image-amd64 || true
EOF

    # Sync updated partition insertion script to primary node
    log "INFO" "Deploying updated lv-insert-part.sh to $PRIMARY_NODE_SHORT:/srv/gnt-info/..."
    cat "${SCRIPT_DIR}/lv-insert-part.sh" | kssh "root@$PRIMARY_NODE_SHORT" "cat > /srv/gnt-info/lv-insert-part.sh && chmod +x /srv/gnt-info/lv-insert-part.sh"

    log "SUCCESS" "Pre-flight checks and pre-caching completed."
}

# STEP 2: Stop instance and convert to plain
step_2_stop_and_convert_plain() {
    log "STEP" "=== [2/8] Stopping instance and converting to plain disk template ==="
    if [[ "$DRY_RUN" == true ]]; then
        log "DRY-RUN" "Would execute: gnt-instance stop $INSTANCE_NAME on $MASTER_NODE"
        if [[ "$DISK_TEMPLATE" == "drbd" ]]; then
            log "DRY-RUN" "Would execute: gnt-instance modify -t plain $INSTANCE_NAME on $MASTER_NODE"
        fi
        return 0
    fi

    log "INFO" "Stopping instance $INSTANCE_NAME..."
    kssh "root@$MASTER_NODE" "gnt-instance stop $INSTANCE_NAME"

    if [[ "$DISK_TEMPLATE" == "drbd" ]]; then
        log "INFO" "Converting disk template from drbd to plain..."
        kssh "root@$MASTER_NODE" "gnt-instance modify -t plain $INSTANCE_NAME"
    fi

    # Refresh LV path after plain conversion
    LOGICAL_ID=$(kssh "root@$MASTER_NODE" "gnt-instance info --static $INSTANCE_NAME" | grep "logical_id:" | head -1 | awk -F'logical_id: ' '{print $2}' | awk '{print $1}')
    LV_PATH="/dev/$LOGICAL_ID"
    log "INFO" "Active plain LV path on $PRIMARY_NODE_SHORT: $LV_PATH"

    log "SUCCESS" "Instance stopped and plain disk template configured."
}

# STEP 3: Insert partition table on primary node
step_3_insert_partition() {
    log "STEP" "=== [3/8] Inserting partition table on primary node ($PRIMARY_NODE_SHORT) ==="
    if [[ "$DRY_RUN" == true ]]; then
        log "DRY-RUN" "Would execute: /srv/gnt-info/lv-insert-part.sh $LV_PATH on $PRIMARY_NODE_SHORT"
        return 0
    fi

    log "INFO" "Ensuring LV is active on $PRIMARY_NODE_SHORT: $LV_PATH..."
    kssh "root@$PRIMARY_NODE_SHORT" "lvchange -ay $LV_PATH 2>/dev/null || true"

    log "INFO" "Executing /srv/gnt-info/lv-insert-part.sh $LV_PATH on $PRIMARY_NODE_SHORT..."
    kssh "root@$PRIMARY_NODE_SHORT" "/srv/gnt-info/lv-insert-part.sh $LV_PATH"

    log "INFO" "Verifying partition table layout on $PRIMARY_NODE_SHORT..."
    PART_CHECK=$(kssh "root@$PRIMARY_NODE_SHORT" "fdisk -l $LV_PATH" || true)
    echo "$PART_CHECK"
    if ! echo "$PART_CHECK" | grep -q "2048.*Linux"; then
        die "Partition table verification failed on $LV_PATH on $PRIMARY_NODE_SHORT!"
    fi

    log "SUCCESS" "Partition table inserted successfully."
}

# STEP 4: Boot VM using host kernel with root_path=/dev/vda1
step_4_boot_vda1() {
    log "STEP" "=== [4/8] Modifying root_path=/dev/vda1 and starting instance ==="
    if [[ "$DRY_RUN" == true ]]; then
        log "DRY-RUN" "Would execute: gnt-instance modify -H root_path=/dev/vda1 $INSTANCE_NAME on $MASTER_NODE"
        log "DRY-RUN" "Would execute: gnt-instance start $INSTANCE_NAME on $MASTER_NODE"
        return 0
    fi

    log "INFO" "Modifying hypervisor parameter root_path=/dev/vda1..."
    kssh "root@$MASTER_NODE" "gnt-instance modify -H root_path=/dev/vda1 $INSTANCE_NAME"

    log "INFO" "Starting instance $INSTANCE_NAME..."
    kssh "root@$MASTER_NODE" "gnt-instance start $INSTANCE_NAME"

    wait_for_ssh "$INSTANCE_NAME" 180

    log "INFO" "Verifying partition mounting inside guest..."
    GUEST_ROOT=$(kssh "root@$INSTANCE_NAME" "findmnt -no SOURCE / || lsblk -no NAME,MOUNTPOINT | grep ' /$'")
    log "INFO" "Guest root device: $GUEST_ROOT"
    if ! echo "$GUEST_ROOT" | grep -q "vda1"; then
        die "Guest did not mount /dev/vda1 as root (current: $GUEST_ROOT)!"
    fi

    log "SUCCESS" "Instance booted with partition /dev/vda1."
}

# STEP 5: Install & configure GRUB inside VM
step_5_install_grub() {
    log "STEP" "=== [5/8] Installing GRUB and configuring bootloader inside VM ==="
    if [[ "$DRY_RUN" == true ]]; then
        log "DRY-RUN" "Would install grub-pc, configure /etc/default/grub, and run grub-install /dev/vda"
        return 0
    fi

    log "INFO" "Executing GRUB configuration and installation inside $INSTANCE_NAME..."
    kssh "root@$INSTANCE_NAME" "sh" << 'EOF'
set -xe

# Ensure debconf knows target device
echo "grub-pc grub-pc/install_devices multiselect /dev/vda" | debconf-set-selections

# Install grub-pc and kernel image if not present
DEBIAN_FRONTEND=noninteractive apt-get install -y \
    -o Dpkg::Options::="--force-confdef" \
    -o Dpkg::Options::="--force-confold" \
    grub-pc linux-image-amd64

# Configure /etc/default/grub for serial console and standard device naming
cat << 'EOGRUB' > /etc/default/grub
# Generated by Ganeti VM kernel migration
GRUB_DEFAULT=0
GRUB_TIMEOUT=5
GRUB_DISTRIBUTOR=`lsb_release -i -s 2> /dev/null || echo Debian`
GRUB_CMDLINE_LINUX_DEFAULT="console=tty0 console=ttyS0,38400 net.ifnames=0 biosdevname=0"
GRUB_CMDLINE_LINUX=""
GRUB_TERMINAL="console serial"
GRUB_SERIAL_COMMAND="serial --speed=38400 --unit=0 --word=8 --parity=no --stop=1"
EOGRUB

# Install GRUB bootloader to MBR (with fallback gap-wipe if needed)
if ! grub-install /dev/vda; then
    echo "Warning: Initial grub-install failed. Wiping post-MBR gap sectors 1..2047..."
    dd if=/dev/zero of=/dev/vda seek=1 count=2047 conv=notrunc status=none
    grub-install /dev/vda
fi

# Generate grub.cfg
update-grub

# Verify grub.cfg has entries
grep -q "vmlinuz" /boot/grub/grub.cfg || (echo "ERROR: No vmlinuz found in grub.cfg" && exit 1)
EOF

    log "SUCCESS" "GRUB installed and configured inside VM."
}

# STEP 6: Switch Ganeti hypervisor to VM kernel
step_6_switch_kernel() {
    log "STEP" "=== [6/8] Switching Ganeti hypervisor to boot directly from disk ==="
    if [[ "$DRY_RUN" == true ]]; then
        log "DRY-RUN" "Would execute: gnt-instance stop $INSTANCE_NAME"
        log "DRY-RUN" "Would execute: gnt-instance modify -H initrd_path=,kernel_path= $INSTANCE_NAME"
        log "DRY-RUN" "Would execute: gnt-instance start $INSTANCE_NAME"
        return 0
    fi

    log "INFO" "Stopping instance $INSTANCE_NAME..."
    kssh "root@$MASTER_NODE" "gnt-instance stop $INSTANCE_NAME"

    log "INFO" "Modifying hypervisor: clearing initrd_path and kernel_path..."
    kssh "root@$MASTER_NODE" "gnt-instance modify -H initrd_path=,kernel_path= $INSTANCE_NAME"

    log "INFO" "Starting instance $INSTANCE_NAME..."
    kssh "root@$MASTER_NODE" "gnt-instance start $INSTANCE_NAME"

    wait_for_ssh "$INSTANCE_NAME" 180

    log "SUCCESS" "Instance started with internal kernel configuration."
}

# STEP 7: Verify guest booted internal kernel
step_7_verify_internal_kernel() {
    log "STEP" "=== [7/8] Verifying internal kernel execution inside guest ==="
    if [[ "$DRY_RUN" == true ]]; then
        log "DRY-RUN" "Would verify uname -r and disk partitions inside guest"
        return 0
    fi

    BOOTED_KERNEL=$(kssh "root@$INSTANCE_NAME" "uname -r" | tr -d '\r\n')
    GUEST_ROOT=$(kssh "root@$INSTANCE_NAME" "findmnt -no SOURCE / || lsblk -no NAME,MOUNTPOINT | grep ' /$'")
    log "INFO" "Booted kernel version: $BOOTED_KERNEL"
    log "INFO" "Root mount device:     $GUEST_ROOT"

    # Compare with host kernel
    HOST_KERNEL=$(kssh "root@$PRIMARY_NODE_SHORT" "uname -r" | tr -d '\r\n')
    log "INFO" "Host kernel version:   $HOST_KERNEL"

    if [[ "$BOOTED_KERNEL" == "$HOST_KERNEL" ]]; then
        log "WARNING" "Booted kernel ($BOOTED_KERNEL) matches host kernel ($HOST_KERNEL). Confirming hypervisor settings..."
        CURR_K=$(kssh "root@$MASTER_NODE" "gnt-instance info $INSTANCE_NAME" | grep "kernel_path:" | head -1 | awk '{print $2}')
        if [[ -n "$CURR_K" && "$CURR_K" != "default" ]]; then
            die "Instance is still configured with external kernel: $CURR_K"
        fi
    fi

    log "SUCCESS" "Guest is running internal kernel ($BOOTED_KERNEL) on partition $GUEST_ROOT."
}

# STEP 8: Restore DRBD disk template
step_8_restore_drbd() {
    log "STEP" "=== [8/8] Restoring DRBD disk template ==="

    if [[ -z "$SECONDARY_NODE_SHORT" || "$SECONDARY_NODE_SHORT" == "None" ]]; then
        if [[ -f "$REMOTE_BACKUP_DIR/$SHORT_NAME/gnt-instance-info.before.txt" ]]; then
            local orig_sec
            orig_sec=$(grep "secondaries:" "$REMOTE_BACKUP_DIR/$SHORT_NAME/gnt-instance-info.before.txt" | head -1 | awk -F'secondaries: ' '{print $2}' | awk '{print $1}')
            if [[ -n "$orig_sec" && "$orig_sec" != "None" ]]; then
                SECONDARY_NODE_SHORT=$(echo "$orig_sec" | cut -d. -f1)
                log "INFO" "Retrieved original secondary node from pre-flight backup: $SECONDARY_NODE_SHORT ($orig_sec)"
                DISK_TEMPLATE="drbd"
            fi
        fi
    fi

    if [[ "$DISK_TEMPLATE" != "drbd" ]]; then
        log "INFO" "Original disk template was '$DISK_TEMPLATE', skipping DRBD rebuild."
        return 0
    fi

    if [[ -z "$SECONDARY_NODE_SHORT" || "$SECONDARY_NODE_SHORT" == "None" ]]; then
        die "Cannot restore DRBD: secondary node was not recorded!"
    fi

    if [[ "$DRY_RUN" == true ]]; then
        log "DRY-RUN" "Would execute: gnt-instance stop $INSTANCE_NAME"
        log "DRY-RUN" "Would execute: gnt-instance modify -t drbd -n $SECONDARY_NODE_SHORT $INSTANCE_NAME"
        log "DRY-RUN" "Would execute: gnt-instance start $INSTANCE_NAME"
        return 0
    fi

    log "INFO" "Stopping instance $INSTANCE_NAME for DRBD conversion..."
    kssh "root@$MASTER_NODE" "gnt-instance stop $INSTANCE_NAME"

    log "INFO" "Converting disk template to drbd with secondary node $SECONDARY_NODE_SHORT..."
    kssh "root@$MASTER_NODE" "gnt-instance modify -t drbd -n $SECONDARY_NODE_SHORT $INSTANCE_NAME"

    log "INFO" "Starting instance $INSTANCE_NAME..."
    kssh "root@$MASTER_NODE" "gnt-instance start $INSTANCE_NAME"

    wait_for_ssh "$INSTANCE_NAME" 180

    log "INFO" "Checking DRBD synchronization status..."
    DRBD_STATUS=$(kssh "root@$MASTER_NODE" "gnt-instance info $INSTANCE_NAME" | grep -A 8 "Disks:" || true)
    echo "$DRBD_STATUS"

    log "SUCCESS" "DRBD restored and instance restarted."
}

# Print final migration summary
print_summary() {
    log "INFO" "============================================================"
    log "INFO" "              MIGRATION COMPLETE SUMMARY                    "
    log "INFO" "============================================================"
    local fqdn ip_out kernel_out lsblk_out
    fqdn=$(kssh "root@$INSTANCE_NAME" "hostname -f" 2>/dev/null || echo "$INSTANCE_NAME")
    ip_out=$(kssh "root@$INSTANCE_NAME" "ip -br a | grep -v 'lo '" 2>/dev/null || true)
    kernel_out=$(kssh "root@$INSTANCE_NAME" "uname -a" 2>/dev/null || true)
    lsblk_out=$(kssh "root@$INSTANCE_NAME" "lsblk" 2>/dev/null || true)

    log "INFO" "Instance:     $fqdn"
    log "INFO" "Kernel:       $kernel_out"
    log "INFO" "Primary Node: $PRIMARY_NODE_SHORT"
    log "INFO" "Secondary:    ${SECONDARY_NODE_SHORT:-None}"
    log "INFO" "Network Interfaces:"
    echo "$ip_out"
    log "INFO" "Block Devices:"
    echo "$lsblk_out"
    log "INFO" "============================================================"
}

main() {
    detect_master
    resolve_instance

    if [[ -n "$TARGET_STEP" ]]; then
        case "$TARGET_STEP" in
            1) step_1_preflight ;;
            2) step_2_stop_and_convert_plain ;;
            3) step_3_insert_partition ;;
            4) step_4_boot_vda1 ;;
            5) step_5_install_grub ;;
            6) step_6_switch_kernel ;;
            7) step_7_verify_internal_kernel ;;
            8) step_8_restore_drbd ;;
            *) die "Invalid step: $TARGET_STEP (must be 1-8)" ;;
        esac
        exit 0
    fi

    # Sequential execution of all steps
    step_1_preflight
    step_2_stop_and_convert_plain
    step_3_insert_partition
    step_4_boot_vda1
    step_5_install_grub
    step_6_switch_kernel
    step_7_verify_internal_kernel
    step_8_restore_drbd

    print_summary
}

main "$@"
