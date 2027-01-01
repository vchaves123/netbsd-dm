#!/bin/sh
# mutants.sh: do the tests find what they are there for?  The program fakedm does
# what the driver has to do, in the simplest way, so they have to pass with it.
# It can also make one of these mistakes, and then the case next to it has to
# fail, for the reason that is given.  Every mistake that fakedm knows is in this
# list, and so is every case of these tests: there is none that cannot fail.
#
# Nothing here uses the driver, and it needs no root.  It runs one test for each
# processor at the same time, and with four of them it takes about 20 minutes.

set -u

TESTS="t_suspend t_mirror t_bitmap t_crash t_size t_fail t_refusing t_event t_hold"
LIST="
suspend_leaks		t_suspend requests_wait	reads and writes done after 3 s
never_wakes		t_suspend requests_wait	waited in vain for reads
drops_waiting		t_suspend requests_wait	stale
drops_waiting		t_suspend new_table_takes_over	stale
old_table		t_suspend new_table_takes_over	stale
removes_in_use		t_suspend in_use_not_removed	should have been refused
no_checks		t_suspend bad_table	should have been refused
refused_empties		t_suspend bad_table_after_good	table: ''
adds_start		t_suspend many_tables	wrong: sector
no_answer		t_suspend many_tables_with_questions	no answer
counts_suspends		t_suspend twice	state: 'L-sw'
early_complete		t_mirror move	wrong: sector|copied too fast
copy_race		t_mirror copies_are_equal	the copy on|stale
copies_suspended	t_mirror suspended_copy	state after 2 s
forgets_the_copy	t_mirror table_again_while_copying	wrong: sector
ignores_log		t_mirror log_remembers	state of the volume made again
trusts_half_a_copy	t_mirror log_remembers_half_a_copy	over too soon
two_only		t_mirror three_copies	/disk2|lost, holds zeros
one_leg			t_mirror without_copy	/disk1 .*stale|lost, holds zeros
past_end		t_mirror odd_sizes	/after1.model
skips_last		t_mirror odd_sizes	lost, holds zeros|holds none of our data
half_request		t_mirror odd_sizes	stale
no_checks		t_mirror bad_tables	should have been refused
own_place		t_bitmap new_one_of_lvm	what differs
wrong_sense		t_bitmap new_one_of_lvm	holds none of our data|what differs
highest_first		t_bitmap new_one_of_lvm	what differs
wrong_sense		t_bitmap without_first_copy	were not copied: 'none'
highest_first		t_bitmap half_a_copy	were not copied
own_place		t_bitmap after_a_write	were not copied: 'none'
ignores_log		t_bitmap after_a_write	were not copied: 'none'
any_number		t_bitmap larger_volume	were not copied
any_magic		t_bitmap something_else	were not copied
no_old_version		t_bitmap old_version	waited in vain
any_version		t_bitmap newer_version	waited in vain
clears_rest		t_bitmap rest_is_kept	what differs
log_late		t_bitmap marks	differ without a mark
never_cleans		t_bitmap marks	what differs
log_late		t_crash log_on_disk	holds write
cleans_early		t_crash log_on_disk	holds write|stale
never_cleans		t_crash log_on_disk	regions not copied again
logs_first_only		t_crash log_on_disk	holds write|stale
mixed_reads		t_crash large_regions	holds write|stale
mixed_reads		t_crash log_in_memory	holds write|stale
core_is_clean		t_crash log_in_memory	holds write|stale
trusts_half_a_copy	t_crash first_copy_log_on_disk	none of our data|stale|holds write
core_is_clean		t_crash first_copy_log_in_memory	copied too fast
early_complete		t_crash after_a_move	wrong: sector
short_log		t_size many_regions	state of the volume made again
cut32			t_size far_away	/disk0 .*lost
cut32			t_size large_volume	wrong: sector
silent			t_fail first_copy_dies	the kernel did not say
looks_incomplete	t_fail first_copy_dies	waited in vain for repair
fails_without_need	t_fail second_copy_dies	write error
claims_health		t_fail second_copy_dies	waited in vain for repair
hides_write_errors	t_fail second_copy_dies	waited in vain for repair
hides_write_errors	t_fail second_copy_dies_log_in_memory	waited in vain for repair
no_second_try		t_fail first_copy_dies_log_in_memory	read error
looks_incomplete	t_fail two_of_three_die	waited in vain for repair
needs_log		t_fail log_dies	write error
drops_without_log	t_fail log_dies_before_a_crash	stale|lost|wrong: sector|after the crash: .3.
acks_on_one_leg		t_fail first_copy_dies_before_it_is_recorded	stale
fails_without_need	t_fail log_and_first_copy_die	write error
looks_incomplete	t_fail first_copy_and_log_die	waited in vain for repair
claims_health		t_fail second_copy_and_log_die	waited in vain for repair
fails_without_need	t_fail both_copies_die	write errors
fails_without_need	t_fail all_disks_die	write errors
acks_on_one_leg		t_fail log_and_first_copy_then_the_power	stale|lost
acks_on_one_leg		t_fail first_copy_and_log_then_the_power	stale|lost
acks_on_one_leg		t_fail second_copy_and_log_then_the_power	stale|lost
acks_on_one_leg		t_fail both_copies_then_the_power	stale|lost
acks_on_one_leg		t_fail all_disks_then_the_power	stale|lost
looks_complete		t_fail new_copy_dies_during_the_first_copy	the copy was over
looks_complete		t_fail source_dies_during_the_first_copy	waited in vain for repair
no_second_try		t_fail bad_sector_on_the_first_copy	read error
hides_errors		t_fail bad_sector_on_the_second_copy	wrong: sector
bad_copy_passes		t_fail bad_sector_on_the_source	over too soon|wrong: sector
mixed_reads		t_fail bad_sector_after_a_crash	wrong: sector|stale|holds write
hides_write_errors	t_refusing log_on_disk	wrong: sector
acks_first_dead		t_refusing log_in_memory	wrong: sector|read error at
hides_write_errors	t_refusing new_copy	waited in vain for v to be 'AD A'
returns_at_once		t_event waits		w does not wait
event_too_early		t_event second_copy_dies	what w saw: '[0-9]+ [0-9]+ AA A'
no_wakeup		t_event second_copy_dies	waited in vain for w to be woken
no_event		t_event log_dies	waited in vain for w to be woken
no_wakeup		t_event copy_finished	waited in vain for w to be woken
no_event		t_event was_earlier	' hangs
wakes_one		t_event two_waiters	waited in vain for w[12] to be woken
returns_at_once		t_event two_events	w1 does not wait
removal_hangs		t_event removed		waited in vain for the volume to be removed
removal_hangs		t_event interrupted	waited in vain for the volume to be removed
no_wakeup		t_event new_table	waited in vain for w to be woken
silent_stop		t_event copy_stops	waited in vain for w to be woken
nameless		t_event name_by_uuid	name that info gives: .., not .v.
nameless		t_event new_name_by_uuid	name that info gives: .., not .w.
holds_reads		t_hold log_dies		hangs
held_blocks_suspend	t_hold another_log	suspend v' hangs
fails_held		t_hold another_log	write error
held_blocks_suspend	t_hold no_log		suspend v' hangs
fails_held		t_hold one_leg_left	write error
leaks_held		t_hold same_table	writes done after
drops_held		t_hold crosses_targets	sector [0-9]+ lost|none of our data
redoes_on_old_table	t_hold crosses_targets	sector [0-9]+ lost
redoes_only_the_piece	t_hold crosses_targets	sector [0-9]+ lost
holds_unasked		t_hold without_the_word	hangs
hides_block		t_hold table_is_told	table: '
held_blocks_suspend	t_hold in_use_not_removed	suspend v' hangs
held_blocks_suspend	t_hold waiter_repairs	waited in vain for the volume to be repaired
leg_before_mark		t_hold power_cut	holds write [0-9]+
stays_suspended		t_hold suspend_interrupted	the volume not to be suspended
forgets_returned	t_hold comes_back_late	the suspend did not wait
looks_incomplete	t_hold first_copy_dies	regions of v that are equal
holds_first_only	t_hold second_copy_dies	waited in vain for the writes to stop
holds_second_only	t_hold old_table_again	waited in vain for the writes to stop
acks_on_one_leg		t_hold old_disk_after_power	waited in vain for the writes to stop
reads_torn		t_hold torn_read	z was read, not held
torn_read_fails		t_hold torn_read	read error|ended with status
reads_torn		t_hold torn_then_power	z was read, not held
copies_while_held	t_hold copy_is_held	says that all [0-9]+ regions are equal|over too soon
fails_without_need	t_hold both_die	write errors
ignores_log		t_hold three_legs	sectors that only a full copy would change
acks_first_dead		t_hold first_copy_without_the_word	should have been refused
"

