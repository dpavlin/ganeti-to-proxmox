#!/bin/sh
# ==============================================================================
# lv-insert-part.sh
# Insert a bootable MBR partition table at sector 2048 (1 MiB offset) on an
# unpartitioned Ganeti LVM logical volume, preserving ext4 UUID and LABEL.
#
# Modes:
#   default        Insert MBR partition table, copy filesystem via LVM snapshot,
#                  preserve UUID/LABEL, update /dev/vda -> /dev/vda1 in fstab.
#   --dry-run      Read-only LVM snapshot inspection of the target LV (safe on
#                  a running VM): reports partition state, OS, kernels, GRUB
#                  packages/config, fstab, network naming, and chroot readiness.
#   --install-grub After partition insertion, attach LV via losetup -P, chroot
#                  into the guest filesystem, run grub-install + update-grub,
#                  and verify core.img + insmod part_msdos (no VM SSH needed).
#   --debug        Enable verbose shell debug output.
#
# Usage:
#   lv-insert-part.sh [--dry-run] [--install-grub] [--snap-size 2G] [--debug] /path/to/lv
# ==============================================================================

set -eu

DRY_RUN=0
INSTALL_GRUB=0
GRUB_ONLY=0
DEBUG=0
INSPECT_SNAP_SIZE="2G"
LV_TARGET=""

log() {
	printf '[lv-insert-part] [%s] %s\n' "$1" "$2" >&2
}

dbg() {
	if [ "$DEBUG" -eq 1 ]; then
		printf '[lv-insert-part] [DEBUG] %s\n' "$1" >&2
	fi
}

die() {
	log "FATAL" "$1"
	exit 1
}

usage() {
	cat >&2 <<EOF
Usage: $0 [OPTIONS] /path/to/lv

Options:
  --dry-run           Inspect LV via temporary read-only LVM snapshot (no changes)
  --install-grub      Install GRUB to MBR and run update-grub inside chroot after partitioning
  --grub-only         Run chroot GRUB installation only on an already-partitioned LV
  --snap-size <size>  Snapshot COW size for --dry-run inspection (default: 2G)
  --debug             Enable verbose debug logging
  -h, --help          Show this help
EOF
	exit 1
}

while [ $# -gt 0 ]; do
	case "$1" in
		--dry-run)
			DRY_RUN=1
			shift
			;;
		--install-grub)
			INSTALL_GRUB=1
			shift
			;;
		--grub-only)
			GRUB_ONLY=1
			shift
			;;
		--snap-size)
			[ $# -ge 2 ] || usage
			INSPECT_SNAP_SIZE="$2"
			shift 2
			;;
		--debug|-v)
			DEBUG=1
			shift
			;;
		-h|--help)
			usage
			;;
		-*)
			log "ERROR" "Unknown option: $1"
			usage
			;;
		*)
			LV_TARGET="$1"
			shift
			;;
	esac
done

if [ -z "$LV_TARGET" ] || [ ! -e "$LV_TARGET" ]; then
	log "ERROR" "Logical volume path missing or does not exist: '$LV_TARGET'"
	usage
fi

if [ "$DEBUG" -eq 1 ]; then
	dbg "DRY_RUN=$DRY_RUN INSTALL_GRUB=$INSTALL_GRUB INSPECT_SNAP_SIZE=$INSPECT_SNAP_SIZE LV_TARGET=$LV_TARGET"
fi

# Resolve VG, LV name, and size
LV_INFO=$(lvs --noheadings --units g --nosuffix -o vg_name,lv_name,lv_size "$LV_TARGET" | awk 'NR==1 {print $1, $2, $3}')
[ -n "$LV_INFO" ] || die "Failed to query LVM metadata for $LV_TARGET"

VG_NAME=$(printf '%s\n' "$LV_INFO" | awk '{print $1}')
LV_NAME=$(printf '%s\n' "$LV_INFO" | awk '{print $2}')
LV_SIZE_G=$(printf '%s\n' "$LV_INFO" | awk '{print $3}')
LV_SIZE_RAW=$(lvs --noheadings -o lv_size "$LV_TARGET" | awk 'NR==1 {print $1}')
LV_DEV="/dev/$VG_NAME/$LV_NAME"

