#!/bin/sh
# Disks that fail while a mirror is in use, and that come back later with what
# they had when they failed.  This is what mirrors are for:
#
#   - as long as one copy is left, nobody who uses the volume gets an error;
#   - somebody is told;
#   - what was acknowledged is there, now and after the volume was made again;
#   - a copy that is said to be good is good.

. "$(dirname "$0")/${ON:-kernel}env.sh"

N=131072		# sectors of the volume, 64 MiB
LARGE=524288		# if something has to happen during the first copy
REGION=128
A=0:64 B=1:128		# the first sectors of the copies

LOG=2			# the disk with the log, or core

# mirrored [option of io_start]: complete, and in use, with a new log.  (ok)
mirrored()
{
	new_log
	TABLE=$(mirror $N $LOG $REGION $A $B)
	vol v "$TABLE"
	io_new v "$(node v)" $N
	in_sync v
	io_start v "$@"
}

# copying [option of io_start]: a plain volume in use becomes a mirror.  (ok)
copying()
{
	new_log
	scribble 1
	TABLE=$(mirror $LARGE 2 $REGION $A $B)
	vol v "$(linear $LARGE $A)"
	io_new v "$(node v)" $LARGE
	io_start v "$@"
	switch v "$TABLE"
	half_way v
}

new_log()
{
	cmd dd if=/dev/zero of="$(disk 2)" bs=64k count=16 conv=notrunc \
	    msgfmt=quiet
}

# As after a reboot.
made_again()
{
	vol_gone v
	vol v "$TABLE"
}

# The end of every case: it still works, and tells the truth.  (ok, 5 times)
usable()
{
	io_start v
	io_goes_on v
	io_stop v
	io_right v
	truth v v $A $B
	vol_gone v
}

# leg_dies <disk> <health afterwards> <the other copy>
leg_dies()
{
	local dead="$1" health="$2" other="$3"

	complaint_wanted
	disks 3 80
	mirrored
	disk_fails "$dead"
	io_goes_on v
	health v "$health"
	io_goes_on v
	io_stop v
	io_right v
	legs_right v "$other"
	# It is back, but without what was written meanwhile.
	disk_is_back "$dead"
	io_right v
	made_again
	io_right v
	usable
}

case_first_copy_dies()
{
	plan 14
	leg_dies 0 "DA A" $B
}

case_second_copy_dies()
{
	plan 14
	leg_dies 1 "AD A" $A
}

# With the log in memory the first copy is the source of the next one, and the
# second one is made again after every start.
case_second_copy_dies_log_in_memory()
{
	plan 14
	LOG=core
	leg_dies 1 "AD core" $A
}

# So when the first copy dies, a write must not be acknowledged: it would be lost
# as soon as that disk is back.  But everything can still be read.
case_first_copy_dies_log_in_memory()
{
	plan 10
	complaint_wanted
	disks 3 80
	TABLE=$(mirror $N core $REGION $A $B)
	vol v "$TABLE"
	io_new v "$(node v)" $N
	in_sync v
	disk_fails 0
	io_right v
	disk_is_back 0
	made_again
	in_sync v
	io_start v -e
	disk_fails 0
	pause 2
	disk_is_back 0
	io_stop v
	made_again
	io_right v
	usable
}

# Two of three copies die, one after the other.
case_two_of_three_die()
{
	plan 12
	complaint_wanted
	disks 4 80
	TABLE=$(mirror $N 3 $REGION $A $B 2:0)
	vol v "$TABLE"
	io_new v "$(node v)" $N
	in_sync v
	io_start v
	disk_fails 0
	io_goes_on v
	health v "DAA A"
	disk_fails 1
	io_goes_on v
	health v "DDA A"
	io_stop v
	io_right v
	legs_right v 2:0
	disk_is_back 0
	disk_is_back 1
	made_again
	io_right v
	truth v v $A $B 2:0
	vol_gone v
}

