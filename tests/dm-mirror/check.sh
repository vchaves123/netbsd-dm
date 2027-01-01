# check.sh: what all tests in this directory stand on.  Sourced, not run.
#
# A PASS has to mean that everything was looked at.  So a case fails unless it
# proves the contrary:
#
#   - it has to reach its end, having made exactly the checks it planned;
#   - "fail" counts wherever it is called, even in a pipeline, in $(...) or in
#     the background;
#   - a command has to end in time, with the status it should have, and to say
#     nothing but what was expected of it; any other output of the case, such
#     as a complaint of the shell, fails it as well;
#   - so does a message of the kernel that was not expected;
#   - and so does anything that is left behind.
#
# A test defines functions case_NAME and ends with "cases NAME ...".  Each case
# runs in a subshell of its own, so that one failure does not hide another.
# Everything about it stays in the directory $C.
#
# The environment of a test (rumpenv.sh, kernelenv.sh, lvmenv.sh) defines
#
#	env_check	once, before all cases: can we work here?
#	env_begin	first thing in every case
#	env_finish	last thing in every case: take the disks away, in order
#	env_left	print what is still there after that
#	env_end		take everything down by force, after a failure
#	kernel_mark	remember where the messages of the kernel are now
#	kernel_new	print the messages since then, without their times
#	via device	print what a program needs in front to use this device
#
# With DRY=1 nothing is run and nothing is checked.  It shows which commands a
# test would run, and whether its plans add up; it never says PASS.  DRY=2 is
# the same with every command of "either" refused.  With ONLY="name ..." only
# these cases are run, and that is no PASS either.

set -u

LIB=${LIB:-$(cd "$(dirname "$0")" && pwd)}
TEST=$(basename "$0" .sh)${ON:+.$ON}
DRY=${DRY:-}
WORK=${WORK:-/var/tmp/dm-mirror}${DRY:+/dry}
T=$WORK/$TEST
export LC_ALL=C
export PATH="$T/bin:$PATH:/sbin:/usr/sbin"

# What no command may ever say.
NEVER='[Ii]nternal error|[Aa]ssertion|core dumped|[Ss]egmentation|[Pp]anic'
NEVER="$NEVER|Manual cleanup"

. "$LIB/io.sh"

#
# Results.
#

# There is no point in going on, not even with the next case.
die()
{
	echo "FAIL $TEST: $*"
	exit 1
}

note()
{
	printf '%s\n' "$*" >>"$C/log"
}

# Something to print next to the result, such as how far a copy had got.
evidence()
{
	printf '%s\n' "$*" >>"$C/evidence"
}

# All of it on one line, which is what a reason or a check has to be.
one_line()
{
	printf '%s' "$*" | tr -s '\n\t' '  '
	echo
}

# This case has failed, whatever comes after it.
fail()
{
	one_line "$*" >>"$C/failed"
	exit 1
}

# Has it failed already, in some subshell?
alive()
{
	[ ! -s "$C/failed" ] || exit 1
}

# How many checks are to come.
plan()
{
	alive
	[ ! -e "$C/plan" ] || fail "planned twice"
	echo "$(($1))" >"$C/plan"
}

# So many more are to come, as luck was needed and there was none yet.
plan_more()
{
	alive
	[ -s "$C/plan" ] || fail "there is no plan yet"
	note "$1 more checks"
	echo "$(($(cat "$C/plan") + $1))" >"$C/plan.new"
	mv "$C/plan.new" "$C/plan"
}

# One of them was made, and it went well.
ok()
{
	alive
	one_line "$*" >>"$C/checks"
	note "ok: $*"
}

# is <what> <got> <wanted>
is()
{
	alive
	[ $# -eq 3 ] || fail "wrong use of is: $*"
	if [ -z "$DRY" ]; then
		[ -n "$3" ] || fail "$1: there is nothing to compare with"
		[ "$2" = "$3" ] || fail "$1: '$2', not '$3'"
	fi
	ok "$1: $2"
}

# like <what> <got> <pattern of the shell>
like()
{
	alive
	[ $# -eq 3 ] || fail "wrong use of like: $*"
	case $2 in
	$3) ;;
	*) [ -n "$DRY" ] || fail "$1: '$2', not '$3'" ;;
	esac
	ok "$1: $2"
}

