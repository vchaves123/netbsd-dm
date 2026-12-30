#!/bin/sh
# A disk of a mounted mirrored volume dies: the volume stays usable, the
# dead disk is dropped and the mirror rebuilt on another one.
. $(dirname $0)/lvmenv.sh
fail() { echo "FAIL: $*"; lvm lvs -a -o +devices $VG; umount -f $W/mnt 2>/dev/null; exit 1; }
PV3=/dev/rvnd3d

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

put()
{
	dd if=/dev/urandom of=$W/mnt/$1 bs=64k count=16 2>/dev/null ||
	    fail "write $1"
	sha256 -q $W/mnt/$1 >$W/sums/$1
}

check()
{
	umount $W/mnt || fail "umount ($1)"
	mount $LV $W/mnt || fail "mount ($1)"
	for s in $W/sums/*; do
		[ "$(sha256 -q $W/mnt/$(basename $s))" = "$(cat $s)" ] ||
		    fail "$1: $(basename $s) is corrupt"
	done
}

for dead in 0 1; do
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
	# Mirrored from the start, with the default log on a third disk.
	lvm lvcreate -m1 -L 100M -n lv0 $VG $PV0 $PV1 $PV3 >/dev/null ||
	    fail "lvcreate -m1"
	waitsync
	rm -rf $W/sums; mkdir -p $W/sums
	newfs -O 2 $RLV >/dev/null || fail newfs
	mount $LV $W/mnt || fail mount
	put before

	# Pull the disk out.
	eval pv=\$PV$dead
	vnconfig -F -u vnd$dead || fail "unconfigure"
	put degraded
	sync
	check "degraded"
	dmsetup status $VG-lv0

	# Drop the dead copy, then mirror on the spare disk.
	echo y | lvm vgreduce --removemissing --force $VG >$W/convert.log 2>&1 ||
	    fail "vgreduce: $(cat $W/convert.log)"
	put dropped
	lvm lvconvert -i 1 -m1 $VG/lv0 $PV2 $PV3 >$W/convert.log 2>&1 ||
	    fail "lvconvert: $(cat $W/convert.log)"
	waitsync
	put rebuilt
	check "rebuilt"
	lvm lvs -a --noheadings -o lv_name,copy_percent,devices $VG
	umount $W/mnt
	fsck_ffs -f -n $RLV >$W/fsck.log 2>&1 || fail fsck
	grep -q "BAD\|INCORRECT\|UNREF\|SALVAGE" $W/fsck.log && fail "fsck: $(cat $W/fsck.log)"
	echo "ok disk vnd$dead replaced"
done
lvm_cleanup
vnconfig -u vnd3
rm -f $W/pv3.img
echo PASS
