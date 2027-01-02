#!/bin/sh
# A disk of a mirror in use dies.  The driver holds the writes and gives notice,
# dmeventd has its mirror plugin take the copy out of that one volume, and the
# writes go on: the program that writes sees a pause and no error.  Nobody types
# a command.
#
# What it needs of the build is said in daemon.sh.
#
# The daemon is stopped for a moment around the failure where it can be, to see
# that the writes are held while nobody repairs.
#
# REPAIR_PLUGIN is used instead of the mirror plugin of lvm, to show that the
# cases can fail.

. "$(dirname "$0")/lvmenv.sh"
. "$LIB/daemon.sh"

AFTER_CHECK=daemon_env_check
BEFORE_END=repair_killed

# A case that has failed may have left writes held, and then nothing can be
# taken down.  So let them fail.
repair_killed()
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

# repair_disks <n> [<MiB>]: new disks, and the plugin.
repair_disks()
{
	disks "$1" "${2:-200}"
	use_plugin "${REPAIR_PLUGIN:-$MIRRORLIB}"
	export H_EVENTS="$C/events"
	log_from_here
}

# watched <name> <log disk> <disk>...: a mirror that holds writes when a disk
# fails, in sync and watched.  (ok, twice)
watched()
{
	local name="$1"

	mirrored_lv "$name" 64 "$2" "$3" "$4" ${5:+"$5"}
	holds "$name"
	wait_for 120 "the first copy of $name" copy_over "$(dmname "$name")"
	wait_for 20 "the plugin to see that $name is in sync" says_lvm_or_dry \
	    "$(dmname "$name") is now in-sync"
	ok "$name is watched"
}

# placed <name> <first extent of the legs> <extent of the log> <log disk> [opt]:
# as watched, with legs on the disks 0 and 1.  lvm chooses itself which disk of
# a list gets what, so say where each part has to be.  (ok, twice)
placed()
{
	lvm_ok lvcreate -m1 -L 64M -n "$1" ${5:-} $VG "$(pv 0):$2-$(($2 + 15))" \
	    "$(pv 1):$2-$(($2 + 15))" "$(pv "$4"):$3-$3"
	holds "$1"
	wait_for 120 "the first copy of $1" copy_over "$(dmname "$1")"
	wait_for 20 "the plugin to see that $1 is in sync" says_lvm_or_dry \
	    "$(dmname "$1") is now in-sync"
	ok "$1 is watched"
}

# The plugin of the test has nothing to say.
says_lvm_or_dry()
{
	[ -n "${REPAIR_PLUGIN:-}" ] || says "$1"
}

daemon_stops()
{
	[ -n "$DRY" ] || kill -STOP "$(daemon_pid)"
}

daemon_goes_on()
{
	[ -n "$DRY" ] || kill -CONT "$(daemon_pid)"
}

# dies <name> <disk> [<what> <sectors>]: a disk goes away while the volume is in
# use, and stays unrepaired until the daemon goes on.  (ok)
dies()
{
	daemon_stops
	pull "$2"
	held "$1"
	daemon_goes_on
}

# repaired <name> <what has failed> <what is left>: the log says both.  (ok,
# twice)  Once the dead disk is out of the group, nothing misses it.
repaired()
{
	local name="$VG/$1"

	wait_for 60 "the repair of $name" says \
	    "$name: repaired, this volume only: .*$3"
	ok "$name is repaired: $3"
	like "the log, before" \
	    "$(plugin_said | grep "$name: failed: " | tail -1)" \
	    "*$name: failed: $2*Repairing; writes are held meanwhile*"
	! says "$name: repaired.*taken out of the group" || forget_lost_disks
}

# leg <n> <volume>, log_of <volume>: as in the log of the plugin.
leg()
{
	echo "leg $1 (${2}_mimage_$1, [0-9]*:[0-9]*)"
}

log_of()
{
	echo "log (${1}_mlog, [0-9]*:[0-9]*)"
}

# goes_right <name> <copies>: the writes go on without errors, and every copy is
# right at the end.  (ok, 4 times and one for each copy)
goes_right()
{
	io_goes_on "$1"
	io_stop "$1"
	io_right "$1"
	wait_for 300 "the copy of $1" copy_over_or_linear "$1"
	copies_right "$1" "$2"
}

copy_over_or_linear()
{
	case $(dm_out table "$(dmname "$1")") in
	*" mirror "*) copy_over "$(dmname "$1")" ;;
	esac
}

# table_is <name> <linear or mirror>: (ok)
table_is()
{
	local pattern="0 * linear *"

	[ "$2" = linear ] || pattern="0 * mirror * block_on_error *"
	like "table of $1" "$(dm_out table "$(dmname "$1")")" "$pattern"
}

# watching <n>: the daemon has so many volumes.  (ok)
watching()
{
	wait_for 30 "$1 volumes to be watched" has_threads $(($1 + 1))
	ok "$1 volumes watched"
}

