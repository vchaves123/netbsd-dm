#!/bin/sh
# pvmove takes the data from one disk to another while it is in use.  Nobody who
# uses it notices, the data is on the new disk afterwards, and what has nothing
# to do with it stays as it is.  If it cannot be done, somebody is told, nothing
# is lost, and it can be given up.

. "$(dirname "$0")/lvmenv.sh"

MOVE=$(dmname pvmove0)		# the volume that pvmove works with

# moving <from> <to>...: it has begun.  (ok)
moving()
{
	local disk all=

	for disk; do
		all="$all $(pv "$disk")"
	done
	lvm_start pvmove pvmove -i 1 $all
	half_way "$MOVE"
}

# hop <from> <to> <layout>: with lv0 and the file system on lv1 in use.
# (ok, 10 times)
hop()
{
	moving "$1" "$2"
	io_goes_on lv0
	io_goes_on lv1
	still_copying "$MOVE"
	finish pvmove
	vg_is "$3"
	io_goes_on lv0
	io_goes_on lv1
}

# A volume, a file system and two volumes that nobody uses, around three disks.
case_around()
{
	plan 43
	disks 3 900
	linear_lv lv0 512 0
	linear_lv lv1 200 0
	linear_lv lv2 32 0
	linear_lv lv3 32 2
	lv_io lv0 512
	lv_file lv1 100
	lv_io lv2 32
	lv_io lv3 32
	io_start lv0
	io_start lv1
	hop 0 1 "lv0=1 lv1=1 lv2=1 lv3=2"
	hop 1 2 "lv0=2 lv1=2 lv2=2 lv3=2"
	hop 2 0 "lv0=0 lv1=0 lv2=0 lv3=0"
	io_stop lv0
	io_stop lv1
	copies_right lv0 1
	copies_right lv2 1
	copies_right lv3 1
	lv_file_right lv1
	again
	io_right lv0
	io_right lv2
	io_right lv3
}

# Only what was asked for is moved.
case_one_volume()
{
	plan 12
	disks 2 300
	linear_lv lv0 128 0
	linear_lv lv1 128 0
	lv_io lv0 128
	lv_io lv1 128
	io_start lv0
	io_start lv1
	lvm_ok pvmove -i 1 -n lv1 "$(pv 0)" "$(pv 1)"
	vg_is "lv0=0 lv1=1"
	io_goes_on lv0
	io_goes_on lv1
	io_stop lv0
	io_stop lv1
	copies_right lv0 1
	copies_right lv1 1
}

# Volumes in many pieces are moved piece by piece, stripes as well.
case_pieces()
{
	local i=0 lv

	plan 20
	disks 3 300
	linear_lv lv0 16 0
	linear_lv lv1 16 0
	while [ $i -lt 4 ]; do
		lvm_ok lvextend -L +16M $VG/lv0 "$(pv 0)"
		lvm_ok lvextend -L +16M $VG/lv1 "$(pv 0)"
		i=$((i + 1))
	done
	lvm_ok lvcreate -i 2 -I 64 -L 64M -n lv2 $VG "$(pv 0)" "$(pv 1)"
	is "pieces" "$(lvm_out lvs --noheadings -o seg_count $VG | tr -d ' \n')" \
	    551
	for lv in lv0 lv1; do
		lv_io $lv 80
		io_start $lv
	done
	lv_io lv2 64
	io_start lv2
	lvm_ok -t 600 pvmove -i 1 "$(pv 0)" "$(pv 2)"
	# lvm decides on which disk the first stripe is.
	vg_is "lv0=2 lv1=2 lv2=2:1" "lv0=2 lv1=2 lv2=1:2"
	for lv in lv0 lv1 lv2; do
		io_goes_on $lv
		io_stop $lv
	done
	copies_right lv0 1
	copies_right lv1 1
	again
	io_right lv0
	io_right lv1
	io_right lv2
	lvm_ok vgreduce $VG "$(pv 0)"
	like "disks in the group" "$(lvm_out vgs --noheadings -o pv_count $VG |
	    tr -d ' ')" 2
	lvm_ok vgextend $VG "$(pv 0)"
	vg_empty 0
}

# vg_empty <disk>: it belongs to the group, and nothing is on it.
vg_empty()
{
	is "extents in use on disk $1" "$(lvm_out pvs --noheadings \
	    -o pv_pe_alloc_count "$(pv "$1")" | tr -d ' ')" 0
}

# No other disk has room for all of it.
case_several_destinations()
{
	plan 9
	disks 3 200
	linear_lv lv0 160 0
	linear_lv lv1 100 1
	linear_lv lv2 100 2
	lv_io lv0 160
	io_start lv0
	lvm_ok pvmove -i 1 "$(pv 0)" "$(pv 1)" "$(pv 2)"
	vg_is "lv0=1,2 lv1=1 lv2=2" "lv0=2,1 lv1=1 lv2=2"
	io_goes_on lv0
	io_stop lv0
	copies_right lv0 1
	vg_empty 0
}

# Given up half way, and done after all.
case_abort()
{
	plan 18
	disks 2 700
	linear_lv lv0 512 0
	lv_io lv0 512
	io_start lv0
	lvm_ok pvmove -b -i 1 "$(pv 0)" "$(pv 1)"
	half_way "$MOVE"
	io_goes_on lv0
	still_copying "$MOVE"
	lvm_ok pvmove --abort
	vg_is "lv0=0"
	io_goes_on lv0
	io_stop lv0
	copies_right lv0 1
	lvm_idle
	io_start lv0
	lvm_ok pvmove -i 1 "$(pv 0)" "$(pv 1)"
	vg_is "lv0=1"
	io_stop lv0
	copies_right lv0 1
}

