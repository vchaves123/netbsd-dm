#!/bin/sh
# lvconvert gives a volume in use more copies, or fewer.  When it says that it is
# done, the copies are equal, and each of them is good enough to be the only one.

. "$(dirname "$0")/lvmenv.sh"

V=$VG/lv0
LV0=$(dmname lv0)
MiB=256

# in_use <disks> [<MiB>]: lv0 on disk 0.
in_use()
{
	disks "$1" $((${2:-$MiB} + 100))
	linear_lv lv0 "${2:-$MiB}" 0
	lv_io lv0 "${2:-$MiB}"
	io_start lv0
}

# became <layout> <copies>: at once, when the command is done.  (ok, 7 times, and
# once more for each copy)
became()
{
	io_stop lv0
	vg_is "$1"
	copies_right lv0 "$2"
	io_start lv0
	io_goes_on lv0
}

# The end of a case, after any of them.  (ok, twice)
ended()
{
	io_stop lv0
	again
	io_right lv0
}

# More copies and fewer, and the choice which ones go.
case_cycle()
{
	plan 72
	in_use 4
	lvm_ok lvconvert -i 1 -m1 $V "$(pv 1)" "$(pv 3)"
	became "lv0=0+1/3" 2
	lvm_ok lvconvert -m0 $V "$(pv 0)"
	became "lv0=1" 1
	lvm_ok lvconvert -i 1 -m1 $V "$(pv 2)" "$(pv 3)"
	became "lv0=1+2/3" 2
	lvm_ok lvconvert -m0 $V "$(pv 2)"
	became "lv0=1" 1
	lvm_ok lvconvert -i 1 -m1 $V "$(pv 0)" "$(pv 3)"
	became "lv0=1+0/3" 2
	lvm_ok lvconvert -i 1 -m2 $V "$(pv 2)"
	became "lv0=1+0+2/3" 3
	lvm_ok lvconvert -m1 $V "$(pv 0)"
	became "lv0=1+2/3" 2
	lvm_ok lvconvert -m0 $V "$(pv 1)"
	became "lv0=2" 1
	ended
}

# The same with a mounted file system on it.
case_file_system()
{
	plan 21
	disks 3 400
	linear_lv lv0 300 0
	lv_file lv0 200
	io_start lv0
	lvm_start convert lvconvert -i 1 -m1 $V "$(pv 1)" "$(pv 2)"
	half_way "$LV0"
	io_goes_on lv0
	finish convert
	vg_is "lv0=0+1/2"
	io_goes_on lv0
	lvm_ok lvconvert -m0 $V "$(pv 0)"
	vg_is "lv0=1"
	io_goes_on lv0
	io_stop lv0
	lv_file_right lv0
	lvm_ok lvconvert -i 1 -m1 $V "$(pv 0)" "$(pv 2)"
	vg_is "lv0=1+0/2"
	is "second copy, all of it" \
	    "$(out -t 300 iocheck sum "$(raw lv0_mimage_1)")" \
	    "$(out -t 300 iocheck sum "$(raw lv0_mimage_0)")"
	cmd mount -o ro "/dev/mapper/$LV0" "$C/mnt/lv0"
	io_right lv0 "the file on lv0"
	cmd umount "$C/mnt/lv0"
}

# It is in use while the copy is made, not only before and after.
case_in_use_meanwhile()
{
	plan 14
	in_use 3 512
	lvm_start convert lvconvert -i 1 -m1 $V "$(pv 1)" "$(pv 2)"
	half_way "$LV0"
	io_goes_on lv0
	still_copying "$LV0"
	finish convert
	became "lv0=0+1/2" 2
	ended
}

