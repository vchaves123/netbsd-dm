#!/bin/sh
# Suspending a volume, and giving it another table while it is in use.  That is
# what lvm does all the time, and what the other tests rely on.

. "$(dirname "$0")/${ON:-rump}env.sh"

N=65536			# sectors of the volume, 32 MiB

in_use()
{
	disks 2 64
	vol v "$(linear $N 0:0)"
	io_new v "$(node v)" $N
	io_start v -j 32	# so that some of them are writes for sure
}

# What was on disk 0 is on disk 1 now.  The volume is suspended.
move_by_hand()
{
	cmd -t 300 dd if="$(disk 0)" of="$(disk 1)" bs=64k \
	    count=$((N / 128)) conv=notrunc msgfmt=quiet
}

# Nothing gets to the disk of a suspended volume, and nothing is lost.
case_requests_wait()
{
	local before sum

	plan 7
	in_use
	dm suspend v
	pause 1
	before=$(io_count v)
	sum=$(disk_sum 0)
	at_least "sectors of writes that wait" "$(io_pending v)" 1
	pause 3
	is "reads and writes done after 3 s more" "$(io_count v)" "$before"
	is "disk 0 after 3 s more" "$(disk_sum 0)" "$sum"
	like "state" "$(attr v)" "L-s?"
	dm resume v
	io_goes_on v
	io_stop v
	io_right v
	vol_gone v
}

# Requests that were waiting go where the new table says.
case_new_table_takes_over()
{
	local sum

	plan 6
	in_use
	dm suspend v
	pause 0.5
	at_least "sectors of writes that wait" "$(io_pending v)" 1
	move_by_hand
	sum=$(disk_sum 0)
	load v "$(linear $N 1:0)"
	dm resume v
	io_goes_on v
	io_stop v
	io_right v
	legs_right v 1:0
	is "the old disk" "$(disk_sum 0)" "$sum"
	vol_gone v
}

# A volume cannot go away under its users.
case_in_use_not_removed()
{
	plan 6
	in_use
	dm_refused -w ".*[Bb]usy.*" remove v
	io_goes_on v
	dm suspend v
	dm_refused -w ".*[Bb]usy.*" remove v
	dm resume v
	io_goes_on v
	io_stop v
	io_right v
	vol_gone v
}

# A table that cannot work is refused, and changes nothing.
case_bad_table()
{
	local table

	plan 7
	in_use
	table=$(dm_out table v)
	load_refused v "0 $N linear /dev/nothing 0"
	load_refused v "0 $N nonsense $(dev 0) 0"
	is "table" "$(dm_out table v)" "$table"
	like "state" "$(attr v)" "L--?"
	io_goes_on v
	io_stop v
	io_right v
	vol_gone v
}

# A good table was loaded, then a bad one is refused.  Whichever of the two
# good ones is used in the end, there has to be one.
case_bad_table_after_good()
{
	plan 5
	in_use
	dm suspend v
	move_by_hand
	load v "$(linear $N 1:0)"
	load_refused v "0 $N linear /dev/nothing 0"
	dm resume v
	like "table" "$(dm_out table v)" "0 $N linear *"
	io_goes_on v
	io_stop v
	io_right v
	vol_gone v
}

# One table after the other, in full use.
case_many_tables()
{
	local i=0 cut

	plan 4
	in_use
	while [ $i -lt 40 ]; do
		cut=$((RANDOM % (N - 1) + 1))
		switch v "0 $cut linear $(dev 0) 0" \
		    "$cut $((N - cut)) linear $(dev 0) $cut"
		i=$((i + 1))
	done
	like "state" "$(attr v)" "L--?"
	io_goes_on v
	io_stop v
	io_right v
	vol_gone v
}

# The same while others ask for the state of the volume all the time.
case_many_tables_with_questions()
{
	local i=0 what

	plan 7
	in_use
	for what in status table info; do
		asked $what $DM $what v
	done
	while [ $i -lt 40 ]; do
		switch v "0 $((i + 1)) linear $(dev 0) 0" \
		    "$((i + 1)) $((N - i - 1)) linear $(dev 0) $((i + 1))"
		i=$((i + 1))
	done
	for what in status table info; do
		asked_enough $what
	done
	like "state" "$(attr v)" "L--?"
	io_goes_on v
	io_stop v
	io_right v
	vol_gone v
}

# lvm may suspend a volume that is suspended already.  One resume is enough, and
# another one does no harm.
case_twice()
{
	plan 6
	in_use
	dm suspend v
	dm_either suspend v
	dm resume v
	like "state" "$(attr v)" "L--?"
	io_goes_on v
	dm_either resume v
	like "state after another one" "$(attr v)" "L--?"
	io_goes_on v
	io_stop v
	io_right v
	vol_gone v
}

cases requests_wait new_table_takes_over in_use_not_removed bad_table \
    bad_table_after_good many_tables many_tables_with_questions twice
