#!/bin/sh
# The source of a copy refuses writes to one range, and reads fine: the write
# must fail as on a plain volume, and nothing else may be lost, neither while
# copying, nor after pvmove --abort, nor after a finished move.
#
# The bad range is a hole in the file behind the disk, on a full file system.
. $(dirname $0)/lvmenv.sh
fail() { echo "FAIL: $*"; dmsetup status; cleanup; exit 1; }

FS=$W/small			# the file system that fills up
LEG_MB=200			# mirror legs for the dmsetup cases
LEG_BAD=180
LV_MB=600
LV_BAD=580
M=/dev/mapper/rm

cleanup()
{
	for d in m l0 l1 ml; do dmsetup remove $d 2>/dev/null; done
	timeout 60 lvm pvmove --abort >/dev/null 2>&1
	lvm_cleanup
	vnconfig -u vnd3 2>/dev/null
	umount $FS 2>/dev/null
	vnconfig -u vnd3 2>/dev/null
	umount $W/ram 2>/dev/null
	rm -f $W/block
}

# letters <letter> <MiB>
letters() { dd if=/dev/zero bs=1m count=$2 2>/dev/null | tr '\0' $1; }

# Offsets are in MiB, transfers are one 64 KiB block.
put()
{
	letters $3 1 >$W/block
	dd if=$W/block of=$1 bs=64k seek=$(($2 * 16)) count=1 2>/dev/null
}
get()
{
	dd if=$1 bs=64k skip=$(($2 * 16)) count=1 2>/dev/null |
	    dd bs=1 count=1 2>/dev/null
}
# expect <device> <MiB> <letter> <what>
expect()
{
	_c=$(get $1 $2)
	[ "$_c" = $3 ] || fail "$4: '${_c:-read error}' at $2 MiB, not $3"
}

# sparse <file> <MiB> <MiB of data>: a file with a hole before its last MiB.
sparse()
{
	letters A $3 >$1
	dd if=/dev/zero of=$1 bs=1m seek=$(($2 - 1)) count=1 conv=notrunc \
	    2>/dev/null
}

status() { dmsetup status $1 2>/dev/null; }
# The status ends in "<copied>/<all> 1 <health> <log>", <log> being 2 or 4 words.
field() { status $1 | awk -v n=$2 '{ for (i = 1; i <= NF; i++)
	if ($i ~ /^[0-9]+\/[0-9]+$/) { print $(i + n); exit } }'; }
percent() { field $1 0 | awk -F/ '{ print int($1 * 100 / $2) }'; }
health() { field $1 2; }

# Wait until some, but not all, of the device was copied.
wait_partial()
{
	_n=0
	while :; do
		_p=$(percent $1)
		[ ${_p:-0} -lt 10 ] || break
		_n=$((_n + 1))
		[ $_n -lt 300 ] || fail "no copy: $(status $1)"
		sleep 0.05
	done
	[ $_p -lt 70 ] || fail "copied $_p% already, nothing tested"
}
wait_full()
{
	_n=0
	until [ "$(percent $1)" = 100 ]; do
		_n=$((_n + 1))
		[ $_n -lt 300 ] || fail "$2: copy stuck: $(status $1)"
		sleep 0.1
	done
}

devno()
{
	echo "$(dmsetup info -c --noheadings -o major,minor $1 | tr -d ' ')"
}
mirror_create()
{
	dmsetup create m --table "0 $((LEG_MB * 2048)) mirror $1" >/dev/null
}

mkdir -p $FS $W/ram $LVM_SYSTEM_DIR
printf 'devices {\n    filter = [ "a|^/dev/rvnd[01]d$|", "r|.*|" ]\n}\n' \
    >$LVM_SYSTEM_DIR/lvm.conf
rm -rf $LVM_SYSTEM_DIR/cache
cleanup
mount -t tmpfs -o -s900m tmpfs $W/ram || fail tmpfs
dd if=/dev/zero of=$W/ram/fs bs=1m count=800 2>/dev/null
vnconfig vnd3 $W/ram/fs || fail vnd3
newfs -I -O 2 /dev/rvnd3d >/dev/null || fail newfs
mount /dev/vnd3d $FS || fail mount

sparse $FS/leg $LEG_MB 170
sparse $FS/pv $((LV_MB + 40)) 1
dd if=/dev/zero of=$W/pv1.img bs=1m count=$((LV_MB + 40)) 2>/dev/null
dd if=/dev/zero of=$W/pv2.img bs=1m count=1 2>/dev/null

