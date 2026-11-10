#!/bin/sh -xe

# insert bootable partition table at beginning of lv
# preserved UUID and label, clean 1MB gap wipe for GRUB embedding

if [ -z "$1" ] || [ ! -e "$1" ]; then
	echo "Usage: $0 /path/to/lv"
	exit 1
fi

lvs --noheadings -o vg_name,name,lv_size "$1" | tee /dev/stderr | while read vg_name name lv_size ; do
	# Check if snapshot already exists from a previous aborted run
	if [ -e "/dev/$vg_name/${name}.snap" ]; then
		echo "Warning: Removing existing stale snapshot /dev/$vg_name/${name}.snap"
		lvremove -y "/dev/$vg_name/${name}.snap" || true
	fi

	# Create snapshot
	lvcreate -s -L "$lv_size" -n "${name}.snap" "/dev/$vg_name/$name"

	# Read original UUID and filesystem label from snapshot
	UUID=$(blkid -c /dev/null -s UUID -o value "/dev/$vg_name/${name}.snap" || true)
	LABEL=$(blkid -c /dev/null -s LABEL -o value "/dev/$vg_name/${name}.snap" || true)
	echo "Preserving UUID='$UUID' LABEL='$LABEL'"

	# Wipe first 2048 sectors (1048576 bytes) so that sfdisk and grub-install embed area are clean
	dd if=/dev/zero of="/dev/$vg_name/$name" bs=512 count=2048 conv=notrunc status=none

	# Create partition table with partition 1 starting at sector 2048
	echo '2048,+,L,*' | sfdisk --no-reread "/dev/$vg_name/$name"

	# Format ext4 partition with preserved UUID and LABEL at 1MB offset (2048 * 512 = 1048576)
	mkfs.ext4 -F ${UUID:+-U "$UUID"} ${LABEL:+-L "$LABEL"} -E offset=1048576 "/dev/$vg_name/$name"

	mkdir -p "/tmp/$name"
	mount "/dev/$vg_name/$name" "/tmp/$name" -o offset=1048576

	mkdir -p "/tmp/${name}.snap"
	mount "/dev/$vg_name/${name}.snap" "/tmp/${name}.snap"

	# Sync filesystem contents
	rsync -raHX --numeric-ids --sparse "/tmp/${name}.snap/" "/tmp/$name/"

	# If /etc/fstab used /dev/vda without partition number, update it to /dev/vda1
	if [ -f "/tmp/$name/etc/fstab" ]; then
		sed -i -E 's#^(/dev/vda)([[:space:]]+)#\11\2#' "/tmp/$name/etc/fstab"
	fi

	# Unmount and clean up mount points
	umount "/tmp/${name}.snap"
	umount "/tmp/$name"

	rmdir "/tmp/${name}.snap"
	rmdir "/tmp/$name"

	# Remove snapshot
	lvremove -y "/dev/$vg_name/${name}.snap"
done
