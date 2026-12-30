#!/bin/sh
# pvmove of a mounted file system under load, and pvmove --abort.
. $(dirname $0)/lvmenv.sh
fail() { echo "FAIL: $*"; touch $W/stop; wait; exit 1; }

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

# Compare every file with its checksum, with the writer paused.
verify()
{
	if [ -n "$wpid" ]; then
		rm -f $W/paused
		touch $W/pause
		while [ ! -f $W/paused ]; do sleep 0.1; done
	fi
	for s in $W/sums/*; do
		f=$(basename $s)
		[ "$(sha256 -q $W/mnt/$f)" = "$(cat $s)" ] || fail "$1: $f is corrupt"
	done
	[ "$(sha256 -q $W/mnt/fixed)" = "$fixed" ] || fail "$1: fixed file is corrupt"
	rm -f $W/pause
}

# pvmove, checking that writes go on while the data is being moved: a move
# that stalls the volume until it is done would pass every other check.
move()
{
	before=$(cat $W/count 2>/dev/null)
	during=
	echo "move $1 $2" >>$W/samples
	timeout 300 lvm pvmove -i 1 $1 $2 >$W/pvmove.log 2>&1 &
	mpid=$!
	while kill -0 $mpid 2>/dev/null; do
		s=$(dmsetup status $VG-pvmove0 2>/dev/null)
		case "$s" in
		*mirror*)
			c=$(cat $W/count)
			sleep 1
			if dmsetup status $VG-pvmove0 2>/dev/null |
			    grep -q mirror; then
				d=$(($(cat $W/count) - c))
				during=$((${during:-0} + d))
				echo "  sample: $d writes, ${s#*mirror }; lv0 $(dmsetup info -c --noheadings -o attr $VG-lv0)" >>$W/samples
				# Suspending for the switch to the next
				# step is fine; staying suspended is not.
				case "$(dmsetup info -c --noheadings -o attr $VG-lv0)" in
				*s*) susp=$((susp + 1));;
				*) susp=0;;
				esac
				[ $susp -lt 2 ] || fail "lv0 stays suspended while moving"
				samples=$((samples + 1))
				[ $d -eq 0 ] || busy=$((busy + 1))
			fi
			;;
		*) sleep 0.1;;
		esac
	done
	wait $mpid || fail "pvmove $1 $2: $(tail -3 $W/pvmove.log)"
	grep -i "ioctl.*failed" $W/pvmove.log && fail "pvmove reported errors"
	if [ -n "$wpid" ]; then
		[ -n "$during" ] || fail "move too fast to observe"
		[ $((busy * 2)) -gt $samples ] ||
		    fail "writes stalled in $((samples - busy)) of $samples samples"
	fi
}

lvm_setup 200M 300 || fail setup
rm -f $W/samples
rm -rf $W/sums $W/stop $W/werr $W/pause $W/count; mkdir -p $W/sums
newfs -O 2 $RLV >/dev/null || fail newfs
mount $LV $W/mnt || fail mount
dd if=/dev/urandom of=$W/mnt/fixed bs=1m count=120 2>/dev/null
fixed=$(sha256 -q $W/mnt/fixed)

writer &
wpid=$!
# Around the three disks, twice, with the writer running.
for round in 1 2; do
	for hop in "$PV0 $PV1" "$PV1 $PV2" "$PV2 $PV0"; do
		set -- $hop
		move $1 $2
		case "$(lv_devices)" in
		/dev/rvnd${2#/dev/rvnd}*) ;;
		*) case "$(lv_devices)" in
		   "${2%d}(0)") ;;
		   *) fail "lv0 is on $(lv_devices) after moving to $2";;
		   esac;;
		esac
		echo "moved $1 -> $2 (files written while copying: $during)"
		verify "after $1 -> $2"
	done
done

# Abort a move half way.
timeout 60 lvm pvmove -b -i 1 $PV0 $PV1 >$W/pvmove.log 2>&1 || fail "pvmove -b"
timeout 60 lvm pvmove --abort >>$W/pvmove.log 2>&1 || fail "pvmove --abort"
echo "after abort lv0 is on $(lv_devices)"
case "$(lv_devices)" in *vnd0*) ;; *) fail "abort did not keep the source";; esac
verify "after abort"

# A source disk that was moved away from can leave the group.
move $PV0 $PV2
lvm vgreduce $VG $PV0 >/dev/null || fail vgreduce
dd if=/dev/zero of=$PV0 bs=64k 2>/dev/null

touch $W/stop; wait; wpid=
[ ! -f $W/werr ] || fail "write error"
umount $W/mnt || fail umount
fsck_ffs -f -n $RLV >$W/fsck.log 2>&1 || fail "fsck"
grep -q "BAD\|INCORRECT\|UNREF\|SALVAGE" $W/fsck.log && fail "fsck: $(cat $W/fsck.log)"
mount $LV $W/mnt || fail remount
verify "after remount"
umount $W/mnt
dmsetup table
lvm_cleanup
echo PASS
