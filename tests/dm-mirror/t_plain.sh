#!/bin/sh
# Logical volumes without copies.  They have to work as they did before there
# were mirrors.

. "$(dirname "$0")/lvmenv.sh"

# A volume grows and shrinks while it is in use, and goes away.  Its neighbour on
# the same disk notices nothing.
case_linear()
{
	plan 25
	disks 2 200
	linear_lv lv0 64 0
	linear_lv lv1 64 0
	lv_io lv0 64
	lv_io lv1 64
	io_start lv0
	io_start lv1
	lvm_ok lvextend -L +64M $VG/lv0 "$(pv 1)"
	vg_is "lv0=0,1 lv1=0"
	io_goes_on lv0
	io_new grown "$(raw lv0)" 131072 131072
	io_start grown
	io_goes_on grown
	io_stop grown
	io_right grown
	lvm_ok lvreduce -f -L 64M $VG/lv0
	vg_is "lv0=0 lv1=0"
	io_goes_on lv0
	io_stop lv0
	copies_right lv0 1
	lvm_ok lvremove -f $VG/lv0
	vg_is "lv1=0"
	io_goes_on lv1
	io_stop lv1
	copies_right lv1 1
	again
	io_right lv1
}

case_striped()
{
	plan 13
	disks 3 200
	lvm_ok lvcreate -i 3 -I 64 -L 96M -n lv0 $VG
	lv_io lv0 96
	io_start lv0
	vg_is "lv0=0:1:2"
	io_goes_on lv0
	lvm_ok lvextend -L +96M $VG/lv0
	vg_is "lv0=0:1:2"
	io_goes_on lv0
	io_stop lv0
	again
	io_right lv0
	lvm_ok lvremove -f $VG/lv0
	is "volumes left" "$(lvm_out vgs --noheadings -o lv_count $VG |
	    tr -d ' ')" 0
}

# What is in use can neither be removed nor taken down.  lvm does not see that it is
# open, but the driver refuses.
IN_USE='(Can.t (remove|deactivate) .*open.*|Unable to deactivate dmtest-lv0 .*)'

case_in_use()
{
	plan 10
	disks 1 100
	linear_lv lv0 64 0
	lv_io lv0 64
	io_start lv0
	lvm_refused "$IN_USE" lvremove -f $VG/lv0
	lvm_refused "$IN_USE" vgchange -a n $VG
	lvm_refused "$IN_USE" vgremove -f $VG
	vg_is "lv0=0"
	io_goes_on lv0
	io_stop lv0
	io_right lv0
}

# A file system that is mounted all the time.
case_file_system()
{
	plan 9
	disks 2 200
	linear_lv lv0 128 0
	lv_file lv0 64
	io_start lv0
	io_goes_on lv0
	lvm_ok lvextend -L +64M $VG/lv0 "$(pv 1)"
	vg_is "lv0=0,1"
	io_goes_on lv0
	io_stop lv0
	lv_file_right lv0
}

cases linear striped in_use file_system