# one_of <what> <got> <wanted>...
one_of()
{
	local what="$1" got="$2" wanted

	alive
	[ $# -ge 3 ] || fail "wrong use of one_of: $*"
	shift 2
	for wanted; do
		if [ -n "$DRY" ] || { [ -n "$got" ] && [ "$got" = "$wanted" ]; }
		then
			ok "$what: $got"
			return
		fi
	done
	fail "$what: '$got', not$(printf " '%s'" "$@")"
}

# at_least <what> <got> <wanted>
at_least()
{
	alive
	[ $# -eq 3 ] || fail "wrong use of at_least: $*"
	if [ -z "$DRY" ]; then
		[ "$2" -ge "$3" ] 2>/dev/null || fail "$1: '$2', not $3 or more"
	fi
	ok "$1: $2"
}

#
# Commands.  They all take these options, before the command:
#
#	-i file		its standard input, instead of /dev/null
#	-o expression	what it may say: every line has to match all of it
#	-t seconds	how long it may take, 60 if not given
#	-w expression	why it has to refuse, if it does: one line has to match
#			all of it
#	-x expression	noise, to be removed from what it says
#
# Every command that touches a device has to be run by one of these, as it may
# never return.
#

_first_words()
{
	cat "$C/err" "$C/out" | grep . | head -1
}

# What goes for every command, whatever is expected of it.
_look()
{
	sed 's/^/	/' "$C/out" "$C/err" >>"$C/log"
	note "	status $RC"
	case $RC in
	124)
		fail "'$CMD' hangs" ;;
	126|127)
		fail "'$CMD' cannot be run: $(_first_words)" ;;
	132|134|136|138|139)
		fail "'$CMD' crashed with status $RC" ;;
	esac
	if grep -Eq -e "$NEVER" "$C/out" "$C/err"; then
		fail "'$CMD' said: $(grep -Eh -e "$NEVER" "$C/out" "$C/err" |
		    head -1)"
	fi
}

# The command itself, without what is only there to get at the driver.
_words()
{
	while :; do
		case $1 in
		env|[A-Z]*=*) shift ;;
		*) break ;;
		esac
	done
	one_line "$*"
}

# Runs it, and leaves its status in RC, what it said in $C/out and $C/err, what
# it may say in SAY, and why it may refuse in WHY.
_try()
{
	local limit=60 input=/dev/null noise= f

	alive
	SAY= WHY=
	while :; do
		case $1 in
		-i) input=$2 ;;
		-o) SAY=$2 ;;
		-t) limit=$2 ;;
		-w) WHY=$2 ;;
		-x) noise=$2 ;;
		*) break ;;
		esac
		shift 2
	done
	CMD=$(_words "$@")
	RC=0
	note "+ $CMD"
	if [ -n "$DRY" ]; then
		: >"$C/out"
		: >"$C/err"
		return
	fi
	limit "$limit" "$@" <"$input" >"$C/out" 2>"$C/err" || RC=$?
	if [ -n "$noise" ]; then
		for f in "$C/out" "$C/err"; do
			sed "s/$noise//g" "$f" >"$f.tmp"
			mv "$f.tmp" "$f"
		done
	fi
	_look
}

_worked()
{
	[ $RC -eq 0 ] ||
	    fail "'$CMD' ended with status $RC: $(_first_words)"
}

# Is every line in these files one that it may say?  Empty lines do not matter.
_expected()
{
	local lines status=0

	# No pipeline here: it would hide the status of a bad expression.
	lines=$(cd "$C" && grep -Evxh -e "$SAY" -e "[[:space:]]*" "$@") ||
	    status=$?
	case $status in
	0) fail "'$CMD' said: $(printf '%s\n' "$lines" | head -1)" ;;
	1) ;;
	*) fail "bad expression: $SAY" ;;
	esac
}

# It has to work, and to say nothing else.
cmd()
{
	_try "$@"
	_worked
	_expected out err
}

# The same, but the caller looks at what it says: $(out command).
out()
{
	_try "$@"
	if [ -n "$DRY" ]; then
		echo 0
		return
	fi
	_worked
	_expected err
	cat "$C/out"
}