# pv_count: how many disks the volume group has.
pv_count()
{
	lvm_out vgs --noheadings -o pv_count $VG | tr -d ' '
}

#
# One disk of a mirror in sync dies.
#

# one_dies <disk> <legs> <log disk>...: setup of the cases below.  (ok, 3 times)
used_mirror()
{
	complaints_allowed
	repair_disks "$1"
	watched lv0 "$2" 0 1
	lv_io lv0 64
	io_start lv0
}

case_first_leg()
{
	plan 16
	used_mirror 3 2
	dies lv0 0
	repaired lv0 "$(leg 0 lv0)" "1 copy left: no longer mirrored"
	goes_right lv0 1
	vg_is "lv0=1"
	table_is lv0 linear
	watching 0
}

case_second_leg()
{
	plan 16
	used_mirror 3 2
	dies lv0 1
	repaired lv0 "$(leg 1 lv0)" "1 copy left: no longer mirrored"
	goes_right lv0 1
	vg_is "lv0=0"
	table_is lv0 linear
	watching 0
}

# The log is only written when a region gets dirty, so wait until they are clean
# again.  The program rests meanwhile, or it would keep them dirty.
log_disk_dies()
{
	complaints_allowed
	repair_disks "$1"
	watched lv0 2 0 1
	lv_io lv0 64
	io_start lv0 -w 600
	interrupt io_lv0 STOP
	pause 12
	daemon_stops
	pull 2
	interrupt io_lv0 CONT
	held lv0
	daemon_goes_on
}

case_log_moves()
{
	plan 17
	log_disk_dies 4
	repaired lv0 "$(log_of lv0)" \
	    "2 copies left; a new log was made on another disk"
	goes_right lv0 2
	vg_is "lv0=0+1/3"
	table_is lv0 mirror
	watching 1
}

case_log_has_no_place()
{
	plan 17
	ALSO=
	log_disk_dies 3
	repaired lv0 "$(log_of lv0)" \
	    "2 copies left; no place found for a log, it is now kept in memory"
	goes_right lv0 2
	vg_is "lv0=0+1"
	table_is lv0 mirror
	watching 1
}

case_three_legs()
{
	plan 21
	complaints_allowed
	repair_disks 4
	watched lv0 3 0 1 2
	lv_io lv0 64
	io_start lv0
	dies lv0 1
	repaired lv0 "$(leg 1 lv0)" "2 copies left"
	watching 1
	io_goes_on lv0
	wait_for 120 "the copies to be equal" copy_over "$(dmname lv0)"
	dies lv0 0
	repaired lv0 "leg 0 (lv0_mimage_[02], [0-9]*:[0-9]*)" \
	    "1 copy left: no longer mirrored"
	goes_right lv0 1
	vg_is "lv0=2"
	table_is lv0 linear
	watching 0
}

# A disk with a leg and the log.
case_leg_and_log()
{
	plan 19
	complaints_allowed
	repair_disks 3
	placed lv0 0 16 0 "--alloc anywhere"
	vg_is "lv0=0+1/0"
	lv_io lv0 64
	io_start lv0
	dies lv0 0
	repaired lv0 "$(leg 0 lv0)" "1 copy left: no longer mirrored"
	goes_right lv0 1
	vg_is "lv0=1"
	watching 0
}

case_only_that_volume()
{
	local table copy first sectors disk at

	plan 34
	complaints_allowed
	repair_disks 3
	placed lv0 0 0 2
	placed lv1 16 1 2
	lv_io lv0 64
	lv_io lv1 64
	# So that nothing is written to lv1 any more, nor to its log.
	pause 12
	table=$(dm_out table "$(dmname lv1)")
	# Once a disk is missing lvm cannot tell what was on it.
	[ -n "$DRY" ] || _pieces lv1 >"$C/lv1.pieces" ||
	    fail "cannot tell where lv1 is"
	io_start lv0
	dies lv0 1
	repaired lv0 "$(leg 1 lv0)" \
	    "1 copy left: no longer mirrored; other volumes of the group"
	goes_right lv0 1
	vg_is "lv0=0 lv1=0+?/2"
	is "table of lv1" "$(dm_out table "$(dmname lv1)")" "$table"
	is "pieces of lv1" $(($(wc -l <"$C/lv1.pieces"))) 2
	while read -r copy first sectors disk at; do
		io_copy_right lv1 "copy $copy of lv1" "/dev/rvnd${disk}d" "$at"
	done <"$C/lv1.pieces"
	is "disks of the group" "$(pv_count)" 3
	watching 1

	# The disk is dead already, so the first write to lv1 sets this off.
	io_start lv1
	repaired lv1 "$(leg 1 lv1)" \
	    "no longer mirrored; the missing disk was taken out of the group"
	goes_right lv1 1
	is "disks of the group, now" "$(pv_count)" 2
	forget_lost_disks
	vg_is "lv0=0 lv1=0"
}

#
# A disk dies during the first copy.
#

