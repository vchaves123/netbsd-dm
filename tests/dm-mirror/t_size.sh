#!/bin/sh
# Mirrors that are large, or have a lot of regions.  The large disks are files with
# holes.  They do not work in a rump kernel, which knows the size of a disk in 32
# bits only.

. "$(dirname "$0")/${ON:-kernel}env.sh"

TERA=$((2048 * 1024 * 1024))		# sectors

# The bitmap on the log needs more than one block of 4096 bytes.
case_many_regions()
{
	local n=524296 table all=65537

	plan 16
	disks 3 300
	vol v "$(linear $n 0:0)"
	io_new v "$(node v)" $n
	table=$(mirror $n 2 8 0:0 1:8)
	io_start v
	switch v "$table"
	half_way v
	in_sync v
	io_stop v
	io_right v
	legs_right v 0:0 1:8
	vol_gone v
	vol v "$table"
	is "state of the volume made again" "$(mirror_state v)" "$all $all AA A"
	pause 12
	io_start v -e
	pause 0.5
	power_off
	io_cut v
	power_on
	vol v "$table"
	set -- $(mirror_state v)
	at_least "regions not copied again" "$1" $((all / 2))
	io_right v
	io_start v
	in_sync v
	io_stop v
	io_right v
	legs_right v 0:0 1:8
	is "state in the end" "$(mirror_state v)" "$all $all AA A"
	vol_gone v
}

# Both copies are more than 2 TiB from the start of their disks.
case_far_away()
{
	local n=524288 a=$((2 * TERA + 1000)) b=$((2 * TERA + 70000))

	plan 13
	disks 2 $((2 * 1024 * 1024 + 400))
	# This is where they would be without the upper bits.
	io_new low0 "$(disk 0)" $((n + 1000)) 0
	io_new low1 "$(disk 1)" $((n + 70000)) 0
	vol v "$(linear $n 0:$a)"
	io_new v "$(node v)" $n
	io_start v
	switch v "$(mirror $n core 128 0:$a 1:$b)"
	half_way v
	io_goes_on v
	in_sync v
	io_stop v
	io_right v
	legs_right v 0:$a 1:$b
	io_right low0
	io_right low1
	switch v "$(linear $n 1:$b)"
	io_start v
	io_goes_on v
	io_stop v
	io_right v
	legs_right v 1:$b
	vol_gone v
}

# The volume itself has more than 2^32 sectors.  Copying all of it would take
# hours, so it starts without.
case_large_volume()
{
	local n=$((2 * TERA + 262144)) at=$((2 * TERA - 65536)) all

	plan 10
	disks 2 $((2 * 1024 * 1024 + 400))
	all=$((n / 1024))
	vol v "0 $n mirror core 2 1024 nosync 2 $(dev 0) 0 $(dev 1) 4096"
	is "state" "$(mirror_state v)" "$all $all AA core"
	io_new start "$(node v)" 262144 0
	io_new end "$(node v)" $((n - at)) $at
	io_start end
	io_goes_on end
	io_stop end
	io_right end
	legs_right end 0:$at 1:$((at + 4096))
	io_right start
	legs_right start 0:0 1:4096
	like "health" "$(mirror_state v)" "* AA core"
	vol_gone v
}

cases many_regions far_away large_volume