_has_refused()
{
	[ $RC -lt 128 ] || fail "'$CMD' was ended by signal $((RC - 128))"
	grep -q . "$C/out" "$C/err" ||
	    fail "'$CMD' failed with status $RC, but does not say why"
	[ -z "$WHY" ] || grep -Eqx -e "$WHY" "$C/out" "$C/err" ||
	    fail "'$CMD' is refused, but not because of '$WHY': $(_first_words)"
}

_refused()
{
	_try "$@"
	[ -z "$DRY" ] || return 0
	[ $RC -ne 0 ] || fail "'$CMD' should have been refused"
	_has_refused
}

# It has to say no, and why.  (ok)
refused()
{
	_refused "$@"
	ok "'$CMD' is refused"
}

# Both will do, but if it says that it worked, then it did.  See RC.
either()
{
	_try "$@"
	[ -z "$DRY" ] || { RC=$((DRY - 1)); return 0; }
	if [ $RC -eq 0 ]; then
		_expected out err
	else
		_has_refused
	fi
}

# start <name> [option]... <command>: in the background, until "finish <name>".
start()
{
	local name="$1" limit=3600 say=

	alive
	shift
	while :; do
		case $1 in
		-o) say=$2 ;;
		-t) limit=$2 ;;
		*) break ;;
		esac
		shift 2
	done
	[ ! -e "$C/$name.job" ] || fail "$name was started already"
	CMD=$(_words "$@")
	note "+ $CMD &"
	printf '%s\n' "$say" >"$C/$name.say"
	printf '%s\n' "$CMD" >"$C/$name.cmd"
	rm -f "$C/$name.pid"
	if [ -n "$DRY" ]; then
		echo 0 >"$C/$name.job"
		return
	fi
	limit -p "$C/$name.pid" "$limit" "$@" </dev/null >"$C/$name.out" \
	    2>"$C/$name.err" 9>&9 &
	echo $! >"$C/$name.job"
}

running()
{
	kill -0 "$(cat "$C/$1.job")" 2>/dev/null
}

# interrupt <name> <signal>: as if from the terminal it was started on.
interrupt()
{
	alive
	note "+ kill -$2 $1"
	[ -z "$DRY" ] || return 0
	kill "-$2" -- "-$(cat "$C/$1.pid")" ||
	    fail "$1 was over before the signal $2"
}

# Whatever its status is; see RC.
finish_any()
{
	local job

	alive
	job=$(cat "$C/$1.job")
	rm "$C/$1.job"
	CMD=$(cat "$C/$1.cmd")
	SAY=$(cat "$C/$1.say")
	WHY=
	RC=0
	if [ -n "$DRY" ]; then
		: >"$C/out"
		: >"$C/err"
		return
	fi
	note "wait for $CMD"
	wait "$job" || RC=$?
	cp "$C/$1.out" "$C/out"
	cp "$C/$1.err" "$C/err"
	_look
}

# It has to have worked, and to have said nothing else.
finish()
{
	finish_any "$1"
	_worked
	_expected out err
}

# It has to have failed, by itself, and to have said why.  (ok)
finish_refused()
{
	finish_any "$1"
	if [ -z "$DRY" ]; then
		[ $RC -ne 0 ] || fail "'$CMD' says that it has worked"
		_has_refused
	fi
	ok "'$CMD' has given up"
}

# cut_short <name> <INT or KILL>: end it with this signal.  (ok)
cut_short()
{
	local status=130

	[ "$2" = INT ] || status=137
	interrupt "$1" "$2"
	finish_any "$1"
	is "status of '$CMD' after the signal $2" "$RC" $status
}

# The opposite of running.
over()
{
	! running "$1"
}

# wait_for <seconds> <what> <predicate> [argument]...
wait_for()
{
	local end what="$2"

	alive
	[ -z "$DRY" ] || return 0
	end=$(($(date +%s) + $1))
	shift 2
	until "$@"; do
		alive
		[ "$(date +%s)" -lt $end ] || fail "waited in vain for $what"
		sleep 0.05
	done
	alive
}

pause()
{
	note "sleep $1"
	[ -n "$DRY" ] || sleep "$1"
}