LIB=$(cd "$(dirname "$0")" && pwd)
export LIB PATH="$PATH:/sbin:/usr/sbin"
W=${WORK:-/var/tmp/dm-mirror}/mutants
JOBS=${JOBS:-$(sysctl -n hw.ncpuonline)}

die()
{
	echo "FAIL mutants: $*"
	exit 1
}

# Where the disks of this test are, which are files.  Memory is faster, but it
# cannot hold the ones of t_size, although nearly all of them are holes.
place()
{
	case $2 in
	t_size) echo "$W/$1" ;;
	*) echo "$FAST/$1" ;;
	esac
}

# Both lists have to have the same lines.
same_list()
{
	[ -n "$2" ] && [ "$2" = "$3" ] || die "not every $1 is in the list"
}

# passes <number> <test>: with a driver that makes no mistake.
passes()
{
	local last

	env ON=fake WORK="$(place "$1" "$2")" sh "$LIB/$2.sh" >"$W/$1.out" \
	    2>&1 </dev/null
	last=$(tail -1 "$W/$1.out")
	case $last in
	"PASS $2.fake: "*) echo "passed  $last" ;;
	*) echo "WRONG   $2 has to pass: $(grep '^FAIL' "$W/$1.out" |
	    head -1)" ;;
	esac
}

