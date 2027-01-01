#!/bin/sh
# A program can sleep until something happens to a volume, as a disk of a mirror
# that fails: "wait <volume> <n>" of dmsetup returns as soon as the number of
# the last event is larger than n.  What the mirror does with reads and writes
# is not looked at here.
#
# With the driver in a rump server, Ctrl-C ends the client, but whether the
# thread of the server stops sleeping cannot be seen.  So only in the kernel
# does "interrupted" show that the sleep itself ends.

. "$(dirname "$0")/${ON:-rump}env.sh"
. "$LIB/under.sh"

N=32768			# sectors of the volume, 16 MiB
REGION=128
ALL=$((N / REGION))	# regions
A=0:64 B=1:128		# the first sectors of the copies
LOG=2			# the disk with the log

# mirrored: a mirror of which the first copy is done.  (ok)
mirrored()
{
	disks 3 40
	TABLE=$(mirror $N $LOG $REGION $A $B)
	vol v "$TABLE"
	io_new v "$(node v)" $N
	in_sync v
}

# The number of the last event.
events()
{
	dm_out info -c --noheadings -o events v | tr -d ' '
}

# waiter <name> <number>: in the background, and say what the state is when the
# wait is over.
waiter()
{
	start "$1" -t 120 -o '.*' sh -c "$DM wait v $2 && $DM status v"
}

# asleep <name>...: after a while they are all still waiting.  (ok, one each)
asleep()
{
	local name

	pause 3
	for name; do
		[ -n "$DRY" ] || running "$name" || {
			finish_any "$name"
			fail "$name does not wait: $(_first_words)"
		}
		ok "$name is still asleep"
	done
}

# woken <name> <pattern>: the wait ends, and the state that is printed then is
# "<regions copied> <regions> <health of the legs> <health of the log>".  (ok)
woken()
{
	wait_for 20 "$1 to be woken" over "$1"
	finish "$1"
	like "what $1 saw" "$(mirror_words <"$C/out")" "$2"
}

# The volume goes away, and does not wait for who waits.  (ok)
removed_at_once()
{
	start remove -o '.*' sh -c "$DM remove v"
	wait_for 5 "the volume to be removed" over remove
	finish remove
	ok "the volume is removed"
}

# ended_with_error <name>: a wait on a volume that is gone.  (ok)
ended_with_error()
{
	wait_for 5 "$1 to end" over "$1"
	finish_refused "$1"
}

case_waits()
{
	plan 7
	mirrored
	n=$(events)
	io_start v
	waiter w "$n"
	asleep w
	io_goes_on v
	io_stop v
	io_right v
	removed_at_once
	ended_with_error w
	disks_gone
}

case_second_copy_dies()
{
	plan 6
	complaint_wanted
	mirrored
	n=$(events)
	io_start v
	waiter w "$n"
	asleep w
	disk_fails 1
	woken w "* $ALL AD A"
	io_goes_on v
	io_stop v
	io_right v
	all_gone
}

# The log is written when a region that is not marked is written to, and by then
# the marks of the first copy are gone.  What the write gets then is not looked
# at here, and no data is either.
case_log_dies()
{
	plan 3
	complaint_wanted
	disks 3 40
	vol v "$(mirror $N $LOG $REGION $A $B)"
	in_sync v
	pause 7
	n=$(events)
	waiter w "$n"
	asleep w
	disk_fails 2
	either -o 'iocheck: 8 sectors written' $(via "$(node v)") iocheck fill -n 8 \
	    -o 8 "$(node v)" "$C/write.model"
	woken w "* $ALL AA D"
	all_gone
}

# The waiter sleeps before the mirror is there, so the copy cannot be over too
# soon.
case_copy_finished()
{
	plan 5
	disks 3 40
	vol v "$(linear $N $A)"
	io_new v "$(node v)" $N
	n=$(events)
	waiter w "$n"
	asleep w
	switch v "$(mirror $N $LOG $REGION $A $B)"
	woken w "$ALL $ALL AA A"
	io_right v
	legs_right v $A $B
	all_gone
}

case_was_earlier()
{
	plan 8
	complaint_wanted
	mirrored
	n=$(events)
	io_start v
	disk_fails 1
	health v "AD A"
	io_stop v
	io_right v
	cmd -x "$NOISE" -t 10 $DM wait v "$n"
	ok "an event that was earlier ends the wait at once"
	n=$(events)
	waiter w "$n"
	asleep w
	removed_at_once
	ended_with_error w
	disks_gone
}