dbg "Resolved LV: VG=$VG_NAME LV=$LV_NAME SIZE=${LV_SIZE_G}G (raw=$LV_SIZE_RAW) DEV=$LV_DEV"

# Global cleanup tracking
CLEANUP_CHROOT_MNT=""
CLEANUP_MNT_NEW=""
CLEANUP_MNT_SNAP=""
CLEANUP_LOOP=""
CLEANUP_INSPECT_SNAP=""

cleanup() {
	rc=$?
	dbg "Running cleanup (rc=$rc)..."
	if [ -n "$CLEANUP_CHROOT_MNT" ]; then
		for sub in run sys proc dev/pts dev; do
			if mountpoint -q "$CLEANUP_CHROOT_MNT/$sub" 2>/dev/null; then
				umount "$CLEANUP_CHROOT_MNT/$sub" 2>/dev/null || umount -l "$CLEANUP_CHROOT_MNT/$sub" 2>/dev/null || true
			fi
		done
		if mountpoint -q "$CLEANUP_CHROOT_MNT" 2>/dev/null; then
			umount "$CLEANUP_CHROOT_MNT" 2>/dev/null || true
		fi
		rmdir "$CLEANUP_CHROOT_MNT" 2>/dev/null || true
	fi
	if [ -n "$CLEANUP_MNT_NEW" ]; then
		if mountpoint -q "$CLEANUP_MNT_NEW" 2>/dev/null; then
			umount "$CLEANUP_MNT_NEW" 2>/dev/null || true
		fi
		rmdir "$CLEANUP_MNT_NEW" 2>/dev/null || true
	fi
	if [ -n "$CLEANUP_MNT_SNAP" ]; then
		if mountpoint -q "$CLEANUP_MNT_SNAP" 2>/dev/null; then
			umount "$CLEANUP_MNT_SNAP" 2>/dev/null || true
		fi
		rmdir "$CLEANUP_MNT_SNAP" 2>/dev/null || true
	fi
	if [ -n "$CLEANUP_LOOP" ]; then
		losetup -d "$CLEANUP_LOOP" 2>/dev/null || true
	fi
	if [ -n "$CLEANUP_INSPECT_SNAP" ] && [ -e "$CLEANUP_INSPECT_SNAP" ]; then
		lvremove -f "$CLEANUP_INSPECT_SNAP" >/dev/null 2>&1 || true
	fi
	return $rc
}

trap cleanup EXIT INT TERM