# Prepare the volume to move first, while there is room, then fill up.
vnconfig vnd0 $FS/pv && vnconfig vnd1 $W/pv1.img || fail vnconfig
{
	lvm pvcreate -ff -y $PV0 $PV1 && lvm vgcreate $VG $PV0 $PV1 &&
	lvm lvcreate -L ${LV_MB}M -n lv0 $VG $PV0
} >$W/setup.log 2>&1 || fail "setup: $(cat $W/setup.log)"
letters A 520 | dd of=$RLV bs=64k 2>/dev/null || fail fill
dd if=/dev/zero of=$FS/junk bs=64k 2>/dev/null
dd if=/dev/zero of=$FS/crumbs bs=2k 2>/dev/null
put $RLV $LV_BAD X && fail "the disk accepts writes everywhere"
expect $RLV 10 A setup

# pvmove, a write error half way, abort.
lvm pvmove -b -i 1 $PV0 $PV1 >$W/pvmove.log 2>&1 || fail pvmove
wait_partial $VG-pvmove0
put $RLV $LV_BAD X && fail "bad write acknowledged"
sleep 0.2
expect $RLV 510 A "not copied yet"
put $RLV 10 B || fail "write to a copied region"
put $RLV 505 B || fail "write to a region not copied yet"
timeout 60 lvm pvmove --abort >$W/pvmove.log 2>&1 || fail abort
case "$(lv_devices)" in *vnd0*) ;; *) fail "after abort on $(lv_devices)";; esac
expect $RLV 10 B "acknowledged write after abort"
expect $RLV 505 B "acknowledged write after abort"
expect $RLV 500 A "after abort"
echo "ok pvmove aborted"

# The same, but the move goes on to the end.
lvm pvmove -b -i 1 $PV0 $PV1 >$W/pvmove.log 2>&1 || fail pvmove2
wait_partial $VG-pvmove0
put $RLV $LV_BAD X && fail "bad write acknowledged"
put $RLV 20 C || fail "write to a copied region"
_n=0
until case "$(lv_devices)" in *vnd1*) true;; *) false;; esac; do
	_n=$((_n + 1))
	[ $_n -lt 120 ] || fail "move stuck: $(status $VG-pvmove0)"
	sleep 0.5
done
expect $RLV 10 B "after the move"
expect $RLV 20 C "after the move"
expect $RLV 510 A "after the move"
put $RLV $LV_BAD D || fail "write on the new disk"
echo "ok pvmove finished"
lvm vgremove -f $VG >/dev/null 2>&1
for i in 0 1; do vnconfig -u vnd$i; done

# Without a disk log the first leg is the source again after every load, so
# a write that missed it must not be acknowledged, even once all is copied.
S=$((LEG_MB * 2048))
vnconfig vnd0 $FS/leg && vnconfig vnd1 $W/pv1.img &&
    vnconfig vnd2 $W/pv2.img || fail vnconfig2
dmsetup create l0 --table "0 $S linear /dev/vnd0d 0" >/dev/null &&
    dmsetup create l1 --table "0 $S linear /dev/vnd1d 0" >/dev/null &&
    dmsetup create ml --table "0 2048 linear /dev/vnd2d 0" >/dev/null ||
    fail legs
LEGS="2 $(devno l0) 0 $(devno l1) 0"
CORE="core 1 1024 $LEGS"
DISK="disk 2 $(devno ml) 1024 $LEGS"
mirror_create "$CORE" || fail create
wait_full m core
put $M $LEG_BAD X && fail "core: bad write acknowledged"
[ "$(health m)" = AA ] || fail "core: leg dropped: $(status m)"
put $M 30 B || fail "core: write"
wait_full m "core, after the error"
dmsetup remove m || fail remove
mirror_create "$CORE" || fail create2
expect $M 30 B "core: acknowledged write after a reload"
dmsetup remove m || fail remove2
echo "ok core log"

# With a disk log: the first copy as above, later the leg is dropped.
mirror_create "$DISK" || fail create3
wait_partial m
put $M $LEG_BAD X && fail "disk log: bad write acknowledged"
expect $M 165 A "disk log: not copied yet"
put $M 40 C || fail "disk log: write"
wait_full m "disk log"
[ "$(health m)" = AA ] || fail "disk log: leg dropped: $(status m)"
cmp -s /dev/mapper/rl0 /dev/mapper/rl1 || fail "disk log: the legs differ"
put $M $LEG_BAD D || fail "disk log: write with a good leg left"
[ "$(health m)" = DA ] || fail "disk log: leg not dropped: $(status m)"
dmsetup remove m || fail remove3
mirror_create "$DISK" || fail create4
expect $M $LEG_BAD D "disk log: after a reload"
expect $M 40 C "disk log: after a reload"
echo "ok disk log"
cleanup
echo PASS
