# daemon.sh: dmeventd and what it says, for the tests that run it.  Sourced
# after lvmenv.sh by t_daemon.sh and t_repair.sh.
#
# It needs a build with LVM2_DMEVENTD_PATH set to the daemon in the object
# directory, as nothing is installed.  Give the pid file and the two fifos
# places of their own as well; if they are in /var/run, no other daemon may be
# there.
#
# The test sets AFTER_CHECK to daemon_env_check, or to a function of its own
# that calls it.

# lvm is to hand its volumes over to the daemon.
WATCHED=1

# Known once daemon_env_check has run, which it does not with DRY.
PIDFILE= FIFO_CLIENT= FIFO_SERVER=

LVM2OBJ=$OBJ/external/gpl2/lvm2
MIRRORLIB=$LVM2OBJ/lib/dmeventd-mirror/libdevmapper-event-lvm2mirror.so
DAEMON=$LVM2OBJ/sbin/dmeventd/dmeventd

AFTER_LVM=daemon_ends
BEFORE_END=released

# built_with <file> <expression>: the only path in it that matches.
built_with()
{
	strings -a "$1" | grep -Ex -e "$2" | head -1
}

# Called once, before the first case.
daemon_env_check()
{
	local inc="$SRC/external/gpl2/lvm2/dist" why path

	why=$(up_to_date "$DAEMON" "$inc/daemons/dmeventd" &&
	    up_to_date "$MIRRORLIB" "$inc/daemons/dmeventd" "$inc/tools" \
	    "$inc/lib") || die "$why"
	path=$(built_with "$LIBDMEVENT/libdevmapper-event.so" '/.*/dmeventd')
	[ "$path" = "$DAEMON" ] ||
	    die "lvm would start '$path' and not $DAEMON"
	PIDFILE=$(built_with "$DAEMON" '/.*\.pid')
	FIFO_CLIENT=$(built_with "$DAEMON" '/.*dmeventd-client')
	FIFO_SERVER=$(built_with "$DAEMON" '/.*dmeventd-server')
	[ -n "$PIDFILE" ] && [ -n "$FIFO_CLIENT" ] && [ -n "$FIFO_SERVER" ] ||
	    die "cannot tell where the daemon has its files"
	case $PIDFILE:$FIFO_CLIENT:$FIFO_SERVER in
	*/var/run/*)
		! pgrep -x dmeventd >/dev/null ||
		    die "another daemon is running" ;;
	esac
	! daemon_running || die "a daemon of this test is still running"
	rm -f "$PIDFILE" "$FIFO_CLIENT" "$FIFO_SERVER" "$FIFO_SERVER.lock"
	mkdir -p "$(dirname "$PIDFILE")" "$(dirname "$FIFO_CLIENT")" ||
	    die "cannot make the directories for the daemon"
}

#
# The daemon.
#

# Its pid, if it is there.
daemon_pid()
{
	local pid

	[ -s "$PIDFILE" ] && pid=$(cat "$PIDFILE") &&
	    [ "$(ps -o ucomm= -p "$pid" 2>/dev/null)" = dmeventd ] &&
	    echo "$pid"
}

daemon_running()
{
	daemon_pid >/dev/null
}

no_daemon()
{
	! daemon_running
}

# It refuses SIGTERM while it watches something, so ask again and again.
daemon_told_to_go()
{
	local pid

	pid=$(daemon_pid) || return 0
	kill -CONT "$pid" 2>/dev/null
	kill -TERM "$pid" 2>/dev/null
	sleep 0.5
	no_daemon
}

daemon_ends()
{
	wait_for 30 "the daemon to end" daemon_told_to_go
	rm -f "$PIDFILE" "$FIFO_CLIENT" "$FIFO_SERVER" "$FIFO_SERVER.lock"
}

daemon_killed()
{
	local pid

	pid=$(daemon_pid) && kill -9 "$pid"
	rm -f "$PIDFILE" "$FIFO_CLIENT" "$FIFO_SERVER" "$FIFO_SERVER.lock"
}

# A case that has failed may have left writes held, and then nothing can be
# taken down.  So let them fail.
released()
{
	local name

	daemon_killed
	for name in $(limit 10 dmsetup ls |
	    awk '/^dmtest-lv[0-9]\t/ { print $1 }'); do
		set -- $(limit 10 dmsetup table "$name")
		echo "0 $2 error" >"$C/error.table"
		limit 10 dmsetup reload "$name" "$C/error.table" &&
		    limit 10 dmsetup resume "$name"
	done
}

env_left()
{
	machine_state >"$C/state" 2>&1
	diff "$T/state" "$C/state"
	! daemon_running || echo "the daemon is still running"
}

# The threads of the daemon: one for each volume that it watches, and its own.
threads()
{
	local pid

	pid=$(daemon_pid) || { echo 0; return; }
	echo $(($(ps -o nlwp= -p "$pid")))
}

has_threads()
{
	[ "$(threads)" = "$1" ]
}

use_plugin()
{
	printf 'dmeventd {\n\tmirror_library = "%s"\n}\n' "$1" \
	    >>"$C/etc/lvm.conf"
}

#
# What the plugin of lvm says.  lvm opens the log again under its own name when
# it starts, so what the plugin says goes there and not to the terminal.  (The
# log is only read; /etc/syslog.conf already keeps these lines.)
#

SYSLOG=/var/log/messages

# From now on.
log_from_here()
{
	LOGGED=$(($(wc -l <$SYSLOG)))
}

# plugin_said: its lines of this daemon, since log_from_here.
plugin_said()
{
	tail -n +$((LOGGED + 1)) $SYSLOG | grep -a " lvm\\[$(daemon_pid)\\]: "
}

says()
{
	plugin_said | grep -q -e "$1"
}
