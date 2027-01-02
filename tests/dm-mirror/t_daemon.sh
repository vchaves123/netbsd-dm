#!/bin/sh
# dmeventd waits for the events of the volumes that lvm hands over to it, and
# gives them to a plugin.  Most cases use the plugin h_events.c, which only
# writes down what it is told, so the daemon is looked at apart from lvm.  One
# loads the mirror plugin of lvm; what that does when a disk is pulled is looked
# at by t_repair.sh.
#
# What it needs of the build, and what it may be given, is said in daemon.sh.
#
# H_CFLAGS are added when the plugin is built, and DAEMON_LVM is used instead of
# the lvm in the object directory.  Both are for showing that the test can fail.

. "$(dirname "$0")/lvmenv.sh"
. "$LIB/daemon.sh"

AFTER_CHECK=events_env_check

# Called once, before the first case.
events_env_check()
{
	local inc="$SRC/external/gpl2/lvm2/dist"

	daemon_env_check

	# shellcheck disable=SC2086
	cc -shared -fPIC -Wall -Wextra -Werror ${H_CFLAGS:-} \
	    -I"$inc/include" -I"$inc/daemons/dmeventd" \
	    -o "$T/bin/h_events.so" "$LIB/h_events.c" -L"$LIBDM" -ldevmapper ||
	    die "cannot build h_events"
	if [ -n "${DAEMON_LVM:-}" ]; then
		ln -sf "$DAEMON_LVM" "$T/bin/lvm"
	fi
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

use_events()
{
	use_plugin "$1"
	export H_EVENTS="$C/events"
}

# watched_disks <n>: new disks, and the plugin that writes down.
watched_disks()
{
	disks "$1" 200
	use_events "$T/bin/h_events.so"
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

# The plugin of the test repairs nothing, so the writes wait until somebody
# does.  released_by_hand [name]: lvm takes out what is dead of it, or of lv0.
released_by_hand()
{
	ALSO="$ALSO|  Mirror status: .*"
	ALSO="$ALSO|  Logical volume .* is already not mirrored\."
	ALSO="$ALSO|  WARNING: Bad device removed from mirror volume, .*"
	ALSO="$ALSO|  WARNING: Mirror volume, .* converted to linear due to"
	ALSO="$ALSO device failure\."
	lvm_ok lvconvert --repair --use-policies $VG/${1:-lv0}
	forget_lost_disks
}

# dies <disk> <legs> <log>: one of the disks of lv0 goes away, and it is
# written to then.
# (ok, 5 times)
# The dead disk leaves the group, or lvm cannot take the group down cleanly.
given_up()
{
	missing_disk
	ALSO="$ALSO|  Wrote out consistent volume group .*"
	ALSO="$ALSO|  WARNING: .*"
	lvm_ok vgreduce --removemissing --force $VG
	forget_lost_disks
}

dies()
{
	complaints_allowed
	watched_disks 3
	watched lv0 2 0 1
	lv_io lv0 64
	io_start lv0
	pull "$1"
	wait_for 30 "the event" told "$(event_of lv0 "$2" "$3")"
	ok "an event with $2 $3"
	held lv0
	released_by_hand
	io_goes_on lv0
	io_stop lv0
	io_right lv0
	given_up
}

case_hears_a_dead_leg()
{
	plan 6
	dies 1 AD A
}

# The log is written when a region gets dirty, so wait until they are clean
# again (two passes of 5 s), or nothing finds the disk of the log dead.  lvm
# does not ask for block_on_error while the target has version 1.0.0, so the
# write that cannot be marked fails.
# The log dies, and the driver holds the writes, as lvm asks it to.  The plugin
# of the test repairs nothing, so they wait until the table changes.
case_hears_a_dead_log()
{
	plan 6
	complaints_allowed
	watched_disks 4
	watched lv0 2 0 1
	lv_io lv0 64
	io_start lv0 -w 600
	interrupt io_lv0 STOP
	# The log is written when a region gets dirty.
	pause 12
	pull 2
	interrupt io_lv0 CONT
	held lv0
	wait_for 30 "the event" told "$(event_of lv0 AA D)"
	ok "an event with AA D"
	# By hand: the log moves to the spare disk.
	released_by_hand
	io_goes_on lv0
	io_stop lv0
	io_right lv0
	given_up
}

case_only_its_volume()
{
	local before

	plan 8
	complaints_allowed
	watched_disks 3
	watched lv0 2 0 1
	watched lv1 2 0 1
	lv_io lv0 64
	# So that nothing is written to the log of lv1 any more.
	pause 12
	before=$(lines "^event\\|$(dmname lv1)\\|")
	io_start lv0
	pull 1
	wait_for 30 "the event" told "$(event_of lv0 AD A)"
	ok "an event of the volume that is written"
	held lv0
	pause 5
	is "events of the other one" "$(lines "^event\\|$(dmname lv1)\\|")" \
	    "$before"
	released_by_hand
	io_goes_on lv0
	io_stop lv0
	io_right lv0
	# So that the disk can leave the group.
	# It fails if the dead disk had only the log of lv1, as there is no other.
	lvm_either lvconvert --repair --use-policies $VG/lv1
	given_up
}

case_hears_again()
{
	plan 8
	complaints_allowed
	watched_disks 4
	watched lv0 3 0 1 2
	lv_io lv0 64
	io_start lv0
	pull 1
	wait_for 30 "the first event" told "$(event_of lv0 ADA A)"
	ok "the first disk is heard of"
	held lv0
	pull 2
	# Nothing more is written.  With the same table again, the writes that wait
	# are done again, and find both dead.
	dm_out table "$(dmname lv0)" >"$C/same.table"
	dm reload "$(dmname lv0)" "$C/same.table"
	dm resume "$(dmname lv0)"
	wait_for 30 "the second event" told "$(event_of lv0 ADD A)"
	ok "the second disk is heard of"
	held lv0
	released_by_hand
	io_goes_on lv0
	io_stop lv0
	io_right lv0
	given_up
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

# The real one.
# No disk is pulled here; t_repair.sh does that.
case_mirror_plugin_loads()
{
	plan 5
	log_from_here
	disks 3 200
	use_events "$MIRRORLIB"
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
