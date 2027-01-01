#!/bin/sh
# dmeventd waits for the events of the volumes that lvm hands over to it, and
# gives them to a plugin.  Most cases use the plugin h_events.c, which only
# writes down what it is told, so the daemon is looked at apart from lvm.  One
# loads the mirror plugin of lvm; no disk is pulled with that one, as what it
# does then is not looked at yet.
#
# It needs a build with LVM2_DMEVENTD=yes, and with LVM2_DMEVENTD_PATH set to
# the daemon in the object directory, as nothing is installed.  Give the pid
# file and the two fifos places of their own as well; if they are in /var/run,
# no other daemon may be there.
#
# H_CFLAGS are added when the plugin is built, and DAEMON_LVM is used instead of
# the lvm in the object directory.  Both are for showing that the test can fail.

. "$(dirname "$0")/lvmenv.sh"

LVM2OBJ=$OBJ/external/gpl2/lvm2
LIBDMEVENT=$LVM2OBJ/lib/libdevmapper-event
MIRRORLIB=$LVM2OBJ/lib/dmeventd-mirror/libdevmapper-event-lvm2mirror.so
DAEMON=$LVM2OBJ/sbin/dmeventd/dmeventd
export LD_LIBRARY_PATH="$LIBDM:$LIBDMEVENT:$DMLIB"

AFTER_CHECK=daemon_env_check
AFTER_LVM=daemon_ends
BEFORE_END=daemon_killed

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

	# shellcheck disable=SC2086
	cc -shared -fPIC -Wall -Wextra -Werror ${H_CFLAGS:-} \
	    -I"$inc/include" -I"$inc/daemons/dmeventd" \
	    -o "$T/bin/h_events.so" "$LIB/h_events.c" -L"$LIBDM" -ldevmapper ||
	    die "cannot build h_events"
	if [ -n "${DAEMON_LVM:-}" ]; then
		ln -sf "$DAEMON_LVM" "$T/bin/lvm"
	fi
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

# The processor time that it has used, in hundredths of a second.
used_time()
{
	ps -o time= -p "$(daemon_pid)" |
	    awk -F '[:.]' '{ print ($1 * 60 + $2) * 100 + $3 }'
}

#
# What the plugin was told.
#

# lines <expression>: how many of them.
lines()
{
	local n

	n=$(grep -Ec -e "$1" "$C/events" 2>/dev/null) || :
	echo "${n:-0}"
}

told()
{
	[ "$(lines "$1")" -ge "${2:-1}" ]
}

# The legs and the log of a mirror as in an event.
event_of()
{
	echo "^event\\|$(dmname "$1")\\|LVM-[^|]*\\|0 [0-9]+ mirror [0-9]+" \
	    "( *[0-9]+:[0-9]+)+ [0-9]+/[0-9]+ 1 $2 3 disk [0-9]+:[0-9]+ $3\$"
}

use_plugin()
{
	printf 'dmeventd {\n\tmirror_library = "%s"\n}\n' "$1" \
	    >>"$C/etc/lvm.conf"
	export H_EVENTS="$C/events"
}

# watched_disks <n>: new disks, and the plugin that writes down.
watched_disks()
{
	disks "$1" 200
	use_plugin "$T/bin/h_events.so"
}

# watched <name> <log disk> <disk>...: a mirror that the daemon watches, with its
# first copy done.  (ok, once)
watched()
{
	local name="$1"

	mirrored_lv "$name" 64 "$2" "$3" "$4" ${5:+"$5"}
	wait_for 120 "the first copy of $name" copy_over "$(dmname "$name")"
	wait_for 20 "the event of the first copy of $name" told \
	    "$(event_of "$name" 'A+' A)"
	ok "$name is watched"
}

#
# Cases.
#

