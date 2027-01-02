#!/bin/sh
# run.sh: the tests, and a verdict that can be trusted.
#
#	run.sh [-n] [-r rounds] [name]...
#
# Without names it runs all of them but t_power, which takes the machine down.
# They need root, vnd0 to vnd3, no ccd, and a machine that nobody else uses; it takes
# some hours.  With -n nothing is run: it only shows whether the plans of the
# tests add up.
#
# A defect that needs bad luck may not show the first time.  With -r everything is
# run that many times, one round after the other, and a test has passed only if it
# did so in every round.  Each round has logs of its own, and of a test that failed
# all its files are kept in run/kept, but for the disks.
#
# Two of them run at the same time: one of those with the driver in a rump
# server, which share nothing, and one of the others, as there is only one kernel.
# For more than that take several machines, and give each of them some names.
#
# A test has passed if it ended in time, with status 0, with nothing on its
# standard error, and with all its cases listed as ok.  Its last line has to be a
# PASS with its own name, with the number of cases that are in its file, and with
# the sum of the checks they have made.  Before all that, selftest.sh and
# mutants.sh have to show that a test fails when it should; that is not done again
# as long as neither the tests nor the kernel have changed.
#
# What was tested is in run/sources: a checksum for each source file.

set -u

# Name, and minutes until it has to be over.  The part after the dot is where the
# driver runs.  Every test in this directory has to be here.
ALL="
t_suspend.rump		20
t_mirror.rump		60
t_bitmap.rump		30
t_event.rump		20
t_hold.rump		30
t_fail.rump		60
t_crash.rump		90
t_suspend.kernel	20
t_mirror.kernel		60
t_bitmap.kernel		30
t_event.kernel		20
t_hold.kernel		30
t_crash.kernel		120
t_fail.kernel		60
t_refusing.kernel	30
t_size.kernel		60
t_plain			30
t_lifecycle		60
t_pvmove		90
t_lvconvert		120
t_stale			60
t_replace		60
t_boot			60
t_lvm_crash		120
t_daemon		30
t_repair		60
"
BY_HAND=t_power

LIB=${LIB:-$(cd "$(dirname "$0")" && pwd)}
export WORK="${WORK:-/var/tmp/dm-mirror}"
LOGS=$WORK/run
DRY=
ROUNDS=1

die()
{
	echo "FAIL: $*"
	exit 1
}

# Every file is known, and every name has a file.
list_is_complete()
{
	local here listed

	here=$(cd "$LIB" && ls t_*.sh | sed 's/\.sh$//' | sort)
	listed=$({ echo "$ALL" | awk 'NF == 2 { print $1 }' |
	    sed 's/\..*//'; echo "$BY_HAND"; } | sort -u)
	[ -n "$here" ] && [ "$here" = "$listed" ]
}

minutes()
{
	echo "$ALL" | awk -v n="$1" '$1 == n { print $2 }'
}

# run <name> <minutes> <command>...: leaves its status in STATUS.
run()
{
	local log="$LOGS/$1.log" pid="$LOGS/$1.pid" minutes="$2"

	shift 2
	"$LOGS/limit" -p "$pid" $((minutes * 60)) "$@" </dev/null >"$log" \
	    2>"$log.err" 9>&9
	STATUS=$?
	rm -f "$pid"
}

# What is wrong with the test that has just ended?  Prints nothing if it passed.
verdict()
{
	local name="$1" log="$2" cases="$3" sum last

	sum=$(awk '$1 == "ok" { gsub(/[^0-9]/, "", $3); n++; sum += $3 }
	    END { print n + 0, sum + 0 }' "$log")
	last=$(tail -1 "$log")
	if [ "$STATUS" = 124 ]; then
		echo "it takes too long"
	elif [ -s "$log.err" ]; then
		echo "it complains: $(head -1 "$log.err")"
	elif grep -q '^FAIL' "$log"; then
		grep '^FAIL' "$log" | head -1 | sed 's/^FAIL *//'
	elif [ "$STATUS" != 0 ]; then
		echo "status $STATUS: $last"
	elif [ "${sum% *}" != "$cases" ]; then
		echo "${sum% *} cases are ok, but it has $cases"
	elif [ "$last" != "PASS $name: $cases cases, ${sum#* } checks" ]; then
		echo "no verdict: $last"
	fi
}

# The same with -n.
dry_verdict()
{
	local name="$1" log="$2" cases="$3" last

	last=$(tail -1 "$log")
	case $STATUS$last in
	"3DRY $name: $cases cases, "*" checks, nothing was tested")
		[ ! -s "$log.err" ] || head -1 "$log.err" ;;
	*)
		echo "status $STATUS: $(grep '^FAIL' "$log" | head -1)" ;;
	esac
}

