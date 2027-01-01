# kernelenv.sh: the driver in the running kernel, on vnd(4) disks backed by
# files.  Sourced by the tests; see dm.sh for what it provides.
#
# Needs root, vnd0 to vnd3, no ccd, and no other use of the driver, as it is loaded
# again for every test, and all messages of the kernel are looked at.  So there
# can be only one test of this kind at a time, wherever its directory is.
# A test may name a function to be called as well: AFTER_CHECK at the end of
# env_check, BEFORE_END at the start of env_end.
# Between each vnd and the volumes is a linear device, diskN, which can be made to
# fail, to have bad sectors, and to come back.

ON=${ON-kernel}
. "${LIB:-$(dirname "$0")}/check.sh"
. "$LIB/dm.sh"
. "$LIB/driver.sh"

DM=dmsetup
NOISE=
BUSY='.*([Bb]usy|errno 16).*'	# why what is in use is not removed
POOL=$WORK/disks		# images are kept, as making them takes time

env_check()
{
	local why i lock="${MACHINE_LOCK:-/var/run/dm-mirror.lock}"

	[ "$(id -u)" = 0 ] || die "this needs root"
	: >>"$lock" || die "cannot write to $lock"
	exec 8>>"$lock"
	flock -w 5 8 8>&8 ||
	    die "another test uses the driver of this machine; see $lock"
	why=$({ module_up_to_date && tools_up_to_date &&
	    use_tools "$T/bin" && load_module; } 2>&1) || die "$why"
	for i in 0 1 2 3; do
		[ "$(vnconfig -l "vnd$i")" = "vnd$i: not in use" ] ||
		    die "vnd$i is in use"
	done
	[ -z "$(ccdconfig -g 2>/dev/null)" ] || die "a ccd is in use"
	! pgrep -lx lvm || die "lvm is running"
	why=$(find /dev/mapper ! -type d ! -type b ! -type c)
	[ -z "$why" ] || die "this is not a device: $why"
	remove_group_dir || die "/dev/dmtest is in the way"
	machine_state >"$T/state" || die "cannot tell the state of the machine"
	${AFTER_CHECK:-:}
}

