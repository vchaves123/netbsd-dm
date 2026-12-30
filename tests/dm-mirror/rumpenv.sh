# Sourced by the tests: runs the dm driver in a rump server on file-backed disks.
#   dm_start <ndisks> <MiB>    start a server with /d0 ... /dN-1
#   dm ...                     run a command against the server
#   dm_stop
W=${W:-/root/dm/t}
DMLIB=${DMLIB:-/root/dm/obj/usr/src/sys/rump/dev/lib/libdm/librumpdev_dm.so}
export RUMP_SERVER=unix://$W/sock

dm_start()
{
	mkdir -p $W
	dm_stop
	_keys=
	_i=0
	while [ $_i -lt $1 ]; do
		[ -f $W/disk$_i ] || dd if=/dev/zero of=$W/disk$_i bs=1m count=$2 2>/dev/null
		_keys="$_keys -d key=/d$_i,hostpath=$W/disk$_i,size=host"
		_i=$((_i + 1))
	done
	# In the foreground (-s), so that a panic message ends up in the log.
	rump_server -s -lrumpvfs -lrumpdev -lrumpdev_disk -l$DMLIB $_keys \
	    $RUMP_SERVER >$W/server.log 2>&1 &
	_i=0
	while [ ! -S $W/sock ] && [ $_i -lt 50 ]; do sleep 0.2; _i=$((_i + 1)); done
}

dm_stop()
{
	rump.halt 2>/dev/null
	return 0
}

dm()
{
	env LD_PRELOAD=/usr/lib/librumphijack.so \
	    RUMPHIJACK=blanket=/dev/mapper,sysctl=yes "$@"
}

# dmsetup, without the noise libdm prints because sysctl cannot find the
# dm device majors inside rump.
dms()
{
	dm dmsetup "$@" 2>$W/dms.err
	_rc=$?
	sed 's/sysctlbyname failed//g' $W/dms.err | grep -v '^$' >&2
	return $_rc
}

# The nodes libdm makes have bogus majors: make a raw node /dev/mapper/raw-NAME.
dm_node()
{
	_maj=$(dm ls -l /dev/mapper/control | awk '{ sub(",", "", $5); print $5 }')
	_min=$(dms info -c --noheadings -o minor $1 | sed 's/.*failed//' | tr -d ' ')
	dm mknod /dev/mapper/raw-$1 c $_maj $_min
}
