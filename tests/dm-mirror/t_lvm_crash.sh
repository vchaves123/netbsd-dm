#!/bin/sh
# The power fails while lvm works on a volume in use.  All disks stop at one
# instant, the kernel forgets everything, and then the system starts again.
# Whatever was acknowledged has to be there at once, and what was going on can be
# finished or given up.

. "$(dirname "$0")/lvmenv.sh"

V=$VG/lv0
LV0=$(dmname lv0)
MOVE=$(dmname pvmove0)
MiB=256
REGIONS=$((MiB * 2))		# of 512 KiB, as lvm makes them

# lvm may have died while volumes were suspended.  With the power off nothing waits for
# them, so let what is under way end.  The lower ones go first.
nothing_is_suspended()
{
	local name

	for name in $(dm_names | awk '{
		n = /_(mimage_[0-9]+|mlog)$/ ? 1 : /_mimagetmp_|pvmove/ ? 2 : 3
		print n, $0 }' | sort | cut -d " " -f 2); do
		either -t 30 dmsetup resume "$name"
	done
}

# crash_during [-c] <command of lvm> [argument]...: some moments after its start, or
# with -c after the copy has begun.  It leaves what is there afterwards in NOW.  (ok,
# twice)
crash_during()
{
	local copy=

	[ "$1" != -c ] || { copy=1; shift; }
	io_start lv0 -e
	lvm_start job "$@"
	[ -z "$copy" ] || wait_for 60 "the copy to begin" copying "$LV0"
	pause_random 2 25
	power_off
	finish_any job		# whatever has become of it
	nothing_is_suspended
	io_cut lv0
	power_on
	NOW=$(layout)
	evidence "after the crash: $NOW"
	io_right lv0
}

# lvm makes the log before the copy, and for a third copy a volume in between that
# has no data.  After a crash the volume may be as it was, with one of these next to
# it that belongs to none.  They can be removed.
no_orphan_left()
{
	local orphan

	case $NOW in
	"lv0=0 lv0_mlog=2") orphan=lv0_mlog ;;
	"lv0=0+1/2 ?lv0_mimagetmp_2") orphan=lv0_mimagetmp_2 ;;
	*) return 0 ;;
	esac
	lvm_ok lvremove -f $VG/$orphan
	NOW=$(layout)
}

# Six moves, each one interrupted.
case_pvmove()
{
	local round=0 from=0 to=1 want half=0 x

	plan $((6 * 11 + 1))
	complaints_allowed
	tray_disks 2 300
	linear_lv lv0 $MiB 0
	lv_io lv0 $MiB
	while [ $round -lt 6 ]; do
		crash_during pvmove -i 1 "$(pv $from)" "$(pv $to)"
		want=$NOW
		[ "$NOW" != "lv0=$from+$to" ] || half=$((half + 1))
		io_start lv0
		if [ $((round % 2)) = 0 ]; then
			lvm_ok -t 600 pvmove -i 1
			[ "$NOW" != "lv0=$from+$to" ] || want="lv0=$to"
		else
			lvm_ok pvmove --abort
			[ "$NOW" != "lv0=$from+$to" ] || want="lv0=$from"
		fi
		lvm_idle
		one_of "place before or after the move" "$want" "lv0=$from" \
		    "lv0=$to"
		vg_is "$want"
		io_goes_on lv0
		io_stop lv0
		copies_right lv0 1
		if [ "$want" = "lv0=$to" ]; then
			x=$from
			from=$to
			to=$x
		fi
		round=$((round + 1))
	done
	at_least "crashes in the middle of a move" $half 2
}

# A second copy is made, and either completed after the crash, or given up.
case_second_copy()
{
	local round=0 half=0

	plan $((3 * 23 + 1))
	complaints_allowed
	tray_disks 3 300
	linear_lv lv0 $MiB 0
	lv_io lv0 $MiB
	while [ $round -lt 3 ]; do
		crash_during lvconvert -i 1 -m1 $V "$(pv 1)" "$(pv 2)"
		no_orphan_left
		one_of "layout" "$NOW" "lv0=0" "lv0=0+1/2"
		io_start lv0
		if [ "$NOW" = "lv0=0" ]; then
			lvm_ok lvconvert -i 1 -m1 $V "$(pv 1)" "$(pv 2)"
		else
			half=$((half + 1))
		fi
		in_sync "$LV0"
		io_stop lv0
		vg_is "lv0=0+1/2"
		copies_right lv0 2
		lvm_ok lvconvert -m0 $V "$(pv 1)"

		crash_during -c lvconvert -i 1 -m1 $V "$(pv 1)" "$(pv 2)"
		no_orphan_left
		one_of "layout" "$NOW" "lv0=0" "lv0=0+1/2"
		io_start lv0
		if [ "$NOW" != "lv0=0" ]; then
			half=$((half + 1))
			lvm_ok lvconvert -m0 $V "$(pv 1)"
		fi
		io_goes_on lv0
		io_stop lv0
		vg_is "lv0=0"
		copies_right lv0 1
		round=$((round + 1))
	done
	at_least "crashes with a new copy" $half 2
}

# A third copy is made on the disk that has the log, which lvm only does if it is told
# to.  There is no fourth disk, as the one below all others needs the last vnd.
case_third_copy()
{
	local round=0 half=0

	plan $((3 * 13 + 5))
	complaints_allowed
	tray_disks 3 300
	mirrored_lv lv0 $MiB 2 0 1
	lv_io lv0 $MiB
	in_sync "$LV0"
	copies_right lv0 2
	while [ $round -lt 3 ]; do
		crash_during lvconvert -i 1 --alloc anywhere -m2 $V "$(pv 2)"
		no_orphan_left
		one_of "layout" "$NOW" "lv0=0+1/2" "lv0=0+1/2+2" "lv0=0+1+2/2"
		io_start lv0
		case $NOW in
		"lv0=0+1/2")
			lvm_ok lvconvert -i 1 --alloc anywhere -m2 $V "$(pv 2)" ;;
		"lv0=0+1/2+2")
			half=$((half + 1))
			lvm_ok -t 600 lvconvert -i 1 $V ;;
		esac
		lvm_idle
		in_sync "$LV0"
		io_stop lv0
		vg_is "lv0=0+1+2/2"
		copies_right lv0 3
		lvm_ok lvconvert -m1 $V "$(pv 2)"
		round=$((round + 1))
	done
	at_least "crashes in the middle of it" $half 1
}

# No command is running, only reads and writes.  Then only what was written last
# is copied again, and in the end both copies are the same.
case_mirror()
{
	local round=0

	plan $((5 * 8 + 2))
	complaints_allowed
	tray_disks 3 300
	mirrored_lv lv0 $MiB 2 0 1
	lv_io lv0 $MiB
	in_sync "$LV0"
	while [ $round -lt 5 ]; do
		pause 12		# it takes a while until the log is clean
		io_start lv0 -e -m 8 -j 4
		pause_random 2 20
		power_off
		io_cut lv0
		power_on
		set -- $(mirror_state "$LV0")
		evidence "after the crash: $1 of $2 regions are equal"
		io_right lv0
		io_start lv0
		in_sync "$LV0"
		io_stop lv0
		copies_right lv0 2
		io_right lv0
		round=$((round + 1))
	done
	is "regions" "$(mirror_state "$LV0")" "$REGIONS $REGIONS AA A"
}

cases pvmove second_copy third_copy mirror
