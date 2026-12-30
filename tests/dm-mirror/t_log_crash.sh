#!/bin/sh
# Power loss while writing to a mirror with a disk log: afterwards only the
# marked regions are copied, and the legs are equal again.  "start" reboots
# the machine; after that load the module and run "resume".
. $(dirname $0)/failenv.sh
fail() { echo "FAIL: $*"; echo "status: $(dmsetup status m)"; exit 1; }

# Number of regions marked in the bitmap on the log disk.
marked()
{
	dd if=/dev/rvnd2d bs=512 skip=8 count=1 2>/dev/null |
	    dd bs=1 count=$((REGIONS / 8)) 2>/dev/null |
	    od -An -v -tu1 | awk '{ for (i = 1; i <= NF; i++)
		for (b = $i; b > 0; b = int(b / 2)) n += b % 2 }
		END { print n + 0 }'
}

case "$1" in
start)
	fresh || fail setup
	mirror_create || fail create
	waitsync
	sleep 11
	echo "marked while idle: $(marked)"
	sync
	# Keep writing to the first 12 MiB, and pull the plug.
	( while :; do
		s=$(od -An -N2 -tu2 /dev/urandom | awk '{ print $1 % 24000 }')
		dd if=/dev/urandom of=$M bs=512 seek=$s count=200 2>/dev/null
	done ) &
	sleep 3
	sync
	reboot -n -q
	;;
resume)
	attach
	n=$(marked)
	echo "marked after the crash: $n of $REGIONS"
	[ $n -gt 0 ] && [ $n -lt $REGIONS ] || fail "unexpected marks"
	part l0 0 && part l1 1 && part ml 2 || fail parts
	mirror_create || fail create
	waitsync
	[ "$(sum /dev/rvnd0d)" = "$(sum /dev/rvnd1d)" ] || fail "legs differ"
	teardown
	lvm_cleanup
	echo PASS
	;;
*)
	echo "usage: $0 start|resume"; exit 2
	;;
esac
