#!/bin/sh
# A disk of a mirrored volume in use dies and is replaced, without a single error
# for those who use the volume.  Then the other disk dies as well, to see what
# the new copy is worth.

. "$(dirname "$0")/lvmenv.sh"

V=$VG/lv0
LV0=$(dmname lv0)

# dies <disk>: lv0 is on 0 and 1, its log on 2, and 3 is the spare.  The group
# gives up the disk.  (ok, 5 times)
dies()
{
	complaint_wanted
	disks 4 300
	mirrored_lv lv0 200 2 0 1
	lv_io lv0 200
	in_sync "$LV0"
	io_start lv0
	pull "$1"
	held lv0
	# With writes held, lvm cannot put the log elsewhere or remove it at once.
	[ "$1" != 2 ] || ALSO="$ALSO|  WARNING: .*|  Failed to deactivate LV lv0_mlog"
	[ "$1" != 2 ] || ALSO="$ALSO|  The log device for .* has failed\."
	lvm_ok vgreduce --removemissing --force $VG
	forget_lost_disks
	io_goes_on lv0
	io_stop lv0
	io_right lv0
	io_start lv0
}

# rebuilt <layout> <disk that dies now> <layout after that>: (ok, 22 times)
rebuilt()
{
	in_sync "$LV0"
	io_stop lv0
	vg_is "$1"
	copies_right lv0 2
	io_start lv0
	pull "$2"
	held lv0
	lvm_ok vgreduce --removemissing --force $VG
	forget_lost_disks
	io_goes_on lv0
	io_stop lv0
	vg_is "$3"
	io_right lv0
	copies_right lv0 1
	restart
	io_right lv0
	copies_right lv0 1
}

case_first_copy()
{
	plan 31
	dies 0
	vg_is "lv0=1"
	lvm_ok lvconvert -i 1 -m1 $V "$(pv 3)" "$(pv 2)"
	rebuilt "lv0=1+3/2" 1 "lv0=3"
}

case_second_copy()
{
	plan 31
	dies 1
	vg_is "lv0=0"
	lvm_ok lvconvert -i 1 -m1 $V "$(pv 3)" "$(pv 2)"
	rebuilt "lv0=0+3/2" 0 "lv0=3"
}

case_log()
{
	plan 31
	dies 2
	vg_is "lv0=0+1"
	lvm_ok lvconvert -i 1 --mirrorlog disk $V "$(pv 3)"
	rebuilt "lv0=0+1/3" 0 "lv0=1"
}

# The dead disk is back when it is no longer a part of the group.  It still says
# that it is, with a copy of the volume from long ago.
case_old_disk_comes_back()
{
	plan 21
	dies 0
	vg_is "lv0=1"
	io_stop lv0
	plug 0
	restart_with_old_disk
	io_right lv0
	copies_right lv0 1
	io_start lv0
	lvm_ok pvcreate -ff -y "$(pv 0)"
	lvm_ok vgextend $VG "$(pv 0)"
	lvm_ok lvconvert -i 1 -m1 $V "$(pv 0)" "$(pv 2)"
	io_stop lv0
	vg_is "lv0=1+0/2"
	copies_right lv0 2
}

# lvm finds two versions of what it knows about the group, and may say so.
restart_with_old_disk()
{
	machine_off
	machine_on
	ALSO="  WARNING: Inconsistent metadata found for VG $VG - updating to use"
	ALSO="$ALSO version [0-9]+|  Removing PV /dev/rccd0d? \(.*\) that no"
	ALSO="$ALSO longer belongs to VG $VG"
	system_start
	ALSO=
}

# Two copies on disks that are left, with one that is dead.
case_three_copies()
{
	plan 21
	complaint_wanted
	disks 4 300
	mirrored_lv lv0 200 3 0 1 2
	lv_io lv0 200
	in_sync "$LV0"
	io_start lv0
	pull 0
	held lv0
	lvm_ok vgreduce --removemissing --force $VG
	forget_lost_disks
	io_goes_on lv0
	in_sync "$LV0"
	io_stop lv0
	vg_is "lv0=1+2/3"
	copies_right lv0 2
	io_start lv0
	pull 1
	held lv0
	lvm_ok vgreduce --removemissing --force $VG
	forget_lost_disks
	io_stop lv0
	vg_is "lv0=2"
	io_right lv0
	copies_right lv0 1
}

cases first_copy second_copy log old_disk_comes_back three_copies