case_starts_by_itself()
{
	plan 8
	watched_disks 3
	is "daemons before" "$(threads)" 0
	watched lv0 2 0 1
	wait_for 10 "the daemon" daemon_running
	ok "a daemon is running"
	is "registrations" "$(lines '^register\|')" 1
	is "of the volume, by its name" \
	    "$(lines "^register\\|$(dmname lv0)\\|LVM-")" 1
	is "threads" "$(threads)" 2
	is "libdevmapper of the daemon" \
	    "$(ldd "$DAEMON" | awk '/ldevmapper\./ { print $3 }')" \
	    "$(ldd "$T/bin/h_events.so" | awk '/ldevmapper\./ { print $3 }')"
	is "and of the mirror plugin" \
	    "$(ldd "$DAEMON" | awk '/ldevmapper\./ { print $3 }')" \
	    "$(ldd "$MIRRORLIB" | awk '/ldevmapper\./ { print $3 }')"
}

# dies <disk> <legs> <log>: one of the disks of lv0 goes away, and it is
# written to then.
# (ok, 4 times)
dies()
{
	complaints_allowed
	watched_disks 3
	watched lv0 2 0 1
	lv_io lv0 64
	pull "$1"
	io_start lv0
	wait_for 30 "the event" told "$(event_of lv0 "$2" "$3")"
	ok "an event with $2 $3"
	io_goes_on lv0
	io_stop lv0
	io_right lv0
}

case_hears_a_dead_leg()
{
	plan 5
	dies 1 AD A
}

# The log is written when a region gets dirty, so wait until they are clean
# again (two passes of 5 s), or nothing finds the disk of the log dead.  lvm
# does not ask for block_on_error while the target has version 1.0.0, so the
# write that cannot be marked fails.
case_hears_a_dead_log()
{
	plan 4
	complaints_allowed
	watched_disks 3
	watched lv0 2 0 1
	lv_io lv0 64
	pause 12
	pull 2
	refused -t 60 -w 'iocheck: write error at sector 0: Input/output error' iocheck \
	    fill -n 8 -o 0 "$(raw lv0)" "$C/write.model"
	wait_for 30 "the event" told "$(event_of lv0 AA D)"
	ok "an event with AA D"
	io_right lv0
}

case_only_its_volume()
{
	local before

	plan 7
	complaints_allowed
	watched_disks 3
	watched lv0 2 0 1
	watched lv1 2 0 1
	lv_io lv0 64
	# So that nothing is written to the log of lv1 any more.
	pause 12
	before=$(lines "^event\\|$(dmname lv1)\\|")
	pull 1
	io_start lv0
	wait_for 30 "the event" told "$(event_of lv0 AD A)"
	ok "an event of the volume that is written"
	io_goes_on lv0
	pause 5
	is "events of the other one" "$(lines "^event\\|$(dmname lv1)\\|")" \
	    "$before"
	io_stop lv0
	io_right lv0
}

case_hears_again()
{
	plan 6
	complaints_allowed
	watched_disks 4
	watched lv0 3 0 1 2
	lv_io lv0 64
	io_start lv0
	pull 1
	wait_for 30 "the first event" told "$(event_of lv0 ADA A)"
	ok "the first disk is heard of"
	io_goes_on lv0
	pull 2
	wait_for 30 "the second event" told "$(event_of lv0 ADD A)"
	ok "the second disk is heard of"
	io_stop lv0
	io_right lv0
}

# ends_when_asked: nothing is watched any more.  (ok, twice)
ends_when_asked()
{
	wait_for 20 "the thread to end" has_threads 1
	ok "the thread is gone"
	kill -TERM "$(daemon_pid)"
	wait_for 10 "SIGTERM to end the daemon" no_daemon
	ok "SIGTERM ends the daemon"
}

case_forgets()
{
	local pid

	plan 11
	watched_disks 3
	watched lv0 2 0 1
	pid=$(daemon_pid)
	kill -TERM "$pid"
	pause 3
	is "the daemon after SIGTERM while it watches" "$(daemon_pid)" "$pid"
	lvm_ok lvchange --monitor n $VG/lv0
	is "unregistered with --monitor n" \
	    "$(lines "^unregister\\|$(dmname lv0)\\|")" 1
	ends_when_asked

	watched lv1 2 0 1
	lvm_ok lvremove -f $VG/lv1
	is "unregistered when removed" \
	    "$(lines "^unregister\\|$(dmname lv1)\\|")" 1
	is "registrations" "$(lines '^register\|')" 2
	ends_when_asked
	is "and nothing is left registered" \
	    "$(lines '^unregister\|')" "$(lines '^register\|')"
}

