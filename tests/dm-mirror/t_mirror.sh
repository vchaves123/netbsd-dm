#!/bin/sh
# Mirror target: initial copy, writes while copying, suspend, table switches.
. $(dirname $0)/rumpenv.sh
fail() { echo "FAIL: $*"; dm_stop; exit 1; }
SECT=131072		# 64 MiB
synced() { dms status v | awk '{ split($(NF-4), a, "/"); exit a[1] != a[2] }'; }
waitsync()
{
	_n=0
	until synced; do
		_n=$((_n + 1)); [ $_n -lt 300 ] || fail "sync stuck: $(dms status v)"
		sleep 0.2
	done
}
# Random writes to the device, mirrored into the model file.
writer()
{
	while [ ! -f $W/stop ] && [ ! -f $W/werr ]; do
		_s=$(od -An -N2 -tu2 /dev/urandom | awk -v m=$((SECT - 64)) '{ print $1 % m }')
		dd if=/dev/urandom of=$W/chunk bs=512 count=$((_s % 63 + 1)) 2>/dev/null
		dm dd if=$W/chunk of=/dev/mapper/raw-v bs=512 seek=$_s 2>/dev/null || touch $W/werr
		dd if=$W/chunk of=$W/model bs=512 seek=$_s conv=notrunc 2>/dev/null
		echo >> $W/count
	done
}
start_writer() { rm -f $W/stop; writer & WPID=$!; }
stop_writer()
{
	touch $W/stop; wait $WPID
	[ ! -f $W/werr ] || fail "write error"
}
same() { cmp -s $W/model $1 || fail "$2: $(basename $1) differs from the model"; }

rm -rf $W; mkdir -p $W
dd if=/dev/urandom of=$W/disk0 bs=1m count=64 2>/dev/null
cp $W/disk0 $W/model
dm_start 2 64 || fail start

LINEAR="0 $SECT linear /d0 0"
MIRROR="0 $SECT mirror core 1 64 2 /d0 0 /d1 0"
dms create v --table "$LINEAR" >/dev/null || fail create
dm_node v

# linear -> mirror under load, as pvmove does
start_writer
sleep 1
dms suspend v || fail suspend
dms load v --table "$MIRROR" || fail "load mirror"
dms resume v || fail resume
echo "status after resume: $(dms status v)"
dms suspend v || fail "suspend during copy"
a=$(dms status v); sleep 1; b=$(dms status v)
[ "$a" = "$b" ] || fail "copy ran while suspended: $a / $b"
echo "status suspended:    $a"
case "$a" in *" 2048/2048 "*) fail "copy finished before the suspend, nothing tested";; esac
dms resume v || fail "resume 2"
waitsync
echo "status synced:       $(dms status v)"
dms table v
sleep 1
stop_writer
same $W/disk0 mirrored
same $W/disk1 mirrored
dm dd if=/dev/mapper/raw-v bs=64k 2>/dev/null | cmp -s - $W/model || fail "read back"

# mirror -> linear on the new leg, the end of a move
start_writer
sleep 1
dms suspend v || fail suspend3
dms load v --table "0 $SECT linear /d1 0" || fail "load linear"
dms resume v || fail resume3
sleep 1
stop_writer
same $W/disk1 moved
echo "writes done: $(wc -l < $W/count)"

# bad tables are refused
dms load v --table "0 $SECT mirror core 1 63 2 /d0 0 /d1 0" 2>/dev/null && fail "bad region size"
dms load v --table "0 $SECT mirror core 1 64 2 /d0 0 /d1 8" 2>/dev/null && fail "leg too small"
dms load v --table "0 $SECT mirror core 1 64 2 /d0 0 /none 0" 2>/dev/null && fail "missing leg"
dms load v --table "0 $SECT mirror core 1 64 1 /d0 0" 2>/dev/null && fail "one leg"
dms remove v || fail remove
dm_stop
echo PASS