# ==============================================================================
# MODE 1: --dry-run (Read-only LVM snapshot inspection)
# ==============================================================================
run_dry_run_inspect() {
	SNAP_NAME="${LV_NAME}.inspect.$$"
	SNAP_DEV="/dev/$VG_NAME/$SNAP_NAME"
	MNT_DIR="/tmp/${LV_NAME}.inspect.$$"

	log "INFO" "Creating temporary read-only LVM snapshot ($INSPECT_SNAP_SIZE) of $LV_DEV..."
	lvcreate -s -L "$INSPECT_SNAP_SIZE" -n "$SNAP_NAME" "$LV_DEV" >/dev/null
	CLEANUP_INSPECT_SNAP="$SNAP_DEV"

	PTTYPE=$(blkid -p -s PTTYPE -o value "$SNAP_DEV" 2>/dev/null || true)
	FSTYPE=$(blkid -c /dev/null -s TYPE -o value "$SNAP_DEV" 2>/dev/null || true)
	UUID=$(blkid -c /dev/null -s UUID -o value "$SNAP_DEV" 2>/dev/null || true)
	LABEL=$(blkid -c /dev/null -s LABEL -o value "$SNAP_DEV" 2>/dev/null || true)

	MOUNT_SRC="$SNAP_DEV"
	PART_STATUS="unpartitioned"
	if [ -n "$PTTYPE" ]; then
		LOOP_DEV=$(losetup -f -P -r --show "$SNAP_DEV")
		CLEANUP_LOOP="$LOOP_DEV"
		if [ -b "${LOOP_DEV}p1" ]; then
			PART_STATUS="partitioned:$PTTYPE"
			MOUNT_SRC="${LOOP_DEV}p1"
			FSTYPE=$(blkid -c /dev/null -s TYPE -o value "$MOUNT_SRC" 2>/dev/null || true)
			UUID=$(blkid -c /dev/null -s UUID -o value "$MOUNT_SRC" 2>/dev/null || true)
			LABEL=$(blkid -c /dev/null -s LABEL -o value "$MOUNT_SRC" 2>/dev/null || true)
		else
			dbg "blkid reported PTTYPE=$PTTYPE but ${LOOP_DEV}p1 does not exist (stray boot signature on raw fs); treating as unpartitioned"
		fi
	fi

	mkdir -p "$MNT_DIR"
	CLEANUP_MNT_SNAP="$MNT_DIR"
	dbg "Mounting $MOUNT_SRC read-only at $MNT_DIR (fstype=$FSTYPE)"
	if [ "$FSTYPE" = "ext4" ] || [ "$FSTYPE" = "ext3" ]; then
		mount -o ro,noload "$MOUNT_SRC" "$MNT_DIR"
	else
		mount -o ro "$MOUNT_SRC" "$MNT_DIR"
	fi

	# Disk usage
	DF_LINE=$(df -BG "$MNT_DIR" | awk 'NR==2 {print $2, $3, $4, $5}')
	FS_SIZE=$(printf '%s\n' "$DF_LINE" | awk '{print $1}')
	FS_USED=$(printf '%s\n' "$DF_LINE" | awk '{print $2}')
	FS_AVAIL=$(printf '%s\n' "$DF_LINE" | awk '{print $3}')
	FS_PCT=$(printf '%s\n' "$DF_LINE" | awk '{print $4}')

	# OS detection
	OS_PRETTY="unknown"
	OS_CODENAME="unknown"
	DEBIAN_VER="unknown"
	if [ -f "$MNT_DIR/etc/os-release" ]; then
		OS_PRETTY=$(awk -F= '/^PRETTY_NAME=/{gsub(/"/,"",$2); print $2}' "$MNT_DIR/etc/os-release" | head -n 1)
		OS_CODENAME=$(awk -F= '/^VERSION_CODENAME=/{gsub(/"/,"",$2); print $2}' "$MNT_DIR/etc/os-release" | head -n 1)
	fi
	if [ -f "$MNT_DIR/etc/debian_version" ]; then
		DEBIAN_VER=$(tr -d '\r\n' < "$MNT_DIR/etc/debian_version")
	fi

	# Installed packages (grub & linux-image)
	HAS_GRUB_PC=0
	HAS_GRUB_PC_BIN=0
	HAS_GRUB_COMMON=0
	HAS_LINUX_IMAGE=0
	INSTALLED_KERNELS=""
	NEWEST_KERNEL="none"

	if [ -f "$MNT_DIR/var/lib/dpkg/status" ]; then
		PKG_LIST=$(awk '
			/^Package: / { pkg=$2 }
			/^Status: .*install ok installed/ {
				if (pkg ~ /^(grub-pc|grub-pc-bin|grub-common|grub2-common|linux-image-)/) {
					print pkg
				}
			}
		' "$MNT_DIR/var/lib/dpkg/status" | sort)

		printf '%s\n' "$PKG_LIST" | grep -qx 'grub-pc' && HAS_GRUB_PC=1 || true
		printf '%s\n' "$PKG_LIST" | grep -qx 'grub-pc-bin' && HAS_GRUB_PC_BIN=1 || true
		printf '%s\n' "$PKG_LIST" | grep -qx 'grub-common' && HAS_GRUB_COMMON=1 || true
		INSTALLED_KERNELS=$(printf '%s\n' "$PKG_LIST" | grep '^linux-image-[0-9]' | tr '\n' ',' | sed 's/,$//' || true)
		if [ -n "$INSTALLED_KERNELS" ]; then
			HAS_LINUX_IMAGE=1
		fi
	fi

	# /boot kernels & grub state
	BOOT_VMLINUZ=$(ls -1 "$MNT_DIR"/boot/vmlinuz-* 2>/dev/null | sed 's#.*/vmlinuz-##' | sort -V || true)
	if [ -n "$BOOT_VMLINUZ" ]; then
		NEWEST_KERNEL=$(printf '%s\n' "$BOOT_VMLINUZ" | tail -n 1)
		HAS_LINUX_IMAGE=1
	fi
	HAS_NEWEST_INITRD=0
	if [ "$NEWEST_KERNEL" != "none" ] && [ -f "$MNT_DIR/boot/initrd.img-$NEWEST_KERNEL" ]; then
		HAS_NEWEST_INITRD=1
	fi

	HAS_GRUB_I386=0
	[ -d "$MNT_DIR/boot/grub/i386-pc" ] && [ -f "$MNT_DIR/boot/grub/i386-pc/core.img" ] && HAS_GRUB_I386=1 || true

	HAS_GRUB_CFG=0
	HAS_INSMOD_MSDOS=0
	if [ -f "$MNT_DIR/boot/grub/grub.cfg" ]; then
		HAS_GRUB_CFG=1
		grep -q 'insmod part_msdos' "$MNT_DIR/boot/grub/grub.cfg" && HAS_INSMOD_MSDOS=1 || true
	fi

	# /etc/default/grub serial speed & cmdline
	GRUB_SERIAL_SPEED="none"
	GRUB_CMDLINE_ALL=""
	if [ -f "$MNT_DIR/etc/default/grub" ]; then
		GRUB_SERIAL_SPEED=$(grep -E '^[^#]*(--speed=|console=ttyS0,)' "$MNT_DIR/etc/default/grub" | tail -n 1 | sed -nE 's/.*(--speed=|ttyS0,)([0-9]+).*/\2/p' || true)
		[ -n "$GRUB_SERIAL_SPEED" ] || GRUB_SERIAL_SPEED="none"
		GRUB_CMDLINE_ALL=$(grep -E '^GRUB_CMDLINE_LINUX' "$MNT_DIR/etc/default/grub" | tr '\n' '; ' | sed 's/; $//' || true)
	fi

	# /etc/fstab root entry
	FSTAB_ROOT="missing"
	FSTAB_VDA_RAW=0
	if [ -f "$MNT_DIR/etc/fstab" ]; then
		FSTAB_ROOT=$(awk '$1 !~ /^#/ && $2 == "/" {print $1, $3, $4; exit}' "$MNT_DIR/etc/fstab" || true)
		[ -n "$FSTAB_ROOT" ] || FSTAB_ROOT="none"
		if grep -qE '^/dev/vda[[:space:]]+' "$MNT_DIR/etc/fstab"; then
			FSTAB_VDA_RAW=1
		fi
	fi

	# Network interface naming & IP
	NET_IFACES="unknown"
	NET_IP="unknown"
	NET_SAFE_ETH0=0
	if [ -f "$MNT_DIR/etc/network/interfaces" ]; then
		NET_IFACES=$(awk '$1 == "iface" && $2 != "lo" {print $2}' "$MNT_DIR/etc/network/interfaces" | tr '\n' ',' | sed 's/,$//' || true)
		NET_IP=$(awk '$1 == "address" {print $2; exit}' "$MNT_DIR/etc/network/interfaces" | cut -d/ -f1 || true)
		[ -n "$NET_IFACES" ] || NET_IFACES="none"
		[ -n "$NET_IP" ] || NET_IP="unknown"
	fi
	if [ -f "$MNT_DIR/etc/systemd/network/50-virtio-kernel-names.link" ] \
		|| [ -f "$MNT_DIR/etc/systemd/network/99-default.link" ] \
		|| ls "$MNT_DIR"/etc/udev/rules.d/*persistent-net*.rules >/dev/null 2>&1 \
		|| printf '%s' "$GRUB_CMDLINE_ALL" | grep -q 'net.ifnames=0'; then
		NET_SAFE_ETH0=1
	fi

	# Test chroot binary compatibility on this host kernel
	CHROOT_COMPAT=0
	CHROOT_GRUB_VER="unavailable"
	if [ -x "$MNT_DIR/usr/sbin/grub-install" ]; then
		if CHROOT_GRUB_VER=$(chroot "$MNT_DIR" /usr/sbin/grub-install --version 2>&1); then
			CHROOT_COMPAT=1
		fi
	elif [ -x "$MNT_DIR/bin/true" ]; then
		if chroot "$MNT_DIR" /bin/true 2>/dev/null; then
			CHROOT_COMPAT=1
			CHROOT_GRUB_VER="grub-install-missing"
		fi
	fi

	# Emit structured key=value summary to stdout
	cat <<EOF
INSPECT_LV_DEV=$LV_DEV
INSPECT_VG_NAME=$VG_NAME
INSPECT_LV_SIZE_G=$LV_SIZE_G
INSPECT_PART_STATUS=$PART_STATUS
INSPECT_FSTYPE=${FSTYPE:-unknown}
INSPECT_UUID=${UUID:-none}
INSPECT_LABEL=${LABEL:-none}
INSPECT_FS_SIZE=${FS_SIZE:-unknown}
INSPECT_FS_USED=${FS_USED:-unknown}
INSPECT_FS_AVAIL=${FS_AVAIL:-unknown}
INSPECT_FS_PCT=${FS_PCT:-unknown}
INSPECT_OS_PRETTY=$OS_PRETTY
INSPECT_OS_CODENAME=${OS_CODENAME:-unknown}
INSPECT_DEBIAN_VER=$DEBIAN_VER
INSPECT_HAS_GRUB_PC=$HAS_GRUB_PC
INSPECT_HAS_GRUB_PC_BIN=$HAS_GRUB_PC_BIN
INSPECT_HAS_GRUB_COMMON=$HAS_GRUB_COMMON
INSPECT_HAS_LINUX_IMAGE=$HAS_LINUX_IMAGE
INSPECT_NEWEST_KERNEL=$NEWEST_KERNEL
INSPECT_HAS_NEWEST_INITRD=$HAS_NEWEST_INITRD
INSPECT_INSTALLED_KERNELS=${INSTALLED_KERNELS:-none}
INSPECT_HAS_GRUB_I386=$HAS_GRUB_I386
INSPECT_HAS_GRUB_CFG=$HAS_GRUB_CFG
INSPECT_HAS_INSMOD_MSDOS=$HAS_INSMOD_MSDOS
INSPECT_GRUB_SERIAL_SPEED=$GRUB_SERIAL_SPEED
INSPECT_GRUB_CMDLINE=$GRUB_CMDLINE_ALL
INSPECT_FSTAB_ROOT=$FSTAB_ROOT
INSPECT_FSTAB_VDA_RAW=$FSTAB_VDA_RAW
INSPECT_NET_IFACES=$NET_IFACES
INSPECT_NET_IP=$NET_IP
INSPECT_NET_SAFE_ETH0=$NET_SAFE_ETH0
INSPECT_CHROOT_COMPAT=$CHROOT_COMPAT
INSPECT_CHROOT_GRUB_VER=$CHROOT_GRUB_VER
EOF
	log "INFO" "Read-only inspection complete; cleaning up snapshot $SNAP_DEV."
}

# ==============================================================================
# MODE 2: Offline chroot GRUB installation on partitioned LV
# ==============================================================================
install_grub_in_chroot() {
	CHROOT_MNT="/tmp/${LV_NAME}.chroot.$$"

	log "INFO" "Attaching partitioned LV $LV_DEV via losetup --partscan..."
	LOOP_DEV=$(losetup -f -P --show "$LV_DEV")
	CLEANUP_LOOP="$LOOP_DEV"
	dbg "Attached loop device: $LOOP_DEV"

	# Wait briefly for partition node to appear
	PART_DEV="${LOOP_DEV}p1"
	i=0
	while [ ! -b "$PART_DEV" ] && [ "$i" -lt 10 ]; do
		sleep 1
		i=$((i + 1))
	done
	[ -b "$PART_DEV" ] || die "Partition device $PART_DEV did not appear after losetup -P $LV_DEV"

	mkdir -p "$CHROOT_MNT"
	CLEANUP_CHROOT_MNT="$CHROOT_MNT"
	mount "$PART_DEV" "$CHROOT_MNT"

	# Verify guest has grub-install and at least one vmlinuz
	[ -x "$CHROOT_MNT/usr/sbin/grub-install" ] || die "Guest is missing /usr/sbin/grub-install (grub-pc not installed)"
	[ -d "$CHROOT_MNT/usr/lib/grub/i386-pc" ] || die "Guest is missing /usr/lib/grub/i386-pc (grub-pc-bin not installed)"
	ls "$CHROOT_MNT"/boot/vmlinuz-* >/dev/null 2>&1 || die "Guest has no /boot/vmlinuz-* kernel image installed"

	# Bind-mount host pseudo-filesystems required by grub-install / grub-probe
	mount --bind /dev "$CHROOT_MNT/dev"
	mount --bind /dev/pts "$CHROOT_MNT/dev/pts"
	mount --bind /proc "$CHROOT_MNT/proc"
	mount --bind /sys "$CHROOT_MNT/sys"
	if [ -d "$CHROOT_MNT/run" ]; then
		mount --bind /run "$CHROOT_MNT/run"
	fi

	log "INFO" "Running grub-install --target=i386-pc $LOOP_DEV inside chroot..."
	chroot "$CHROOT_MNT" /usr/sbin/grub-install --target=i386-pc "$LOOP_DEV"

	# Avoid leaving a loop-backed device.map inside the guest
	if [ -f "$CHROOT_MNT/boot/grub/device.map" ] && grep -q 'loop' "$CHROOT_MNT/boot/grub/device.map"; then
		dbg "Removing temporary loop-based /boot/grub/device.map"
		rm -f "$CHROOT_MNT/boot/grub/device.map"
	fi

	log "INFO" "Running update-grub (GRUB_DISABLE_OS_PROBER=true) inside chroot..."
	chroot "$CHROOT_MNT" /usr/bin/env GRUB_DISABLE_OS_PROBER=true /usr/sbin/update-grub

	# Verify artifacts
	[ -f "$CHROOT_MNT/boot/grub/i386-pc/core.img" ] || die "Verification failed: /boot/grub/i386-pc/core.img missing after grub-install"
	grep -q 'insmod part_msdos' "$CHROOT_MNT/boot/grub/grub.cfg" || die "Verification failed: 'insmod part_msdos' missing in /boot/grub/grub.cfg"
	grep -q 'vmlinuz-' "$CHROOT_MNT/boot/grub/grub.cfg" || die "Verification failed: no vmlinuz entry in /boot/grub/grub.cfg"

	log "INFO" "Verified GRUB chroot install: core.img present, insmod part_msdos present, vmlinuz entries present."
	sync
}

# ==============================================================================
# MODE 3: Live Partition Insertion
# ==============================================================================
run_insert_partition() {
	# Safety check: refuse to overwrite an already-partitioned LV
	EXISTING_PT=$(blkid -p -s PTTYPE -o value "$LV_DEV" 2>/dev/null || true)
	if [ -n "$EXISTING_PT" ]; then
		die "Refusing to partition $LV_DEV: existing partition table detected (PTTYPE=$EXISTING_PT)."
	fi

	# Check VG free space against LV size
	VG_FREE_G=$(vgs --noheadings --units g --nosuffix -o vg_free "$VG_NAME" | awk 'NR==1 {printf "%d", $1}')
	LV_NEED_G=$(printf '%s\n' "$LV_SIZE_G" | awk '{printf "%d", $1 + 1}')
	dbg "VG $VG_NAME free=${VG_FREE_G}G, required=${LV_NEED_G}G"
	if [ "$VG_FREE_G" -lt "$LV_NEED_G" ]; then
		die "Insufficient free space in VG $VG_NAME: free=${VG_FREE_G}G, need >= ${LV_NEED_G}G for snapshot."
	fi

	SNAP_NAME="${LV_NAME}.snap"
	SNAP_DEV="/dev/$VG_NAME/$SNAP_NAME"

	# Check if snapshot already exists from a previous aborted run
	if [ -e "$SNAP_DEV" ]; then
		die "Stale snapshot $SNAP_DEV already exists! Inspect and remove manually before retrying."
	fi

	log "INFO" "Creating full LVM snapshot $SNAP_DEV (size $LV_SIZE_RAW)..."
	lvcreate -s -L "$LV_SIZE_RAW" -n "$SNAP_NAME" "$LV_DEV"

	# Read original UUID and filesystem label from snapshot
	UUID=$(blkid -c /dev/null -s UUID -o value "$SNAP_DEV" || true)
	LABEL=$(blkid -c /dev/null -s LABEL -o value "$SNAP_DEV" || true)
	log "INFO" "Preserving UUID='$UUID' LABEL='$LABEL'"

	# Wipe first 2048 sectors (1048576 bytes) so sfdisk and grub-install embed area are clean
	log "INFO" "Wiping first 2048 sectors (1 MiB) of $LV_DEV..."
	dd if=/dev/zero of="$LV_DEV" bs=512 count=2048 conv=notrunc status=none

	# Create partition table with partition 1 starting at sector 2048
	log "INFO" "Writing bootable MBR partition table (start sector 2048)..."
	printf '2048,+,L,*\n' | sfdisk --no-reread "$LV_DEV"

	# Format ext4 partition with preserved UUID and LABEL at 1 MiB offset (2048 * 512 = 1048576)
	log "INFO" "Formatting ext4 at 1 MiB offset (1048576 bytes) with preserved UUID/LABEL..."
	mkfs.ext4 -F ${UUID:+-U "$UUID"} ${LABEL:+-L "$LABEL"} -E offset=1048576 "$LV_DEV"

	MNT_NEW="/tmp/$LV_NAME"
	MNT_SNAP="/tmp/${LV_NAME}.snap"
	mkdir -p "$MNT_NEW" "$MNT_SNAP"
	CLEANUP_MNT_NEW="$MNT_NEW"
	CLEANUP_MNT_SNAP="$MNT_SNAP"

	# Replay journal and verify snapshot consistency before rsync (avoids EFSCORRUPTED on dirty shutdown)
	if command -v e2fsck >/dev/null 2>&1; then
		log "INFO" "Replaying journal / checking snapshot $SNAP_DEV with e2fsck -p..."
		fsck_rc=0
		e2fsck -p "$SNAP_DEV" || fsck_rc=$?
		if [ "$fsck_rc" -ge 4 ]; then
			log "WARNING" "e2fsck -p returned $fsck_rc; running e2fsck -f -y on snapshot $SNAP_DEV..."
			e2fsck -f -y "$SNAP_DEV" || fsck_rc=$?
			[ "$fsck_rc" -lt 4 ] || die "e2fsck failed on snapshot $SNAP_DEV (rc=$fsck_rc)."
		fi
	fi

	mount "$LV_DEV" "$MNT_NEW" -o offset=1048576
	mount -o ro "$SNAP_DEV" "$MNT_SNAP"

	log "INFO" "Syncing filesystem contents from $SNAP_DEV to partitioned $LV_DEV..."
	if ! rsync -raHX --numeric-ids --sparse "$MNT_SNAP/" "$MNT_NEW/"; then
		die "rsync failed! Original snapshot $SNAP_DEV has been PRESERVED for recovery."
	fi

	# If /etc/fstab used /dev/vda without partition number, update it to /dev/vda1
	if [ -f "$MNT_NEW/etc/fstab" ]; then
		if grep -qE '^/dev/vda[[:space:]]+' "$MNT_NEW/etc/fstab"; then
			log "INFO" "Updating /dev/vda -> /dev/vda1 in guest /etc/fstab..."
			sed -i -E 's#^(/dev/vda)([[:space:]]+)#\11\2#' "$MNT_NEW/etc/fstab"
		else
			dbg "Guest /etc/fstab does not use bare /dev/vda (likely UUID=); leaving untouched."
		fi
	fi

	sync
	umount "$MNT_SNAP"
	umount "$MNT_NEW"
	rmdir "$MNT_SNAP" "$MNT_NEW"
	CLEANUP_MNT_SNAP=""
	CLEANUP_MNT_NEW=""

	log "INFO" "Removing snapshot $SNAP_DEV..."
	lvremove -y "$SNAP_DEV"

	if [ "$INSTALL_GRUB" -eq 1 ]; then
		install_grub_in_chroot
	fi

	log "INFO" "Partition insertion complete on $LV_DEV."
}

if [ "$DRY_RUN" -eq 1 ]; then
	run_dry_run_inspect
elif [ "$GRUB_ONLY" -eq 1 ]; then
	install_grub_in_chroot
else
	run_insert_partition
fi