# Without the log there are still two good copies, so nothing has to stop.
case_log_dies()
{
	plan 14
	complaint_wanted
	disks 3 80
	mirrored
	disk_fails 2
	io_goes_on v
	health v "AA [DF]"
	pause 12		# until no mark from before is left
	io_goes_on v
	io_stop v
	io_right v
	legs_right v $A $B
	disk_is_back 2
	made_again
	io_right v
	usable
}

# The log that comes back knows nothing of the writes after its failure, and says
# that both copies are equal.  Where a write was cut off they may not be, and no
# driver can know that.  But whatever was acknowledged is on both of them.
case_log_dies_before_a_crash()
{
	local round=0

	plan $((4 * 6))
	complaint_wanted
	disks 3 80
	while [ $round -lt 4 ]; do
		mirrored -e
		pause 12
		disk_fails 2
		health v "AA [DF]"
		pause_random 1 15
		power_off
		io_cut v
		power_on
		vol v "$TABLE"
		io_in_doubt v
		io_right v
		truth v v $A $B
		vol_gone v
		round=$((round + 1))
	done
}

# The first copy dies while the log takes its time, so nobody can write down yet
# which copy is the good one, and then the power fails.  By then no write may have
# been acknowledged that is on the other copy only: after the restart the log says
# that both are good.  Few regions are in use, so that all of them are marked and
# the log is needed for nothing else.
case_first_copy_dies_before_it_is_recorded()
{
	plan 8
	complaint_wanted
	disks 3 80
	new_log
	TABLE=$(mirror $N $LOG $REGION $A $B)
	vol v "$TABLE"
	io_new v "$(node v)" $((4 * REGION))
	in_sync v
	io_start v -e
	pause 1
	disk_stalls $LOG
	disk_fails 0
	pause 3
	power_off
	io_cut v
	power_on
	vol v "$TABLE"
	io_right v
	usable
}

# together <disk>...: they fail at the same time, such as when they share a cable,
# and come back together.
together()
{
	local n

	complaint_wanted
	disks 3 80
	mirrored -e
	for n; do
		disk_fails "$n"
	done
	pause 2
	for n; do
		disk_is_back "$n"
	done
	io_stop v
	made_again
	io_right v
	usable
}

# then_the_power <disk>...: the same, but before they come back the power fails
# too, so nobody can write down any more what has happened.  Without the log (disk
# 2) the copies may differ after that, but only where a write has failed.
then_the_power()
{
	local n

	complaint_wanted
	disks 3 80
	mirrored -e
	for n; do
		disk_fails "$n"
	done
	pause 2
	power_off
	io_cut v
	power_on
	vol v "$TABLE"
	case " $* " in
	*" 2 "*)
		io_in_doubt v
		io_right v
		truth v v $A $B
		io_new v "$(node v)" $N ;;
	*)
		io_right v ;;
	esac
	usable
}

case_log_and_first_copy_die()
{
	plan 8
	together 2 0
}

case_first_copy_and_log_die()
{
	plan 8
	together 0 2
}

case_second_copy_and_log_die()
{
	plan 8
	together 1 2
}

# Everything on both disks is fine again, so the volume has to be as well.
case_both_copies_die()
{
	plan 8
	together 0 1
}

# The same for all disks of the mirror, in no order that would help.
case_all_disks_die()
{
	plan 8
	together 1 2 0
}

case_log_and_first_copy_then_the_power()
{
	plan 10
	then_the_power 2 0
}

case_first_copy_and_log_then_the_power()
{
	plan 10
	then_the_power 0 2
}

case_second_copy_and_log_then_the_power()
{
	plan 10
	then_the_power 1 2
}

case_both_copies_then_the_power()
{
	plan 8
	then_the_power 0 1
}

case_all_disks_then_the_power()
{
	plan 10
	then_the_power 1 2 0
}

# The volume works as before, on its only copy, and does not claim to have two.
case_new_copy_dies_during_the_first_copy()
{
	plan 12
	complaint_wanted
	disks 3 300
	copying
	disk_fails 1
	io_goes_on v
	health v "AD A"
	still_copying v
	io_stop v
	io_right v
	disk_is_back 1
	made_again
	io_right v
	usable
}

