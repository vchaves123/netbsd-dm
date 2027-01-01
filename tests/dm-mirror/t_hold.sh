#!/bin/sh
# A target may hold a write for as long as it likes, and the volume can still be
# suspended and be given another table: the write is then done again on that one.
# The mirror holds writes when its table says "block_on_error", the log device
# has failed, and a region has to be marked for the write.
#
# Cases that interrupt a suspend look at the state of the volume afterwards, as
# with a rump server the status of the client alone would show nothing.

. "$(dirname "$0")/${ON:-rump}env.sh"
. "$LIB/under.sh"

N=32768			# sectors of the volume, 16 MiB
REGION=8		# so small that most of them are not marked
W=24576			# sectors that are written all the time
R=8128			# and after those, sectors that are only read
S=$((W + R))		# and 64 for single writes
M=16384			# sectors of the mirror, if a linear line follows
A=0:64 B=1:128		# the first sectors of the copies
LOG=2			# the disk with the log
SPARE=3			# a disk for another log, or a linear volume
BLOCK=y
CHATTER='(sysctlbyname failed)*' # what dmsetup says in a rump server

# A mark goes away with the second round of cleaning after the last write, and
# there is a round every 5 s.
unmarked()
{
	pause 11
}

# A mirror of which the first copy is done, and no region is marked.  (ok)
mirrored()
{
	disks 4 40
	TABLE=$(mirror $N $LOG $REGION $A $B)
	vol v "$TABLE"
	io_new v "$(node v)" $W
	io_new r "$(node v)" $R $W
	in_sync v
	unmarked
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

# The log device dies while v is in use.  (ok, three)
held()
{
	io_start v -j 32 -w 600 "$@"
	disk_fails $LOG
	wait_for 60 "the writes to stop" _stopped
	still_held
}

# (ok, three)
still_held()
{
	local before

	before=$(writes)
	at_least "sectors of writes that are held" "$(io_pending v)" 1
	pause 3
	is "writes done after 3 s more" "$(writes)" "$before"
	health v "AA D"
}

# release <line>...: the held writes are done on this table.  (ok)
release()
{
	local before

	before=$(writes)
	switch v "$@"
	wait_for 20 "the writes to go on" io_did v $((before + 50)) 0
	ok "the writes go on"
}

# All that was written is there.  (ok, three)
right()
{
	io_stop v
	io_right v
	io_right r
}

# ... also on both copies.  (ok, six)
both_right()
{
	right
	in_sync v
	legs_right v $A $B
}

# The sectors of r are read, while writes are held.  (ok)
reader()
{
	cmd -t 60 -o "iocheck: $R of $R sectors right, 0 wrong, 0 read errors, \
0 left out, 0 never written" $(via "$(node v)") iocheck verify -o $W -c $R \
	    "$(node v)" "$C/r.model"
	ok "a reader of its own reads right data"
}

# write_start <name> <sector of v> <sectors>: fill them again, in the background.
write_start()
{
	start "write_$1" -o "iocheck: $3 sectors written" \
	    $(via "$(node v)") iocheck fill -n "$3" -o "$2" "$(node v)" \
	    "$C/$1.model"
}

# still_writing <name> <what>  (ok)
still_writing()
{
	[ -n "$DRY" ] || running "write_$1" || {
		finish "write_$1"
		fail "$1 was written, not held"
	}
	ok "$2"
}

# held_write <name> <sector of v> <sectors>  (ok, two)
held_write()
{
	write_start "$@"
	pause 3
	still_writing "$1" "the write of $1 is held"
	at_least "sectors of $1 that are held" "$(io_pending "$1")" 1
}

# (ok)
write_done()
{
	wait_for 20 "the write of $1 to end" over "write_$1"
	finish "write_$1"
	ok "the write of $1 has ended"
}

# The two lines of a volume that is a mirror and then a linear volume.
two_lines()
{
	# two_lines <log> <linear device> <its first sector>
	TABLE1=$(mirror $M "$1" $REGION $A $B)
	TABLE2="$M $((N - M)) linear $2 $3"
}

# parts_right <name> <disk> <first sector>: the sectors around the border, read
# directly from the disks: 8 on both legs, and 8 on the linear one.  (ok, three)
parts_right()
{
	io_verify "$1" "$(disk 0)" $((${A#*:} + M - 8)) 0 8
	ok "the end of the mirror on the first leg"
	io_verify "$1" "$(disk 1)" $((${B#*:} + M - 8)) 0 8
	ok "the end of the mirror on the second leg"
	io_verify "$1" "$(disk "$2")" "$3" 8 8
	ok "the start of the linear part"
}

_not_suspended()
{
	case $(attr v) in
	??s*) return 1 ;;
	esac
	return 0
}

# suspend_and_interrupt <name>: it is still waiting, and Ctrl-C ends it.  (ok, two)
suspend_and_interrupt()
{
	start "$1" $DM suspend v
	pause 3
	[ -n "$DRY" ] || running "$1" || {
		finish "$1"
		fail "the suspend did not wait"
	}
	ok "the suspend waits"
	interrupt "$1" INT
	wait_for 5 "the suspend to end" over "$1"
	finish_any "$1"
	is "status of the suspend after Ctrl-C" $RC 130
	# A server notices a moment later than the client is gone.
	wait_for 5 "the volume not to be suspended" _not_suspended
}

case_log_dies()
{
	plan 12
	mirrored
	complaint_wanted
	held
	reader
	release "$(mirror $N core $REGION $A $B)"
	both_right
	all_gone
}

case_another_log()
{
	plan 12
	mirrored
	complaint_wanted
	held
	release "$(mirror $N $SPARE $REGION $A $B)"
	health v "AA A"
	both_right
	all_gone
}

case_no_log()
{
	plan 12
	mirrored
	complaint_wanted
	held
	release "$(mirror $N core $REGION $A $B)"
	health v "AA core"
	both_right
	all_gone
}

case_one_leg_left()
{
	plan 9
	mirrored
	complaint_wanted
	held
	release "$(linear $N $A)"
	right
	legs_right v $A
	all_gone
}

case_same_table()
{
	local i=0 before

	plan 15
	mirrored
	complaint_wanted
	held
	before=$(writes)
	while [ $i -lt 20 ]; do
		dm suspend v
		dm resume v
		i=$((i + 1))
	done
	pause 2
	is "writes done after 20 suspends" "$(writes)" "$before"
	still_held
	release "$(mirror $N core $REGION $A $B)"
	both_right
	all_gone
}

# One write over the border of the two lines.
case_crosses_targets()
{
	plan 10
	complaint_wanted
	disks 4 40
	two_lines $LOG "$(dev $SPARE)" 0
	vol v "$TABLE1" "$TABLE2"
	in_sync v
	io_new x "$(node v)" 16 $((M - 8))
	unmarked
	disk_fails $LOG
	held_write x $((M - 8)) 16
	health v "AA D"
	# The linear part moves, so that only a write done again gets there.
	two_lines core "$(dev $SPARE)" 1024
	switch v "$TABLE1" "$TABLE2"
	write_done x
	io_right x
	in_sync v
	parts_right x $SPARE 1024
	all_gone
}

case_without_the_word()
{
	BLOCK=
	plan 8
	mirrored
	complaint_wanted
	[ "$ON" != fake ] || cmd fakedm strict
	disk_fails $LOG
	refused -t 60 -w 'iocheck: write error at sector 0: Input/output error' \
	    $(via "$(node v)") iocheck fill -n 8 -o 0 "$(node v)" "$C/z.model"
	health v "AA D"
	switch v "$(mirror $N core $REGION $A $B)"
	io_right v
	io_right r
	in_sync v
	legs_right v $A $B
	all_gone
}

case_table_is_told()
{
	local table

	plan 12
	mirrored
	complaint_wanted
	io_new z "$(node v)" 16 $S
	table=$(dm_out table v)
	like "table" "$table" "*mirror disk 3 * $REGION block_on_error 2 *"
	disk_fails $LOG
	# The log cannot be read any more, so every write needs it.
	switch v "$table"
	health v "* D"
	held_write z $S 16
	switch v "$(mirror $N core $REGION $A $B)"
	write_done z
	io_right z
	io_right v
	io_right r
	in_sync v
	legs_right v $A $B
	all_gone
}

case_in_use_not_removed()
{
	plan 15
	mirrored
	complaint_wanted
	held
	dm_refused -w "$BUSY" remove v
	still_held
	release "$(mirror $N core $REGION $A $B)"
	both_right
	all_gone
}

# A program that waits for the event and repairs the volume.
case_waiter_repairs()
{
	local n

	plan 9
	mirrored
	complaint_wanted
	n=$(dm_out info -c --noheadings -o events v | tr -d ' ')
	table "$(mirror $N core $REGION $A $B)"
	cp "$C/table" "$C/repair"
	start repair -t 120 -o '.*' sh -c "$DM wait v $n && $DM suspend v &&
	    $DM load v $C/repair && $DM resume v"
	io_start v -j 32 -w 600
	disk_fails $LOG
	wait_for 60 "the volume to be repaired" over repair
	finish repair
	ok "who waited was woken, and has put in the other table"
	io_goes_on v
	both_right
	all_gone
}

# Everything that was acknowledged is there after the power was off while writes
# were held.  In the kernel the held writes keep the volume open, so once the
# disks are gone it gets the "error" target, which makes them fail.
case_power_cut()
{
	plan 10
	mirrored
	# What the server says about the log is lost with it.
	complaints_allowed
	held -e
	power_off
	[ "$ON" != kernel ] || switch v "0 $N error"
	io_cut v
	power_on
	volumes_under
	vol v "$TABLE"
	io_right v
	io_right r
	in_sync v
	legs_right v $A $B
	all_gone
}

# A write to a leg that stalls keeps the suspend waiting, which is interrupted.
case_suspend_interrupted()
{
	plan 19
	mirrored
	complaint_wanted
	io_new y "$(node v)" 8 $((S + 32))
	io_new z "$(node v)" 8 $S
	unmarked
	disk_stalls 1
	write_start y $((S + 32)) 8
	pause 2
	still_writing y "the write of y waits for the second leg"
	disk_fails $LOG
	held_write z $S 8
	health v "AA D"
	suspend_and_interrupt stop
	like "state" "$(attr v)" "L--?"
	pause 3
	still_writing z "z is still held"
	disk_goes_on 1
	write_done y
	pause 3
	still_writing z "z is held again"
	switch v "$(mirror $N core $REGION $A $B)"
	write_done z
	io_right y
	io_right z
	io_right v
	io_right r
	in_sync v
	legs_right v $A $B
	all_gone
}

# disk_goes_on <disk>: after disk_stalls.
disk_goes_on()
{
	case $ON in
	fake) disk_is_back "$1" ;;
	*) dm resume "disk$1" ;;
	esac
}

# The request that waits for the stalled disk goes on, later ones still wait.
# With the driver this takes a second volume, "gate", above the disk.
first_goes_on()
{
	if [ "$ON" = fake ]; then
		cmd fakedm disk $SPARE pass
	else
		start gating -o "$CHATTER" $DM suspend gate
		pause 3
		[ -n "$DRY" ] || running gating ||
		    fail "the gate was suspended at once"
		dm resume "disk$SPARE"
		wait_for 10 "the gate to be shut" over gating
		finish gating
	fi
	ok "the stalled write is done, and later ones still wait"
}

all_go_on()
{
	case $ON in
	fake) disk_is_back $SPARE ;;
	*) dm resume gate ;;
	esac
}

# A write over the border is handed back by a suspend that is interrupted, as the
# linear part of it is stalled.  Only then that part is done, and the write has
# to be done again although nobody resumes the volume: the next suspend has to
# wait for its linear part once more.
case_comes_back_late()
{
	local linear

	plan 15
	complaint_wanted
	disks 4 40
	case $ON in
	fake)
		linear=$(dev $SPARE) ;;
	*)
		vol gate "0 $((N - M)) linear $(dev $SPARE) 0"
		linear=$(dm_out info -c --noheadings -o minor gate | tr -d ' ')
		[ "$ON" = rump ] && linear=169:$linear || linear=$(devno gate) ;;
	esac
	two_lines $LOG "$linear" 0
	vol v "$TABLE1" "$TABLE2"
	in_sync v
	io_new x "$(node v)" 16 $((M - 8))
	unmarked
	disk_fails $LOG
	disk_stalls $SPARE
	held_write x $((M - 8)) 16
	suspend_and_interrupt stop
	like "state" "$(attr v)" "L--?"
	first_goes_on
	pause 3
	still_writing x "x is still held"
	start again -o "$CHATTER" $DM suspend v
	pause 3
	[ -n "$DRY" ] || running again || {
		finish again
		fail "the write was not done again: the suspend did not wait"
	}
	ok "the write was done again, and the suspend waits for it"
	all_go_on
	wait_for 10 "the suspend to end" over again
	finish again
	two_lines core "$linear" 0
	load v "$TABLE1" "$TABLE2"
	dm resume v
	write_done x
	io_right x
	in_sync v
	parts_right x $SPARE 0
	vol_gone v
	[ "$ON" = fake ] || vol_gone gate
	disks_gone
}

cases log_dies another_log no_log one_leg_left same_table crosses_targets \
    without_the_word table_is_told in_use_not_removed waiter_repairs power_cut \
    suspend_interrupted comes_back_late
