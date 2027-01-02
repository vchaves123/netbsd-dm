# lvmenv.sh: logical volumes in the running kernel.  Sourced by the tests.
#
# The physical volumes are ccd0 to ccd3, all in the volume group dmtest, and lvm
# sees nothing else.  Each ccd has one component, the linear device diskN of
# kernelenv.sh, so a disk can fail in the middle of everything without taking a
# vnd away by force, which NetBSD does not always survive.  The ccd is there
# because lvm cannot use a disk whose name is as long as /dev/mapper/disk0.
#
# The logical volumes are lv0, lv1 and so on, and this is also how the functions
# of io.sh know them.  The functions that make one check of the plan say so with
# "ok".
#
#	disks <n> <MiB> [<at>]	new physical volumes, 0 to n-1; if the last one is
#				given, disk 0 refuses all writes to the MiB
#				that starts there
#	tray_disks <n> <MiB>	the same on a tray (kernelenv.sh), 3 at most
#	power_off, power_on	for these: every disk stops at one instant
#	pull <n>, plug <n>	take a disk away, and put it back
#	restart			the machine is started again; or step by step:
#	machine_off, lose <n>, machine_on, system_start
#	linear_lv <name> <MiB> <disk>...
#	mirrored_lv <name> <MiB> <log disk> <disk>...
#	pv <n>			disk n, as lvm knows it
#	raw <name>		the raw device of a logical volume
#	dmname <name>		what dmsetup calls it

# A test may name a function in AFTER_LVM that env_finish calls at its end.

ON=
. "${LIB:-$(dirname "$0")}/kernelenv.sh"

VG=dmtest

env_begin()
{
	kernel_may 'Error target init function called!!'
	kernel_may 'Stripe target (init function called!!|chunk size .*|device name .*)'
	kernel_may 'ccd[0-9]: Concatenating 1 components'
	kernel_may 'ccd[0-9]: /dev/mapper/disk[0-9] \([0-9]+ blocks\)'
	kernel_may 'ccd[0-9]: total [0-9]+ blocks'
	kernel_may 'ccd[0-9]: detached'
	export LVM_SYSTEM_DIR="$C/etc"
	mkdir "$C/etc" "$C/mnt"
	printf 'y\ny\ny\ny\ny\ny\ny\ny\n' >"$C/yes"
	ALSO=
	PULLED=
	TRAY=
}

complaints_allowed()
{
	mirror_complaints_allowed
	kernel_may 'ccd[0-9]: error [0-9]+ on component 0'
}

pv()
{
	echo "/dev/rccd${1}d"
}

raw()
{
	echo "/dev/mapper/r$VG-$1"
}

dmname()
{
	echo "$VG-$1"
}

#
# The lvm commands.  These are all the things they may say if they work.
#

