#!/bin/sh
# Disks that fail while a mirror is in use, and that come back later with what
# they had when they failed.  This is what mirrors are for.  The tables say
# "block_on_error", so that the driver holds writes when a disk fails, until
# repair.sh, which stands for the daemon, has put another table in place:
#
#   - as long as one copy is left, nobody who uses the volume gets an error;
#   - somebody is told;
#   - what was acknowledged is there, now and after the volume was made again;
#   - a copy that is said to be good is good.

. "$(dirname "$0")/${ON:-kernel}env.sh"
. "$LIB/under.sh"

N=131072		# sectors of the volume, 64 MiB
LARGE=524288		# if something has to happen during the first copy
REGION=128
A=0:64 B=1:128		# the first sectors of the copies

LOG=2			# the disk with the log, or core
BLOCK=y
REPAIR=y		# repair.sh runs while the volume is in use
SIZE=$N			# of the volume in the case
CHATTER='(sysctlbyname failed)*' # what dmsetup says in a rump server

# repair.sh on v, which has the table $TABLE.  The table in use is in
# $C/inuse from now on.
repairing()
{
	[ -n "$REPAIR" ] || return 0
	echo "$TABLE" >"$C/inuse"
	start repair -o '.*' env DMCMD="$DM" sh "$LIB/repair.sh" v "$C/inuse"
}

# Nothing to do if it is not running.
repair_ends()
{
	[ -e "$C/repair.job" ] || return 0
	[ -n "$DRY" ] || ! running repair || interrupt repair INT
	finish_any repair
}

_said()
{
	grep -qF -- "$1" "$C/repair.out"
}

# repaired_say <words>: repair.sh has said this.  (ok)
repaired_say()
{
	wait_for 60 "repair.sh to say '$1'" _said "$1"
	ok "repair.sh: $1"
}

# It took out the second leg while not all regions were equal.  (ok)
was_incomplete()
{
	[ -n "$DRY" ] || awk '$2 == "AD" && / took out / {
		split($3, n, /[\/:]/)
		if (n[1] + 0 < n[2] + 0)
			found = 1
	} END { exit !found }' "$C/repair.out" ||
	    fail "the copy was over before the leg was taken out"
	ok "the copy was not complete"
}

writes()
{
	local count

	count=$(io_count v)
	echo "${count% *}"
}

_stopped()
{
	local before

	before=$(writes)
	sleep 1
	[ "$(writes)" = "$before" ]
}

# Writes are held.  (ok, twice)
writes_wait()
{
	local before

	wait_for 60 "the writes to stop" _stopped
	before=$(writes)
	at_least "sectors of writes that are held" "$(io_pending v)" 1
	pause 3
	is "writes done after 3 s more" "$(writes)" "$before"
}

# All that ran was done.  Only right after io_stop.  (ok)
no_write_errors()
{
	like "the report" "$(cat "$C/out")" "* 0 write errors,*"
}

# mirrored [option of io_start]: complete, and in use, with a new log.  (ok)
mirrored()
{
	SIZE=$N
	new_log
	TABLE=$(mirror $N $LOG $REGION $A $B)
	vol v "$TABLE"
	io_new v "$(node v)" $N
	in_sync v
	repairing
	io_start v "$@"
}

# copying [option of io_start]: a plain volume in use becomes a mirror.  (ok)
copying()
{
	SIZE=$LARGE
	new_log
	scribble 1
	TABLE=$(mirror $LARGE 2 $REGION $A $B)
	vol v "$(linear $LARGE $A)"
	io_new v "$(node v)" $LARGE
	io_start v "$@"
	switch v "$TABLE"
	repairing
	half_way v
}

new_log()
{
	local disk="$LOG"

	[ $disk != core ] || disk=2
	cmd dd if=/dev/zero of="$(disk $disk)" bs=64k count=16 conv=notrunc \
	    msgfmt=quiet
}

# As after a reboot, with the table that repair.sh has written down, if any.
made_again()
{
	repair_ends
	[ ! -e "$C/inuse" ] || TABLE=$(cat "$C/inuse")
	vol_gone v
	vol v "$TABLE"
}

# old_copy <leg> [reason]: it misses something, or there would be nothing to
# test.  (ok)
old_copy()
{
	_refused -t 900 -w ".*wrong: sector [0-9]+ ${2:-stale}.*" iocheck \
	    verify -k -o "${1#*:}" -c $SIZE "$(disk "${1%:*}")" "$C/v.model"
	ok "the copy on disk ${1%:*} is old"
}

# added_back <leg>...: as lvm would after the repair, with the disks that are
# back as new copies after the ones that stayed.  (ok, 2 + one for each leg)
added_back()
{
	TABLE=$(mirror $SIZE $LOG $REGION "$@")
	dm suspend v
	[ $LOG = core ] || new_log
	load v "$TABLE"
	dm resume v
	in_sync v
	io_right v
	legs_right v "$@"
}

# The end of every case: it still works, and tells the truth.  (ok, 5 times)
usable()
{
	io_start v
	io_goes_on v
	io_stop v
	io_right v
	truth v v $A $B
	gone
}