# pause_random <from> <to>: in tenths of a second.
pause_random()
{
	local n=$((RANDOM % ($2 - $1 + 1) + $1))

	pause "$((n / 10)).$((n % 10))"
}

#
# Kernel messages, as expressions that match a whole line.
#

# It may say this during this case.
kernel_may()
{
	printf '%s\n' "$1" >>"$C/may"
}

# It has to say this, at least once.
kernel_must()
{
	printf '%s\n' "$1" >>"$C/may"
	printf '%s\n' "$1" >>"$C/must"
}

# Has it said this in this case?  (predicate)
kernel_said()
{
	kernel_new >"$C/said" && grep -Eqx -e "$1" "$C/said"
}

# new_messages <before> <after>: what came to the message buffer between these
# two dumps of it.  Fails if there is nothing in common: too much has come.
new_messages()
{
	awk '
	FNR == NR { a[++n] = $0; next }
	{ b[++m] = $0 }
	# Is this what is left of that line?  The time in it does not count, as
	# dmesg shows more of its digits if it does not see where it starts.
	function rest_of(part, line) {
		if (part == line)
			return 1
		if (part ~ /^[ 0-9.]*\] ?/) {
			sub(/^[ 0-9.]*\] ?/, "", part)
			sub(/^\[ *[0-9]+\.[0-9]+\] ?/, "", line)
			return part == line
		}
		return length(part) < length(line) &&
		    substr(line, length(line) - length(part) + 1) == part
	}
	END {
		# The start of the buffer may be gone, in the middle of a line.
		for (k = 0; k < n; k++) {
			if (n - k > m || !rest_of(b[1], a[k + 1]))
				continue
			for (i = 2; i <= n - k && a[k + i] == b[i]; i++)
				;
			if (i > n - k)
				break
		}
		if (k == n)
			exit 3
		for (i = n - k + 1; i <= m; i++) {
			sub(/^\[ *[0-9]+\.[0-9]+\] ?/, "", b[i])
			print b[i]
		}
	}' "$1" "$2"
}

#
# Cases.
#

processes_left()
{
	pgrep -lf -- "$C/"
}

what_is_left()
{
	{ env_left; processes_left; } 2>&1
}