# keep <name> <round>: what a test has left, as the next round begins with nothing.
keep()
{
	local to="$LOGS/kept/$1.$2"

	[ -d "$WORK/$1" ] || return
	mkdir -p "$to" &&
	    (cd "$WORK/$1" && find . -type f -size -20480 |
	    cpio -pdm "$to" 2>/dev/null) ||
		echo "cannot keep all files of $1, round $2"
}

# test_one <name> [<round>]: leaves a line in its result, "pass" or "FAIL" or
# "dry".
test_one()
{
	local name="$1" round="${2:-}" file on cases log why start took

	file=$LIB/${name%%.*}.sh
	on=${name#"${name%%.*}"}
	on=${on#.}
	cases=$(grep -c '^case_' "$file")
	log=$LOGS/$name${round:+.$round}.log
	start=$(date +%s)
	run "$name${round:+.$round}" "$(minutes "$name")" env ${on:+"ON=$on"} \
	    ${DRY:+"DRY=$DRY"} sh "$file"
	took=$((($(date +%s) - start + 59) / 60))
	if [ -e "$LOGS/stop" ]; then
		why="interrupted"
	elif [ -n "$DRY" ]; then
		why=$(dry_verdict "$name" "$log" "$cases")
	else
		why=$(verdict "$name" "$log" "$cases")
	fi
	if [ -n "$why" ]; then
		printf 'FAIL  %-18s %s\n' "$name" "$why; see $log"
		[ -z "$round" ] || keep "$name" "$round" >&2
	elif [ -n "$DRY" ]; then
		printf 'dry   %-18s %s\n' "$name" "$(tail -1 "$log")"
	else
		printf 'pass  %-18s %s, %s min\n' "$name" \
		    "$(tail -1 "$log" | sed 's/.*: //')" "$took"
	fi | tee -a "$LOGS/$name.result"
}

# lane <rump or kernel>: the tests of this kind, one after the other.
lane()
{
	local round=1

	while [ $round -le $ROUNDS ]; do
		one_round "$1" $round
		round=$((round + 1))
	done
}

one_round()
{
	local kind="$1" round="$2" name

	[ $ROUNDS -gt 1 ] || round=
	for name in $NAMES; do
		[ ! -e "$LOGS/stop" ] || return
		case $name in
		*.rump) [ "$kind" = rump ] || continue ;;
		*) [ "$kind" = kernel ] || continue ;;
		esac
		if [ -z "$DRY" ]; then
			test_one "$name" $round
		else
			DRY=1 test_one "$name"
			DRY=2 test_one "$name"
		fi
	done
}

# Both of them have to pass before a test can be trusted.
trust()
{
	local name log

	for name in selftest mutants; do
		log=$LOGS/$name.log
		run $name 90 sh "$LIB/$name.sh"
		if [ "$STATUS" != 0 ] || [ -s "$log.err" ] || ! tail -1 "$log" |
		    grep -Eqx "PASS $name: [1-9][0-9]* (check|mistake)s"; then
			echo "$name.sh" >"$LOGS/doubt"
			return
		fi
		tail -1 "$log"
	done
	tests >"$LOGS/trusted"
}

# What a result of the two depends on.
tests()
{
	(cd "$LIB" && cksum *.sh *.c && uname -rvm)
}

