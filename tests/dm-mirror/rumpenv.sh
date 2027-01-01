# rumpenv.sh: the driver in a rump server, that is, a kernel in a process.  The
# disks are files, and pulling the plug is kill -9.  Sourced by the tests; see
# dm.sh for what it provides.

ON=${ON:-rump}
. "${LIB:-$(dirname "$0")}/check.sh"
. "$LIB/dm.sh"
. "$LIB/driver.sh"

SOCK=$T/rump.sock
export RUMP_SERVER="unix://$SOCK"

# A client whose server is gone has to die, not to wait for another one.
HIJACK="env LD_PRELOAD=/usr/lib/librumphijack.so RUMPHIJACK_RETRYCONNECT=die"
HIJACK="$HIJACK RUMPHIJACK=blanket=/dev/mapper"
DM="$HIJACK,sysctl=yes dmsetup"

# libdm looks for the majors of the driver with sysctl, which finds none here.
NOISE='sysctlbyname failed'
BUSY='.*([Bb]usy|errno (16|0)).*'	# the number of the error is lost here
HALT=rump.halt

env_check()
{
	local why

	why=$({ rump_up_to_date && tools_up_to_date &&
	    use_tools "$T/bin"; } 2>&1) || die "$why"
	why=$(env_left)
	[ -z "$why" ] || die "this is still running: $why"
}

env_begin()
{
	kernel_may 'entropy: ready'
	kernel_may 'rump kernel halting\.\.\.'
	kernel_may 'syncing disks\.\.\. done'
	kernel_may 'unmounting (file systems\.\.\.|done)'
	kernel_may halted
}

env_finish()
{
	local left

	[ -e "$C/server.job" ] || return 0
	left=$(dm_out ls)
	[ -n "$DRY" ] || [ "$left" = "No devices found" ] ||
	    fail "volumes left: $left"
	cmd $HALT
	finish_any server
	_server_said
	_worked
	rm -f "$C"/disk[0-9]
}

env_end()
{
	rm -f "$C"/disk[0-9] "$SOCK"
}

# Other tests have servers too.
env_left()
{
	pgrep -lf "rump_server .*unix://$SOCK\$"
}

kernel_mark()
{
	return 0
}

kernel_new()
{
	cat "$C/server.log"
}

_server_said()
{
	sed 's/^\[ *[0-9.]*\] *//' "$C/out" "$C/err" >>"$C/server.log"
}

via()
{
	case $1 in
	/dev/mapper/*) echo "$HIJACK" ;;
	esac
}

disks()
{
	files "$1" "$2"
	power_on
}

# With holes, so that large ones cost nothing.
files()
{
	local i=0

	DISKS=$1 MB=$2
	while [ $i -lt "$1" ]; do
		cmd dd if=/dev/zero of="$C/disk$i" bs=1m count=1 \
		    seek=$(($2 - 1)) msgfmt=quiet
		i=$((i + 1))
	done
}

dev()
{
	echo "/d$1"
}

disk()
{
	echo "$C/disk$1"
}

_server_answers()
{
	running server || {
		finish_any server
		fail "the rump server died with status $RC: $(_first_words)"
	}
	[ -S "$SOCK" ] && limit 10 $HIJACK /bin/test -c /dev/mapper/control \
	    2>/dev/null
}

power_on()
{
	local i=0 keys=

	alive
	while [ $i -lt $DISKS ]; do
		keys="$keys -d key=/d$i,hostpath=$C/disk$i,size=host"
		i=$((i + 1))
	done
	rm -f "$SOCK"
	# In the foreground (-s), so that a panic message can be seen, and with
	# its messages by the line, or they are lost when the power fails.
	start server env STDBUF1=L rump_server -s -lrumpvfs -lrumpdev \
	    -lrumpdev_disk "-l$RUMPLIB" $keys "$RUMP_SERVER"
	wait_for 30 "the rump server" _server_answers
}

power_off()
{
	interrupt server KILL
	finish_any server
	[ -n "$DRY" ] || [ $RC -eq 137 ] ||
	    fail "the rump server had died before, with status $RC"
	_server_said
}

# The server went away under it, so it has no say in the matter.  (ok)
io_cut()
{
	finish_any "io_$1"
	is "status of the reads and writes on $1 after the crash" "$RC" 1
}

# The nodes that libdm makes have the wrong major in here.  This one is there
# before the volume can do anything, for a program that waits for it.
vol()
{
	local name="$1" major minor

	shift
	table "$@"
	dm create "$name" ${UUID:+-u "$UUID"} --notable
	major=$(out $HIJACK ls -l /dev/mapper/control |
	    awk '{ sub(",", "", $5); print $5 }')
	minor=$(dm_out info -c --noheadings -o minor "$name" | tr -d ' ')
	cmd $HIJACK mknod "$(node "$name")" c "$major" "$minor"
	dm load "$name" "$C/table"
	dm resume "$name"
}

vol_gone()
{
	dm remove "$1"
	cmd $HIJACK rm "$(node "$1")"
}

node()
{
	echo "/dev/mapper/raw-$1"
}

# lvm does not run in here, so nobody but the test removes them.
exists()
{
	return 0
}
