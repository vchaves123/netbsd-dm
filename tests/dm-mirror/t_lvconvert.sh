#!/bin/sh
# A mounted logical volume in use is mirrored, and unmirrored again keeping
# the copy of choice.  Four disks are needed: three copies and the log.
. $(dirname $0)/lvmenv.sh
fail() { echo "FAIL: $*"; lvm lvs -a -o +devices $VG; touch $W/stop; wait; exit 1; }
PV3=/dev/rvnd3d

writer()
{
	n=0
	while [ ! -f $W/stop ]; do
		if [ -f $W/pause ]; then
			touch $W/paused
			sleep 0.1
			continue
		fi
		f=f$((n % 40))
		dd if=/dev/urandom of=$W/new bs=4k count=$((n % 97 + 1)) 2>/dev/null
		if cp $W/new $W/mnt/$f; then
			sha256 -q $W/new >$W/sums/$f
		else
			touch $W/werr
		fi
		n=$((n + 1))
		echo $n >$W/count.tmp && mv $W/count.tmp $W/count
	done
}

pause()
{
	rm -f $W/paused
	touch $W/pause
	while [ ! -f $W/paused ]; do sleep 0.1; done
}
unpause() { rm -f $W/pause; }

check_files()
{
	for s in $W/sums/*; do
		f=$(basename $s)
		[ "$(sha256 -q $1/$f)" = "$(cat $s)" ] || fail "$2: $f is corrupt"
	done
	[ "$(sha256 -q $1/fixed)" = "$fixed" ] || fail "$2: fixed file is corrupt"
}

verify() { pause; check_files $W/mnt "$1"; unpause; }

waitsync()
{
	_n=0
	until [ "$(lvm lvs --noheadings -o copy_percent $VG/lv0 2>/dev/null |
	    tr -d ' ')" = 100.00 ]; do
		_n=$((_n + 1))
		[ $_n -lt 600 ] || fail "sync stuck"
		sleep 0.5
	done
}

# The copies must be identical while nothing is writing.
same_copies()
{
	pause
	sync
	sleep 2
	sync
	first=
	for d in /dev/mapper/r$VG-lv0_mimage_?; do
		s=$(dd if=$d bs=64k 2>/dev/null | sha256 -q)
		[ -z "$first" ] && first=$s
		[ "$s" = "$first" ] || fail "$1: the copies differ"
	done
	unpause
}

# Where the data of lv0 is, e.g. "/dev/rvnd1".
disks()
{
	lvm lvs -a --noheadings -o lv_name,devices $VG 2>/dev/null |
	    awk '$1 ~ /^\[?lv0(_mimage_[0-9]+)?\]?$/ && $2 ~ /^\/dev/ {
		sub(/\(.*/, "", $2); print $2 }' | sort | tr '\n' ' '
}

# convert <what> <lvconvert arguments>: with the writer running.
convert()
{
	what=$1
	shift
	before=$(cat $W/count 2>/dev/null)
	timeout 600 lvm lvconvert -i 1 "$@" >$W/convert.log 2>&1 ||
	    fail "$what: $(tail -5 $W/convert.log)"
	grep -i "ioctl.*failed" $W/convert.log && fail "$what: ioctl errors"
	echo "$what: lv0 on $(disks)(files written meanwhile: $(($(cat $W/count) - ${before:-0})))"
}

lvm_cleanup
vnconfig -u vnd3 2>/dev/null
mkdir -p $W
for i in 0 1 2 3; do
	dd if=/dev/zero of=$W/pv$i.img bs=1m count=200 2>/dev/null
done
lvm_attach
vnconfig vnd3 $W/pv3.img || fail vnd3
lvm pvcreate -ff -y $PV0 $PV1 $PV2 $PV3 >/dev/null || fail pvcreate
lvm vgcreate $VG $PV0 $PV1 $PV2 $PV3 >/dev/null || fail vgcreate
lvm lvcreate -L 100M -n lv0 $VG $PV0 >/dev/null || fail lvcreate
rm -rf $W/sums $W/stop $W/werr $W/pause $W/count; mkdir -p $W/sums
newfs -O 2 $RLV >/dev/null || fail newfs
mount $LV $W/mnt || fail mount
dd if=/dev/urandom of=$W/mnt/fixed bs=1m count=60 2>/dev/null
fixed=$(sha256 -q $W/mnt/fixed)
writer &
sleep 2

# Linear to two copies (log on a third disk), then drop the first copy.
convert "add copy" -m1 $VG/lv0 $PV1 $PV3
waitsync
same_copies "two copies"
verify "two copies"
convert "drop first copy" -m0 $VG/lv0 $PV0
[ "$(disks)" = "/dev/rvnd1 " ] || fail "expected only vnd1: $(disks)"
verify "first copy dropped"

# Again, and drop the second (the new) copy.
convert "add copy" -m1 $VG/lv0 $PV2 $PV3
waitsync
same_copies "two copies again"
convert "drop second copy" -m0 $VG/lv0 $PV2
[ "$(disks)" = "/dev/rvnd1 " ] || fail "expected only vnd1: $(disks)"
verify "second copy dropped"

# Three copies, then drop a chosen one.
convert "add copy" -m1 $VG/lv0 $PV0 $PV3
waitsync
convert "third copy" -m2 $VG/lv0 $PV2
waitsync
same_copies "three copies"
verify "three copies"
convert "drop the copy on vnd0" -m1 $VG/lv0 $PV0
[ "$(disks)" = "/dev/rvnd1 /dev/rvnd2 " ] || fail "expected vnd1 and vnd2: $(disks)"
waitsync
same_copies "after dropping one of three"
verify "one of three dropped"
convert "back to one copy" -m0 $VG/lv0 $PV1
[ "$(disks)" = "/dev/rvnd2 " ] || fail "expected only vnd2: $(disks)"

touch $W/stop; wait
[ ! -f $W/werr ] || fail "write error"
umount $W/mnt || fail umount
fsck_ffs -f -n $RLV >$W/fsck.log 2>&1 || fail fsck
grep -q "BAD\|INCORRECT\|UNREF\|SALVAGE" $W/fsck.log && fail "fsck: $(cat $W/fsck.log)"
mount $LV $W/mnt || fail remount
check_files $W/mnt "after remount"
umount $W/mnt
lvm_cleanup
vnconfig -u vnd3
rm -f $W/pv3.img
echo PASS