# one_copy_too_early <layout>... -- [<disk>]: ask for one copy only while the
# second one is made.  It may be refused, or take until that is complete, but if
# it says that it was done, then one of these is what is left.  (ok, 10 times)
one_copy_too_early()
{
	local layouts= disk= refused

	while [ "$1" != -- ]; do
		layouts="$layouts $1"
		shift
	done
	[ $# = 1 ] || disk=$(pv "$2")
	in_use 3 512
	lvm_ok lvconvert -b -m1 $V "$(pv 1)" "$(pv 2)"
	half_way "$LV0"
	lvm_either lvconvert -m0 $V $disk
	refused=$RC
	io_goes_on lv0
	io_stop lv0
	io_right lv0
	if [ $refused = 0 ]; then
		one_of "layout" "$(layout)" $layouts
		ok "it was done"
		ok "so there is no second copy that could be wrong"
		copies_right lv0 1
	else
		# Then it has to work now, or it was refused for another reason.
		is "layout" "$(layout)" "lv0=0+1/2"
		in_sync "$LV0"
		copies_right lv0 2
		lvm_ok lvconvert -m0 $V $disk
	fi
	again
	io_right lv0
}

# The copy that everything comes from is the only good one until the other one
# is complete.
case_drop_source_too_early()
{
	plan 10
	one_copy_too_early "lv0=1" -- 0
}

# If nobody says which one has to go, it must not be that one either.
case_drop_any_too_early()
{
	plan 10
	one_copy_too_early "lv0=0" "lv0=1" --
}

# The one that is not complete yet may go at any time.
case_drop_new_copy_early()
{
	plan 12
	in_use 3 512
	lvm_ok lvconvert -b -m1 $V "$(pv 1)" "$(pv 2)"
	half_way "$LV0"
	still_copying "$LV0"
	lvm_ok lvconvert -m0 $V "$(pv 1)"
	became "lv0=0" 1
	ended
}

# Two disks are enough for a mirror if its log is in memory.  With a third one it
# can be put there, and back.
case_log_types()
{
	plan 39
	in_use 3
	lvm_ok lvconvert -i 1 -m1 --mirrorlog core $V "$(pv 1)"
	became "lv0=0+1" 2
	lvm_ok lvconvert -i 1 --mirrorlog disk $V "$(pv 2)"
	in_sync "$LV0"
	became "lv0=0+1/2" 2
	lvm_ok lvconvert -i 1 --mirrorlog core $V
	in_sync "$LV0"
	became "lv0=0+1" 2
	lvm_ok lvconvert -m0 $V "$(pv 0)"
	became "lv0=1" 1
	ended
}

# The command goes away, but the copy is completed all the same.
case_interrupted()
{
	plan 14
	in_use 3 512
	lvm_start convert lvconvert -i 1 -m1 $V "$(pv 1)" "$(pv 2)"
	half_way "$LV0"
	cut_short convert INT
	in_sync "$LV0"
	became "lv0=0+1/2" 2
	ended
}

# A third copy takes several steps.  The command that makes it is killed, and
# another one goes on...
case_third_copy_goes_on()
{
	plan 24
	in_use 4 512
	lvm_ok lvconvert -i 1 -m1 $V "$(pv 1)" "$(pv 3)"
	became "lv0=0+1/3" 2
	lvm_start convert lvconvert -i 1 -m2 $V "$(pv 2)"
	wait_for 60 "another copy to begin" copying "$LV0"
	half_way "$LV0"
	pause 1.3		# it looks once a second, so now it is asleep
	cut_short convert KILL
	io_goes_on lv0
	lvm_ok -t 600 lvconvert -i 1 $V
	became "lv0=0+1+2/3" 3
	ended
}

# ...or removes the copy again.
case_third_copy_given_up()
{
	plan 23
	in_use 4 512
	lvm_ok lvconvert -i 1 -m1 $V "$(pv 1)" "$(pv 3)"
	became "lv0=0+1/3" 2
	lvm_start convert lvconvert -i 1 -m2 $V "$(pv 2)"
	wait_for 60 "another copy to begin" copying "$LV0"
	half_way "$LV0"
	pause 1.3
	cut_short convert KILL
	io_goes_on lv0
	lvm_ok lvconvert -m1 $V "$(pv 2)"
	became "lv0=0+1/3" 2
	ended
}

# Taken down and up again half way, as when the machine is restarted.  The new
# copy must not pass for complete.
case_restart_half_way()
{
	plan 16
	in_use 3 512
	lvm_ok lvconvert -b -m1 $V "$(pv 1)" "$(pv 2)"
	half_way "$LV0"
	io_stop lv0
	still_copying "$LV0"
	restart
	io_right lv0
	io_start lv0
	in_sync "$LV0"
	became "lv0=0+1/2" 2
	ended
}

# What cannot be done is refused, and changes nothing.
case_refused()
{
	plan 18
	disks 3 400
	linear_lv lv0 152 0
	linear_lv lv1 300 1
	lvm_ok lvcreate -i 2 -I 64 -L 32M -n lv2 $VG "$(pv 1)" "$(pv 2)"
	lv_io lv0 152
	io_start lv0
	# There is room, but on the disk of the first copy; then there is none.
	lvm_refused "Insufficient (suitable allocatable extents|free space:) .*" \
	    lvconvert -m1 --mirrorlog core $V "$(pv 0)"
	lvm_refused "Insufficient (suitable allocatable extents|free space:) .*" \
	    lvconvert -m1 --mirrorlog core $V "$(pv 1)"
	# Neither for the log, nor for so many copies.
	lvm_refused "Not enough PVs with free space .*" \
	    lvconvert -m1 $V "$(pv 2)"
	lvm_refused "Not enough PVs with free space .*" lvconvert -m9 $V
	lvm_refused "Physical Volume \"$(pv 3)\" not found in .*" \
	    lvconvert -m1 --mirrorlog core $V "$(pv 3)"
	lvm_refused "Unknown mirrorlog type: nonsense" \
	    lvconvert -m1 --mirrorlog nonsense $V
	lvm_refused 'Logical volume "lv7" not found in volume group .*' \
	    lvconvert -m1 $VG/lv7
	lvm_refused "Mirrors of striped volumes are not yet supported\\." \
	    lvconvert -m1 --mirrorlog core $VG/lv2 "$(pv 0)"
	vg_is "lv0=0 lv1=1 lv2=2:1"
	io_goes_on lv0
	io_stop lv0
	copies_right lv0 1
	again
	io_right lv0
	is "copies of lv0 in the driver" "$(mirror_state "$LV0")" \
	    "0 0 none none"
}

cases cycle file_system in_use_meanwhile drop_source_too_early \
    drop_any_too_early drop_new_copy_early log_types interrupted \
    third_copy_goes_on third_copy_given_up restart_half_way refused
