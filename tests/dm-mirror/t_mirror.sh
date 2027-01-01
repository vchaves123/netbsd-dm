#!/bin/sh
# The mirror target with disks that work: the copy, reads and writes during it,
# the tables lvm uses, and where the data goes.  The data of every copy is
# compared on its disk, and so is what is around it.

. "$(dirname "$0")/${ON:-rump}env.sh"

N=524288		# sectors of the volume, 256 MiB: the copy takes a while
MiB=300			# of each disk
A=0:1000 B=1:35000	# the first sectors of the copies
REGION=128
ALL=$((N / REGION))

# in_use <disks>: a plain volume in use, as pvmove and lvconvert find it.
in_use()
{
	disks "$1" $MiB
	guard 0 ${A#*:} $N
	guard 1 ${B#*:} $N
	vol v "$(linear $N $A)"
	io_new v "$(node v)" $N
	io_start v
}

# all_right <copy>...: everything is where it should be, and nothing else was
# touched.  (ok, 5 times and once more for each copy)
all_right()
{
	io_right v
	legs_right v "$@"
	guards_right 0
	guards_right 1
}

# A mirror in use becomes a plain volume again, on its new disk.
case_move()
{
	local sum

	plan 12
	in_use 2
	switch v "$(mirror $N core $REGION $A $B)"
	half_way v
	io_goes_on v
	in_sync v
	health v "AA core"
	switch v "$(linear $N $B)"
	sum=$(disk_sum 0)
	io_goes_on v
	is "the old disk after the move" "$(disk_sum 0)" "$sum"
	io_stop v
	io_right v
	legs_right v $B
	guards_right 1
	is "the old disk in the end" "$(disk_sum 0)" "$sum"
	rm "$C/before0.unseen" "$C/after0.unseen"	# seen by the sums
	vol_gone v
}

# Both copies are equal, and right, when the driver says so.
case_copies_are_equal()
{
	plan 13
	in_use 3
	switch v "$(mirror $N 2 $REGION $A $B)"
	half_way v
	io_goes_on v
	in_sync v
	health v "AA A"
	io_goes_on v
	io_stop v
	all_right $A $B
	vol_gone v
}

# A suspended mirror does not copy either.
case_suspended_copy()
{
	local state sum

	plan 13
	in_use 2
	switch v "$(mirror $N core $REGION $A $B)"
	half_way v
	dm suspend v
	state=$(mirror_state v)
	sum=$(disk_sum 1)
	pause 2
	is "state after 2 s" "$(mirror_state v)" "$state"
	is "disk 1 after 2 s" "$(disk_sum 1)" "$sum"
	still_copying v
	dm resume v
	in_sync v
	io_stop v
	all_right $A $B
	vol_gone v
}

# lvm loads the table of a mirror again and again while it copies.
case_table_again_while_copying()
{
	local table i=0

	plan 10
	in_use 2
	table=$(mirror $N core $REGION $A $B)
	switch v "$table"
	half_way v
	while [ $i -lt 10 ]; do
		switch v "$table"
		i=$((i + 1))
	done
	in_sync v
	io_stop v
	all_right $A $B
	vol_gone v
}

# What the log is for: nothing is copied twice, not even after the volume was
# taken down.
case_log_remembers()
{
	local table

	plan 13
	in_use 3
	table=$(mirror $N 2 $REGION $A $B)
	switch v "$table"
	in_sync v
	io_stop v
	vol_gone v
	vol v "$table"
	is "state of the volume made again" "$(mirror_state v)" "$ALL $ALL AA A"
	legs_right v $A $B
	io_start v
	io_stop v
	all_right $A $B
	vol_gone v
}

# The same in the middle of the first copy.  It must not be taken for complete.
case_log_remembers_half_a_copy()
{
	local table

	plan 11
	in_use 3
	io_stop v
	table=$(mirror $N 2 $REGION $A $B)
	switch v "$table"
	half_way v
	vol_gone v
	vol v "$table"
	still_copying v
	in_sync v
	all_right $A $B
	vol_gone v
}

case_three_copies()
{
	plan 12
	in_use 4
	switch v "$(mirror $N 3 $REGION $A $B 2:7)"
	half_way v
	in_sync v
	health v "AAA A"
	io_stop v
	all_right $A $B 2:7
	vol_gone v
}

# lvcreate --nosync: nothing is copied, but every write goes to both.
case_without_copy()
{
	plan 6
	disks 2 $MiB
	vol v "0 $N mirror core 2 $REGION nosync 2 $(dev 0) 1000 $(dev 1) 35000"
	is "state" "$(mirror_state v)" "$ALL $ALL AA core"
	io_new v "$(node v)" $N
	io_start v
	io_goes_on v
	io_stop v
	io_right v
	legs_right v $A $B
	vol_gone v
}

# Volumes that end within a region, regions larger than the volume, copies that
# start anywhere.
case_odd_sizes()
{
	local size region a b sets=0

	plan $((6 * 9))
	disks 2 80
	while read -r size region a b; do
		guard 0 "$a" "$size"
		guard 1 "$b" "$size"
		vol v "$(linear "$size" "0:$a")"
		io_new v "$(node v)" "$size"
		switch v "$(mirror "$size" core "$region" "0:$a" "1:$b")"
		in_sync v
		io_start v
		pause 0.5
		io_stop v
		all_right "0:$a" "1:$b"
		vol_gone v
		sets=$((sets + 1))
	done <<-END
		8 8 1 3
		100 8 63 64
		1000 1024 7 9
		65537 8 1000 1
		99999 64 64 63
		131071 2048 100 30000
	END
	[ $sets = 6 ] || fail "only $sets sizes were tested"
}

# Tables that cannot work are refused, and change nothing.
case_bad_tables()
{
	local table d0 d1

	plan 18
	kernel_may 'dm mirror: unsupported log type nonsense'
	in_use 2
	table=$(dm_out table v)
	d0=$(dev 0) d1=$(dev 1)
	load_refused v "0 $N mirror core 1 0 2 $d0 1000 $d1 35000"
	load_refused v "0 $N mirror core 1 100 2 $d0 1000 $d1 35000"
	load_refused v "0 $N mirror core 1 128 1 $d0 1000"
	load_refused v "0 $N mirror core 1 128 3 $d0 1000 $d1 35000"
	load_refused v "0 $N mirror core 1 128 2 $d0 1000 /dev/nothing 0"
	load_refused v "0 $N mirror core 1 128 2 $d0 1000 $d1 $((MiB * 2048 - 8))"
	load_refused v "0 $N mirror disk 2 /dev/nothing 128 2 $d0 1000 $d1 0"
	load_refused v "0 $N mirror nonsense 1 128 2 $d0 1000 $d1 35000"
	load_refused v "0 $N mirror"
	is "table" "$(dm_out table v)" "$table"
	like "state" "$(attr v)" "L--?"
	io_goes_on v
	io_stop v
	io_right v
	guards_right 0
	guards_right 1
	vol_gone v
}

cases move copies_are_equal suspended_copy table_again_while_copying \
    log_remembers log_remembers_half_a_copy three_copies without_copy \
    odd_sizes bad_tables