# finds <number> <mistake> <test> <case> <reason>
finds()
{
	local got

	env ON=fake MISTAKE="$2" ONLY="$4" WORK="$(place "$1" "$3")" \
	    sh "$LIB/$3.sh" >"$W/$1.out" 2>&1 </dev/null
	got=$(grep "^FAIL  $4 (" "$W/$1.out" | head -1)
	if [ -z "$got" ]; then
		echo "MISSED  $2 by $3 $4: $(tail -1 "$W/$1.out")"
	elif ! printf '%s\n' "$got" | grep -Eq -e "$5"; then
		echo "WRONG   $2 by $3 $4, not for \"$5\": $got"
	else
		echo "found   $2 by $3 $4: $(printf '%s\n' "$got" |
		    grep -Eo -e "$5" | head -1)"
	fi
}

# Take what nobody else has taken yet.  Each line gets one try, so the mark that
# it was taken stays there.
worker()
{
	local n mistake test name why

	while read -r n mistake test name why; do
		mkdir "$W/$n.taken" 2>/dev/null || continue
		if [ "$mistake" = none ]; then
			passes "$n" "$test"
		else
			finds "$n" "$mistake" "$test" "$name" "$why"
		fi >"$W/$n.result"
		rm -rf "${W:?}/$n" "${FAST:?}/$n"
	done <"$W/list"
}

same_list mistake "$(grep -o 'WRONG("[a-z0-9_]*")' "$LIB/fakedm.c" |
    cut -d '"' -f 2 | sort -u)" \
    "$(echo "$LIST" | awk 'NF { print $1 }' | sort -u)"
same_list case "$(for t in $TESTS; do
	sed -n "s/^case_\\([a-z0-9_]*\\)().*/$t \\1/p" "$LIB/$t.sh"
done | sort -u)" \
    "$(echo "$LIST" | awk 'NF { print $2, $3 }' | sort -u)"

mkdir -p "$W" || die "cannot make $W"
exec 9>>"$W.lock"
flock -w 5 9 9>&9 || die "running already in $W"
rm -rf "$W"
mkdir "$W" || die "cannot make $W"
{ [ -n "${ONLY_MISTAKES:-}" ] || for t in $TESTS; do echo "none $t"; done
echo "$LIST" | grep .; } | awk '{ print NR, $0 }' >"$W/list"
workers=
FAST=$W
TMP=$(mktemp -d /tmp/dm-mutants.XXXXXX) || die "cannot use /tmp"
trap 'rm -rf "$TMP"' EXIT
trap 'kill $workers 2>/dev/null; exit 1' HUP INT TERM
[ "$(df -k "$TMP" | awk 'NR == 2 { print $4 }')" -le $((JOBS * 700000)) ] ||
    FAST=$TMP
i=0
while [ $i -lt "$JOBS" ]; do
	worker &
	workers="$workers $!"
	i=$((i + 1))
done
wait

n=0
while read -r i rest; do
	cat "$W/$i.result" 2>/dev/null || echo "WRONG   nothing about $rest"
done <"$W/list" >"$W/results"
cat "$W/results"
all=$(($(wc -l <"$W/list")))
good=$(grep -c '^found ' "$W/results")
passed=$(grep -c '^passed ' "$W/results")
[ $((good + passed)) -eq $all ] || die "$((all - good - passed)) of $all"
[ -z "${ONLY_MISTAKES:-}" ] || { echo "PARTIAL mutants"; exit 3; }
echo "PASS mutants: $good mistakes"
