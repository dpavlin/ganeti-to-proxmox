#!/bin/bash
# ==============================================================================
# migrate-to-kernel.sh
# Migrate Ganeti instance from host-provided kernel to internal VM kernel & GRUB
#
# Supports two execution modes:
#   - Standard (SSH):   Uses ssh root@<instance> to install grub-pc/kernel.
#   - Chroot (--chroot): Works WITHOUT an account/SSH on the target VM by
#                        inspecting via LVM snapshot and installing GRUB to MBR
#                        inside an offline chroot on the primary Ganeti node.
#
# Enhanced --dry-run:
#   Non-destructively inspects the live instance via a temporary read-only LVM
#   snapshot on the primary node (no VM downtime, no guest SSH needed, no files
#   written remotely) and reports required packages, partition/UUID state, GRUB
#   config, network naming safety, QEMU/cpu_type & serial_speed compatibility.
# ==============================================================================

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REMOTE_BACKUP_DIR="${SCRIPT_DIR}/remote"
KSSH="${SSH_CMD:-${KSSH:-$(command -v ssh)}}"
GANETI_MASTERS="${GANETI_MASTERS:-gnt-master}"

# Default configuration
MASTER_NODE=""
DRY_RUN=false
CHROOT_MODE=false
TARGET_STEP=""
DEBUG=false
INSPECT_SNAP_SIZE="2G"

# Discovered inspection & recommendation globals
INSPECT_REPORT=""
NEED_CPU_KVM64=false
NEED_SERIAL_SPEED=""
GUEST_IP=""
LV_SIZE_G=""
HOST_QEMU_VER=""
HOST_QEMU_MAJOR=0
BLOCKERS=()
WARNINGS=()
MODS_PLANNED=()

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
  --master <node>      Ganeti master node (default: auto-detect r1u32/lib30)
  --chroot             Offline chroot mode (no SSH account on target VM required)
  --step <N>           Execute only step N (1-8)
  --dry-run            Read-only LVM snapshot exploration & migration plan (no changes)
  --snap-size <size>   Temporary snapshot COW size for inspection (default: 2G)
  --debug, -v          Enable verbose debugging
  --help, -h           Display this help message

Steps:
  1: Pre-flight checks, LVM snapshot exploration, and backup capture
  2: Stop instance and convert to plain disk template (if DRBD)
  3: Insert partition table on primary node LV (+ chroot GRUB if --chroot)
  4: Boot instance using host kernel with root_path=/dev/vda1 (skipped in --chroot)
  5: Install grub-pc and configure bootloader inside VM (skipped in --chroot)
  6: Switch Ganeti hypervisor to VM kernel (+ cpu_type/serial_speed if needed)
  7: Verify internal kernel execution (SSH or network/console check in --chroot)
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
        --chroot)
            CHROOT_MODE=true; shift ;;
        --step)
            TARGET_STEP="$2"; shift 2 ;;
        --dry-run)
            DRY_RUN=true; shift ;;
        --snap-size)
            INSPECT_SNAP_SIZE="$2"; shift 2 ;;
        --debug|-v)
            DEBUG=true; shift ;;
        --help|-h)
            usage ;;
        *)
            POSITIONAL+=("$1"); shift ;;
    esac
done
set -- "${POSITIONAL[@]}"

INSTANCE_INPUT="${1:-}"
[[ -z "$INSTANCE_INPUT" ]] && usage

[[ -x "$KSSH" ]] || die "SSH binary not found or not executable: $KSSH"

# Auto-detect Ganeti master hosting INSTANCE_INPUT if not specified
detect_master() {
    if [[ -n "$MASTER_NODE" ]]; then
        MASTER_NODE=$(echo "$MASTER_NODE" | cut -d. -f1)
        debug "Using explicitly specified master: $MASTER_NODE"
        return 0
    fi
    local first_reachable=""
    for candidate in $GANETI_MASTERS; do
        debug "Probing Ganeti master candidate: $candidate"
        if "$KSSH" -o ConnectTimeout=3 -o BatchMode=yes "root@$candidate" "gnt-cluster getmaster" >/dev/null 2>&1; then
            local master_fqdn master_short
            master_fqdn=$("$KSSH" -o ConnectTimeout=3 -o BatchMode=yes "root@$candidate" "gnt-cluster getmaster" | tr -d '\r\n')
            master_short=$(echo "$master_fqdn" | cut -d. -f1)
            [[ -z "$first_reachable" ]] && first_reachable="$master_short"
            if "$KSSH" -o ConnectTimeout=3 -o BatchMode=yes "root@$master_short" "gnt-instance list --no-headers -o name $INSTANCE_INPUT" >/dev/null 2>&1; then
                MASTER_NODE="$master_short"
                log "INFO" "Auto-detected Ganeti master hosting '$INSTANCE_INPUT': $MASTER_NODE ($master_fqdn)"
                return 0
            fi
        fi
    done
    if [[ -n "$first_reachable" ]]; then
        MASTER_NODE="$first_reachable"
        log "WARNING" "Instance '$INSTANCE_INPUT' not matched during probe; defaulting master to $MASTER_NODE"
        return 0
    fi
    die "Could not determine Ganeti cluster master. Specify with --master <node>."
}

