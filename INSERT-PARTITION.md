Examine ganeti using kssh root@r1u32 and script /srv/gnt-info/lv-insert-part.sh which inserts partition
at beginning of disk.

For insert part script to work, we need to stop instance first, change boot to use /dev/vda1 after partition
insertion and start instance again.

After first boot with partition, we need to install kernel image and grub on machine.

Then, we need to stop instance again, and modify it to use kernel inside instance.

For a start, we want to move ovpn instance to use kernel inside vm. You have kssh root@ovpn access which you can use to
install kernel image and grub, so that instance will use it's own kernel.

our goal is to create script which can use instance name to migrate it to kernel inside vm.

If you need more information about FFZG infrastructure there is documentation in /home/dpavlin/ffzg-infra