# together <function and its argument>...: run them at the same time until all
# have ended.  After a Ctrl-C no other test begins, and those under way get it
# too, but only once, as they have to clean up after that.
together()
{
	local job jobs= what f

	for what; do
		(trap '' HUP INT TERM; $what) &
		jobs="$jobs $!"
	done
	for job in $jobs; do
		while kill -0 $job 2>/dev/null; do
			[ -e "$LOGS/stop" ] || {
				wait $job
				continue
			}
			for f in "$LOGS"/*.pid; do
				[ -s "$f" ] || continue
				kill -INT -- "-$(cat "$f")" 2>/dev/null
				rm -f "$f"
			done
			sleep 1
		done
	done
	[ ! -e "$LOGS/stop" ] || die "interrupted"
}

while getopts nr: option; do
	case $option in
	n) DRY=1 ;;
	r) ROUNDS=$OPTARG ;;
	*) die "run.sh [-n] [-r rounds] [name]..." ;;
	esac
done
shift $((OPTIND - 1))
case $ROUNDS in
''|*[!0-9]*|0*) die "not a number of rounds: '$ROUNDS'" ;;
esac
list_is_complete || die "the list of tests is not complete"
all=$(echo "$ALL" | awk 'NF == 2 { print $1 }')
[ $# -gt 0 ] || set -- $all
for name; do
	[ -n "$(minutes "$name")" ] || die "no such test: $name"
done
NAMES=$(printf '%s\n' "$@" | awk '!seen[$0]++')

mkdir -p "$LOGS" || die "cannot make $LOGS"
exec 9>>"$LOGS/lock"
flock -w 5 9 9>&9 || die "run.sh is running already in $WORK, or a test it has \
started; another WORK is another place"
rm -f "$LOGS"/*.result "$LOGS"/*.pid "$LOGS/stop" "$LOGS/doubt"
rm -rf "${LOGS:?}/kept"
cc -std=gnu11 -O2 -Wall -Wextra -Werror -o "$LOGS/limit" "$LIB/limit.c" ||
    die "cannot build limit"
trap ': >"$LOGS/stop"' HUP INT TERM

if [ -z "$DRY" ]; then
	(. "$LIB/driver.sh" && sources) >"$LOGS/sources" 2>"$LOGS/sources.err"
	[ -s "$LOGS/sources" ] && [ ! -s "$LOGS/sources.err" ] ||
	    die "cannot tell what is tested: $(head -1 "$LOGS/sources.err")"
	echo "sources: $(cksum <"$LOGS/sources"), see $LOGS/sources"
	if [ "$(tests)" = "$(cat "$LOGS/trusted" 2>/dev/null)" ]; then
		echo "selftest and mutants: passed before, with the same tests"
	else
		rm -f "$LOGS/trusted"
		together trust
		[ "$(tests)" = "$(cat "$LOGS/trusted" 2>/dev/null)" ] ||
		    die "$(cat "$LOGS/doubt") has not passed, so no test can" \
		    "be trusted; see $LOGS"
	fi
fi
together "lane kernel" "lane rump"

# Whatever has left no result did not pass.
want=pass times=$ROUNDS
[ -z "$DRY" ] || { want=dry times=$((2 * ROUNDS)); }
BAD=
for name in $NAMES; do
	[ "$(cut -d ' ' -f 1 "$LOGS/$name.result" 2>/dev/null)" = \
	    "$(yes $want | head -$times)" ] || BAD="$BAD $name"
done
[ -z "$BAD" ] || die "$BAD"
if [ -n "$DRY" ]; then
	echo "DRY: nothing was tested"
	exit 3
fi
NOT_RUN=
for name in $all; do
	[ -s "$LOGS/$name.result" ] || NOT_RUN="$NOT_RUN $name"
done
echo "NOT RUN:$NOT_RUN $BY_HAND, which takes the machine down"
(. "$LIB/driver.sh" && module_has_assertions) ||
    echo "NOTE: the module was built without DIAGNOSTIC, so it checks less"
n=$(echo "$NAMES" | wc -l | tr -d ' ')
often=
[ $ROUNDS = 1 ] || often=" $ROUNDS times"
[ -z "$NOT_RUN" ] || {
	echo "PARTIAL: only $n tests were run, and passed$often"
	exit 3
}
echo "PASS: all $n tests$often"