lvm_says()
{
	local lv='lv[0-9]' pv='/dev/rccd[0-9]d?' says= size='[0-9.]+ [KMGT]i?B'
	local vglv="$VG/lv[0-9]"

	case $1 in
	pvcreate)
		says="Physical volume \"$pv\" successfully created" ;;
	vgcreate|vgremove|vgextend)
		says="Volume group \"$VG\" successfully (crea|remo|exten)"
		says="$says(t|v|d)ed|Logical volume \"$lv\" successfully removed" ;;
	vgreduce)
		says="Removed \"$pv\" from volume group \"$VG\""
		says="$says|Wrote out consistent volume group $VG"
		says="$says|(The log|Log) device for $vglv has failed\."
		says="$says|WARNING: Bad device removed from mirror volume, $vglv"
		says="$says|WARNING: Mirror volume, $vglv (disk log removed|"
		says="${says}converted to linear) due to device failure\." ;;
	vgscan)
		says="Reading all physical volumes\.  This may take a while"
		says="$says\.\.\.|Found volume group \"$VG\" using metadata"
		says="$says type lvm2" ;;
	vgchange)
		says="[0-9]+ logical volume\(s\) in volume group \"$VG\" now"
		says="$says active"
		says="$says|Volume group \"$VG\" successfully changed" ;;
	lvcreate)
		says="Logical volume \"$lv\" created"
		case " $* " in
		*" --nosync "*)
			says="$says|WARNING: New mirror won't be synchronised\."
			says="$says Don't read what you didn't write!" ;;
		esac ;;
	lvremove)
		says="Logical volume \"$lv(_mlog|_mimagetmp_2)?\" successfully removed" ;;
	lvrename)
		says="Renamed \"$lv\" to \"$lv\" in volume group \"$VG\"" ;;
	lvchange)
		says="Logical volume \"$lv\" changed" ;;
	lvextend|lvreduce)
		says="Extending [0-9]+ mirror images\."
		says="$says|(Extend|Reduc)ing logical volume $lv to $size"
		says="$says|Logical volume $lv successfully resized"
		says="$says|Using stripesize of last segment $size"
		says="$says|WARNING: Reducing active( and open)? logical volume"
		says="$says to $size|THIS MAY DESTROY YOUR DATA"
		says="$says \(filesystem etc\.\)" ;;
	lvconvert)
		says="($VG/)?$lv: Converted: [0-9.]+%"
		says="$says|Logical volume $lv converted\." ;;
	pvmove)
		says="$pv: Moved: [0-9.]+%"
		says="$says|Skipping mirror (LV|log LV|image LV) ${lv}[a-z0-9_]*" ;;
	esac
	case " $* " in
	*" --partial "*)
		says="$says|Partial mode\. Incomplete volume groups will be"
		says="$says activated read-only\." ;;
	esac
	echo " *($says)${ALSO:+|$ALSO}"
}

# What lvm says of a disk that cannot be read.
_UNREADABLE="  /dev/rccd[0-9]d?: (read|write) failed after 0 of [0-9]+ at"
_UNREADABLE="$_UNREADABLE [0-9]+: (Device not configured|Input/output error)"

# From now on a disk is missing, and every command may say so.
missing_disk()
{
	ALSO="$_UNREADABLE"
	ALSO="$ALSO|  Couldn't find device with uuid '[^']*'\."
}

# lvm_ok [-t seconds] <command> [argument]...  If it asks something, the answer
# is yes, but the question is not on the list of what it may say.
lvm_ok()
{
	local limit=300

	case $1 in
	-t) limit=$2; shift 2 ;;
	esac
	cmd -i "$C/yes" -t "$limit" -o "$(lvm_says "$@")" lvm "$@"
}

lvm_out()
{
	out -t 120 -o "$ALSO" lvm "$@"
}

# lvm_refused <reason> <command> [argument]...: a mistake in the command would be
# refused as well, so it has to be for this reason.  (ok)
lvm_refused()
{
	local why="$1"

	shift
	refused -w "  $why" -t 120 lvm "$@"
}

lvm_either()
{
	either -i "$C/yes" -t 300 -o "$(lvm_says "$@")" lvm "$@"
}

# lvm_start <name> [-t seconds] <command> [argument]...: until "finish <name>"
lvm_start()
{
	local name="$1" limit=600

	shift
	case $1 in
	-t) limit=$2; shift 2 ;;
	esac
	start "$name" -t "$limit" -o "$(lvm_says "$@")" lvm "$@"
}

no_lvm()
{
	! pgrep -x lvm >/dev/null
}

# The lvm that works in the background, if any, has to come to an end.
lvm_idle()
{
	wait_for 120 "lvm in the background to end" no_lvm
}

#
# Disks.
#

only_our_disks()
{
	printf 'devices {\n\tfilter = [ "a|^/dev/rccd[0-%d]d$|", "r|.*|" ]\n' \
	    $((DISKS - 1)) >"$C/etc/lvm.conf"
	printf '\twrite_cache_state = 0\n}\n' >>"$C/etc/lvm.conf"
	# Not watched by dmeventd unless the test sets WATCHED=1.
	printf 'activation {\n\tmonitoring = %d\n}\n' "${WATCHED:-0}" \
	    >>"$C/etc/lvm.conf"
}

# plug_in <n>, unplug <n>: what is between vnd <n> and lvm.
plug_in()
{
	_volume "disk$1" "$(_whole "$1")"
	cmd ccdconfig "ccd$1" 0 none "/dev/mapper/disk$1"
	: >"$C/ccd$1"
}