# A case that dies halfway leaves the links of lvm in /dev/dmtest behind, and
# then lvm refuses to make the volume group again.  A link that was new when the
# machine went down may be empty.  Nothing but these links is removed, so this fails if
# there is anything else.
remove_group_dir()
{
	local dir="${1:-/dev/dmtest}" link

	[ -d "$dir" ] || return 0
	for link in "$dir"/*; do
		[ -L "$link" ] || continue
		case $(readlink "$link") in
		""|/dev/mapper/dmtest-*|/dev/mapper/rdmtest-*) rm -f "$link" ;;
		esac
	done
	rmdir "$dir"
}

# Everything that a test may leave behind.
machine_state()
{
	echo "== volumes" && dmsetup ls && ls /dev/mapper &&
	    echo "== volume group" && { ls -d /dev/dmtest 2>/dev/null || :; } &&
	    echo "== disks" && vnconfig -l &&
	    { ccdconfig -g 2>/dev/null || :; } &&
	    echo "== mounted" && mount &&
	    echo "== processes" && { pgrep -lx lvm || :; }
}

env_begin()
{
	# The "error" target of NetBSD says this each time it is used.
	kernel_may 'Error target init function called!!'
	TRAY=
}

# Taking away a disk that a volume still uses fails.
env_finish()
{
	local i=0

	while [ $i -lt "${DISKS:-0}" ]; do
		dm remove "disk$i"
		cmd vnconfig -u "vnd$i"
		i=$((i + 1))
	done
	[ -z "$TRAY" ] || tray_gone
}

# Only what belongs to the tests is removed: volumes in $C/volumes and those of
# the volume group of the tests.
env_end()
{
	local pass i name

	${BEFORE_END:-:}
	pkill -9 -x lvm
	touch "$C/volumes"
	for pass in 1 2 3 4 5 6; do
		for name in $(mount | awk -v c="$C/" \
		    'index($3, c) == 1 { print $3 }'); do
			limit 60 umount -f "$name"
		done
		for name in $(limit 10 dmsetup ls |
		    awk '$2 ~ /^\(/ { print $1 }'); do
			case $name in
			dmtest-*) ;;
			*) grep -qx "$name" "$C/volumes" || continue ;;
			esac
			limit 10 dmsetup resume "$name"
			limit 10 dmsetup remove "$name"
		done
		for i in 0 1 2 3; do
			[ ! -e "$C/ccd$i" ] ||
			    ! limit 30 ccdconfig -u "ccd$i" ||
			    rm "$C/ccd$i"
			case $(vnconfig -l "vnd$i") in
			*"not in use") ;;
			*) limit 30 vnconfig -u "vnd$i" ;;
			esac
		done
	done
	for i in 0 1 2 3; do
		case $(vnconfig -l "vnd$i") in
		*"not in use") ;;
		*) limit 30 vnconfig -F -u "vnd$i" ;;
		esac
	done
	remove_group_dir
}

env_left()
{
	machine_state >"$C/state" 2>&1
	diff "$T/state" "$C/state"
}

kernel_mark()
{
	dmesg >"$T/dmesg"
}

kernel_new()
{
	dmesg >"$C/dmesg" && new_messages "$T/dmesg" "$C/dmesg"
}

via()
{
	:
}

# image <file> <MiB>: with all its blocks, as vnd works differently on a file
# with holes.  Only one of a tebibyte or more has to have them.
image()
{
	if [ -z "$DRY" ] && [ -f "$1" ] &&
	    [ "$(stat -f %z "$1")" -eq $(($2 * 1048576)) ]; then
		return
	fi
	[ -n "$DRY" ] || mkdir -p "$(dirname "$1")"
	if [ "$2" -ge 1048576 ]; then
		cmd dd if=/dev/zero of="$1" bs=1m count=1 seek=$(($2 - 1)) \
		    msgfmt=quiet
		return
	fi
	cmd -t 900 dd if=/dev/zero of="$1" bs=1m count="$2" msgfmt=quiet
}

# vnd <n> <MiB> [<directory>]: a new disk.  Whatever is left on it from another
# case has the marks of that case, but labels and logs are wiped.
vnd()
{
	local dir="${3:-$POOL/$2}"

	image "$dir/disk$1" "$2"
	echo "$dir/disk$1" >"$C/vnd$1"
	cmd vnconfig "vnd$1" "$dir/disk$1"
	cmd -t 120 dd if=/dev/zero of="/dev/rvnd${1}d" bs=1m count=4 \
	    msgfmt=quiet
}

# all_vnds [<at>]: the disks below all this.
all_vnds()
{
	local i=0

	while [ $i -lt $DISKS ]; do
		if [ $i = 0 ] && [ -n "${1:-}" ]; then
			refusing_vnd 0 "$MB" "$1"
		else
			vnd "$i" "$MB"
		fi
		i=$((i + 1))
	done
}

# disks <how many> <MiB> [<at>]: if the last one is given, disk 0 refuses all
# writes to the MiB that starts there; see refusing_vnd.
disks()
{
	local i=0

	DISKS=$1 MB=$2
	all_vnds "${3:-}"
	while [ $i -lt "$1" ]; do
		_volume "disk$i" "$(_whole "$i")"
		i=$((i + 1))
	done
}

_whole()
{
	echo "0 $((MB * 2048)) linear /dev/vnd${1}d 0"
}

# Another volume as <major>:<minor>.
devno()
{
	dm_out info -c --noheadings -o major,minor "$1" | tr -d ' '
}

dev()
{
	devno "disk$1"
}

disk()
{
	echo "/dev/rvnd${1}d"
}

# One sector of a disk, with whatever is wrong with it.
_read_disk="dd of=/dev/null bs=512 count=1 msgfmt=quiet"

# Every request to this disk fails from now on.
disk_fails()
{
	switch "disk$1" "0 $((MB * 2048)) error"
	_refused $_read_disk "if=/dev/mapper/rdisk$1"
}

# Requests to this disk are neither done nor refused, until the power fails.
disk_stalls()
{
	dm suspend "disk$1"
	case $DRY$(attr "disk$1") in
	[12]*|??s*) ;;
	*) fail "disk $1 was not suspended" ;;
	esac
}

# disk_has_bad_sectors <n> <sector> <count>: neither the first nor the last one.
disk_has_bad_sectors()
{
	switch "disk$1" "0 $2 linear /dev/vnd${1}d 0" "$2 $3 error" \
	    "$(($2 + $3)) $((MB * 2048 - $2 - $3)) linear /dev/vnd${1}d \
$(($2 + $3))"
	_refused $_read_disk "if=/dev/mapper/rdisk$1" "skip=$2"
	cmd $_read_disk "if=/dev/mapper/rdisk$1" "skip=$(($2 - 1))"
	cmd $_read_disk "if=/dev/mapper/rdisk$1" "skip=$(($2 + $3))"
}

# It works again, with what it had when it failed.
disk_is_back()
{
	switch "disk$1" "$(_whole "$1")"
	cmd $_read_disk "if=/dev/mapper/rdisk$1"
}

# What is under way when a disk is suspended is held, and never gets there.
# That is a crash as far as the disks can tell: the ones suspended last were
# just faster than the others.
power_off()
{
	local i=0

	while [ $i -lt $DISKS ]; do
		dm suspend "disk$i"
		i=$((i + 1))
	done
	i=0
	while [ $i -lt $DISKS ]; do
		load "disk$i" "0 $((MB * 2048)) error"
		dm resume "disk$i"
		i=$((i + 1))
	done
}

# As after a reboot, there are no volumes.
power_on()
{
	local i=0 name

	for name in $(cat "$C/volumes"); do
		case $name in
		disk[0-9]) ;;
		*) vol_gone "$name" ;;
		esac
	done
	while [ $i -lt $DISKS ]; do
		disk_is_back "$i"
		i=$((i + 1))
	done
}

# It goes on without its disks, and gets errors.  (ok)
io_cut()
{
	io_stop "$1"
}

_volume()
{
	local name="$1"

	shift
	table "$@"
	echo "$name" >>"$C/volumes"
	dm create "$name" ${UUID:+-u "$UUID"} "$C/table"
}

vol()
{
	_volume "$@"
}

vol_gone()
{
	dm remove "$1"
	grep -vx "$1" "$C/volumes" >"$C/volumes.new" || :
	mv "$C/volumes.new" "$C/volumes"
}

node()
{
	echo "/dev/mapper/r$1"
}

exists()
{
	[ -e "/dev/mapper/r$1" ]
}

# tray <MiB>: a file system on vnd3, to put the images of other disks on.  What
# happens to it happens to them: that is how a disk that has no volume below it
# gets a bad sector, refuses writes, or loses its power together with all others
# at one instant.
tray()
{
	TRAY=$1
	vnd 3 "$1"
	_volume tray "0 $(($1 * 2048)) linear /dev/vnd3d 0"
	cmd -t 120 -o '.*' newfs -O 2 -b 16384 -f 2048 /dev/mapper/rtray
	mkdir "$C/tray"
	cmd mount -o noatime /dev/mapper/tray "$C/tray"
}

tray_gone()
{
	cmd umount "$C/tray"
	vol_gone tray
	cmd vnconfig -u vnd3
}

# refusing_vnd <n> <MiB> <at>: a disk that reads fine, but refuses all writes to
# the MiB that starts at this one.  There is a hole in its image, and no room
# left on the tray to fill it.
refusing_vnd()
{
	local image="$C/tray/disk$1" hole="$3"

	kernel_may 'uid [0-9]+, pid [0-9]+, command .*, on .*: file system full'
	tray $(($2 + 60))
	cmd -t 300 dd if=/dev/zero of="$image" bs=1m count="$hole" \
	    msgfmt=quiet
	cmd -t 300 dd if=/dev/zero of="$image" bs=1m seek=$((hole + 1)) \
	    count=$(($2 - hole - 1)) conv=notrunc msgfmt=quiet
	_refused -t 300 dd if=/dev/zero of="$C/tray/full" bs=64k
	_refused -t 300 dd if=/dev/zero of="$C/tray/fuller" bs=2k
	vnd "$1" "$2" "$C/tray"
	cmd dd if="/dev/rvnd${1}d" of=/dev/null bs=64k skip=$((hole * 16)) \
	    count=16 msgfmt=quiet
	_refused dd if=/dev/zero of="/dev/rvnd${1}d" bs=64k \
	    seek=$((hole * 16)) count=1 msgfmt=quiet
}

# tray_has_bad_sector <name for io> <sector>: the place where this sector of the
# volume is, below the image, cannot be read any more.
tray_has_bad_sector()
{
	local at

	cmd sync
	at=$(out -t 300 iocheck where -s "$2" /dev/mapper/rtray "$C/$1.model")
	case $at in
	''|*[!0-9]*) [ -n "$DRY" ] || fail "sector $2 of $1 is at: $at" ;;
	esac
	note "sector $2 of $1 is at $at of the tray"
	switch tray "0 $at linear /dev/vnd3d 0" "$at 1 error" "$((at + 1)) \
$((TRAY * 2048 - at - 1)) linear /dev/vnd3d $((at + 1))"
}

tray_is_whole()
{
	switch tray "0 $((TRAY * 2048)) linear /dev/vnd3d 0"
}

tray_off()
{
	switch tray "0 $((TRAY * 2048)) error"
}