# copying <disks> <log disk>: a mirror of 1 GiB that is still being copied, in
# use.  (ok)
copying()
{
	complaints_allowed
	repair_disks "$1" 1300
	mirrored_lv lv0 1024 "$2" 0 1
	holds lv0
	io_new lv0 "$(raw lv0)" 2048
	io_start lv0 -w 600
}

# (ok)
still_copying()
{
	[ -n "$DRY" ] || set -- $(mirror_state "$(dmname lv0)")
	[ -n "$DRY" ] || [ "$1" -lt "$2" ] ||
	    fail "the first copy was over before the disk failed"
	ok "the first copy is not done: ${1:-0} of ${2:-1} regions"
}

case_only_complete_copy()
{
	local table

	plan 19
	copying 3 2
	table=$(dm_out table "$(dmname lv0)")
	daemon_stops
	pull 0
	held lv0
	still_copying
	daemon_goes_on
	wait_for 60 "the plugin to give up" says \
	    "$VG/lv0: failed: $(leg 0 lv0).*The only complete copy"
	ok "the log says why"
	like "what it says to do" "$(plugin_said | grep 'only complete')" \
	    "*Do NOT run lvconvert --repair*reload $(dmname lv0)*resume $(dmname lv0)*"
	pause 10
	wait_for 30 "the writes to stay held" writes_stand lv0
	ok "writes are still held"
	is "table" "$(dm_out table "$(dmname lv0)")" "$table"
	is "repairs" "$(plugin_said | grep -c 'Repairing')" 0

	plug 0
	# What the log says: lvm would not load a table that is the same.
	dm_out table "$(dmname lv0)" >"$C/same.table"
	dm reload "$(dmname lv0)" "$C/same.table"
	dm resume "$(dmname lv0)"
	io_goes_on lv0
	io_stop lv0
	io_right lv0
	wait_for 600 "the first copy" copy_over "$(dmname lv0)"
	copies_right lv0 2
	vg_is "lv0=0+1/2"
	watching 1
}

case_unfinished_copy_dies()
{
	plan 16
	copying 3 2
	daemon_stops
	pull 1
	held lv0
	still_copying
	daemon_goes_on
	repaired lv0 "$(leg 1 lv0)" "1 copy left: no longer mirrored"
	goes_right lv0 1
	vg_is "lv0=0"
	table_is lv0 linear
	watching 0
}

# The log of a first copy dies.  The daemon is not stopped here, as the copy
# would go on while it waits.
case_log_dies_while_copying()
{
	plan 17
	copying 4 2
	pull 2
	repaired lv0 "$(log_of lv0)" "2 copies left; a new log"
	like "what was copied then" "$(plugin_said | grep "failed: log")" \
	    "*first copy not done*"
	like "table" "$(dm_out table "$(dmname lv0)")" \
	    "0 * mirror disk * block_on_error 2 *"
	goes_right lv0 2
	vg_is "lv0=0+1/3"
	table_is lv0 mirror
	watching 1
}

#
# Not watched, and after a repair.
#

case_not_watched()
{
	plan 14
	complaints_allowed
	WATCHED=0
	disks 3 200
	mirrored_lv lv0 64 2 0 1
	holds lv0
	wait_for 120 "the first copy" copy_over "$(dmname lv0)"
	is "daemons" "$(threads)" 0
	lv_io lv0 64
	io_start lv0 -w 600
	pull 1
	held lv0
	pause 10
	wait_for 30 "the writes to stay held" writes_stand lv0
	ok "writes are still held"
	ALSO="$ALSO|  Mirror status: 1 of 2 images failed\."
	ALSO="$ALSO|  Logical volume lv0 is already not mirrored\."
	ALSO="$ALSO|  WARNING: Bad device removed from mirror volume, $VG/lv0"
	ALSO="$ALSO|  WARNING: Mirror volume, $VG/lv0 converted to linear due to"
	ALSO="$ALSO device failure\."
	lvm_ok lvconvert --repair --use-policies $VG/lv0
	goes_right lv0 1
	vg_is "lv0=0"
	is "daemons, after" "$(threads)" 0
	lvm_ok vgreduce --removemissing $VG
	forget_lost_disks
}

case_survives_restart()
{
	plan 17
	complaints_allowed
	repair_disks 4
	watched lv0 3 0 1 2
	lv_io lv0 64
	io_start lv0
	dies lv0 0
	repaired lv0 "$(leg 0 lv0)" "2 copies left"
	io_goes_on lv0
	io_stop lv0
	wait_for 120 "the copies to be equal" copy_over "$(dmname lv0)"
	machine_off
	machine_on
	ALSO="$_UNREADABLE"
	system_start
	wait_for 120 "the copies to be equal" copy_over "$(dmname lv0)"
	io_right lv0
	copies_right lv0 2
	vg_is "lv0=1+2/3"
	table_is lv0 mirror
	watching 1
}

cases first_leg second_leg log_moves log_has_no_place three_legs leg_and_log \
    only_that_volume only_complete_copy unfinished_copy_dies \
    log_dies_while_copying not_watched survives_restart