unplug()
{
	[ -e "$C/ccd$1" ] || return 0
	cmd ccdconfig -u "ccd$1"
	rm "$C/ccd$1"
	vol_gone "disk$1"
	cmd vnconfig -u "vnd$1"
}

_group()
{
	local i=0 all=

	only_our_disks
	while [ $i -lt $DISKS ]; do
		plug_in $i
		all="$all $(pv $i)"
		i=$((i + 1))
	done
	lvm_ok pvcreate -ff -y $all
	lvm_ok vgcreate $VG $all
}

disks()
{
	DISKS=$1 MB=$2
	all_vnds "${3:-}"
	_group
}

tray_disks()
{
	local i=0

	DISKS=$1 MB=$2
	tray $(($1 * $2 * 21 / 20 + 40))
	while [ $i -lt "$1" ]; do
		vnd "$i" "$2" "$C/tray"
		i=$((i + 1))
	done
	_group
}

# From this moment on it gives errors.
pull()
{
	disk_fails "$1"
	lose "$1"
}

# It will not be there when the machine is started.
lose()
{
	PULLED="$PULLED $1"
	missing_disk
}

# (ok)
is_gone()
{
	refused -w '.*Device not configured.*' $_read_disk "if=$(pv "$1")"
}

# The volume group has no longer anything to do with the disks that are missing.  But
# the machine still has them, and lvm tries to read every disk.
forget_lost_disks()
{
	ALSO="$_UNREADABLE"
}

is_pulled()
{
	case " $PULLED " in
	*" $1 "*) return 0 ;;
	esac
	return 1
}

plug()
{
	local n left=

	if [ -e "$C/ccd$1" ]; then
		disk_is_back "$1"
	else
		cmd vnconfig "vnd$1" "$(cat "$C/vnd$1")"
		plug_in "$1"
	fi
	for n in $PULLED; do
		[ "$n" = "$1" ] || left="$left $n"
	done
	PULLED=$left
	[ -n "$left" ] || ALSO=
}

# Everything has to come off in the end, without force.  lvm does not remove a
# group that misses a disk, so that one has to be back.
env_finish()
{
	local i=0

	[ -n "${DISKS:-}" ] || return 0
	lvm_idle
	if [ "${ALSO#*find device with uuid}" != "$ALSO" ]; then
		machine_off
		PULLED= ALSO=
		machine_on
	fi
	lvm_ok vgremove -f $VG
	# lvm leaves the links of volumes that were never started.
	remove_group_dir || fail "/dev/$VG cannot be removed"
	is_no_volume_left
	while [ $i -lt $DISKS ]; do
		unplug "$i"
		i=$((i + 1))
	done
	[ -z "$TRAY" ] || tray_gone
	${AFTER_LVM:-:}
}

dm_names()
{
	dm_out ls | awk -v vg="$VG-" 'index($1, vg) == 1 { print $1 }'
}

is_no_volume_left()
{
	local left

	left=$(dm_names)
	[ -z "$left" ] || fail "the volume group is gone, but not" $left
}

# Nothing gets to any disk from now on.
power_off()
{
	tray_off
}

#
# lvm writes what it knows to one disk after the other, so a crash may come in
# between.  Then it repairs that, and says so.
power_on()
{
	machine_off
	machine_on
	ALSO="  WARNING: Inconsistent metadata found for VG $VG - updating to use"
	ALSO="$ALSO version [0-9]+"
	system_start
	ALSO=
}

restart()
{
	machine_off
	machine_on
	system_start
}

# Processes and volumes are gone, whatever state they were in.
machine_off()
{
	local pass name i=0

	[ -n "$DRY" ] || no_lvm || pkill -9 -x lvm
	wait_for 30 "lvm to die" no_lvm
	for pass in 1 2 3 4 5 6; do
		for name in $(dm_names); do
			either -t 30 dmsetup resume "$name"
			either -t 30 dmsetup remove "$name"
		done
	done
	is_no_volume_left
	while [ $i -lt $DISKS ]; do
		unplug "$i"
		i=$((i + 1))
	done
}