case_two_waiters()
{
	plan 7
	complaint_wanted
	mirrored
	n=$(events)
	io_start v
	waiter w1 "$n"
	waiter w2 "$n"
	asleep w1 w2
	disk_fails 1
	woken w1 "* $ALL AD A"
	woken w2 "* $ALL AD A"
	io_stop v
	io_right v
	all_gone
}

# The first event is the end of the first copy, the second one a disk.
case_two_events()
{
	plan 6
	complaint_wanted
	disks 3 40
	vol v "$(linear $N $A)"
	io_new v "$(node v)" $N
	n=$(events)
	waiter w1 "$n"
	asleep w1
	switch v "$(mirror $N $LOG $REGION $A $B)"
	woken w1 "$ALL $ALL AA A"
	n=$(events)
	waiter w2 "$n"
	asleep w2
	io_start v
	disk_fails 1
	woken w2 "* $ALL AD A"
	io_stop v
	io_right v
	all_gone
}

case_removed()
{
	plan 5
	mirrored
	io_right v
	n=$(events)
	waiter w "$n"
	asleep w
	removed_at_once
	ended_with_error w
	disks_gone
}

case_interrupted()
{
	plan 5
	mirrored
	io_right v
	n=$(events)
	waiter w "$n"
	asleep w
	cut_short w INT
	removed_at_once
	disks_gone
}

case_new_table()
{
	plan 6
	complaint_wanted
	mirrored
	n=$(events)
	waiter w "$n"
	asleep w
	switch v "$TABLE"
	asleep w
	io_start v
	disk_fails 1
	woken w "* $ALL AD A"
	io_stop v
	io_right v
	all_gone
}

# The source has bad sectors where the copy begins, so that it stops.  The driver
# then calls the first leg "R", and the copy stays incomplete.
case_copy_stops()
{
	local state

	plan 4
	complaint_wanted
	disks 3 40
	vol v "$(linear $N $A)"
	n=$(events)
	waiter w "$n"
	asleep w
	disk_has_bad_sectors 0 ${A#*:} 8
	switch v "$(mirror $N $LOG $REGION $A $B)"
	woken w "* $ALL RA A"
	state=$(mirror_words <"$C/out")
	[ -n "$DRY" ] || [ "${state%% *}" -lt $ALL ] ||
	    fail "the copy is complete: $state"
	ok "the copy is not complete"
	removed_at_once
	disks_gone
}

# Who knows a volume by its uuid only, as dmeventd does, learns its name from
# the answer.  The volume is linear at first, so that there is an event to come:
# the end of the copy, once it is a mirror.

# asked <name>: what "info" and "status" call the volume.  (ok, twice)
asked()
{
	is "name that info gives" \
	    "$(dm_out info -c --noheadings -o name -u "$UUID" | tr -d ' ')" "$1"
	is "name that status gives" \
	    "$(dm_out status -v -u "$UUID" | awk '$1 == "Name:" { print $2 }')" "$1"
}

# woken_by_uuid <name>: wait until the first copy is there, and look at what
# the answer calls the volume.  (ok, twice)
woken_by_uuid()
{
	local n

	n=$(dm_out info -c --noheadings -o events -u "$UUID" | tr -d ' ')
	start w -t 120 -o '.*' $DM wait -v -u "$UUID" "$n"
	asleep w
	switch "$1" "$(mirror $N $LOG $REGION $A $B)"
	wait_for 20 "w to be woken" over w
	finish w
	is "name that wait gives" \
	    "$(awk '/Name:/ { sub(/.*Name: */, ""); print }' "$C/out")" "$1"
}

case_name_by_uuid()
{
	plan 4
	disks 3 40
	UUID=dmtest-event
	vol v "$(linear $N $A)"
	asked v
	woken_by_uuid v
	all_gone
}

# renamed <from> <to>: in the rump server the node cannot be renamed along.
renamed()
{
	cmd -x "$NOISE" -o "Unable to rename device node from .*" $DM rename "$1" "$2"
}

# The name is the one of now, not the one it was made with.
case_new_name_by_uuid()
{
	plan 6
	disks 3 40
	UUID=dmtest-event
	vol v "$(linear $N $A)"
	# So that a case which fails takes this one away as well.
	echo w >>"$C/volumes"
	renamed v w
	asked w
	woken_by_uuid w
	renamed w v
	asked v
	all_gone
}

cases waits second_copy_dies log_dies copy_finished was_earlier two_waiters \
    two_events removed interrupted new_table copy_stops name_by_uuid \
    new_name_by_uuid
