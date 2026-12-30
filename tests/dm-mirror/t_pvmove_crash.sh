#!/bin/sh
# Power loss in the middle of a pvmove.  "start" reboots the machine without
# syncing; after the reboot load the new module again and run "resume".
. $(dirname $0)/lvmenv.sh
fail() { echo "FAIL: $*"; exit 1; }

case "$1" in
start)
	lvm_setup 200M 300 || fail setup
	dd if=/dev/urandom of=$W/data bs=1m count=200 2>/dev/null
	dd if=$W/data of=$RLV bs=64k 2>/dev/null || fail fill
	sha256 -q $W/data >$W/sum
	sync
	lvm pvmove -b -i 1 $PV0 $PV1 >$W/pvmove.log 2>&1 || fail "pvmove -b"
	sleep 2
	{ dmsetup status; lvm lvs -a -o +devices $VG; } >$W/before-crash 2>&1
	grep -q 'pvmove0' $W/before-crash || fail "nothing was moving"
	sync
	sleep 1
	reboot -n -q
	;;
resume)
	cat $W/before-crash | grep -v WARNING
	lvm_attach
	lvm vgchange -ay $VG || fail vgchange
	echo "after reboot:"
	lvm lvs -a -o +devices $VG
	[ "$(dd if=$RLV bs=64k 2>/dev/null | sha256 -q)" = "$(cat $W/sum)" ] ||
	    fail "data corrupt before resuming"
	# Without arguments pvmove carries on what was interrupted.
	timeout 300 lvm pvmove -i 1 || fail "pvmove resume"
	case "$(lv_devices)" in *vnd1*) ;; *) fail "lv0 is on $(lv_devices)";; esac
	[ "$(dd if=$RLV bs=64k 2>/dev/null | sha256 -q)" = "$(cat $W/sum)" ] ||
	    fail "data corrupt after the move"
	lvm lvs -a -o +devices $VG
	lvm_cleanup
	rm -f $W/data $W/sum $W/before-crash
	echo PASS
	;;
*)
	echo "usage: $0 start|resume"; exit 2
	;;
esac
