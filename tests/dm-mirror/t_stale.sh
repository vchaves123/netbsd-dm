#!/bin/sh
# The first disk of a mirror was away for a while, and is back with what it had
# then.  That data is old, and nobody may ever see it, whatever is done to the
# volume next.  A command may refuse to work on such a volume.

. "$(dirname "$0")/lvmenv.sh"

V=$VG/lv0
LV0=$(dmname lv0)

# What somebody may want to do.  $1 is lvm_ok or lvm_either, and $2 the volume.
one_copy()
{
	"$1" lvconvert -m0 "$2"
}

larger()
{
	"$1" lvextend -L +32M "$2"
}

# "Resync" means to copy everything from one disk to the other.  If the wrong one
# is taken, all is lost.
copy_again()
{
	"$1" lvchange --resync -y "$2"
}

log_in_memory()
{
	"$1" lvconvert --mirrorlog core "$2"
}

third_copy()
{
	"$1" lvconvert -i 1 -m2 "$2" "$(pv 2)"
}

# The driver holds the writes while a disk is dead, so no copy can miss one that
# was said to be done.  A table without that, as an old lvm loads it, lets one be
# left behind.
write_past_the_dead_disk()
{
	[ -n "$DRY" ] || dm_out table "$LV0" |
	    sed 's/ disk 3 \([^ ]* [0-9]*\) block_on_error / disk 2 \1 /' >"$C/old.table"
	dm reload "$LV0" "$C/old.table"
	dm resume "$LV0"
}

# stale: disk 0 is.  (ok, 6 times)
stale()
{
	mirrored_lv lv0 200 3 0 1
	lv_io lv0 200
	in_sync "$LV0"
	io_start lv0
	pull 0
	held lv0
	write_past_the_dead_disk
	io_goes_on lv0
	pause 2
	io_stop lv0
	plug 0
	copy_is_old lv0 1 0
	io_right lv0
}

# do_to_stale <one of the above>: it works with a volume that is all right, so if
# it is refused later, that is because of the old copy.  (ok, 7 times)
do_to_stale()
{
	complaint_wanted
	disks 4 300
	mirrored_lv lv1 32 3 0 1
	in_sync "$(dmname lv1)"
	"$1" lvm_ok $VG/lv1
	lvm_ok lvremove -f $VG/lv1
	stale
	"$1" lvm_either $V
}

# still_right <copies>: now, in use, and after a restart.  The volume may have
# lost the bad copy, or got it back; every copy that counts has to be right.
# (ok, 9 times, and once more for each copy)
still_right()
{
	io_right lv0
	io_start lv0
	io_goes_on lv0
	io_stop lv0
	io_right lv0
	lvm_idle
	restart
	io_right lv0
	copies_true lv0 "$1"
	io_start lv0
	io_goes_on lv0
	io_stop lv0
	io_right lv0
}

case_nothing()
{
	plan 17
	complaint_wanted
	disks 4 300
	stale
	still_right 2
}

case_down_and_up()
{
	plan 18
	complaint_wanted
	disks 4 300
	stale
	again
	io_right lv0
	still_right 2
}

# The way to do it right: the old copy goes, and a new one is made.
case_new_copy()
{
	plan 30
	complaint_wanted
	disks 4 300
	stale
	lvm_ok lvconvert -m0 $V "$(pv 0)"
	vg_is "lv0=1"
	io_right lv0
	lvm_ok lvconvert -i 1 -m1 $V "$(pv 0)" "$(pv 3)"
	vg_is "lv0=1+0/3"
	copies_right lv0 2
	still_right 2
	nothing_to_copy "$LV0"
}

# lvm chooses which copy goes.
case_one_copy()
{
	plan 18
	do_to_stale one_copy
	if [ $RC -eq 0 ]; then
		one_of "layout" "$(layout)" "lv0=0" "lv0=1"
		still_right 1
	else
		still_right 2
	fi
}

case_larger()
{
	plan 18
	do_to_stale larger
	still_right 2
}

case_copy_again()
{
	plan 18
	do_to_stale copy_again
	still_right 2
}

case_log_in_memory()
{
	plan 18
	do_to_stale log_in_memory
	still_right 2
}

case_third_copy()
{
	plan 19
	do_to_stale third_copy
	if [ $RC -eq 0 ]; then
		still_right 3
	else
		is "layout" "$(layout)" "lv0=0+1/3"
		still_right 2
	fi
}

cases nothing down_and_up new_copy one_copy larger copy_again log_in_memory \
    third_copy
