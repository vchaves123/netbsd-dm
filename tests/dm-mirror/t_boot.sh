#!/bin/sh
# The machine is started without one of the disks.  A mirrored volume has all its
# data on the others, so it has to be there, and so has every volume that does not
# need the missing disk.

. "$(dirname "$0")/lvmenv.sh"

# before <disk>: lv0 is mirrored on 0 and 1 with its log on 2, lv1 with its log in
# memory, and lv2 is on disk 3 only.  Then the machine is off, and this disk is
# lost.  (ok, 3 times)
before()
{
	complaints_allowed
	disks 4 300
	mirrored_lv lv0 100 2 0 1
	lvm_ok lvcreate -m 1 --mirrorlog core -L 64M -n lv1 $VG "$(pv 0)" \
	    "$(pv 1)"
	linear_lv lv2 64 3
	lv_io lv0 100
	lv_io lv1 64
	lv_io lv2 64
	in_sync "$(dmname lv0)"
	in_sync "$(dmname lv1)"
	machine_off
	lose "$1"
	machine_on
	is_gone "$1"
}

# All volumes are there, can be used, and have what they had.  (ok, 12 times)
all_there()
{
	local lv

	for lv in lv0 lv1 lv2; do
		io_right $lv
		io_start $lv
		io_goes_on $lv
		io_stop $lv
		io_right $lv
	done
}

# without <disk>: it starts by itself, as it does every day.
without()
{
	plan 15
	before "$1"
	system_start
	all_there
}

case_without_first_copy()
{
	without 0
}

case_without_second_copy()
{
	without 1
}

case_without_log()
{
	without 2
}

# The volume that has nothing to do with it, if nothing else.
case_other_volumes()
{
	plan 6
	complaints_allowed
	disks 4 300
	mirrored_lv lv0 100 2 0 1
	linear_lv lv2 64 3
	lv_io lv2 64
	io_right lv2
	machine_off
	lose 0
	machine_on
	is_gone 0
	lvm_either vgscan --mknodes --ignorelockingfailure
	lvm_either vgchange --ignorelockingfailure -a y
	io_right lv2
	io_start lv2
	io_goes_on lv2
	io_stop lv2
	io_right lv2
}

# by_hand <disk>: somebody has to help, in the way that the manual says.
by_hand()
{
	before "$1"
	lvm_ok vgscan --mknodes --ignorelockingfailure
	lvm_ok vgchange -a y --partial $VG
	all_there
}

case_by_hand_without_first_copy()
{
	plan 15
	by_hand 0
}

case_by_hand_without_second_copy()
{
	plan 15
	by_hand 1
}

case_by_hand_without_log()
{
	plan 15
	by_hand 2
}

# The disk is given up before the volumes are started.
case_given_up()
{
	plan 23
	before 0
	lvm_ok vgscan --mknodes --ignorelockingfailure
	lvm_ok vgreduce --removemissing --force $VG
	forget_lost_disks
	lvm_ok vgchange -a y $VG
	vg_is "lv0=1 lv1=1 lv2=3"
	all_there
	copies_right lv0 1
	copies_right lv1 1
}

# The disk was only missing once.  What it has is old by then.
case_disk_is_back()
{
	plan 25
	before 0
	lvm_ok vgscan --mknodes --ignorelockingfailure
	lvm_ok vgchange -a y --partial $VG
	all_there
	machine_off
	PULLED= ALSO=
	machine_on
	system_start
	io_right lv0
	io_right lv1
	io_right lv2
	copies_true lv0 2
	in_sync "$(dmname lv1)"
	copies_right lv1 2
}

cases without_first_copy without_second_copy without_log other_volumes \
    by_hand_without_first_copy by_hand_without_second_copy \
    by_hand_without_log given_up disk_is_back