gone()
{
	vol_gone v
	disks_gone
}

# After the power was off.
back()
{
	power_on
	volumes_under
}

# The power fails.  Held writes keep the volume open in the kernel, so once the
# disks are gone it gets the "error" target, which makes them fail.
power_fails()
{
	power_off
	[ "$ON" != kernel ] || switch v "0 $SIZE error"
	io_cut v
}

# leg_dies <disk> <its copy> <the other copy>: writes wait until the dead leg is
# taken out, and go on.  The disk is added again when it is back.
leg_dies()
{
	local dead="$1" old="$2" other="$3"

	complaint_wanted
	disks 3 80
	mirrored
	disk_fails "$dead"
	repaired_say "took out $(dev "$dead")"
	io_goes_on v
	health v "none none"
	io_goes_on v
	io_stop v
	io_right v
	legs_right v "$other"
	# It is back, but without what was written meanwhile.
	disk_is_back "$dead"
	io_right v
	old_copy "$old"
	made_again
	io_right v
	added_back "$other" "$old"
	usable
}

case_first_copy_dies()
{
	plan 20
	leg_dies 0 $A $B
}

case_second_copy_dies()
{
	plan 20
	leg_dies 1 $B $A
}

# With the log in memory the first copy is the source of the next one, and the
# second one is made again after every start.
case_second_copy_dies_log_in_memory()
{
	plan 20
	LOG=core
	leg_dies 1 $B $A
}

# So when the first copy dies, a write must not be acknowledged before that copy
# is out of the table: it would be lost as soon as that disk is back.  But
# everything can still be read.
case_first_copy_dies_log_in_memory()
{
	plan 18
	LOG=core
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
	repairing
	io_start v
	disk_fails 0
	repaired_say "took out $(dev 0)"
	io_goes_on v
	io_stop v
	io_right v
	disk_is_back 0
	old_copy $A
	made_again
	io_right v
	added_back $B $A
	usable
}

# Two of three copies die, one after the other.
case_two_of_three_die()
{
	plan 22
	LOG=3
	complaint_wanted
	disks 4 80
	TABLE=$(mirror $N 3 $REGION $A $B 2:0)
	vol v "$TABLE"
	io_new v "$(node v)" $N
	in_sync v
	repairing
	io_start v
	disk_fails 0
	repaired_say "took out $(dev 0)"
	io_goes_on v
	health v "AA A"
	# The copy that the first repair has begun has to be over, or the
	# first leg is the only one with everything, and nothing may go.
	in_sync v
	disk_fails 1
	repaired_say "took out $(dev 1)"
	io_goes_on v
	health v "none none"
	io_stop v
	io_right v
	legs_right v 2:0
	disk_is_back 0
	disk_is_back 1
	old_copy $A
	old_copy $B
	made_again
	io_right v
	added_back 2:0 $A $B
	truth v v 2:0 $A $B
	gone
}

# Without the log there are still two good copies, so nothing has to stop.
case_log_dies()
{
	plan 15
	complaint_wanted
	disks 3 80
	mirrored
	disk_fails 2
	repaired_say "took out the log $(dev 2)"
	io_goes_on v
	health v "AA core"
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

# The log is replaced by one in memory, which makes both copies equal again
# after a crash.  Whatever was acknowledged is on both of them.
case_log_dies_before_a_crash()
{
	local round=0

	plan $((4 * 7))
	complaint_wanted
	disks 3 80
	while [ $round -lt 4 ]; do
		mirrored -e
		pause 12
		disk_fails 2
		repaired_say "took out the log $(dev 2)"
		health v "AA core"
		pause_random 1 15
		repair_ends
		power_fails
		back
		TABLE=$(cat "$C/inuse")
		rm "$C/inuse"
		vol v "$TABLE"
		io_in_doubt v
		io_right v
		truth v v $A $B
		vol_gone v
		round=$((round + 1))
	done
	disks_gone
}

# The first copy dies while the log takes its time, so nobody can write down yet
# which copy is the good one, and then the power fails.  By then no write may have
# been acknowledged that is on the other copy only: after the restart the log says
# that both are good.  Few regions are in use, so that all of them are marked and
# the log is needed for nothing else.  Nobody repairs anything.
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
	power_fails
	back
	vol v "$TABLE"
	io_right v
	usable
}

# together <leg> <disk>...: they fail at the same time, such as when they share a
# cable, and come back together.  Only one leg is among them, which is taken out.
together()
{
	local leg="$1" old other n

	shift
	case $leg in
	0) old=$A other=$B ;;
	1) old=$B other=$A ;;
	esac
	complaint_wanted
	disks 3 80
	mirrored
	for n; do
		disk_fails "$n"
	done
	pause 2
	repaired_say "took out $(dev "$leg")"
	io_goes_on v
	for n; do
		disk_is_back "$n"
	done
	io_stop v
	io_right v
	old_copy $old
	made_again
	io_right v
	added_back $other $old
	usable
}

