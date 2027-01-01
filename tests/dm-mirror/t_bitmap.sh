#!/bin/sh
# The bitmap on the log is the one of LVM2 on Linux, byte for byte, so that a
# mirror can go from one system to the other.  In linux-bitmaps is what a real
# Linux has written, for a mirror with the same number of regions.  The driver is
# given such a bitmap, and some regions in which the copies differ without its
# knowledge: those that are still different afterwards were not copied.

. "$(dirname "$0")/${ON:-rump}env.sh"

LINUX=$LIB/linux-bitmaps
REGION=128		# sectors; the bitmap does not say how many
ALL=202			# regions, as in the samples
N=$((ALL * REGION))
A=0:1024 B=1:32768	# the first sectors of the copies
BITS=1024		# the byte where the bits begin
CHUNK=128		# sectors that dd takes at a time

# Two copies that are equal, and a file that will be the bitmap.
equal_copies()
{
	disks 3 40
	TABLE=$(mirror $N 2 $REGION $A $B)
	vol v "$(linear $N $A)"
	io_new v "$(node v)" $N
	vol_gone v
	cmd -t 300 dd if="$(disk 0)" of="$(disk 1)" bs=64k \
	    skip=$((${A#*:} / CHUNK)) seek=$((${B#*:} / CHUNK)) \
	    count=$((N / CHUNK)) conv=notrunc msgfmt=quiet
}

sample()
{
	cmd cp "$LINUX/$1" "$C/bitmap"
}

# put <first byte> <how many> <octal>: into the file.
put()
{
	awk -v n="$2" -v c="$3" 'BEGIN { while (n-- > 0) printf "\\%s", c }' \
	    >"$C/octal"
	printf "$(cat "$C/octal")" >"$C/bytes"
	cmd dd if="$C/bytes" of="$C/bitmap" bs=1 seek="$1" conv=notrunc \
	    msgfmt=quiet
}

bitmap_to_disk()
{
	cmd dd if="$C/bitmap" of="$(disk 2)" bs=4096 count=1 conv=notrunc \
	    msgfmt=quiet
}

bitmap_from_disk()
{
	cmd dd if="$(disk 2)" of="$C/now" bs=4096 count=1 msgfmt=quiet
}

# bitmap_is <file>: on the disk.  (ok)
bitmap_is()
{
	local differs=nothing

	bitmap_from_disk
	[ -n "$DRY" ] || cmp "$C/now" "$1" >"$C/cmp" 2>&1 ||
	    differs=$(sed 's/.*differ/differs/' "$C/cmp" | head -1)
	is "what differs in the bitmap" "$differs" nothing
}

# spoil <region>...: in the second copy.
spoil()
{
	local region

	for region; do
		cmd dd if=/dev/urandom of="$(disk 1)" bs=64k count=1 \
		    seek=$(((${B#*:} + region * REGION) / CHUNK)) conv=notrunc \
		    msgfmt=quiet
	done
}

# The regions in which the copies differ.
differing()
{
	local leg

	for leg in $A $B; do
		cmd -t 300 dd if="$(disk "${leg%:*}")" of="$C/leg${leg%:*}" \
		    bs=64k skip=$((${leg#*:} / CHUNK)) count=$((N / CHUNK)) \
		    msgfmt=quiet
	done
	[ -z "$DRY" ] || return 0
	# With two files it miscounts the bytes after the first MiB.
	{ cmp -l - "$C/leg1" <"$C/leg0" 2>&1 || :; } | awk -v size=$((REGION * 512)) '
	$1 !~ /^[0-9]+$/ { print "?"; next }
	{ r = int(($1 - 1) / size) }
	!(r in seen) { seen[r] = 1; print r }' | tr '\n' ' '
	rm "$C/leg0" "$C/leg1"
}

# not_copied <region>...: make the volume with this bitmap, until all is equal as
# far as the driver knows.  (ok, three times)
not_copied()
{
	bitmap_to_disk
	vol v "$TABLE"
	in_sync v
	health v "AA A"
	vol_gone v
	is "regions that were not copied" "$(differing)none" "$*${*:+ }none"
}

# What lvm writes for a new mirror: no number of regions yet, and nothing is equal.
case_new_one_of_lvm()
{
	plan 6
	equal_copies
	scribble 1
	sample 3_synced
	put 8 8 377
	put $BITS 26 000
	bitmap_to_disk
	vol v "$TABLE"
	in_sync v
	io_right v
	vol_gone v
	bitmap_is "$LINUX/3_synced"
	legs_right v $A $B
	is "regions that differ" "$(differing)none" none
}

# The same after "lvcreate --nosync", which fills all behind the header with ones.
case_without_first_copy()
{
	plan 5
	equal_copies
	sample 3_synced
	put 8 $((4096 - 8)) 377
	spoil 50
	not_copied 50
	sample 3_synced
	put 16 $((BITS - 16)) 377
	put $((BITS + 32)) $((4096 - BITS - 32)) 377
	bitmap_is "$C/bitmap"
	legs_right v $A
}

# The first copy was begun on Linux: 19 regions were done.
case_half_a_copy()
{
	plan 5
	equal_copies
	sample 2_half
	spoil 3 18 19 20 201
	not_copied 3 18
	bitmap_is "$LINUX/3_synced"
	legs_right v $A
}

# The power failed on Linux after a write to the last region.
case_after_a_write()
{
	plan 5
	equal_copies
	sample 4_after_write
	spoil 0 7 8 200 201
	not_copied 0 7 8 200
	bitmap_is "$LINUX/3_synced"
	legs_right v $A
}

# It had 100 regions when it was used last.  Whatever the bits of the others say,
# they are new.
case_larger_volume()
{
	plan 5
	equal_copies
	sample 3_synced
	put 8 1 144
	spoil 99 100 101 201
	not_copied 99
	bitmap_is "$LINUX/3_synced"
	legs_right v $A
}

# Not a bitmap at all, so nothing can be known.
case_something_else()
{
	plan 5
	equal_copies
	sample 3_synced
	put 0 4 116
	spoil 5 201
	not_copied
	bitmap_is "$LINUX/3_synced"
	legs_right v $A
}

# Linux takes this one as well, and makes a new one of it.
case_old_version()
{
	plan 5
	equal_copies
	sample 3_synced
	put 4 1 001
	spoil 5
	not_copied 5
	bitmap_is "$LINUX/3_synced"
	legs_right v $A
}

# Who knows what that one means?  Nothing is changed then, neither in the bitmap
# nor in the copies, but the data can be read, and somebody is told.
case_newer_version()
{
	plan 6
	complaint_wanted
	kernel_may 'dm mirror: log device [0-9:]+ has the unknown version 3'
	equal_copies
	sample 3_synced
	put 4 1 003
	bitmap_to_disk
	spoil 5
	vol v "$TABLE"
	health v "?? D"
	io_right v
	refused $(via "$(node v)") iocheck fill -n 8 -o 8 "$(node v)" \
	    "$C/refused.model"
	pause 7
	vol_gone v
	bitmap_is "$C/bitmap"
	is "regions that differ" "$(differing)none" "5 none"
	legs_right v $A
}

# Whatever is between the header and the bits, and behind them, belongs to others.
case_rest_is_kept()
{
	plan 6
	equal_copies
	sample 3_synced
	put 16 $((BITS - 16)) 245
	put $((BITS + 32)) $((4096 - BITS - 32)) 132
	bitmap_to_disk
	vol v "$TABLE"
	io_start v
	io_goes_on v
	io_stop v
	io_right v
	vol_gone v
	bitmap_is "$C/bitmap"
	legs_right v $A $B
}

# Regions in which the copies differ although the bitmap says that they do not.
differing_unmarked()
{
	differing | tr ' ' '\n' >"$C/differing"
	bitmap_from_disk
	[ -z "$DRY" ] || return 0
	od -An -v -tu1 -j $BITS -N 32 "$C/now" | tr -s ' \n' '\n\n' |
	    awk 'NF { for (i = 0; i < 8; i++) {
		if ($1 % 2 == 0) print n
		n++; $1 = int($1 / 2) } }' n=0 >"$C/marked"
	awk 'NR == FNR { marked[$1] = 1; next }
	NF && !($1 in marked)' "$C/marked" "$C/differing" | tr '\n' ' '
}

# What Linux would find after a crash, and once the mirror is at rest, still in
# use.
case_marks()
{
	plan 10
	complaints_allowed
	equal_copies
	sample 3_synced
	bitmap_to_disk
	vol v "$TABLE"
	io_start v -e
	pause 3
	power_off
	io_cut v
	power_on
	is "differ without a mark" "$(differing_unmarked)none" none
	[ -n "$DRY" ] || evidence "$(awk "\$1 < $ALL" "$C/marked" |
	    wc -l | tr -d " ") regions were marked, and in $(grep -c . \
	    "$C/differing" || :) the copies differed"
	vol v "$TABLE"
	in_sync v
	io_right v
	io_start v
	io_goes_on v
	io_stop v
	io_right v
	pause 15
	bitmap_is "$LINUX/3_synced"
	legs_right v $A $B
	vol_gone v
}

cases new_one_of_lvm without_first_copy half_a_copy after_a_write \
    larger_volume something_else old_version newer_version rest_is_kept marks