end_processes()
{
	local f n=0

	while [ $n -lt 50 ] && processes_left >/dev/null; do
		for f in "$C"/*.pid; do
			[ ! -s "$f" ] || kill -9 -- "-$(cat "$f")"
		done 2>/dev/null
		sleep 0.1
		n=$((n + 1))
	done
}

# Prints PASS, if really nothing is wrong, or what is.  Every condition is
# written so that an error in evaluating it does not lead to PASS.
judge()
{
	local lines planned pattern f

	[ ! -s "$C/failed" ] || { head -1 "$C/failed"; return; }
	[ "$1" = 0 ] || {
		echo "stopped with status $1: $(tail -1 "$C/stray")"
		return
	}
	[ "$(cat "$C/end" 2>/dev/null)" = end ] || {
		echo "did not reach its end"
		return
	}
	[ -f "$C/stray" ] && [ ! -s "$C/stray" ] || {
		echo "unexpected output: $(head -1 "$C/stray")"
		return
	}
	for f in "$C"/*.job "$C"/*.unseen; do
		[ "$f" = "$C/*.job" ] || [ "$f" = "$C/*.unseen" ] || {
			echo "nobody looked at the end of $(basename "$f")"
			return
		}
	done
	planned=$(cat "$C/plan" 2>/dev/null)
	[ "$MADE" -gt 0 ] && [ "$MADE" = "$planned" ] || {
		echo "made $MADE checks, but planned ${planned:-none}"
		return
	}
	[ -z "$DRY" ] || { echo DRY; return; }

	[ -f "$C/kernel" ] || {
		echo "messages of the kernel were lost"
		return
	}
	lines=$(grep -Evx -f "$C/may" "$C/kernel" 2>/dev/null)
	case $? in
	0)
		echo "the kernel said: $(printf '%s\n' "$lines" | head -1)"
		return ;;
	1)
		;;
	*)
		echo "bad expression for a message of the kernel"
		return ;;
	esac
	while IFS= read -r pattern; do
		grep -Eqx -e "$pattern" "$C/kernel" || {
			echo "the kernel did not say: $pattern"
			return
		}
	done <"$C/must"
	[ -f "$C/left" ] && [ ! -s "$C/left" ] || {
		echo "left behind: $(head -1 "$C/left")"
		return
	}
	echo PASS
}

# Leaves its verdict in RESULT.  Not to be called from "if", "&&" or "||", as
# the shell would ignore errors in the case then.
one_case()
{
	local status f

	C=$T/$1
	RESULT=
	mkdir "$C" || die "cannot make $C"
	for f in log checks may must; do
		: >"$C/$f" || die "cannot write to $C"
	done
	[ -n "$DRY" ] || kernel_mark ||
	    die "cannot read the messages of the kernel"
	(
		set -e
		set -o pipefail
		env_begin
		"case_$1"
		env_finish
		echo end >"$C/end"
	) >"$C/stray" 2>&1 </dev/null
	status=$?
	if [ -z "$DRY" ]; then
		what_is_left >"$C/left"
		kernel_new >"$C/kernel" 2>>"$C/log" || rm -f "$C/kernel"
	fi
	MADE=$(($(wc -l <"$C/checks")))
	RESULT=$(judge $status)
	case $RESULT in
	PASS)
		echo "ok    $1 ($MADE checks)" ;;
	DRY)
		echo "dry   $1 ($MADE checks)" ;;
	*)
		echo "FAIL  $1 ($MADE checks made): ${RESULT:-no verdict}" ;;
	esac
	[ ! -s "$C/evidence" ] || sed 's/^/      /' "$C/evidence"

	# The next case has to find a clean machine.
	if [ -z "$DRY" ] && [ "$RESULT" != PASS ]; then
		end_processes
		env_end >>"$C/log" 2>&1
		what_is_left >"$C/still"
		[ ! -s "$C/still" ] ||
		    die "cannot clean up after $1: $(head -1 "$C/still")"
	fi
}

build_tools()
{
	local cc="cc -std=gnu11 -O2 -Wall -Wextra -Werror"

	$cc -o "$T/bin/limit" "$LIB/limit.c" &&
	    $cc -o "$T/bin/iocheck" "$LIB/iocheck.c" -lpthread
}

# Different tests can run at the same time, as each of them has a directory of
# its own, but not the same one twice.  The lock lasts as long as this process,
# its subshells, and what "start" has started, since a command that has outlived
# its test is still in the way.  The shell gives such a file to a command only if
# it is told to, so there is "9>&9".  See kernelenv.sh for another lock.
alone()
{
	mkdir -p "$WORK" || die "cannot make $WORK"
	: >>"$WORK/$TEST.lock" || die "cannot write to $WORK"
	exec 9>>"$WORK/$TEST.lock"
	flock -w 5 9 9>&9 || die "$TEST is running already in $WORK"
}

# The end of every test: run these cases, give the verdict and exit.
cases()
{
	local all="$#" good=0 checks=0 bad= name

	[ "$(grep -c '^case_' "$0")" = $all ] ||
	    die "the list of cases is not complete"
	[ -z "${ONLY:-}" ] || set -- $ONLY
	alone
	rm -rf "$WORK/${TEST:?}"
	mkdir -p "$T/bin" || die "cannot make $T"
	if [ -z "$DRY" ]; then
		build_tools || die "cannot build the tools"
		env_check
	fi

	# After Ctrl-C the case fails, and is cleaned up like any other.
	trap 'STOP=1' HUP INT TERM
	for name; do
		one_case "$name"
		[ -z "${STOP:-}" ] || die "interrupted in $name"
		case $RESULT in
		PASS|DRY)
			good=$((good + 1))
			checks=$((checks + MADE)) ;;
		*)
			bad="$bad $name" ;;
		esac
	done

	if [ -n "$bad" ] || [ $good -ne $# ]; then
		echo "FAIL $TEST: $(($# - good)) of $# cases:$bad"
		exit 1
	fi
	if [ -n "$DRY" ]; then
		echo "DRY $TEST: $# cases, $checks checks, nothing was tested"
		exit 3
	fi
	if [ $# -ne $all ]; then
		echo "PARTIAL $TEST: only $# of $all cases"
		exit 3
	fi
	echo "PASS $TEST: $all cases, $checks checks"
	exit 0
}