# The volume goes while the plugin is busy with an event, so the daemon is not
# waiting for it: the next wait must not be taken for an event.
case_gone_between_waits()
{
	local events

	plan 4
	watched_disks 3
	: >"$C/events.slow"
	mirrored_lv lv0 64 2 0 1
	wait_for 120 "an event" told '^event\|'
	dm remove "$(dmname lv0)"
	ok "removed while the plugin is busy"
	events=$(lines '^event\|')
	wait_for 30 "the thread to end" has_threads 1
	ok "the daemon lets go of it"
	is "events after that" "$(lines '^event\|')" "$events"
	is "unregistered" "$(lines '^unregister\|')" 1
	# What lvm had put below it.
	dm remove "$(dmname lv0)_mlog"
	dm remove "$(dmname lv0)_mimage_0"
	dm remove "$(dmname lv0)_mimage_1"
}

case_idle_is_idle()
{
	local before

	plan 5
	watched_disks 3
	watched lv0 2 0 1
	watched lv1 2 0 1
	is "threads" "$(threads)" 3
	pause 3
	before=$(used_time)
	pause 20
	before=$(($(used_time) - before))
	evidence "processor time in 20 s: $before hundredths of a second"
	[ -n "$DRY" ] || [ $before -lt 20 ] ||
	    fail "the idle daemon used $before hundredths of a second in 20 s"
	ok "the daemon sleeps"
	is "events meanwhile, of the first copies only" \
	    "$(grep -E '^event' "$C/events" | grep -Evc ' 1 AA 3 disk')" 0
}

case_by_hand()
{
	local says

	plan 6
	_try -t 10 "$DAEMON" -V
	is "status of -V" "$RC" 1
	like "what -V says" "$(cat "$C/out")" "dmeventd version: *"
	start daemon -t 120 -o '.*' "$DAEMON" -d
	wait_for 10 "the daemon" daemon_running
	pause 2
	[ -n "$DRY" ] || running daemon || fail "-d does not stay in front"
	ok "-d stays in the foreground"
	says=$(cat "$C/daemon.err")
	like "it says on the terminal that it is ready" "$says" \
	    "*ready for processing*"
	kill -TERM "$(daemon_pid)"
	wait_for 10 "the daemon to end" over daemon
	finish daemon
	ok "SIGTERM ends it"
	is "daemons after" "$(threads)" 0
}

# The real one.  lvm opens the log again under its own name when it starts, so
# what the plugin says goes there and not to the terminal.  (The log is only
# read; /etc/syslog.conf already keeps these lines.)
SYSLOG=/var/log/messages

# plugin_said: its lines of this daemon, since $LOGGED.
plugin_said()
{
	tail -n +$((LOGGED + 1)) $SYSLOG | grep -a " lvm\\[$(daemon_pid)\\]: "
}

says()
{
	plugin_said | grep -q -e "$1"
}

# no disk is pulled here.
case_mirror_plugin_loads()
{
	plan 5
	LOGGED=$(($(wc -l <$SYSLOG)))
	disks 3 200
	use_plugin "$MIRRORLIB"
	start daemon -t 600 -o '.*' "$DAEMON" -d
	wait_for 10 "the daemon" daemon_running
	mirrored_lv lv0 64 2 0 1
	wait_for 60 "the plugin to take the volume" says \
	    "Monitoring mirror device $(dmname lv0) for events"
	ok "the plugin is loaded and lvm2_init works"
	wait_for 120 "the first copy" says "$(dmname lv0) is now in-sync"
	ok "it has seen that the volume is in sync"
	is "complaints" "$(plugin_said | grep -Eic 'fail|unable|error')" 0
	lvm_ok lvremove -f $VG/lv0
	wait_for 30 "the thread to end" has_threads 1
	ok "the thread is gone"
	kill -TERM "$(daemon_pid)"
	wait_for 10 "the daemon to end" over daemon
	finish daemon
	ok "SIGTERM ends it"
}

cases starts_by_itself hears_a_dead_leg hears_a_dead_log only_its_volume \
    hears_again forgets gone_between_waits idle_is_idle by_hand \
    mirror_plugin_loads
