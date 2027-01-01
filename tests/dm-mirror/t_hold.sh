#!/bin/sh
# A target may hold a write for as long as it likes, and the volume can still be
# suspended and be given another table: the write is then done again on that one.
# The mirror holds writes when its table says "block_on_error" and a leg has
# failed, or the log device has and a region has to be marked for the write.
# It holds a read as well if the legs may differ there and it cannot be taken
# from the first one.  Without the word nothing is held.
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
Z=16			# of them are z
M=16384			# sectors of the mirror, if a linear line follows
A=0:64 B=1:128		# the first sectors of the copies
LOG=2			# the disk with the log
SPARE=3			# a disk for another log, or a linear volume
BLOCK=y
CHATTER='(sysctlbyname failed)*' # what dmsetup says in a rump server

# No region of v is marked: on the disk with the log all of the bits are set.
_no_marks()
{
	set -- $(mirror_state v)
	dd if="$(disk $LOG)" bs=512 skip=2 count=$(($2 / 4096 + 1)) 2>/dev/null |
	    od -An -v -tx1 | tr -d " \n" | cut -c "1-$(($2 / 4))" |
	    grep -q "^ff\(ff\)*$"
}

# A mark goes away with the second round of cleaning after the last write, and
# there is a round every 5 s, or later if the disks are slow.
unmarked()
{
	wait_for 60 "the marks to go" _no_marks
}

