#!/bin/sh
# A disk that still reads well, but refuses to write some sectors.  A write to
# them may fail or not, but what was acknowledged is there afterwards, also when
# the volume was made again, and the other sectors do not suffer.

. "$(dirname "$0")/${ON:-kernel}env.sh"

N=131072		# sectors of the volume, 64 MiB
MiB=80			# of each disk
HOLE=40			# the MiB of disk 0 that cannot be written
REGION=128

# first_copy <log>: disk 0 gets a second copy while it is in use.
first_copy()
{
	local table

	complaint_wanted
	disks 3 $MiB $HOLE
	vol v "$(linear $N 0:0)"
	io_except v $((HOLE * 2048)) 2048 writes
	io_new v "$(node v)" $N
	io_start v
	table=$(mirror $N "$1" $REGION 0:0 1:0)
	switch v "$table"
	copy_ends v
	io_goes_on v
	pause 3			# enough to get to the bad sectors
	io_stop v
	io_right v
	vol_gone v
	vol v "$table"
	io_right v
	truth v v 0:0 1:0
	io_start v
	io_goes_on v
	io_stop v
	io_right v
	vol_gone v
}

case_log_on_disk()
{
	plan 10
	first_copy 2
}

case_log_in_memory()
{
	plan 10
	first_copy core
}

# The new copy cannot be completed.  That does no harm to the volume, but the
# copy must not be said to be good.
case_new_copy()
{
	local table

	plan 9
	complaint_wanted
	disks 3 $MiB $HOLE
	vol v "$(linear $N 1:0)"
	io_new v "$(node v)" $N
	io_start v
	table=$(mirror $N 2 $REGION 1:0 0:0)
	switch v "$table"
	copy_ends v
	health v "AD A"
	io_goes_on v
	io_stop v
	io_right v
	vol_gone v
	vol v "$table"
	health v "AD A"
	io_right v
	truth v v 1:0 0:0
	vol_gone v
}

cases log_on_disk log_in_memory new_copy
