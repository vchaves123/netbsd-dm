#!/bin/sh
# The machine is started without one of the disks.  lvm does not start the mirrored
# volumes of such a group by itself, which is a decision, but every volume that does
# not need the missing disk has to be there.  Then somebody helps, and as a mirrored
# volume has all its data on the other disks, it has to be there as well.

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

	for lv in lv0 lv2 lv1; do
		io_right $lv
		io_start $lv
		io_goes_on $lv
		io_stop $lv
		io_right $lv
	done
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
	system_tries_to_start
	io_right lv2
	io_start lv2
	io_goes_on lv2
	io_stop lv2
	io_right lv2
}

# As every day, but now it may say that it cannot.
system_tries_to_start()
{
	lvm_either vgscan --mknodes --ignorelockingfailure
	lvm_either vgchange --ignorelockingfailure -a y
}

# The driver holds the writes of a mirror with a dead disk, and here no daemon
# runs: each mirror has to be repaired before it can be written.  It fails if
# there is no disk left for a new log, with the mirror already repaired.
repaired_by_hand()
{
	local lv

	missing_disk
	ALSO="$ALSO|  Mirror status: .*|  WARNING: .*|  Unable to .*"
	ALSO="$ALSO|  Logical volume lv[0-9] is already not mirrored\."
	for lv in lv0 lv1; do
		lvm_either lvconvert --repair --use-policies $VG/$lv
	done
	# The dead disk leaves the group, or lvm cannot take the group down cleanly.
	ALSO="$ALSO|  Wrote out consistent volume group .*"
	lvm_ok vgreduce --removemissing $VG
	forget_lost_disks
}

# by_hand <disk>: somebody has to help, in the way that the manual says.
by_hand()
{
	before "$1"
	system_tries_to_start
	lvm_ok vgchange -a y --partial $VG
	repaired_by_hand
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
	# They were not started, so nobody knows the state of their copies.
	ALSO="$ALSO|  Unable to determine mirror sync status of $VG/lv[0-9]\."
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

cases other_volumes by_hand_without_first_copy by_hand_without_second_copy \
    by_hand_without_log given_up disk_is_back