# Resolve instance configuration from Ganeti
resolve_instance() {
    log "INFO" "Resolving instance '$INSTANCE_INPUT' on Ganeti master $MASTER_NODE..."

    INSTANCE_INFO=$("$KSSH" "root@$MASTER_NODE" "gnt-instance info --static $INSTANCE_INPUT" 2>/dev/null || true)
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
    DISK_COUNT=$(echo "$INSTANCE_INFO" | grep -cE "^[[:space:]]+- disk/[0-9]+:" || echo 1)

    LOGICAL_ID=$(echo "$INSTANCE_INFO" | grep "logical_id:" | head -1 | awk -F'logical_id: ' '{print $2}' | awk '{print $1}')
    LV_PATH="/dev/$LOGICAL_ID"

    CURR_KERNEL=$(echo "$INSTANCE_INFO" | grep "kernel_path:" | head -1 | awk -F'kernel_path: ' '{print $2}')
    CURR_INITRD=$(echo "$INSTANCE_INFO" | grep "initrd_path:" | head -1 | awk -F'initrd_path: ' '{print $2}')
    CURR_ROOT=$(echo "$INSTANCE_INFO" | grep "root_path:" | head -1 | awk -F'root_path: ' '{print $2}')
    CURR_CPU_TYPE=$(echo "$INSTANCE_INFO" | grep "cpu_type:" | head -1 | awk -F'cpu_type: ' '{print $2}')
    CURR_SERIAL_SPEED=$(echo "$INSTANCE_INFO" | grep "serial_speed:" | head -1 | awk -F'serial_speed: ' '{print $2}' | sed -nE 's/.*\(([0-9]+)\).*/\1/p')
    if [[ -z "$CURR_SERIAL_SPEED" ]]; then
        CURR_SERIAL_SPEED=$(echo "$INSTANCE_INFO" | grep "serial_speed:" | head -1 | awk -F'serial_speed: ' '{print $2}' | tr -d ' \r\n')
    fi

    STATE_UP=$("$KSSH" "root@$MASTER_NODE" "gnt-instance list --no-headers -o status $INSTANCE_NAME" | tr -d ' \r\n')

    log "INFO" "Instance Details:"
    log "INFO" "  - FQDN:          $INSTANCE_NAME ($SHORT_NAME)"
    log "INFO" "  - State:         $STATE_UP"
    log "INFO" "  - Mode:          $( [[ "$CHROOT_MODE" == true ]] && echo "chroot (no guest SSH)" || echo "standard (SSH)" )$( [[ "$DRY_RUN" == true ]] && echo " [DRY-RUN]" || true )"
    log "INFO" "  - Primary Node:  $PRIMARY_NODE ($PRIMARY_NODE_SHORT)"
    log "INFO" "  - Secondary:     ${SECONDARY_NODE:-None} (${SECONDARY_NODE_SHORT:-None})"
    log "INFO" "  - Disk Template: $DISK_TEMPLATE (disks: $DISK_COUNT, disk/0 size: $DISK_SIZE)"
    log "INFO" "  - LV Path:       $LV_PATH"
    log "INFO" "  - Hypervisor:    kernel=$CURR_KERNEL | initrd=$CURR_INITRD | root=$CURR_ROOT"
    log "INFO" "  - CPU / Serial:  cpu_type=$CURR_CPU_TYPE | serial_speed=${CURR_SERIAL_SPEED:-unknown}"
}

