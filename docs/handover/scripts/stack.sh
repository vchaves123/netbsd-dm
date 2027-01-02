# A mirror whose second leg has lost its label, and then what the plugin runs.
export PATH=/sbin:/usr/sbin:/bin:/usr/bin
W=/dmtest/step5b/stack
O=/dmtest/obj5b/dmtest/step5b/src
export LD_LIBRARY_PATH=$O/external/gpl2/lvm2/lib/libdevmapper:$O/external/gpl2/lvm2/lib/libdevmapper-event:$O/lib/libdm
PLUGIN=$O/external/gpl2/lvm2/lib/dmeventd-mirror/libdevmapper-event-lvm2mirror.so
LVM=$O/external/gpl2/lvm2/sbin/lvm/lvm
mkdir -p $W/etc; cd $W || exit 1
[ -z "$(dmsetup ls 2>/dev/null | grep -v 'No devices')" ] || { echo "volumes there"; exit 1; }
pgrep -x dmeventd && { echo "a daemon runs"; exit 1; }
cc -O -Wall -o stack /dmtest/step5a/stack.c -lpthread || exit 1
cat > etc/lvm.conf <<END
devices { filter = [ "a|^/dev/rvnd[0-2]d$|", "r|.*|" ] write_cache_state = 0 }
activation { monitoring = 0 }
END
export LVM_SYSTEM_DIR=$W/etc
modunload dm; modload $O/sys/modules/dm/dm.kmod || exit 1
for i in 0 1 2; do dd if=/dev/zero of=d$i bs=1m count=200 msgfmt=quiet; vnconfig vnd$i $W/d$i; done
for mode in main thread; do
	echo "=== $mode"
	$LVM pvcreate -ff -y /dev/rvnd0d /dev/rvnd1d /dev/rvnd2d >/dev/null &&
	$LVM vgcreate stk /dev/rvnd0d /dev/rvnd1d /dev/rvnd2d >/dev/null &&
	$LVM lvcreate -m 1 -L 64M -n lv0 stk /dev/rvnd0d /dev/rvnd1d /dev/rvnd2d >lvcreate.log 2>&1
	sleep 5
	dd if=/dev/zero of=/dev/rvnd1d bs=512 count=64 msgfmt=quiet
	for cmd in "lvconvert --config devices{ignore_suspended_devices=1} --repair --use-policies stk/lv0" "vgreduce --removemissing stk"; do
		echo "--- $cmd"
		./stack $PLUGIN $mode "$cmd" 2>&1 | grep -v "Couldn.t find"
	done
	dmsetup status stk-lv0
	for v in stk-lv0 stk-lv0_mlog stk-lv0_mimage_0 stk-lv0_mimage_1; do dmsetup remove $v >/dev/null 2>&1; done
	rm -rf /dev/stk
done
for i in 0 1 2; do vnconfig -u vnd$i; done
modunload dm; modload dm
rm -f d0 d1 d2 stack
modstat -n dm; dmsetup ls
