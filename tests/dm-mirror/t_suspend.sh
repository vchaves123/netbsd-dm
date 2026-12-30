#!/bin/sh
# Suspend must hold new I/O, and held I/O must follow the table loaded meanwhile.
. $(dirname $0)/rumpenv.sh
fail() { echo "FAIL: $*"; dm_stop; exit 1; }

rm -rf $W; dm_start 2 8 || fail start
dms create v --table "0 8192 linear /d0 0" || fail create; dm_node v
printf 'AAAA' | dm dd of=/dev/mapper/raw-v bs=512 conv=sync 2>/dev/null || fail write
[ "$(dd if=$W/disk0 bs=4 count=1 2>/dev/null)" = AAAA ] || fail "first write"

dms suspend v || fail suspend
printf 'BBBB' > $W/b
dm dd if=$W/b of=/dev/mapper/raw-v bs=512 conv=sync 2>/dev/null &
pid=$!
sleep 2
kill -0 $pid 2>/dev/null || fail "write completed while suspended"
[ "$(dd if=$W/disk0 bs=4 count=1 2>/dev/null)" = AAAA ] || fail "disk changed while suspended"

dms load v --table "0 8192 linear /d1 0" || fail load
dms resume v || fail resume
wait $pid || fail "held write"
[ "$(dd if=$W/disk1 bs=4 count=1 2>/dev/null)" = BBBB ] || fail "held write missed the new table"
[ "$(dd if=$W/disk0 bs=4 count=1 2>/dev/null)" = AAAA ] || fail "old disk written"

# A device with held I/O is open, so removing it must fail, and say so.
dms suspend v || fail suspend2
dm dd if=$W/b of=/dev/mapper/raw-v bs=512 seek=1 conv=sync 2>/dev/null &
pid=$!
sleep 1
dms remove v 2>/dev/null && fail "removed a busy device"
dms resume v || fail resume2
wait $pid || fail "held write after failed remove"

# Errors of a table load must reach the caller.
dms load v --table "0 8192 linear /nonexistent 0" 2>/dev/null &&
    fail "bad table accepted"
dm_stop
echo PASS