# Read-only LVM snapshot exploration on primary node (no guest SSH, no remote writes)
inspect_via_lvm_snapshot() {
    log "INFO" "Exploring $INSTANCE_NAME offline via temporary read-only LVM snapshot on $PRIMARY_NODE_SHORT..."
    local debug_flag=""
    [[ "$DEBUG" == true ]] && debug_flag="--debug"

    INSPECT_REPORT=$(cat "${SCRIPT_DIR}/lv-insert-part.sh" | "$KSSH" "root@$PRIMARY_NODE_SHORT" "sh -s -- --dry-run --snap-size $INSPECT_SNAP_SIZE $debug_flag $LV_PATH")

    # Parse INSPECT_* key=value pairs safely
    while IFS='=' read -r k v; do
        case "$k" in
            INSPECT_*)
                printf -v "$k" '%s' "$v"
                debug "  $k=$v"
                ;;
        esac
    done <<< "$INSPECT_REPORT"

    [[ -n "${INSPECT_LV_DEV:-}" ]] || die "Snapshot inspection did not return expected INSPECT_* metrics."

    LV_SIZE_G="${INSPECT_LV_SIZE_G:-0}"
    if [[ -n "${INSPECT_NET_IP:-}" && "${INSPECT_NET_IP}" != "unknown" ]]; then
        GUEST_IP="$INSPECT_NET_IP"
    fi

    # Query primary node QEMU version
    HOST_QEMU_VER=$("$KSSH" "root@$PRIMARY_NODE_SHORT" "kvm --version 2>/dev/null | head -n 1 || echo unknown" | tr -d '\r\n')
    HOST_QEMU_MAJOR=$(echo "$HOST_QEMU_VER" | sed -nE 's/.*version ([0-9]+)\..*/\1/p')
    HOST_QEMU_MAJOR="${HOST_QEMU_MAJOR:-0}"
    debug "Primary host QEMU: $HOST_QEMU_VER (major=$HOST_QEMU_MAJOR)"

    # Evaluate readiness, blockers, warnings, and required modifications
    BLOCKERS=()
    WARNINGS=()
    MODS_PLANNED=()
    NEED_CPU_KVM64=false
    NEED_SERIAL_SPEED=""

    # 1. VG free space check against full LV size (lv-insert-part.sh needs full LV snapshot)
    local vg_need_gb
    vg_need_gb=$(awk -v sz="${LV_SIZE_G:-0}" 'BEGIN { printf "%d", sz + 2 }')
    if (( VG_FREE_GB < vg_need_gb )); then
        BLOCKERS+=("VG '$VG_NAME' free space (${VG_FREE_GB} GB) is below required snapshot space (${vg_need_gb} GB for ${LV_SIZE_G} GB LV).")
    fi

    # 2. Partition status check
    if [[ "${INSPECT_PART_STATUS:-unpartitioned}" == "unpartitioned" ]]; then
        MODS_PLANNED+=("Insert bootable MBR partition 1 at sector 2048 on $LV_PATH (preserving UUID=${INSPECT_UUID}, LABEL=${INSPECT_LABEL}).")
    else
        WARNINGS+=("LV is already partitioned (${INSPECT_PART_STATUS}); lv-insert-part.sh will refuse to re-partition (use --grub-only if only GRUB install is needed).")
    fi

    # 3. Guest fstab check
    if [[ "${INSPECT_FSTAB_VDA_RAW:-0}" == "1" ]]; then
        MODS_PLANNED+=("Rewrite bare /dev/vda -> /dev/vda1 in guest /etc/fstab (handled automatically by lv-insert-part.sh).")
    fi

    # 4. Required guest packages for internal kernel boot
    local missing_pkgs=()
    [[ "${INSPECT_HAS_GRUB_PC:-0}" != "1" ]] && missing_pkgs+=("grub-pc")
    [[ "${INSPECT_HAS_GRUB_PC_BIN:-0}" != "1" ]] && missing_pkgs+=("grub-pc-bin")
    [[ "${INSPECT_HAS_LINUX_IMAGE:-0}" != "1" ]] && missing_pkgs+=("linux-image-amd64")

    if (( ${#missing_pkgs[@]} > 0 )); then
        if [[ "$CHROOT_MODE" == true ]]; then
            BLOCKERS+=("Missing required packages inside guest for --chroot mode: ${missing_pkgs[*]} (install inside guest first, or run in SSH mode).")
        else
            MODS_PLANNED+=("Install missing packages inside guest via SSH: ${missing_pkgs[*]}")
        fi
    fi

    if [[ "${INSPECT_HAS_LINUX_IMAGE:-0}" == "1" && "${INSPECT_HAS_NEWEST_INITRD:-0}" != "1" ]]; then
        BLOCKERS+=("Initrd missing for newest kernel ${INSPECT_NEWEST_KERNEL}: /boot/initrd.img-${INSPECT_NEWEST_KERNEL} not found.")
    fi

    # 5. Chroot compatibility check
    if [[ "${INSPECT_CHROOT_COMPAT:-0}" != "1" ]]; then
        if [[ "$CHROOT_MODE" == true ]]; then
            BLOCKERS+=("Host $PRIMARY_NODE_SHORT failed chroot test against guest root (result: ${INSPECT_CHROOT_GRUB_VER:-failed}).")
        else
            WARNINGS+=("Chroot test on $PRIMARY_NODE_SHORT failed (${INSPECT_CHROOT_GRUB_VER:-failed}); SSH mode required.")
        fi
    fi

    # 6. GRUB MBR + grub.cfg state
    if [[ "${INSPECT_HAS_GRUB_I386:-0}" != "1" || "${INSPECT_HAS_INSMOD_MSDOS:-0}" != "1" ]]; then
        MODS_PLANNED+=("Install GRUB MBR stage (i386-pc) and regenerate /boot/grub/grub.cfg with insmod part_msdos.")
    fi

    # 7. Network interface naming safety when moving from 3.16 host kernel to newer guest kernel
    if echo "${INSPECT_NET_IFACES:-}" | grep -qE '(^|,)eth[0-9]+' && [[ "${INSPECT_NET_SAFE_ETH0:-0}" != "1" ]]; then
        WARNINGS+=("Guest /etc/network/interfaces uses '${INSPECT_NET_IFACES}' without .link / persistent-net / net.ifnames=0 — kernel upgrade may rename eth0 to ens3!")
    fi

    # 8. Debian 12+ kernel (6.x+) on old QEMU (< 4.x) -> clear_page_erms panic guard
    local kern_major
    kern_major=$(echo "${INSPECT_NEWEST_KERNEL:-0}" | cut -d. -f1 | tr -cd '0-9')
    kern_major="${kern_major:-0}"
    if (( kern_major >= 6 && HOST_QEMU_MAJOR > 0 && HOST_QEMU_MAJOR < 4 )); then
        if echo "$CURR_CPU_TYPE" | grep -qE '^(default|host|$)'; then
            NEED_CPU_KVM64=true
            MODS_PLANNED+=("Set Ganeti -H cpu_type=kvm64 (prevents clear_page_erms kernel panic with Linux ${INSPECT_NEWEST_KERNEL} on QEMU ${HOST_QEMU_MAJOR}.x).")
        fi
    fi

    # 9. Serial console baud rate alignment
    if [[ -n "${INSPECT_GRUB_SERIAL_SPEED:-}" && "${INSPECT_GRUB_SERIAL_SPEED}" != "none" ]]; then
        if [[ -n "$CURR_SERIAL_SPEED" && "$INSPECT_GRUB_SERIAL_SPEED" != "$CURR_SERIAL_SPEED" ]]; then
            NEED_SERIAL_SPEED="$INSPECT_GRUB_SERIAL_SPEED"
            MODS_PLANNED+=("Set Ganeti -H serial_speed=${NEED_SERIAL_SPEED} to match guest /etc/default/grub (currently Ganeti=${CURR_SERIAL_SPEED}).")
        fi
    fi

    # 10. Ganeti hypervisor kernel switch
    MODS_PLANNED+=("Set Ganeti -H root_path=/dev/vda1,initrd_path=,kernel_path= to boot internal kernel ${INSPECT_NEWEST_KERNEL}.")
    if [[ "$DISK_TEMPLATE" == "drbd" ]]; then
        MODS_PLANNED+=("Convert DRBD -> plain before partitioning, then restore DRBD to secondary ${SECONDARY_NODE_SHORT} after boot verification.")
    fi

    # Print structured exploration report
    echo ""
    log "INFO" "================ LVM SNAPSHOT EXPLORATION REPORT ================"
    log "INFO" "  [Storage]"
    log "INFO" "    LV Device:       ${INSPECT_LV_DEV} (${INSPECT_LV_SIZE_G} GB)"
    log "INFO" "    VG Free Space:   ${VG_FREE_GB} GB (needed >= ${vg_need_gb} GB)"
    log "INFO" "    Partition Table: ${INSPECT_PART_STATUS}"
    log "INFO" "    Filesystem:      ${INSPECT_FSTYPE} | Used ${INSPECT_FS_USED} / ${INSPECT_FS_SIZE} (${INSPECT_FS_PCT}, avail ${INSPECT_FS_AVAIL})"
    log "INFO" "    UUID / LABEL:    UUID=${INSPECT_UUID} | LABEL=${INSPECT_LABEL}"
    log "INFO" "  [Guest OS & Packages]"
    log "INFO" "    OS / Version:    ${INSPECT_OS_PRETTY} (Debian ${INSPECT_DEBIAN_VER})"
    log "INFO" "    grub-pc:         $( [[ "${INSPECT_HAS_GRUB_PC:-0}" == "1" ]] && echo "INSTALLED" || echo "MISSING" )"
    log "INFO" "    grub-pc-bin:     $( [[ "${INSPECT_HAS_GRUB_PC_BIN:-0}" == "1" ]] && echo "INSTALLED" || echo "MISSING" )"
    log "INFO" "    Newest Kernel:   ${INSPECT_NEWEST_KERNEL} (initrd: $( [[ "${INSPECT_HAS_NEWEST_INITRD:-0}" == "1" ]] && echo "OK" || echo "MISSING" ))"
    log "INFO" "    All Kernels:     ${INSPECT_INSTALLED_KERNELS}"
    log "INFO" "    Chroot Test:     $( [[ "${INSPECT_CHROOT_COMPAT:-0}" == "1" ]] && echo "OK (${INSPECT_CHROOT_GRUB_VER})" || echo "FAILED (${INSPECT_CHROOT_GRUB_VER})" )"
    log "INFO" "  [Bootloader & Config]"
    log "INFO" "    MBR core.img:    $( [[ "${INSPECT_HAS_GRUB_I386:-0}" == "1" ]] && echo "PRESENT" || echo "MISSING (needs grub-install)" )"
    log "INFO" "    grub.cfg:        $( [[ "${INSPECT_HAS_GRUB_CFG:-0}" == "1" ]] && echo "PRESENT" || echo "MISSING" ) | insmod part_msdos: $( [[ "${INSPECT_HAS_INSMOD_MSDOS:-0}" == "1" ]] && echo "YES" || echo "NO (needs update-grub)" )"
    log "INFO" "    GRUB Serial:     ${INSPECT_GRUB_SERIAL_SPEED} baud (Ganeti serial_speed=${CURR_SERIAL_SPEED:-unknown})"
    log "INFO" "    /etc/fstab root: ${INSPECT_FSTAB_ROOT} (bare /dev/vda rewrite needed: $( [[ "${INSPECT_FSTAB_VDA_RAW:-0}" == "1" ]] && echo "YES" || echo "NO" ))"
    log "INFO" "  [Network & Hypervisor]"
    log "INFO" "    Guest IP/Ifaces: ${GUEST_IP:-unknown} (${INSPECT_NET_IFACES}) | eth0 naming preserved: $( [[ "${INSPECT_NET_SAFE_ETH0:-0}" == "1" ]] && echo "YES" || echo "NO" )"
    log "INFO" "    Primary QEMU:    ${HOST_QEMU_VER}"
    log "INFO" "    cpu_type=kvm64:  $( [[ "$NEED_CPU_KVM64" == true ]] && echo "REQUIRED (QEMU ${HOST_QEMU_MAJOR}.x + Linux ${INSPECT_NEWEST_KERNEL})" || echo "not required" )"
    log "INFO" "  [Planned Modifications]"
    for m in "${MODS_PLANNED[@]}"; do
        log "INFO" "    * $m"
    done
    if (( ${#WARNINGS[@]} > 0 )); then
        log "WARNING" "  [Warnings]"
        for w in "${WARNINGS[@]}"; do
            log "WARNING" "    ! $w"
        done
    fi
    if (( ${#BLOCKERS[@]} > 0 )); then
        log "ERROR" "  [BLOCKERS]"
        for b in "${BLOCKERS[@]}"; do
            log "ERROR" "    X $b"
        done
    else
        log "SUCCESS" "  [Readiness] ALL PRE-FLIGHT REQUIREMENTS SATISFIED."
    fi
    log "INFO" "================================================================="
    echo ""
}

wait_for_ssh() {
    local target="$1"
    local timeout="${2:-180}"
    local start_time
    start_time=$(date +%s)
    log "INFO" "Waiting for SSH on $target (timeout: ${timeout}s)..."
    while true; do
        if "$KSSH" -o ConnectTimeout=5 -o BatchMode=yes "root@$target" "uptime" >/dev/null 2>&1; then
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

# Wait for network / SSH TCP port reachability without needing an SSH account
wait_for_network() {
    local target_ip="$1"
    local timeout="${2:-180}"
    local start_time
    start_time=$(date +%s)

    if [[ -z "$target_ip" || "$target_ip" == "unknown" ]]; then
        target_ip="$INSTANCE_NAME"
    fi

    log "INFO" "Waiting for network & TCP/22 banner on $target_ip (no SSH login; timeout: ${timeout}s)..."
    while true; do
        if "$KSSH" "root@$MASTER_NODE" "ping -c 1 -W 2 $target_ip >/dev/null 2>&1 && timeout 3 bash -c '</dev/tcp/$target_ip/22' 2>/dev/null" >/dev/null 2>&1; then
            local elapsed=$(( $(date +%s) - start_time ))
            log "SUCCESS" "Host $target_ip is reachable (ICMP + TCP/22 open) after ${elapsed}s."
            return 0
        fi
        if (( $(date +%s) - start_time >= timeout )); then
            log "WARNING" "Timeout waiting for $target_ip (ICMP+TCP/22) after ${timeout}s. Check console: kssh root@$MASTER_NODE 'gnt-instance console $INSTANCE_NAME'"
            return 1
        fi
        sleep 4
    done
}

# Build dynamic Ganeti -H parameter string for Step 6
build_hv_modify_args() {
    local params="initrd_path=,kernel_path="
    if [[ "$CHROOT_MODE" == true ]]; then
        params="root_path=/dev/vda1,${params}"
    fi
    if [[ "$NEED_CPU_KVM64" == true ]]; then
        params="${params},cpu_type=kvm64"
    fi
    if [[ -n "$NEED_SERIAL_SPEED" ]]; then
        params="${params},serial_speed=${NEED_SERIAL_SPEED}"
    fi
    echo "$params"
}

# STEP 1: Pre-flight checks and preparation
step_1_preflight() {
    log "STEP" "=== [1/8] Pre-flight validation and preparation ==="

    log "INFO" "Verifying connectivity to primary node $PRIMARY_NODE_SHORT..."
    "$KSSH" "root@$PRIMARY_NODE_SHORT" "hostname" >/dev/null || die "Cannot reach primary node $PRIMARY_NODE_SHORT via SSH."

    if [[ -n "$SECONDARY_NODE_SHORT" && "$SECONDARY_NODE_SHORT" != "None" ]]; then
        log "INFO" "Verifying connectivity to secondary node $SECONDARY_NODE_SHORT..."
        "$KSSH" "root@$SECONDARY_NODE_SHORT" "hostname" >/dev/null || die "Cannot reach secondary node $SECONDARY_NODE_SHORT via SSH."
    fi

    log "INFO" "Checking free space in Volume Group on $PRIMARY_NODE_SHORT..."
    VG_NAME=$(echo "$LOGICAL_ID" | cut -d/ -f1)
    VG_FREE_GB=$("$KSSH" "root@$PRIMARY_NODE_SHORT" "vgs --noheadings --units g --nosuffix -o vg_free $VG_NAME" | awk 'NR==1 {printf "%d", $1}')
    log "INFO" "  VG '$VG_NAME' free space: ${VG_FREE_GB} GB."

    # Check guest SSH reachability (non-fatal in --dry-run or --chroot)
    GUEST_SSH_OK=false
    GUEST_TARGET=""
    if [[ "$CHROOT_MODE" != true ]]; then
        log "INFO" "Testing SSH connectivity to guest instance $INSTANCE_NAME..."
        if "$KSSH" -o ConnectTimeout=5 -o BatchMode=yes "root@$INSTANCE_NAME" "uptime" >/dev/null 2>&1; then
            GUEST_SSH_OK=true
            GUEST_TARGET="$INSTANCE_NAME"
        elif "$KSSH" -o ConnectTimeout=5 -o BatchMode=yes "root@$SHORT_NAME" "uptime" >/dev/null 2>&1; then
            GUEST_SSH_OK=true
            GUEST_TARGET="$SHORT_NAME"
        else
            if [[ "$DRY_RUN" == true ]]; then
                log "WARNING" "No root SSH access to $INSTANCE_NAME — automatically using --chroot inspection mode for dry-run."
                CHROOT_MODE=true
            else
                die "Cannot reach guest instance $INSTANCE_NAME via SSH. Re-run with --chroot if you have no account on the VM."
            fi
        fi
    fi

    # Always run read-only LVM snapshot exploration in --dry-run or --chroot
    if [[ "$DRY_RUN" == true || "$CHROOT_MODE" == true ]]; then
        inspect_via_lvm_snapshot
    fi

    # In --dry-run, stop here without modifying guest, local backups, or remote /srv/gnt-info
    if [[ "$DRY_RUN" == true ]]; then
        log "DRY-RUN" "Read-only exploration complete. No files were modified on $MASTER_NODE, $PRIMARY_NODE_SHORT, or $INSTANCE_NAME."
        return 0
    fi

    # Abort live run if any pre-flight blockers were detected
    if (( ${#BLOCKERS[@]} > 0 )); then
        die "Pre-flight failed with ${#BLOCKERS[@]} blocker(s). Resolve issues listed above before running live migration."
    fi

    # Save local pre-flight backups
    log "INFO" "Saving pre-flight state locally to $REMOTE_BACKUP_DIR/$SHORT_NAME/..."
    mkdir -p "$REMOTE_BACKUP_DIR/$SHORT_NAME"
    printf '%s\n' "$INSTANCE_INFO" > "$REMOTE_BACKUP_DIR/$SHORT_NAME/gnt-instance-info.before.txt"

    if [[ "$CHROOT_MODE" == true ]]; then
        printf '%s\n' "$INSPECT_REPORT" > "$REMOTE_BACKUP_DIR/$SHORT_NAME/lvm-inspect.before.txt"
    else
        "$KSSH" "root@$GUEST_TARGET" "cat /etc/fstab" > "$REMOTE_BACKUP_DIR/$SHORT_NAME/fstab.orig"
        "$KSSH" "root@$GUEST_TARGET" "blkid" > "$REMOTE_BACKUP_DIR/$SHORT_NAME/blkid.orig"
        "$KSSH" "root@$GUEST_TARGET" "uname -a" > "$REMOTE_BACKUP_DIR/$SHORT_NAME/uname.orig"
        "$KSSH" "root@$GUEST_TARGET" "ip -br a" > "$REMOTE_BACKUP_DIR/$SHORT_NAME/ip_addr.orig"

        ORIG_UUID=$("$KSSH" "root@$GUEST_TARGET" "blkid -s UUID -o value /dev/vda || true" | tr -d '\r\n')
        log "INFO" "Current root filesystem UUID: $ORIG_UUID"

        # Pre-configure APT and pre-download packages inside guest
        log "INFO" "Checking guest package repository and pre-caching grub-pc / linux-image..."
        "$KSSH" "root@$GUEST_TARGET" "sh" << 'EOF'
set -e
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
DEBIAN_FRONTEND=noninteractive apt-get install -d -y grub-pc linux-image-amd64 || true
EOF
    fi

    # Deploy updated partition insertion script to primary node (live mode only)
    log "INFO" "Deploying updated lv-insert-part.sh to $PRIMARY_NODE_SHORT:/srv/gnt-info/..."
    cat "${SCRIPT_DIR}/lv-insert-part.sh" | "$KSSH" "root@$PRIMARY_NODE_SHORT" "cat > /srv/gnt-info/lv-insert-part.sh && chmod +x /srv/gnt-info/lv-insert-part.sh"

    log "SUCCESS" "Pre-flight checks and backups completed."
}

# STEP 2: Stop instance and convert to plain
step_2_stop_and_convert_plain() {
    log "STEP" "=== [2/8] Stopping instance and converting to plain disk template ==="
    if [[ "$DRY_RUN" == true ]]; then
        log "DRY-RUN" "Would execute on $MASTER_NODE: gnt-instance stop $INSTANCE_NAME"
        if [[ "$DISK_TEMPLATE" == "drbd" ]]; then
            log "DRY-RUN" "Would execute on $MASTER_NODE: gnt-instance modify -t plain $INSTANCE_NAME"
        fi
        return 0
    fi

    log "INFO" "Stopping instance $INSTANCE_NAME..."
    "$KSSH" "root@$MASTER_NODE" "gnt-instance stop $INSTANCE_NAME"

    if [[ "$DISK_TEMPLATE" == "drbd" ]]; then
        log "INFO" "Converting disk template from drbd to plain..."
        "$KSSH" "root@$MASTER_NODE" "gnt-instance modify -t plain $INSTANCE_NAME"
    fi

    # Refresh LV path after plain conversion
    LOGICAL_ID=$("$KSSH" "root@$MASTER_NODE" "gnt-instance info --static $INSTANCE_NAME" | grep "logical_id:" | head -1 | awk -F'logical_id: ' '{print $2}' | awk '{print $1}')
    LV_PATH="/dev/$LOGICAL_ID"
    log "INFO" "Active plain LV path on $PRIMARY_NODE_SHORT: $LV_PATH"

    log "SUCCESS" "Instance stopped and plain disk template configured."
}

# STEP 3: Insert partition table on primary node (+ chroot GRUB if --chroot)
step_3_insert_partition() {
    log "STEP" "=== [3/8] Inserting partition table on primary node ($PRIMARY_NODE_SHORT) ==="
    local part_flags=""
    [[ "$CHROOT_MODE" == true ]] && part_flags="--install-grub"
    [[ "$DEBUG" == true ]] && part_flags="${part_flags} --debug"

    if [[ "$DRY_RUN" == true ]]; then
        log "DRY-RUN" "Would deploy ${SCRIPT_DIR}/lv-insert-part.sh -> $PRIMARY_NODE_SHORT:/srv/gnt-info/lv-insert-part.sh"
        log "DRY-RUN" "Would execute on $PRIMARY_NODE_SHORT: /srv/gnt-info/lv-insert-part.sh ${part_flags} $LV_PATH"
        return 0
    fi

    log "INFO" "Ensuring LV is active on $PRIMARY_NODE_SHORT: $LV_PATH..."
    "$KSSH" "root@$PRIMARY_NODE_SHORT" "lvchange -ay $LV_PATH 2>/dev/null || true"

    log "INFO" "Executing /srv/gnt-info/lv-insert-part.sh ${part_flags} $LV_PATH on $PRIMARY_NODE_SHORT..."
    "$KSSH" "root@$PRIMARY_NODE_SHORT" "/srv/gnt-info/lv-insert-part.sh ${part_flags} $LV_PATH"

    log "INFO" "Verifying partition table layout on $PRIMARY_NODE_SHORT..."
    PART_CHECK=$("$KSSH" "root@$PRIMARY_NODE_SHORT" "fdisk -l $LV_PATH" || true)
    echo "$PART_CHECK"
    if ! echo "$PART_CHECK" | grep -q "2048.*Linux"; then
        die "Partition table verification failed on $LV_PATH on $PRIMARY_NODE_SHORT!"
    fi

    log "SUCCESS" "Partition table inserted$( [[ "$CHROOT_MODE" == true ]] && echo " and GRUB installed via chroot" || true )."
}

# STEP 4: Boot VM using host kernel with root_path=/dev/vda1
step_4_boot_vda1() {
    log "STEP" "=== [4/8] Modifying root_path=/dev/vda1 and starting instance ==="
    if [[ "$CHROOT_MODE" == true ]]; then
        log "INFO" "Skipping Step 4 in --chroot mode (GRUB already installed offline in Step 3; root_path=/dev/vda1 applied in Step 6)."
        return 0
    fi
    if [[ "$DRY_RUN" == true ]]; then
        log "DRY-RUN" "Would execute on $MASTER_NODE: gnt-instance modify -H root_path=/dev/vda1 $INSTANCE_NAME"
        log "DRY-RUN" "Would execute on $MASTER_NODE: gnt-instance start $INSTANCE_NAME"
        return 0
    fi

    log "INFO" "Modifying hypervisor parameter root_path=/dev/vda1..."
    "$KSSH" "root@$MASTER_NODE" "gnt-instance modify -H root_path=/dev/vda1 $INSTANCE_NAME"

    log "INFO" "Starting instance $INSTANCE_NAME..."
    "$KSSH" "root@$MASTER_NODE" "gnt-instance start $INSTANCE_NAME"

    wait_for_ssh "$INSTANCE_NAME" 180

    log "INFO" "Verifying partition mounting inside guest..."
    GUEST_ROOT=$("$KSSH" "root@$INSTANCE_NAME" "findmnt -no SOURCE / || lsblk -no NAME,MOUNTPOINT | grep ' /$'")
    log "INFO" "Guest root device: $GUEST_ROOT"
    if ! echo "$GUEST_ROOT" | grep -q "vda1"; then
        die "Guest did not mount /dev/vda1 as root (current: $GUEST_ROOT)!"
    fi

    log "SUCCESS" "Instance booted with partition /dev/vda1."
}

# STEP 5: Install & configure GRUB inside VM (SSH mode only)
step_5_install_grub() {
    log "STEP" "=== [5/8] Installing GRUB and configuring bootloader inside VM ==="
    if [[ "$CHROOT_MODE" == true ]]; then
        log "INFO" "Skipping Step 5 in --chroot mode (GRUB MBR + update-grub already completed offline in Step 3)."
        return 0
    fi
    if [[ "$DRY_RUN" == true ]]; then
        log "DRY-RUN" "Would install grub-pc, configure /etc/default/grub, and run grub-install /dev/vda via SSH"
        return 0
    fi

    log "INFO" "Executing GRUB configuration and installation inside $INSTANCE_NAME..."
    "$KSSH" "root@$INSTANCE_NAME" "sh" << 'EOF'
set -xe

echo "grub-pc grub-pc/install_devices multiselect /dev/vda" | debconf-set-selections

DEBIAN_FRONTEND=noninteractive apt-get install -y \
    -o Dpkg::Options::="--force-confdef" \
    -o Dpkg::Options::="--force-confold" \
    grub-pc linux-image-amd64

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

if ! grub-install /dev/vda; then
    echo "Warning: Initial grub-install failed. Wiping post-MBR gap sectors 1..2047..."
    dd if=/dev/zero of=/dev/vda seek=1 count=2047 conv=notrunc status=none
    grub-install /dev/vda
fi

update-grub
grep -q "vmlinuz" /boot/grub/grub.cfg || (echo "ERROR: No vmlinuz found in grub.cfg" && exit 1)
EOF

    log "SUCCESS" "GRUB installed and configured inside VM."
}

# STEP 6: Switch Ganeti hypervisor to VM kernel
step_6_switch_kernel() {
    log "STEP" "=== [6/8] Switching Ganeti hypervisor to boot directly from disk ==="
    local hv_args
    hv_args=$(build_hv_modify_args)

    local orig_k orig_i
    orig_k=$(echo "$CURR_KERNEL" | awk '{print $1}')
    orig_i=$(echo "$CURR_INITRD" | awk '{print $1}')

    if [[ "$DRY_RUN" == true ]]; then
        if [[ "$CHROOT_MODE" != true ]]; then
            log "DRY-RUN" "Would execute on $MASTER_NODE: gnt-instance stop $INSTANCE_NAME"
        fi
        log "DRY-RUN" "Would execute on $MASTER_NODE: gnt-instance modify -H ${hv_args} $INSTANCE_NAME"
        log "DRY-RUN" "Would execute on $MASTER_NODE: gnt-instance start $INSTANCE_NAME"
        if [[ -n "$orig_k" && "$orig_k" != "default" ]]; then
            log "DRY-RUN" "Rollback command if internal boot fails:"
            log "DRY-RUN" "  gnt-instance modify -H kernel_path=${orig_k},initrd_path=${orig_i} $INSTANCE_NAME && gnt-instance reboot $INSTANCE_NAME"
        fi
        return 0
    fi

    if [[ "$CHROOT_MODE" != true ]]; then
        log "INFO" "Stopping instance $INSTANCE_NAME..."
        "$KSSH" "root@$MASTER_NODE" "gnt-instance stop $INSTANCE_NAME"
    else
        local cur_state
        cur_state=$("$KSSH" "root@$MASTER_NODE" "gnt-instance list --no-headers -o status $INSTANCE_NAME" | tr -d ' \r\n')
        if [[ "$cur_state" == "running" ]]; then
            log "INFO" "Stopping instance $INSTANCE_NAME..."
            "$KSSH" "root@$MASTER_NODE" "gnt-instance stop $INSTANCE_NAME"
        fi
    fi

    log "INFO" "Modifying hypervisor parameters: -H ${hv_args}"
    "$KSSH" "root@$MASTER_NODE" "gnt-instance modify -H ${hv_args} $INSTANCE_NAME"

    if [[ -n "$orig_k" && "$orig_k" != "default" ]]; then
        log "INFO" "Instant rollback command (if needed):"
        log "INFO" "  gnt-instance modify -H kernel_path=${orig_k},initrd_path=${orig_i} $INSTANCE_NAME && gnt-instance reboot $INSTANCE_NAME"
    fi

    log "INFO" "Starting instance $INSTANCE_NAME..."
    "$KSSH" "root@$MASTER_NODE" "gnt-instance start $INSTANCE_NAME"

    if [[ "$CHROOT_MODE" == true ]]; then
        wait_for_network "$GUEST_IP" 180 || die "Instance did not respond on network (${GUEST_IP:-$INSTANCE_NAME}) after internal kernel boot! Inspect console or run rollback command above."
    else
        wait_for_ssh "$INSTANCE_NAME" 180
    fi

    log "SUCCESS" "Instance started with internal kernel configuration."
}

# STEP 7: Verify guest booted internal kernel
step_7_verify_internal_kernel() {
    log "STEP" "=== [7/8] Verifying internal kernel execution ==="
    if [[ "$DRY_RUN" == true ]]; then
        if [[ "$CHROOT_MODE" == true ]]; then
            log "DRY-RUN" "Would verify Ganeti running state, empty kernel_path/initrd_path, and ICMP+TCP/22 reachability on ${GUEST_IP:-$INSTANCE_NAME}"
        else
            log "DRY-RUN" "Would verify uname -r and disk partitions inside guest via SSH"
        fi
        return 0
    fi

    local cur_state curr_k
    cur_state=$("$KSSH" "root@$MASTER_NODE" "gnt-instance list --no-headers -o status $INSTANCE_NAME" | tr -d ' \r\n')
    curr_k=$("$KSSH" "root@$MASTER_NODE" "gnt-instance info $INSTANCE_NAME" | grep "kernel_path:" | head -1 | awk '{print $2}')

    if [[ "$cur_state" != "running" ]]; then
        die "Instance $INSTANCE_NAME is not running (state: $cur_state)!"
    fi
    if [[ -n "$curr_k" && "$curr_k" != "default" ]]; then
        die "Instance is still configured with external kernel: $curr_k"
    fi

    if [[ "$CHROOT_MODE" == true ]]; then
        local target_probe="${GUEST_IP:-$INSTANCE_NAME}"
        local ssh_banner
        ssh_banner=$("$KSSH" "root@$MASTER_NODE" "timeout 5 bash -c 'exec 3<>/dev/tcp/$target_probe/22; head -n 1 <&3' 2>/dev/null || true" | tr -d '\r\n')
        log "INFO" "Ganeti state: $cur_state | kernel_path: $curr_k"
        log "INFO" "Guest network probe ($target_probe:22): ${ssh_banner:-open (no banner)}"
        log "INFO" "Optional visual console check: kssh root@$MASTER_NODE \"gnt-instance console $INSTANCE_NAME\""
        log "SUCCESS" "Guest is running on internal kernel and reachable over network."
        return 0
    fi

    BOOTED_KERNEL=$("$KSSH" "root@$INSTANCE_NAME" "uname -r" | tr -d '\r\n')
    GUEST_ROOT=$("$KSSH" "root@$INSTANCE_NAME" "findmnt -no SOURCE / || lsblk -no NAME,MOUNTPOINT | grep ' /$'")
    log "INFO" "Booted kernel version: $BOOTED_KERNEL"
    log "INFO" "Root mount device:     $GUEST_ROOT"

    HOST_KERNEL=$("$KSSH" "root@$PRIMARY_NODE_SHORT" "uname -r" | tr -d '\r\n')
    log "INFO" "Host kernel version:   $HOST_KERNEL"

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
        log "DRY-RUN" "Would execute on $MASTER_NODE: gnt-instance stop $INSTANCE_NAME"
        log "DRY-RUN" "Would execute on $MASTER_NODE: gnt-instance modify --no-wait-for-sync -t drbd -n $SECONDARY_NODE_SHORT $INSTANCE_NAME"
        log "DRY-RUN" "Would execute on $MASTER_NODE: gnt-instance start $INSTANCE_NAME"
        return 0
    fi

    log "INFO" "Stopping instance $INSTANCE_NAME for DRBD conversion..."
    "$KSSH" "root@$MASTER_NODE" "gnt-instance stop $INSTANCE_NAME"

    log "INFO" "Converting disk template to drbd (--no-wait-for-sync) with secondary node $SECONDARY_NODE_SHORT..."
    "$KSSH" "root@$MASTER_NODE" "gnt-instance modify --no-wait-for-sync -t drbd -n $SECONDARY_NODE_SHORT $INSTANCE_NAME"

    log "INFO" "Starting instance $INSTANCE_NAME..."
    "$KSSH" "root@$MASTER_NODE" "gnt-instance start $INSTANCE_NAME"

    if [[ "$CHROOT_MODE" == true ]]; then
        wait_for_network "$GUEST_IP" 180 || log "WARNING" "Network probe timed out after DRBD start; inspect console."
    else
        wait_for_ssh "$INSTANCE_NAME" 180
    fi

    log "INFO" "Checking DRBD synchronization status..."
    DRBD_STATUS=$("$KSSH" "root@$MASTER_NODE" "gnt-instance info $INSTANCE_NAME" | grep -A 8 "Disks:" || true)
    echo "$DRBD_STATUS"

    log "SUCCESS" "DRBD restored and instance restarted."
}

# Print final migration summary
print_summary() {
    if [[ "$DRY_RUN" == true ]]; then
        log "INFO" "Dry-run finished. Review the exploration report and planned commands above."
        if (( ${#BLOCKERS[@]} > 0 )); then
            exit 2
        fi
        return 0
    fi

    log "INFO" "============================================================"
    log "INFO" "              MIGRATION COMPLETE SUMMARY                    "
    log "INFO" "============================================================"
    log "INFO" "Instance:     $INSTANCE_NAME"
    log "INFO" "Primary Node: $PRIMARY_NODE_SHORT"
    log "INFO" "Secondary:    ${SECONDARY_NODE_SHORT:-None}"
    if [[ "$CHROOT_MODE" == true ]]; then
        log "INFO" "Mode:         chroot (offline GRUB, no guest SSH)"
        log "INFO" "Guest IP:     ${GUEST_IP:-unknown}"
    else
        local fqdn ip_out kernel_out lsblk_out
        fqdn=$("$KSSH" "root@$INSTANCE_NAME" "hostname -f" 2>/dev/null || echo "$INSTANCE_NAME")
        ip_out=$("$KSSH" "root@$INSTANCE_NAME" "ip -br a | grep -v 'lo '" 2>/dev/null || true)
        kernel_out=$("$KSSH" "root@$INSTANCE_NAME" "uname -a" 2>/dev/null || true)
        lsblk_out=$("$KSSH" "root@$INSTANCE_NAME" "lsblk" 2>/dev/null || true)
        log "INFO" "FQDN:         $fqdn"
        log "INFO" "Kernel:       $kernel_out"
        log "INFO" "Network Interfaces:"
        echo "$ip_out"
        log "INFO" "Block Devices:"
        echo "$lsblk_out"
    fi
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
