export PATH=/sbin:/usr/sbin:/bin:/usr/bin
O=/dmtest/obj5b/dmtest/step5b/src
export LD_LIBRARY_PATH=$O/external/gpl2/lvm2/lib/libdevmapper:$O/external/gpl2/lvm2/lib/libdevmapper-event:$O/lib/libdm
P=$O/external/gpl2/lvm2/lib/dmeventd-mirror/libdevmapper-event-lvm2mirror.so
cd /dmtest/step5b/leak || exit 1
cc -O -Wall -o leak leak.c || exit 1
mkdir -p etc
printf 'devices { filter = [ "r|.*|" ] write_cache_state = 0 }\nactivation { monitoring = 0 }\n' >etc/lvm.conf
export LVM_SYSTEM_DIR=$PWD/etc
for m in 0 1; do
	for c in "vgs" "vgs --config devices{ignore_suspended_devices=1}"; do
		echo "== memlock $m: $c"; ./leak $P "$c" $m 2>/dev/null
	done
done