machine_on()
{
	local i=0

	[ -z "$TRAY" ] || tray_is_whole
	while [ $i -lt $DISKS ]; do
		if ! is_pulled "$i"; then
			cmd vnconfig "vnd$i" "$(cat "$C/vnd$i")"
			plug_in "$i"
		fi
		i=$((i + 1))
	done
}

# These are the commands of /etc/rc.d/lvm.
system_start()
{
	lvm_ok vgscan --mknodes --ignorelockingfailure
	lvm_ok vgchange --ignorelockingfailure -a y
}

#
# Volumes.
#

linear_lv()
{
	local name="$1" size="$2" disk all=

	shift 2
	for disk; do
		all="$all $(pv "$disk")"
	done
	lvm_ok lvcreate -L "${size}M" -n "$name" $VG $all
}

mirrored_lv()
{
	local name="$1" size="$2" log="$3" disk all= copies

	shift 3
	copies=$#
	for disk; do
		all="$all $(pv "$disk")"
	done
	lvm_ok lvcreate -m $((copies - 1)) -L "${size}M" -n "$name" $VG $all \
	    "$(pv "$log")"
}

# lv_io <name> <MiB>: fill it, for io_start.
lv_io()
{
	io_new "$1" "$(raw "$1")" $(($2 * 2048))
}

# lv_file <name> <MiB>: a mounted file system on it, with a file of this size.
# It is the file that io_start uses.
lv_file()
{
	cmd -t 120 -o '.*' newfs -O 2 "$(raw "$1")"
	mkdir "$C/mnt/$1"
	cmd mount "/dev/mapper/$VG-$1" "$C/mnt/$1"
	cmd dd if=/dev/zero of="$C/mnt/$1/data" bs=1m count="$2" msgfmt=quiet
	io_new "$1" "$C/mnt/$1/data" $(($2 * 2048))
}

# lv_file_right <name>: nobody uses it any more, so look at the file system, and
# at the file with nothing left in the cache.  It ends up unmounted.  (ok, twice)
lv_file_right()
{
	local says='\*\* .* \(NO WRITE\)|\*\* File system is already clean'

	says="$says|\*\* Last Mounted on .*|\*\* Phase [1-5] - .*"
	says="$says|[0-9]+ files, .*, [0-9.]+% fragmentation\)"
	cmd umount "$C/mnt/$1"
	cmd -t 300 -o "$says" fsck_ffs -f -n "$(raw "$1")"
	ok "the file system on $1 is fine"
	cmd mount -o ro "/dev/mapper/$VG-$1" "$C/mnt/$1"
	io_right "$1" "the file on $1"
	cmd umount "$C/mnt/$1"
}

#
# What is where.
#

_segments()
{
	lvm_out lvs -a --noheadings --segments --units s --nosuffix \
	    --separator '|' -o lv_name,mirror_log,segtype,seg_start_pe,\
seg_size,devices $VG
}

layout()
{
	_segments | layout_words
}