# The sectors of z hold zeros on both legs, whatever an earlier case has left there.
blank_z()
{
	local leg

	for leg in $A $B; do
		cmd dd if=/dev/zero of="$(disk "${leg%:*}")" bs=512 count=$Z \
		    seek=$((${leg#*:} + S)) conv=notrunc msgfmt=quiet
	done
}

# A mirror of which the first copy is done, and no region is marked.  (ok)
mirrored()
{
	disks 4 40
	blank_z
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

# still_held [<health>]: "AA D" if not given.  (ok, three)
still_held()
{
	local before

	before=$(writes)
	at_least "sectors of writes that are held" "$(io_pending v)" 1
	pause 3
	is "writes done after 3 s more" "$(writes)" "$before"
	health v "${1:-AA D}"
}

# leg_held <disk> <health> [option of io_start]: a leg dies while v is in use.
# (ok, three)
leg_held()
{
	local disk="$1" health="$2"

	shift 2
	io_start v -j 32 -w 600 "$@"
	disk_fails "$disk"
	wait_for 60 "the writes to stop" _stopped
	still_held "$health"
}

# The state says that all regions are equal, so the other leg has everything.
# (ok)
complete()
{
	[ -n "$DRY" ] || set -- $(mirror_state v)
	is "regions of v that are equal" "${1:-1}" "${2:-1}"
}

# ... or that they are not, and the copy is not over.  (ok)
incomplete()
{
	[ -n "$DRY" ] || set -- $(mirror_state v)
	[ -n "$DRY" ] || [ "$1" -lt "$2" ] ||
	    fail "v says that all $2 regions are equal"
	ok "${1:-0} of ${2:-1} regions of v are equal"
}

# All that ran was done.  Only right after io_stop.  (ok)
no_write_errors()
{
	like "the report" "$(cat "$C/out")" "* 0 write errors,*"
}

# changed <what> <before> <after>  (ok)
changed()
{
	[ -n "$DRY" ] || [ "$2" != "$3" ] || fail "$1 has not changed"
	ok "$1 has changed"
}


# z_right <never written> [<device> <where S is there>]: each holds the write or
# zeros, as nothing else was ever there, and it stays so.  (ok)
z_right()
{
	local dev="${2:-$(node v)}" at="${3:-$S}"

	cmd -o "iocheck: $Z of $Z sectors right, 0 wrong, 0 read errors, \
0 left out, $1 never written" $(via "$dev") iocheck verify -o "$at" -c $Z \
	    "$dev" "$C/z.model"
	ok "the sectors of z are right on $dev"
}

# read_start: read them in the background, while they are being written.  The
# model is locked by who writes, so the reader has a copy of it.
read_start()
{
	[ -n "$DRY" ] || cp "$C/z.model" "$C/zr.model"
	start read_z -o "iocheck: $Z of $Z sectors right, 0 wrong, 0 read errors, \
0 left out, 0 never written" $(via "$(node v)") iocheck verify -o $S -c $Z \
	    "$(node v)" "$C/zr.model"
}

# still_reading <what>  (ok)
still_reading()
{
	[ -n "$DRY" ] || running read_z || {
		finish read_z
		fail "z was read, not held"
	}
	ok "$1"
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

# A leg dies while v is in use: writes stop, and reads do not.
# first_or_second <disk> <health> <the other leg>
first_or_second()
{
	mirrored
	complaint_wanted
	leg_held "$1" "$2"
	complete
	reader
	release "$(linear $N $3)"
	right
	legs_right v $3
	all_gone
}

case_first_copy_dies()
{
	plan 11
	first_or_second 0 "DA A" $B
}

case_second_copy_dies()
{
	plan 11
	first_or_second 1 "AD A" $A
}

# The first leg dies and comes back without the table having changed: it has
# missed nothing that was acknowledged.
case_old_table_again()
{
	plan 11
	mirrored
	complaint_wanted
	leg_held 0 "DA A"
	disk_is_back 0
	release "$TABLE"
	both_right
	all_gone
}

# The same with the power failing instead.
case_old_disk_after_power()
{
	plan 10
	mirrored
	complaints_allowed
	leg_held 0 "DA A" -e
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

# One write while the first leg is dead: the second one has it, but nobody may
# see it yet.
case_torn_read()
{
	local before

	plan 14
	mirrored
	complaint_wanted
	disk_fails 0
	before=$(out iocheck sum -c $Z -o $((${B#*:} + S)) "$(disk 1)")
	held_write z $S $Z
	health v "DA A"
	changed "the second leg" "$before" \
	    "$(out iocheck sum -c $Z -o $((${B#*:} + S)) "$(disk 1)")"
	read_start
	pause 3
	still_reading "the read of z waits"
	reader
	switch v "$(linear $N $B)"
	write_done z
	wait_for 20 "the read of z to end" over read_z
	finish read_z
	ok "the read of z has ended"
	z_right 0
	z_right 0 "$(disk 1)" $((${B#*:} + S))
	io_right v
	io_right r
	legs_right v $B
	all_gone
}

# The same, but the power fails, and the first disk is back with the old table.
case_torn_then_power()
{
	plan 13
	mirrored
	complaints_allowed
	disk_fails 0
	held_write z $S $Z
	health v "DA A"
	read_start
	pause 3
	still_reading "the read of z waits"
	power_off
	[ "$ON" != kernel ] || switch v "0 $N error"
	finish_any write_z
	[ -n "$DRY" ] || [ $RC -ne 0 ] || fail "the write of z was acknowledged"
	finish_any read_z
	[ -n "$DRY" ] || [ $RC -ne 0 ] || fail "somebody has read z"
	ok "who waited for z got nothing"
	power_on
	volumes_under
	vol v "$TABLE"
	z_right '[0-9]+'
	z_right '[0-9]+'
	in_sync v
	z_right '[0-9]+' "$(disk 0)" $((${A#*:} + S))
	z_right '[0-9]+' "$(disk 1)" $((${B#*:} + S))
	io_right v
	io_right r
	all_gone
}

# The new copy dies during the first copy: it is not complete, and does not say
# that it is.
case_copy_is_held()
{
	local large=524288

	plan 10
	disks 4 300
	TABLE=$(mirror $large $LOG 128 $A $B)
	vol v "$(linear $large $A)"
	io_new v "$(node v)" $W
	complaint_wanted
	switch v "$TABLE"
	half_way v
	leg_held 1 "AD A"
	incomplete
	still_copying v
	release "$(linear $large $A)"
	io_stop v
	io_right v
	legs_right v $A
	all_gone
}

# Both legs die at once, and come back: nothing may be taken out, and no write
# fails.  Reads do, as there is nowhere to take them from.
case_both_die()
{
	plan 12
	mirrored
	complaint_wanted
	io_start v -j 32 -w 600 -e
	dm suspend v
	disk_fails 0
	disk_fails 1
	dm resume v
	wait_for 60 "the writes to stop" _stopped
	still_held "DD A"
	disk_is_back 0
	disk_is_back 1
	release "$TABLE"
	io_stop v
	no_write_errors
	io_right v
	io_right r
	in_sync v
	legs_right v $A $B
	all_gone
}

# The first of three legs dies: the two others stay, and they need no copy as the
# log is kept.  What is on the third disk where nothing was written is not
# changed by the repair.
case_three_legs()
{
	local poisoned=$((W + 16))

	plan 14
	disks 4 40
	TABLE=$(mirror $N $LOG $REGION $A $B $SPARE:0)
	vol v "$TABLE"
	io_new v "$(node v)" $W
	io_new r "$(node v)" $R $W
	in_sync v
	unmarked
	complaint_wanted
	leg_held 0 "DAA A"
	complete
	cmd dd if=/dev/zero of="$(disk $SPARE)" bs=512 seek=$poisoned count=8 \
	    conv=notrunc msgfmt=quiet
	poisoned=$(out iocheck sum -c 8 -o $poisoned "$(disk $SPARE)")
	release "$(mirror $N $LOG $REGION $B $SPARE:0)"
	io_goes_on v
	io_stop v
	io_right v
	in_sync v
	is "sectors that only a full copy would change" \
	    "$(out iocheck sum -c 8 -o $((W + 16)) "$(disk $SPARE)")" "$poisoned"
	legs_right v $B $SPARE:0
	legs_right r 1:$((${B#*:} + W))
	all_gone
}

# Without "block_on_error" the write that the first leg did not take fails, and
# nothing else changes.
case_first_copy_without_the_word()
{
	local log

	BLOCK=
	plan 22
	complaint_wanted
	disks 4 40
	for log in core $LOG; do
		blank_z
		vol v "$(mirror $N $log $REGION $A $B)"
		io_new v "$(node v)" $W
		io_new r "$(node v)" $R $W
		in_sync v
		[ $log = core ] || unmarked
		disk_fails 0
		refused -t 60 \
		    -w 'iocheck: write error at sector 0: Input/output error' \
		    $(via "$(node v)") iocheck fill -n $Z -o $S "$(node v)" \
		    "$C/z.model"
		health v "* [Acore]*"
		reader
		# An error or the data, and from then on always the same.
		either -o "iocheck: $Z of $Z sectors right, .*" \
		    -w '.*read error at sector .*' \
		    $(via "$(node v)") iocheck verify -o $S -c $Z \
		    "$(node v)" "$C/z.model"
		disk_is_back 0
		vol_gone v
		vol v "$(mirror $N $log $REGION $A $B)"
		in_sync v
		z_right '[0-9]+'
		io_right v
		io_right r
		legs_right v $A $B
		z_right '[0-9]+' "$(disk 1)" $((${B#*:} + S))
		vol_gone v
		cmd dd if=/dev/zero of="$(disk $LOG)" bs=64k count=16 \
		    conv=notrunc msgfmt=quiet
	done
	disks_gone
}

cases log_dies another_log no_log one_leg_left same_table crosses_targets \
    without_the_word table_is_told in_use_not_removed waiter_repairs power_cut \
    suspend_interrupted comes_back_late first_copy_dies second_copy_dies \
    old_table_again old_disk_after_power torn_read torn_then_power \
    copy_is_held both_die three_legs first_copy_without_the_word