# What was not copied yet is not there now, and has to give errors: anything
# else would be wrong data.  With the disk back it is all there.
case_source_dies_during_the_first_copy()
{
	plan 8
	complaint_wanted
	disks 3 300
	copying -e
	disk_fails 0
	pause 2
	io_stop v
	disk_is_back 0
	made_again
	io_right v
	usable
}

# bad_sector <copy>: one sector cannot be read, but the other copy has it.  The
# driver may read from any of them, so read it often.
bad_sector()
{
	local leg="$1" sector=70001

	complaints_allowed
	disks 3 80
	mirrored
	io_stop v
	disk_has_bad_sectors "${leg%:*}" $((sector + ${leg#*:})) 1
	io_insist v $((sector - 50)) 100
	io_insist v $sector 1
	io_right v
	io_start v
	io_goes_on v
	io_stop v
	io_right v
	disk_is_back "${leg%:*}"
	made_again
	io_right v
	usable
}

case_bad_sector_on_the_first_copy()
{
	plan 14
	bad_sector $A
}

case_bad_sector_on_the_second_copy()
{
	plan 14
	bad_sector $B
}

# The only copy has a bad sector.  It cannot be copied, so the mirror must never
# seem complete, somebody has to be told, and nothing else may suffer.
case_bad_sector_on_the_source()
{
	local bad=400000

	plan 12
	complaint_wanted
	disks 3 300
	new_log
	scribble 1
	TABLE=$(mirror $LARGE 2 $REGION $A $B)
	vol v "$(linear $LARGE $A)"
	io_new v "$(node v)" $LARGE
	disk_has_bad_sectors 0 $((bad + ${A#*:})) 8
	io_except v $bad 8
	io_start v
	switch v "$TABLE"
	pause 10
	still_copying v
	io_goes_on v
	io_stop v
	io_right v
	# The disk has recovered, so now it can be finished.
	disk_is_back 0
	io_except v 0 0
	made_again
	in_sync v
	io_right v
	legs_right v $A $B
	io_start v
	io_goes_on v
	io_stop v
	io_right v
	legs_right v $A
	vol_gone v
}

# After a crash one copy has a bad sector where the other one is good.
case_bad_sector_after_a_crash()
{
	local round=0 rounds=4 bad found=0

	plan $((2 + rounds * 8 + 3))
	complaint_wanted
	disks 3 80
	mirrored
	io_stop v
	while [ $round -lt $rounds ]; do
		io_start v -e
		pause_random 3 15
		power_off
		io_cut v
		power_on
		bad=$(io_apart v $A $B)
		if [ -n "$bad" ]; then
			disk_has_bad_sectors 0 $((bad + ${A#*:})) 1
			found=$((found + 1))
		fi
		vol v "$TABLE"
		io_right v
		io_start v
		io_goes_on v
		io_stop v
		io_right v
		disk_is_back 0
		made_again
		io_right v
		truth v v $A $B
		round=$((round + 1))
	done
	io_start v
	io_stop v
	io_right v
	at_least "bad sectors where the copies differed" $found 1
	vol_gone v
}

cases first_copy_dies second_copy_dies second_copy_dies_log_in_memory \
    first_copy_dies_log_in_memory two_of_three_die log_dies \
    log_dies_before_a_crash first_copy_dies_before_it_is_recorded \
    log_and_first_copy_die first_copy_and_log_die \
    second_copy_and_log_die both_copies_die all_disks_die \
    log_and_first_copy_then_the_power first_copy_and_log_then_the_power \
    second_copy_and_log_then_the_power both_copies_then_the_power \
    all_disks_then_the_power \
    new_copy_dies_during_the_first_copy \
    source_dies_during_the_first_copy bad_sector_on_the_first_copy \
    bad_sector_on_the_second_copy bad_sector_on_the_source \
    bad_sector_after_a_crash
