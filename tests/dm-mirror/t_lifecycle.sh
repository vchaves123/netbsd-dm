#!/bin/sh
# Mirrored volumes from their creation to their end.  They are in use from the
# first moment on, also while the copies are made equal.

. "$(dirname "$0")/lvmenv.sh"

LV0=$(dmname lv0)

# created <layout> <copies>: (ok, 9 times, and once more for each copy)
created()
{
	lv_io lv0 128
	io_start lv0
	io_goes_on lv0
	in_sync "$LV0"
	vg_is "$1"
	io_stop lv0
	copies_right lv0 "$2"
	again
	io_right lv0
}

case_two_copies()
{
	plan 12
	disks 3 200
	mirrored_lv lv0 128 2 0 1
	created "lv0=0+1/2" 2
	nothing_to_copy "$LV0"
}

case_three_copies()
{
	plan 13
	disks 4 200
	mirrored_lv lv0 128 3 0 1 2
	created "lv0=0+1+2/3" 3
	nothing_to_copy "$LV0"
}

case_log_in_memory()
{
	plan 11
	disks 2 200
	lvm_ok lvcreate -m 1 --mirrorlog core -L 128M -n lv0 $VG "$(pv 0)" \
	    "$(pv 1)"
	created "lv0=0+1" 2
}

# There is nothing to copy as nothing was written yet, but from then on both have
# to be equal.
case_without_first_copy()
{
	plan 13
	disks 3 200
	lvm_ok lvcreate -m 1 --nosync -L 128M -n lv0 $VG "$(pv 0)" "$(pv 1)" \
	    "$(pv 2)"
	nothing_to_copy "$LV0"
	created "lv0=0+1/2" 2
	nothing_to_copy "$LV0"
}

# The part that is new has to be mirrored as well.
case_extend()
{
	local half=$((96 * 2048))

	plan 16
	disks 3 300
	mirrored_lv lv0 96 2 0 1
	lv_io lv0 96
	io_start lv0
	lvm_ok lvextend -L +96M $VG/lv0
	io_goes_on lv0
	io_new grown "$(raw lv0)" $half $half
	io_start grown
	io_goes_on grown
	in_sync "$LV0"
	vg_is "lv0=0+1/2"
	io_stop lv0
	io_stop grown
	copies_right lv0 2
	io_copy_right grown "new part, first copy" "$(raw lv0_mimage_0)" $half
	io_copy_right grown "new part, second copy" "$(raw lv0_mimage_1)" $half
	again
	io_right lv0
	io_right grown
}

case_reduce()
{
	plan 11
	disks 3 200
	mirrored_lv lv0 128 2 0 1
	lv_io lv0 64
	io_start lv0
	lvm_ok lvreduce -f -L 64M $VG/lv0
	vg_is "lv0=0+1/2"
	io_goes_on lv0
	in_sync "$LV0"
	io_stop lv0
	copies_right lv0 2
	again
	io_right lv0
}

case_rename()
{
	plan 10
	disks 3 200
	mirrored_lv lv0 128 2 0 1
	lv_io lv0 128
	in_sync "$LV0"
	lvm_ok vgchange -a n $VG
	lvm_ok lvrename $VG lv0 lv1
	lvm_ok vgchange -a y $VG
	vg_is "lv1=0+1/2"
	nothing_to_copy "$(dmname lv1)"
	io_copy_right lv0 "volume with the new name" "$(raw lv1)" 0
	lvm_refused 'One or more specified logical volume\(s\) not found\.' \
	    lvremove -f $VG/lv0
	lvm_ok lvremove -f $VG/lv1
	is "volumes left" "$(lvm_out vgs --noheadings -o lv_count $VG |
	    tr -d ' ')" 0
	is "dm volumes left" "$(dm_names; echo none)" none
}

# There is no need to wait until all is copied.
case_remove_while_copying()
{
	plan 8
	disks 3 700
	linear_lv lv1 64 2
	lv_io lv1 64
	io_start lv1
	mirrored_lv lv0 600 2 0 1
	half_way "$LV0"
	lvm_ok -t 60 lvremove -f $VG/lv0
	vg_is "lv1=2"
	io_goes_on lv1
	io_stop lv1
	io_right lv1
}

# lvm makes the log just as large as the bitmap of Linux needs it, to the sector.
case_small_extents()
{
	plan 12
	disks 3 200
	lvm_ok vgchange -s 1k $VG
	mirrored_lv lv0 128 2 0 1
	is "KiB for the log" "$(lvm_out lvs -a --noheadings --units k --nosuffix \
	    -o lv_name,lv_size $VG | awk '/_mlog/ { print $2 }')" 2.00
	created "lv0=0+1/2" 2
}

# Several mirrors at the same time, while somebody asks for their state again and
# again.
case_several_at_once()
{
	local lv

	plan 28
	disks 4 400
	for lv in lv0 lv1 lv2; do
		lvm_ok lvcreate -m 1 --mirrorlog core -L 100M -n $lv $VG \
		    "$(pv 0)" "$(pv 1)"
	done
	asked lvs lvm lvs -a -o +devices,copy_percent $VG
	for lv in lv0 lv1 lv2; do
		lv_io $lv 100
		io_start $lv
	done
	for lv in lv0 lv1 lv2; do
		io_goes_on $lv
		in_sync "$(dmname $lv)"
	done
	lvm_ok lvconvert -m0 $VG/lv1 "$(pv 0)"
	asked_enough lvs
	vg_is "lv0=0+1 lv1=1 lv2=0+1"
	for lv in lv0 lv1 lv2; do
		io_goes_on $lv
		io_stop $lv
	done
	copies_right lv0 2
	copies_right lv1 1
	copies_right lv2 2
	again
	io_right lv0
	io_right lv1
	io_right lv2
}

cases two_copies three_copies log_in_memory without_first_copy extend \
    small_extents reduce rename remove_while_copying several_at_once