# These read what _segments prints.  In front of it, "pieces" also needs a line
# with the size of an extent, and for each disk its name and the start of its
# extents.
_layout_awk='
	BEGIN { FS = "|" }
	{ gsub(/ /, "") }
	NF == 1 { extent = $1 }
	NF == 2 && $1 ~ /^\/dev\// { start_of[disk($1)] = $2 }
	NF > 2 {
		name = $1
		gsub(/[][]/, "", name)
		if (!(name in segs)) {
			names[++count] = name
			hidden[name] = $1 != name
		}
		n = ++segs[name]
		logs[name] = $2
		type[name, n] = $3
		first[name, n] = $4
		size[name, n] = $5
		areas[name, n] = $6
	}
	function disk(dev) {
		if (dev !~ /^\/dev\/rccd[0-9]d?(\([0-9]+\))?$/)
			return "?"
		return substr(dev, 10, 1)
	}
	function base(area) {
		sub(/\([0-9]+\)$/, "", area)
		return area
	}
	function extent_of(area) {
		sub(/^.*\(/, "", area)
		return area + 0
	}'

# A line of "<volume>=<disks>": "1,2" are pieces one after the other, "1+2" two
# copies, "1:2" stripes, and "/3" is the log.  A disk that is missing is "?", and
# so is a hidden volume that belongs to none.  Pieces that follow each other on
# the same disks count as one.
layout_words()
{
	awk "$_layout_awk"'
	function where(lv,	i, text, this, last) {
		seen[lv] = 1
		for (i = 1; i <= segs[lv]; i++) {
			this = segment(lv, i)
			if (this != last)
				text = text (i > 1 ? "," : "") this
			last = this
		}
		return text (logs[lv] == "" ? "" : "/" where(logs[lv]))
	}
	function segment(lv, i,	a, k, n, text, area, sign) {
		sign = type[lv, i] == "mirror" ? "+" : ":"
		n = split(areas[lv, i], a, ",")
		for (k = 1; k <= n; k++) {
			area = base(a[k])
			text = text (k > 1 ? sign : "")
			text = text (area in segs ? where(area) : disk(area))
		}
		return text
	}
	END {
		for (c = 1; c <= count; c++)
			if (!hidden[names[c]])
				line = line " " names[c] "=" where(names[c])
		for (c = 1; c <= count; c++)
			if (!(names[c] in seen))
				line = line " ?" names[c]
		print substr(line, 2)
	}'
}

# piece_words <volume>: "<copy> <first sector> <sectors> <disk> <first sector
# there>" for every piece of every copy.  Fails if that is not all there is.
piece_words()
{
	awk -v lv="$1" "$_layout_awk"'
	function copy(c, part,	i, d) {
		for (i = 1; i <= segs[part]; i++) {
			d = disk(areas[part, i])
			if (type[part, i] != "linear" || !(d in start_of))
				bad = 1
			print c, first[part, i] * extent, size[part, i], d, \
			    start_of[d] + extent_of(areas[part, i]) * extent
		}
		if (segs[part] == 0)
			bad = 1
	}
	END {
		if (type[lv, 1] == "mirror") {
			n = split(areas[lv, 1], a, ",")
			for (k = 1; k <= n; k++)
				copy(k, base(a[k]))
			if (segs[lv] != 1)
				bad = 1
		} else
			copy(1, lv)
		exit bad || !extent
	}'
}

_pieces()
{
	{
		lvm_out vgs --noheadings --units s --nosuffix \
		    -o vg_extent_size $VG
		lvm_out pvs --noheadings --units s --nosuffix --separator '|' \
		    -o pv_name,pe_start
		_segments
	} | piece_words "$1"
}

# vg_is <layout>...: the volumes are where they should be, or in another one of
# these places, and all is in order.  (ok, 4 times)
vg_is()
{
	local dm lvs

	one_of "layout" "$(layout)" "$@"
	lvm_ok vgck $VG
	ok "vgck has nothing to say"
	dm=$(dm_out info -c --noheadings --separator ' ' -o name,attr |
	    awk -v vg="$VG-" 'index($1, vg) == 1 { print substr($1,
	    length(vg) + 1), $2 }' | sort)
	is "volumes without a live table, suspended, or with another table" \
	    "$(echo "$dm" | awk '$2 !~ /^L--/ { printf "%s ", $1 }'
	    echo none)" none
	lvs=$(lvm_out lvs -a --noheadings -o lv_name $VG | tr -d '[] ' | sort)
	is "volumes that the driver has" "$(echo "$dm" | cut -d ' ' -f 1)" \
	    "$lvs"
}

# start_on_disk <volume>: the sector of its disk where it starts, if it is in one
# piece.
start_on_disk()
{
	[ -z "$DRY" ] || { echo 0; return; }
	_pieces "$1" >"$C/pieces" || fail "cannot tell where $1 is"
	[ $(($(wc -l <"$C/pieces"))) -eq 1 ] || fail "$1 is not in one piece"
	cut -d ' ' -f 5 "$C/pieces"
}

# copies_right <volume> <copies>: every copy holds the right data, read directly
# from the disks.  (ok, and one more for each copy)
copies_right()
{
	_copies "$1" "$2" AAAAAAAA
}

