#!/bin/sh
# The power fails while a mirror is in use.  Whatever was acknowledged has to be
# there afterwards; a write that was under way may be there or not, but once it
# was read, one or the other, it has to stay so; and in the end both copies have
# to be the same again.  In the rump kernel the crash is kill -9, in the real
# one the disks stop one after the other.

. "$(dirname "$0")/${ON:-rump}env.sh"

N=131072		# sectors of the volume, 64 MiB
BUSY=$((N / 4))		# only the first part of it is in use
A=0:0 B=1:4096
ROUNDS=4
MOST=20			# if it was never in time

# crash_in_use: some moments after everything has begun.  (ok, twice)
crash_in_use()
{
	io_start hot -e -m 8
	io_start part -e
	pause_random 1 15
	power_off
	io_cut hot
	io_cut part
	CUT=$((CUT + $(io_pending hot) + $(io_pending part)))
	power_on
}

# crashes_while_writing <log> <region> <in time>: three in a row, the last two
# while the copies are being made equal again, then everything has to be right.
# The last regions in use are the ones where most of it happens, so they have to
# wait for the others; this many sectors have to be read before their turn comes.
# Each of them has an even chance to show a driver that reads from both copies.
# It takes luck to be in time, so there are more rounds until they are enough.
crashes_while_writing()
{
	local log="$1" region="$2" in_time="$3" round=0 i table hot checks=30

	[ "$log" != core ] || checks=27

	hot=$((4 * region))
	disks 3 80
	table=$(mirror $N "$log" "$region" $A $B)
	vol v "$table"
	io_new part "$(node v)" $((BUSY - hot))
	io_new hot "$(node v)" $hot $((BUSY - hot))
	io_new rest "$(node v)" $((N - BUSY)) $BUSY
	in_sync v
	pause 12		# it takes a while until the log is clean
	CUT=0 IN_TIME=0
	while [ $round -lt $ROUNDS ] || { [ -z "$DRY" ] &&
	    [ $IN_TIME -lt "$in_time" ] && [ $round -lt $MOST ]; }; do
		[ $round -lt $ROUNDS ] || plan_more $checks
		for i in 1 2 3; do
			crash_in_use
			io_watch hot $A $B
			io_watch part $A $B
			vol v "$table"
			if [ "$log" != core ]; then
				set -- $(mirror_state v)
				at_least "regions not copied again" "$1" \
				    $((N / region * 5 / 8))
			fi
			io_watched hot
			io_watched part
			io_right hot
			io_right part
		done
		io_start hot -m 8
		io_start part
		in_sync v
		io_stop hot
		io_stop part
		io_right hot
		io_right part
		legs_right part $A $B
		legs_right hot "0:$((${A#*:} + BUSY - hot))" \
		    "1:$((${B#*:} + BUSY - hot))"
		round=$((round + 1))
	done
	io_right rest
	legs_right rest "0:$((${A#*:} + BUSY))" "1:$((${B#*:} + BUSY))"
	evidence "$CUT sectors with a write that was cut off, $IN_TIME of them" \
	    "read while the copies differed"
	at_least "sectors with a write that was cut off" $CUT 1
	at_least "sectors read while the copies differed" $IN_TIME "$in_time"
	vol_gone v
}

case_log_on_disk()
{
	plan $((1 + ROUNDS * (3 * 7 + 9) + 5))
	complaints_allowed
	crashes_while_writing 2 128 0
}

# These take longer to copy.
case_large_regions()
{
	plan $((1 + ROUNDS * (3 * 7 + 9) + 5))
	complaints_allowed
	crashes_while_writing 2 2048 10
}

case_log_in_memory()
{
	plan $((1 + ROUNDS * (3 * 6 + 9) + 5))
	complaints_allowed
	crashes_while_writing core 128 10
}

# crash_during_first_copy <log>: the second disk is still worthless.
COPIES=6
crash_during_first_copy()
{
	local log="$1" round=0 table size=524288

	disks 3 300
	table=$(mirror $size "$log" 128 $A $B)
	while [ $round -lt $COPIES ]; do
		scribble 1
		scribble_log
		vol v "$(linear $size $A)"
		io_new v "$(node v)" $size
		io_start v -e
		switch v "$table"
		half_way v
		power_off
		io_cut v
		power_on
		io_watch v
		vol v "$table"
		io_watched v
		io_right v
		io_start v
		in_sync v
		io_stop v
		io_right v
		legs_right v $A $B
		vol_gone v
		round=$((round + 1))
	done
}

# lvm gives a new mirror an empty log.
scribble_log()
{
	cmd dd if=/dev/zero of="$(disk 2)" bs=64k count=16 conv=notrunc \
	    msgfmt=quiet
}

case_first_copy_log_on_disk()
{
	plan $((COPIES * 9))
	complaints_allowed
	crash_during_first_copy 2
}

case_first_copy_log_in_memory()
{
	plan $((COPIES * 9))
	complaints_allowed
	crash_during_first_copy core
}

# The crash comes after a move, when only the new disk counts.
case_after_a_move()
{
	plan 9
	complaints_allowed
	disks 2 80
	vol v "$(linear $N $A)"
	io_new v "$(node v)" $N
	io_start v -e
	switch v "$(mirror $N core 128 $A $B)"
	in_sync v
	switch v "$(linear $N $B)"
	io_goes_on v
	power_off
	io_cut v
	power_on
	vol v "$(linear $N $B)"
	io_right v
	legs_right v $B
	io_start v
	io_goes_on v
	io_stop v
	io_right v
	legs_right v $B
	vol_gone v
}

cases log_on_disk large_regions log_in_memory first_copy_log_on_disk \
    first_copy_log_in_memory after_a_move