# all_of_them <disk>...: the same with both legs among them, so that nothing may
# be taken out: the writes wait until the disks are back and the table is loaded
# again.  The disks fail while the volume is suspended, so that both legs are
# found out by the writes that are under way when it goes on.
all_of_them()
{
	local n

	complaint_wanted
	disks 3 80
	mirrored -e
	dm suspend v
	for n; do
		disk_fails "$n"
	done
	dm resume v
	repaired_say "nothing may go"
	writes_wait
	for n; do
		disk_is_back "$n"
	done
	switch v "$(cat "$C/inuse")"
	io_goes_on v
	io_stop v
	no_write_errors
	io_right v
	made_again
	io_right v
	usable
}

# then_the_power <disk>...: the same, but before they come back the power fails
# too, so nobody can write down any more what has happened.  Nobody repairs
# anything.  Without the log (disk 2) the copies may differ after that, but only
# where a write has failed.
then_the_power()
{
	local n

	REPAIR=
	complaint_wanted
	disks 3 80
	mirrored -e
	for n; do
		disk_fails "$n"
	done
	pause 2
	power_fails
	back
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
	plan 16
	together 0 2 0
}

case_first_copy_and_log_die()
{
	plan 16
	together 0 0 2
}

case_second_copy_and_log_die()
{
	plan 16
	together 1 1 2
}

# Everything on both disks is fine again, so the volume has to be as well.
case_both_copies_die()
{
	plan 14
	all_of_them 0 1
}

# The same for all disks of the mirror, in no order that would help.
case_all_disks_die()
{
	plan 14
	all_of_them 1 2 0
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
	plan 18
	complaint_wanted
	disks 3 300
	copying
	disk_fails 1
	repaired_say "took out $(dev 1)"
	was_incomplete
	health v "none none"
	io_goes_on v
	io_stop v
	io_right v
	disk_is_back 1
	old_copy $B '.*'
	made_again
	io_right v
	added_back $A $B
	usable
}

# What was not copied yet is not there now, and has to give errors: anything
# else would be wrong data.  Writes wait, as nothing may be taken out.  With the
# disk back it is all there.
case_source_dies_during_the_first_copy()
{
	plan 14
	complaint_wanted
	disks 3 300
	copying -e
	disk_fails 0
	repaired_say "nothing may go"
	writes_wait
	disk_is_back 0
	switch v "$(cat "$C/inuse")"
	io_goes_on v
	io_stop v
	no_write_errors
	io_right v
	made_again
	io_right v
	usable
}

# bad_sector <copy> <the other one>: one sector cannot be read, but the other
# copy has it.  The driver may read from any of them, so read it often.  Filling
# the volume again writes there, and that takes the disk out.
bad_sector()
{
	local leg="$1" other="$2" sector=70001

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
	io_new v "$(node v)" $N
	repaired_say "took out $(dev "${leg%:*}")"
	io_right v
	disk_is_back "${leg%:*}"
	old_copy $leg '.*'
	made_again
	io_right v
	added_back $other $leg
	usable
}

case_bad_sector_on_the_first_copy()
{
	plan 21
	bad_sector $A $B
}

case_bad_sector_on_the_second_copy()
{
	plan 21
	bad_sector $B $A
}

# The only copy has a bad sector.  It cannot be copied, so the mirror must never
# seem complete, somebody has to be told, and nothing else may suffer.  So this is
# without "block_on_error": with it, a write to that sector stops all writes, as in
# source_dies_during_the_first_copy.
case_bad_sector_on_the_source()
{
	local bad=400000

	BLOCK=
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
	gone
}

# After a crash one copy has a bad sector where the other one is good.  The log
# cannot say that the copies were equal once, so the other copy may not be used
# for a region that is marked: that sector gives an error or right data, never
# wrong data, and all others are right.
case_bad_sector_after_a_crash()
{
	local round=0 rounds=8 bad found=0

	REPAIR=
	plan $((3 + rounds * 10))
	complaint_wanted
	disks 3 80
	mirrored
	io_stop v
	while [ $round -lt $rounds ]; do
		io_start v -e
		pause_random 3 15
		power_fails
		back
		bad=$(io_apart v $A $B)
		if [ -n "$bad" ]; then
			disk_has_bad_sectors 0 $((bad + ${A#*:})) 1
			found=$((found + 1))
		fi
		vol v "$TABLE"
		if [ -n "$bad" ]; then
			io_except v $bad 1
			io_right v
			either -o "iocheck: 1 of 1 sectors right, .*" \
			    -w '.*read error at sector .*' \
			    $(via "$(node v)") iocheck verify -o $bad -s $bad -c 1 \
			    "$(node v)" \
			    "$C/v.model"
			disk_is_back 0
			made_again
			io_except v 0 0
		else
			io_right v
			made_again
		fi
		ok "where the copies differed nothing wrong was read"
		in_sync v
		io_right v
		truth v v $A $B
		io_start v
		io_goes_on v
		io_stop v
		io_right v
		round=$((round + 1))
	done
	at_least "bad sectors where the copies differed" $found 1
	vol_gone v
	disks_gone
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