# copies_true <volume> <copies>: every copy that is said to be good is good, but
# there may be others.  (ok, and one more for each copy)
copies_true()
{
	local name

	name=$(dmname "$1")
	alive
	if [ -n "$DRY" ]; then
		set -- "$1" "$2" 0 0 none
	else
		set -- "$1" "$2" $(mirror_state "$name")
	fi
	if [ "$5" = none ]; then
		_copies "$1" "$2" A
		return
	fi
	wait_for 300 "the copy of $1 to end" copy_over "$name"
	set -- "$1" "$2" $(mirror_state "$name")
	_copies "$1" "$2" "$5"
}

# copy_is_old <volume> <copy> <disk>: it misses something that was acknowledged,
# or there would be nothing to test.  (ok)
copy_is_old()
{
	alive
	if [ -z "$DRY" ]; then
		_pieces "$1" >"$C/pieces" || fail "cannot tell where $1 is"
		set -- "$1" "$2" "$3" $(awk -v c="$2" -v d="$3" \
		    '$1 == c && $4 == d { print $2, $3, $5 }' "$C/pieces")
		[ $# -eq 6 ] || fail "copy $2 of $1 is not one piece of disk $3"
		_refused -t 300 -w '.*wrong: sector [0-9]+ stale.*' \
		    iocheck verify -k -s "$4" -c "$5" -o "$6" "$(disk "$3")" \
		    "$C/$1.model"
	fi
	ok "copy $2 of $1 is old"
}

# _copies <volume> <copies> <health of each>
_copies()
{
	local name="$1" copies="$2" health="$3"
	local size letter=D now=0 total=0 c first n disk at

	alive
	if [ -n "$DRY" ]; then
		while [ $total -le "$copies" ]; do
			ok "a copy of $name"
			total=$((total + 1))
		done
		io_seen "$name"
		return
	fi
	size=$(_io "$name" size)
	_pieces "$name" >"$C/pieces" || fail "cannot tell where $name is"
	note "pieces of $name:" && cat "$C/pieces" >>"$C/log"
	is "copies of $name" "$(tail -1 "$C/pieces" | cut -d ' ' -f 1)" \
	    "$copies"
	case $health in
	*A*) ;;
	*) fail "$name has no good copy: $health" ;;
	esac
	echo end >>"$C/pieces"
	while read -r c first n disk at; do
		if [ "$c" != $now ]; then
			case $now$letter in
			0?) ;;
			?A) is "sectors of copy $now of $name" $total "$size" ;;
			*) ok "copy $now of $name is not in use" ;;
			esac
			now=$c total=0
			[ "$c" = end ] || letter=$(echo "$health" | cut -c "$c")
		fi
		[ "$c" != end ] || break
		[ "$letter" = A ] || continue
		# The volume may be larger than what is known of it.
		[ $((first + n)) -le "$size" ] || n=$((size - first))
		[ "$n" -gt 0 ] || continue
		io_verify "$name" "$(disk "$disk")" "$at" "$first" "$n"
		total=$((total + n))
	done <"$C/pieces"
	io_seen "$name"
}

# Take all volumes down and up again: is it on the disks, or only in memory?
again()
{
	lvm_ok vgchange -a n $VG
	is_no_volume_left
	lvm_ok vgchange -a y $VG
}

# What a mirror does that holds the writes when a disk of it fails.

# holds <name>: it is one.  (ok)
holds()
{
	like "table of $1" "$(dm_out table "$(dmname "$1")")" \
	    "*mirror * block_on_error *"
}

# writes_stand <name>: nothing was written in the last 2 seconds.
writes_stand()
{
	local before

	before=$(io_count "$1" | cut -d ' ' -f 1)
	sleep 2
	[ "$(io_count "$1" | cut -d ' ' -f 1)" = "$before" ]
}

# health_has <name> <letter>: the driver says so of a leg or of the log.
health_has()
{
	case $(dm_out status "$(dmname "$1")") in
	*" 1 "*"$2"*) return 0 ;;
	esac
	return 1
}

# held <name>: a disk is found dead and the writes stop.  (ok)
held()
{
	wait_for 60 "a disk of $1 to be found dead" health_has "$1" D
	wait_for 30 "the writes to $1 to stop" writes_stand "$1"
	ok "writes to $1 are held"
}