# The command goes away, the move does not.  It can be finished by another one...
case_interrupted()
{
	plan 11
	disks 2 700
	linear_lv lv0 512 0
	lv_io lv0 512
	io_start lv0
	moving 0 1
	pause 1.3		# it looks once a second, so now it is asleep
	cut_short pvmove INT
	io_goes_on lv0
	lvm_ok -t 600 pvmove -i 1
	vg_is "lv0=1"
	io_goes_on lv0
	io_stop lv0
	copies_right lv0 1
}

# ...or given up.
case_killed()
{
	plan 11
	disks 2 700
	linear_lv lv0 512 0
	lv_io lv0 512
	io_start lv0
	moving 0 1
	pause 1.3
	cut_short pvmove KILL
	io_goes_on lv0
	lvm_ok pvmove --abort
	vg_is "lv0=0"
	io_goes_on lv0
	io_stop lv0
	copies_right lv0 1
}

# What cannot be done is refused, and changes nothing.
case_refused()
{
	plan 18
	disks 3 200
	linear_lv lv0 152 0
	linear_lv lv1 100 1
	lv_io lv0 152
	lv_io lv1 100
	io_start lv0
	io_start lv1
	lvm_refused "Insufficient (suitable allocatable extents|free space:) .*" \
	    pvmove -i 1 "$(pv 0)" "$(pv 1)"
	lvm_refused "No extents available for allocation" \
	    pvmove -i 1 "$(pv 0)" "$(pv 0)"
	lvm_refused "No data to move for $VG" pvmove -i 1 "$(pv 2)"
	lvm_refused "Physical volume $(pv 3) not found" pvmove -i 1 "$(pv 3)"
	lvm_refused "No data to move for $VG" pvmove -i 1 -n lv1 "$(pv 0)"
	lvm_refused "Logical volume lv7 not found\." \
	    pvmove -i 1 -n lv7 "$(pv 0)"
	vg_is "lv0=0 lv1=1"
	io_goes_on lv0
	io_goes_on lv1
	io_stop lv0
	io_stop lv1
	copies_right lv0 1
	copies_right lv1 1
}

# The new disk dies.  The old one still has everything.
case_destination_dies()
{
	plan 12
	complaint_wanted
	disks 2 700
	linear_lv lv0 512 0
	lv_io lv0 512
	io_start lv0
	moving 0 1
	pull 1
	io_goes_on lv0
	wait_for 60 "pvmove to give up" over pvmove
	finish_refused pvmove
	io_goes_on lv0
	plug 1
	lvm_ok pvmove --abort
	vg_is "lv0=0"
	io_goes_on lv0
	io_stop lv0
	copies_right lv0 1
}

# The old disk goes away for a while.  Meanwhile there are errors, but what was
# acknowledged is there when it is back, and the move can go on.
case_source_goes_away()
{
	plan 13
	complaint_wanted
	disks 2 700
	linear_lv lv0 512 0
	lv_io lv0 512
	io_start lv0 -e
	moving 0 1
	pull 0
	pause 2
	io_stop lv0
	wait_for 60 "pvmove to give up" over pvmove
	finish_refused pvmove
	plug 0
	restart
	io_right lv0
	io_start lv0
	lvm_ok -t 600 pvmove -i 1
	lvm_idle
	vg_is "lv0=1"
	io_goes_on lv0
	io_stop lv0
	io_right lv0
	copies_right lv0 1
}

# bad_sector: lv0 has one that cannot be read, on disk 0.
bad_sector()
{
	complaint_wanted
	tray_disks 2 300
	linear_lv lv0 256 0
	lv_io lv0 256
	io_right lv0
	tray_has_bad_sector lv0 300000
	io_except lv0 300000 1
	io_start lv0
}

# The command cannot do what it was told to, so it has to say so.  It must not
# go on for ever, let alone say that it was done.
case_bad_sector_is_told()
{
	plan 10
	bad_sector
	moving 0 1
	wait_for 90 "pvmove to say that it cannot go on" over pvmove
	finish_refused pvmove
	io_goes_on lv0
	lvm_either pvmove --abort
	vg_is "lv0=0"
	io_stop lv0
	io_right lv0
}

# In any case it can be given up, and only that sector is lost.
case_bad_sector_abort()
{
	plan 10
	bad_sector
	lvm_ok pvmove -b -i 1 "$(pv 0)" "$(pv 1)"
	half_way "$MOVE"
	wait_for 60 "the kernel to say it" kernel_said '.*mirror.*error.*'
	io_goes_on lv0
	lvm_ok pvmove --abort
	vg_is "lv0=0"
	io_goes_on lv0
	io_stop lv0
	io_right lv0
}

# refusing <layout> [abort]: lv0 is on a disk that refuses to write a MiB of it.
# (ok, 10 times)
refusing()
{
	complaints_allowed
	disks 2 500 300
	linear_lv lv0 400 0
	io_except lv0 $((300 * 2048 - $(start_on_disk lv0))) 2048 writes
	lv_io lv0 400
	io_start lv0
	moving 0 1
	io_goes_on lv0
	if [ "${2:-}" = abort ]; then
		still_copying "$MOVE"
		lvm_ok pvmove --abort
		finish_any pvmove
	else
		pause 1
		finish pvmove
		ok "the move has come to its end"
	fi
	vg_is "$1"
	io_goes_on lv0
	io_stop lv0
	io_right lv0
	again
	io_right lv0
}

# Everything can be read, so it can be moved.
case_refusing_disk()
{
	plan 11
	refusing "lv0=1"
}

case_refusing_disk_abort()
{
	plan 11
	refusing "lv0=0" abort
}

cases around one_volume pieces several_destinations abort interrupted killed \
    refused destination_dies source_goes_away bad_sector_is_told \
    bad_sector_abort refusing_disk refusing_disk_abort
