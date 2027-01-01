#!/bin/sh
# selftest.sh: can a PASS of the tests be trusted?  Here is what they stand on,
# in situations where it has to say no:
#
#	check.sh	something was not looked at, or not as planned
#	iocheck		wrong data, of every kind
#	limit		commands that hang
#	lvmenv.sh, dm.sh	copies, volumes and commands of lvm that are not in
#			order, and what lvm and dmsetup print
#	driver.sh	a driver that was built from other sources
#	run.sh		a test that does not say PASS, or that should not
#	mutants.sh	a test that does not find a mistake
#
# mutants.sh itself does the same for the tests.  Nothing here uses the driver or
# lvm, only files, and it needs no root.

set -u

LIB=$(cd "$(dirname "$0")" && pwd)
export LIB
PLANNED=443		# if one of them is lost, this does not pass
made=0 bad=0

# In the name of some processes, as another selftest.sh may have the same ones.
export ME="$(printf '%06d' $$)"
W=$(mktemp -d /var/tmp/dm-selftest.XXXXXX) || exit 1
trap 'rm -rf "$W"' EXIT
trap 'exit 1' HUP INT TERM

# expect <what> <got> <expression that has to match all of it>
expect()
{
	made=$((made + 1))
	[ "$(printf '%s\n' "$2" | wc -l)" -eq 1 ] &&
	    printf '%s\n' "$2" | grep -Eqx -e "$3" || {
		echo "FAIL  $1: '$2', not '$3'"
		bad=$((bad + 1))
	}
}

cc -std=gnu11 -O2 -Wall -Wextra -Werror -o "$W/limit" "$LIB/limit.c" &&
    cc -std=gnu11 -O2 -Wall -Wextra -Werror -o "$W/iocheck" \
    "$LIB/iocheck.c" -lpthread || {
	echo "FAIL selftest: cannot build the tools"
	exit 1
}

#
# Verdicts.  An environment without any device: the kernel says what is in the
# file "messages", and "junk" is what a case leaves behind.
#

cat >"$W/stub.sh" <<'END'
. "$LIB/check.sh"
build_tools() { cp "$W/limit" "$W/iocheck" "$T/bin/"; }
env_check() { [ -z "${NO_ENV:-}" ] || die "cannot work here"; }
env_begin() { :; }
env_finish() { :; }
env_end() { [ -n "${STICKY:-}" ] || rm -f "$C/junk"; }
env_left() { [ ! -e "$C/junk" ] || cat "$C/junk"; }
kernel_mark() { :; }
kernel_new() { [ ! -e "$C/lost" ] && cat "$C/log.kernel" 2>/dev/null || [ ! -e "$C/lost" ]; }
via() { :; }
says() { echo "$*" >>"$C/log.kernel"; }
END

# script <variable>...: run "$W/t_it.sh", and leave what it says in "$W/out", its
# last line in LAST and its status in STATUS.
script()
{
	env W="$W" WORK="$W/work" "$@" sh "$W/t_it.sh" >"$W/out" 2>&1 \
	    </dev/null
	STATUS=$?
	LAST=$(tail -1 "$W/out")
}

# holds <file>: another process has this lock, until lets_go.
holds()
{
	mkdir -p "${1%/*}"
	rm -f "$W/holder"
	flock "$1" sh -c "echo \$\$ >'$W/holder'; exec sleep 60" &
	while [ ! -s "$W/holder" ]; do
		sleep 0.1
	done
}

lets_go()
{
	kill "$(cat "$W/holder")"
	wait 2>/dev/null
}

STUB=stub.sh

# The body of a case is on the standard input.
one_script()
{
	{
		echo ". \"\$W/$STUB\""
		echo 'case_it()'
		echo '{'
		cat
		echo '}'
		echo 'cases it'
	} >"$W/t_it.sh"
	script
}

# fails <what> <why>: this is no PASS, and it says why.
fails()
{
	one_script
	expect "$1" "$(head -1 "$W/out")" "FAIL  it \([0-9]+ checks made\): $2"
	expect "$1, in the end" "$STATUS $LAST" "1 FAIL t_it: 1 of 1 cases: it"
}

# passes <what> <checks>
passes()
{
	one_script
	expect "$1" "$STATUS $(head -1 "$W/out")" "0 ok    it \($2 checks\)"
	expect "$1, in the end" "$LAST" "PASS t_it: 1 cases, $2 checks"
}

passes "a good case" 8 <<'END'
	plan 8
	ok one
	is two 2 2
	like three 34 "3*"
	one_of four 4 3 4
	at_least five 6 5
	cmd true
	cmd -o 'hel+o' echo hello
	is six "$(out echo 6)" 6
	refused sh -c 'echo no; exit 1'
	refused -w 'no r.*' sh -c 'echo sorry; echo no room >&2; exit 1'
END
passes "checks of several lines are one each" 2 <<'END'
	plan 2
	is lines "$(printf 'a\nb\nc')" "$(printf 'a\nb\nc')"
	ok "one
more"
END
fails "a check that was not made" "made 1 checks, but planned 2" <<'END'
	plan 2
	ok one
END
fails "a check too many" "made 2 checks, but planned 1" <<'END'
	plan 1
	ok one
	ok two
END
fails "no plan" "made 1 checks, but planned none" <<'END'
	ok one
END
fails "nothing at all" "made 0 checks, but planned 0" <<'END'
	plan 0
END
passes "a longer plan" 3 <<'END'
	plan 1
	ok one
	plan_more 2
	ok two
	ok three
END
fails "a longer plan, but no more checks" "made 1 checks, but planned 3" <<'END'
	plan 1
	ok one
	plan_more 2
END
fails "a longer plan without a plan" "there is no plan yet" <<'END'
	plan_more 2
	ok one
END
fails "a second plan" "planned twice" <<'END'
	plan 1
	ok one
	plan 1
END
fails "a loop over nothing" "made 0 checks, but planned 2" <<'END'
	plan 2
	for i in $(out true); do ok "$i"; done
END

fails "a failure in a pipeline" oops <<'END'
	plan 1
	fail oops | cat
	ok one
END
fails 'a failure in $(...)' oops <<'END'
	plan 1
	x=$(fail oops) || :
	ok one
END
fails "a failure in a condition" oops <<'END'
	plan 1
	if (fail oops); then :; fi
	ok one
END
fails "a failure in the background" oops <<'END'
	plan 1
	fail oops &
	wait $! || :
	ok one
END
fails "a failure after the last check" oops <<'END'
	plan 1
	ok one
	(fail oops) || :
END
fails "a command of the shell that fails" "stopped with status 1: " <<'END'
	plan 1
	ok one
	false
	:
END
fails "the first command of a pipeline" "stopped with status 1: " <<'END'
	plan 1
	ok one
	false | true
END
fails "an early end" "did not reach its end" <<'END'
	plan 1
	ok one
	exit 0
END
fails "a mistyped command" \
    "stopped with status 127: .*mistyped: not found" <<'END'
	plan 1
	ok one
	mistyped
END
fails "a mistyped command in a condition" \
    "unexpected output: .*mistyped: not found" <<'END'
	plan 1
	ok one
	if mistyped; then :; fi
END
fails "a mistyped variable" "stopped with status [0-9]+: .*MISTYPED.*" <<'END'
	plan 1
	ok one
	: "$MISTYPED"
END
fails "something printed" "unexpected output: hello" <<'END'
	plan 1
	ok one
	echo hello
END
fails "a complaint" "unexpected output: hello" <<'END'
	plan 1
	ok one
	echo hello >&2
END

fails "a comparison that fails" "x: '3', not '4'" <<'END'
	plan 1
	is x 3 4
END
fails "a comparison with nothing" "x: there is nothing to compare with" <<'END'
	plan 1
	is x "$(out true)" "$(out true)"
END
fails "a comparison without a value" "wrong use of is: x 3" <<'END'
	plan 1
	is x $(out true) 3
END
fails "a pattern that does not fit" "x: 'abc', not 'b\*'" <<'END'
	plan 1
	like x abc 'b*'
END
fails "none of several" "x: '', not 'a' 'b'" <<'END'
	plan 1
	one_of x "" a b
END
fails "too few" "x: '2', not 3 or more" <<'END'
	plan 1
	at_least x 2 3
END
fails "not even a number" "x: 'many', not 3 or more" <<'END'
	plan 1
	at_least x many 3
END

fails "output that nobody expects" "'echo hello' said: hello" <<'END'
	plan 1
	cmd echo hello
	ok one
END
fails "the same on the standard error" "'sh -c .*' said: hello" <<'END'
	plan 1
	cmd sh -c 'echo hello >&2'
	ok one
END
fails "more than was expected" "'echo hello world' said: hello world" <<'END'
	plan 1
	cmd -o hello echo hello world
	ok one
END
fails "one line too many" "'sh -c .*' said: world" <<'END'
	plan 1
	cmd -o hello sh -c 'echo hello; echo world'
	ok one
END
fails "an error next to the answer" "'sh -c .*' said: world" <<'END'
	plan 1
	is x "$(out sh -c 'echo hello; echo world >&2')" hello
END
fails "a command that fails" "'sh -c .*' ended with status 3: why" <<'END'
	plan 1
	cmd sh -c 'echo why; exit 3'
	ok one
END
fails "a command without an answer" "'false' ended with status 1: " <<'END'
	plan 1
	is x "$(out false)" hello
END
fails "a command that hangs" "'sleep 100' hangs" <<'END'
	plan 1
	cmd -t 1 sleep 100
	ok one
END
fails "a crash" "'sh -c kill -SEGV .*' crashed with status 139" <<'END'
	plan 1
	cmd sh -c 'kill -SEGV $$'
	ok one
END
fails "a crash instead of a refusal" "'sh -c .*' crashed with status 139" <<'END'
	plan 1
	refused sh -c 'echo no; kill -SEGV $$'
END
fails "a command that does not exist" "'mistyped' cannot be run: .*" <<'END'
	plan 1
	refused mistyped
END
fails "an internal error in what may be said" \
    "'echo Internal error: 5' said: Internal error: 5" <<'END'
	plan 1
	cmd -o '.*' echo "Internal error: 5"
	ok one
END
fails "an internal error in a refusal" "'sh -c .*' said: Internal error" <<'END'
	plan 1
	refused sh -c 'echo Internal error; exit 5'
END
fails "a bad expression" "bad expression: \(" <<'END'
	plan 1
	cmd -o '(' echo hello
	ok one
END
fails "something that should not work" "'true' should have been refused" <<'END'
	plan 1
	refused true
END
fails "a refusal without a reason" \
    "'false' failed with status 1, but does not say why" <<'END'
	plan 1
	refused false
END
fails "a refusal for another reason" \
    "'sh -c .*' is refused, but not because of 'no': no room" <<'END'
	plan 1
	refused -w no sh -c 'echo no room; exit 1'
END
fails "a command and a reason of several lines" \
    "'sh -c echo no; exit 1' ended with status 1: no" <<'END'
	plan 1
	cmd sh -c 'echo no;
	exit 1'
END
fails "a signal instead of a refusal" \
    "'sh -c .*' was ended by signal 15" <<'END'
	plan 1
	refused sh -c 'echo no; kill -TERM $$'
END
fails "either, but without a reason" \
    "'false' failed with status 1, but does not say why" <<'END'
	plan 1
	either false
	ok one
END
fails "either, but with surprises" "'echo hello' said: hello" <<'END'
	plan 1
	either echo hello
	ok one
END

passes "commands in the background" 4 <<'END'
	plan 4
	start j -o hello sh -c 'sleep 0.2; echo hello'
	finish j
	start j sh -c 'echo no; exit 1'
	finish_refused j
	start j sleep 100
	pause 0.3
	cut_short j INT
	start j sleep 100
	pause 0.3
	cut_short j KILL
	wait_for 2 "a second" sleep 0.1
	ok one
END
fails "a job that nobody waits for" "nobody looked at the end of j.job" <<'END'
	plan 1
	start j true
	ok one
END
fails "a job that fails" "'false' ended with status 1: " <<'END'
	plan 1
	start j false
	finish j
	ok one
END
fails "a job that says something" "'echo hello' said: hello" <<'END'
	plan 1
	start j echo hello
	finish j
	ok one
END
fails "a job that should fail" "'true' says that it has worked" <<'END'
	plan 1
	start j true
	finish_refused j
END
fails "a job that was over before" "j was over before the signal INT" <<'END'
	plan 1
	start j true
	pause 0.5
	cut_short j INT
END
fails "a job that has not noticed" \
    "status of 'sh -c .*' after the signal INT: '0', not '130'" <<'END'
	plan 1
	start j sh -c 'trap "" INT; sleep 1'
	pause 0.3
	cut_short j INT
END
fails "something that never happens" "waited in vain for rain" <<'END'
	plan 1
	wait_for 1 rain false
	ok one
END
fails "a program that still runs" "left behind: [0-9]+ .*sleep.*" <<'END'
	plan 1
	start j sleep 1000
	rm "$C/j.job"
	ok one
END

passes "messages of the kernel" 1 <<'END'
	plan 1
	kernel_may 'hel+o'
	kernel_must 'w.*d'
	says hello
	says world
	ok one
END
fails "a message of the kernel" "the kernel said: hello" <<'END'
	plan 1
	says hello
	ok one
END
fails "more than it may say" "the kernel said: hello world" <<'END'
	plan 1
	kernel_may hello
	says hello
	says hello world
	ok one
END
fails "a kernel that keeps it to itself" "the kernel did not say: hello" <<'END'
	plan 1
	kernel_must hello
	ok one
END
fails "messages that were lost" "messages of the kernel were lost" <<'END'
	plan 1
	: >"$C/lost"
	ok one
END
fails "a bad expression for the kernel" \
    "bad expression for a message of the kernel" <<'END'
	plan 1
	kernel_may '('
	says hello
	ok one
END

fails "something left behind" "left behind: rubbish" <<'END'
	plan 1
	echo rubbish >"$C/junk"
	ok one
END
passes "data that was looked at" 4 <<'END'
	plan 4
	: >"$C/x"
	io_new x "$C/x" 1000
	io_right x
	io_start x
	io_goes_on x
	io_stop x
	io_right x
END
fails "data that nobody looked at" "nobody looked at the end of x.unseen" <<'END'
	plan 1
	: >"$C/x"
	io_new x "$C/x" 1000
	ok one
END
fails "data of which only a part was looked at" \
    "nobody looked at the end of x.unseen" <<'END'
	plan 1
	: >"$C/x"
	io_new x "$C/x" 1000
	io_insist x 0 999
END
fails "the same after more writes" "nobody looked at the end of x.unseen" <<'END'
	plan 2
	: >"$C/x"
	io_new x "$C/x" 1000
	io_right x
	io_start x
	io_stop x
END
fails "wrong data" "'iocheck verify .*' ended with status 3: .* sector 7 .*" \
    <<'END'
	plan 1
	: >"$C/x"
	io_new x "$C/x" 1000
	dd if=/dev/zero of="$C/x" bs=512 seek=7 count=1 conv=notrunc \
	    msgfmt=quiet
	io_right x
END
fails "wrong data while it is in use" \
    "the reads and writes on x have ended: iocheck: .*" <<'END'
	plan 2
	: >"$C/x"
	io_new x "$C/x" 100
	io_start x -r 99
	dd if=/dev/zero of="$C/x" bs=512 count=100 conv=notrunc msgfmt=quiet
	pause 1
	io_goes_on x
	io_stop x
END
fails "errors that are not allowed" \
    "'iocheck run .*' ended with status [34]: iocheck: (read error|wrong).*" \
    <<'END'
	plan 1
	: >"$C/x"
	io_new x "$C/x" 1000
	io_start x -r 99
	dd if=/dev/null of="$C/x" bs=512 seek=500 msgfmt=quiet
	pause 1
	: >"$C/x.stop"
	finish io_x
	ok one
END

# Whole tests.
cat >"$W/t_it.sh" <<'END'
. "$W/stub.sh"
case_a() { plan 1; fail oops; }
case_b() { plan 1; ok one; }
cases a b
END
script
expect "one bad case of two" "$STATUS $LAST" "1 FAIL t_it: 1 of 2 cases: a"
expect "the other one is run" "$(sed -n 2p "$W/out")" "ok    b \(1 checks\)"
script ONLY=b
expect "only some cases" "$STATUS $LAST" "3 PARTIAL t_it: only 1 of 2 cases"
script DRY=1
expect "a dry run" "$STATUS $LAST" "1 FAIL t_it: 1 of 2 cases: a"
script ONLY=b DRY=1
expect "a dry run of a good one" "$STATUS $LAST" \
    "3 DRY t_it: 1 cases, 1 checks, nothing was tested"
script NO_ENV=1
expect "a wrong environment" "$STATUS $LAST" "1 FAIL t_it: cannot work here"
holds "$W/work/t_it.lock"
script
expect "the same test twice" "$STATUS $LAST" \
    "1 FAIL t_it: t_it is running already in $W/work"
lets_go
cat >"$W/t_it.sh" <<'END'
. "$W/stub.sh"
case_a()
{
	plan 1
	: >"$W/$TEST.here"
	wait_for 20 "the other one" [ -e "$W/$OTHER.here" ]
	ok one
}
cases a
END
cp "$W/t_it.sh" "$W/t_at.sh"
env W="$W" WORK="$W/work" OTHER=t_it sh "$W/t_at.sh" >"$W/out2" 2>&1 \
    </dev/null &
script OTHER=t_at
wait $!
expect "two different ones" "$LAST; $(tail -1 "$W/out2")" \
    "PASS t_it: 1 cases, 1 checks; PASS t_at: 1 cases, 1 checks"
cat >"$W/t_it.sh" <<'END'
. "$W/stub.sh"
case_a() { plan 1; start x sleep 31.4$ME; : >"$W/started"; sleep 31.5$ME; ok 1; }
cases a
END
env W="$W" WORK="$W/work" sh "$W/t_it.sh" >/dev/null 2>&1 </dev/null &
while [ ! -e "$W/started" ]; do
	sleep 0.1
done
kill -9 $!
wait $! 2>/dev/null
pkill -f "sleep 31\.5$ME"
script
expect "a command that has outlived its test" "$STATUS $LAST" \
    "1 FAIL t_it: t_it is running already in $W/work"
pkill -f "sleep 31\.4$ME"

# Nothing is loaded here, whatever happens.
cat >"$W/t_it.sh" <<'END'
. "$LIB/kernelenv.sh"
id() { echo 0; }
module_up_to_date() { echo "this is as far as it goes"; return 1; }
case_a() { :; }
cases a
END
holds "$W/machine"
script MACHINE_LOCK="$W/machine"
expect "two tests of the driver" "$STATUS $LAST" "1 FAIL t_it\.kernel: \
another test uses the driver of this machine; see $W/machine"
lets_go
script MACHINE_LOCK="$W/machine"
expect "only one of them" "$STATUS $LAST" \
    "1 FAIL t_it\.kernel: this is as far as it goes"

# server <directory>: something that looks like the server of this test.
server()
{
	awk "BEGIN { system(\"exec sleep 60.7$ME\") }" rump_server -s \
	    "unix://$W/work/$1/rump.sock" &
}

cat >"$W/t_it.sh" <<'END'
. "$LIB/rumpenv.sh"
rump_up_to_date() { :; }
tools_up_to_date() { :; }
use_tools() { :; }
case_a() { plan 1; : >"$C/server.log"; ok one; }
cases a
END
server t_at.rump
script
expect "the server of another test" "$STATUS $LAST" \
    "0 PASS t_it\.rump: 1 cases, 1 checks"
server t_it.rump
script
expect "a server that was left" "$STATUS $LAST" \
    "1 FAIL t_it\.rump: this is still running: .*/t_it\.rump/rump\.sock"
pkill -f "sleep 60\.7$ME"
wait 2>/dev/null
cat >"$W/t_it.sh" <<'END'
. "$W/stub.sh"
case_a() { plan 1; echo rubbish >"$C/junk"; ok one; }
case_b() { plan 1; ok one; }
cases a b
END
script STICKY=1
expect "a machine that is not clean again" "$STATUS $LAST" \
    "1 FAIL t_it: cannot clean up after a: rubbish"
sed 's/^cases a b/cases a/' "$W/t_it.sh" >"$W/t_it.new"
mv "$W/t_it.new" "$W/t_it.sh"
script
expect "a case that is not in the list" "$STATUS $LAST" \
    "1 FAIL t_it: the list of cases is not complete"

#
# iocheck.  "good" and "good.model" are never changed, only copies of them.
#

N=2048			# sectors

# data <what> <status and output> <argument of iocheck>...
data()
{
	local what="$1" want="$2" got status

	shift 2
	got=$("$W/limit" 60 "$W/iocheck" "$@" 2>&1 </dev/null)
	status=$?
	expect "$what" "$status $(printf '%s' "$got" | tr '\n' ' ')" "$want"
}

again()
{
	cp "$W/good" "$W/d"
	cp "$W/good.model" "$W/m"
}

# put <from> <sector> <to> <sector> [<bytes>]
put()
{
	dd if="$1" of="$3" bs=1 skip=$(($2 * 512)) seek=$(($4 * 512)) \
	    count="${5:-512}" conv=notrunc msgfmt=quiet
}

right="0 iocheck: $N of $N sectors right, 0 wrong, 0 read errors, 0 left out, \
0 never written"
wrong="3 iocheck: wrong: sector"

: >"$W/good"
data "fill" "0 iocheck: $N sectors written" fill -n $N "$W/good" \
    "$W/good.model"
again
data "good data" "$right" verify "$W/d" "$W/m"
put /dev/zero 0 "$W/d" 100 8
data "a part of a sector" "$wrong 100 holds none of our data .*" verify \
    "$W/d" "$W/m"
again
dd if=/dev/zero of="$W/d" bs=1 seek=$((101 * 512 - 8)) count=8 conv=notrunc \
    msgfmt=quiet
data "the end of a sector" "$wrong 100 torn .*" verify "$W/d" "$W/m"
again
put /dev/zero 0 "$W/d" $((N - 1))
data "a sector of zeros" "$wrong $((N - 1)) lost, holds zeros.*, 1 wrong.*" \
    verify "$W/d" "$W/m"
again
put "$W/good" 5 "$W/d" 6
data "a sector in the wrong place" "$wrong 6 holds sector 5 .*" verify \
    "$W/d" "$W/m"
data "a part that is right" "0 iocheck: 6 of 6 sectors right, .*" verify \
    -c 6 "$W/d" "$W/m"
data "a part that is not" "$wrong 6 .* 1 of 2 sectors right, 1 wrong, .*" \
    verify -o 6 -s 6 -c 2 "$W/d" "$W/m"
data "a part from another place" "$wrong 6 .* 0 of 2 sectors right, .*" \
    verify -o 8 -s 6 -c 2 "$W/d" "$W/m"
data "the same, left out" \
    "0 iocheck: $((N - 1)) of $N sectors right, .*, 1 left out, .*" verify \
    -x 6,1 "$W/d" "$W/m"
data "nothing but what is left out" "2 iocheck: 0 of 1 sectors right, .*" \
    verify -o 6 -s 6 -c 1 -x 6,1 "$W/d" "$W/m"
data "where it is" "0 5 6 *" where -s 5 "$W/d" "$W/m"
data "where it is not" "3 iocheck: sector 6 is nowhere on .*" where -s 6 \
    "$W/d" "$W/m"
again
data "fill again" "0 iocheck: $N sectors written" fill -n $N "$W/d" "$W/m"
data "the data of another model" "$wrong 0 holds none of our data .*" verify \
    "$W/good" "$W/m"
again
dd if="$W/good" of="$W/short" bs=512 count=1000 msgfmt=quiet
data "a short device" "4 iocheck: read error at sector 1000: cut short .*" \
    verify "$W/short" "$W/m"
data "reads of a short device" "4 iocheck: read error at sector .*" run \
    -r 100 -t 5 "$W/short" "$W/m"
data "the same, if it may" "0 iocheck: 0 writes, .* 0 wrong sectors, .*" run \
    -e -r 100 -t 1 "$W/short" "$W/m"
data "the same, if it may there" "0 iocheck: 0 writes, .*" run -x 1000,1048 \
    -r 100 -t 1 "$W/short" "$W/m"
data "the same, if it may elsewhere" "4 iocheck: read error at sector .*" run \
    -x 0,1000 -r 100 -t 5 "$W/short" "$W/m"

again
data "reads and writes" "0 iocheck: [0-9]+ writes, [0-9]+ reads, 0 write \
errors, 0 read errors, 0 wrong sectors, .*" run -t 1 "$W/d" "$W/m"
data "their data" "$right" verify "$W/d" "$W/m"
last=$("$W/iocheck" last "$W/m")
put "$W/good" "$last" "$W/d" "$last"
data "an old sector" "$wrong $last stale, holds write 1, .*" verify "$W/d" \
    "$W/m"
data "an old sector while it is in use" "3 iocheck: wrong: sector .*" run \
    -r 100 -t 20 "$W/good" "$W/m"
again
"$W/iocheck" run -t 1 "$W/d" "$W/m" >/dev/null
last=$("$W/iocheck" last "$W/m")
data "a sector from the future" "$wrong [0-9]+ holds write [0-9]+, but 1 was \
the last one, .*" verify "$W/d" "$W/good.model"

# A write to sector $last of which nobody knows whether it was done.
cp "$W/m" "$W/doubt"
dd if="$W/good.model" of="$W/doubt" bs=1 skip=$((4096 + 8 * last)) \
    seek=$((4096 + 8 * last)) count=8 conv=notrunc msgfmt=quiet
cp "$W/doubt" "$W/m"
cp "$W/d" "$W/old"
put "$W/good" "$last" "$W/old" "$last"
data "one in doubt" "0 1 *" pending "$W/m"
data "the new data, still in doubt" "$right" verify -k "$W/d" "$W/m"
data "the old data, still in doubt" "$right" verify -k "$W/old" "$W/m"
data "still in doubt" "0 1 *" pending "$W/m"
data "the old data" "$right" verify "$W/old" "$W/m"
data "no longer in doubt" "0 0 *" pending "$W/m"
data "then the new data" "$wrong $last holds write [0-9]+, but 1 was .*" \
    verify "$W/d" "$W/m"
cp "$W/doubt" "$W/m"
data "the new data" "$right" verify "$W/d" "$W/m"
data "then the old data" "$wrong $last stale, .*" verify "$W/old" "$W/m"
cp "$W/doubt" "$W/m"
data "where copies differ" "0 $last" apart -l "$W/d,0" -l "$W/old,0" "$W/m"
dd if="$W/old" of="$W/moved" bs=512 seek=100 conv=sparse msgfmt=quiet
data "copies that are the same" "0 *" apart -l "$W/old,0" -l "$W/moved,100" \
    "$W/m"
data "a copy that is somewhere else" "0 $last" apart -l "$W/old,0" \
    -l "$W/moved,99" "$W/m"
data "only one copy" "2 iocheck: wrong use, .*" apart -l "$W/old,0" "$W/m"
in_doubt="0 iocheck: 1 sectors in doubt,"
data "it does not change" \
    "$in_doubt 0 differ, 0 read in time, read 1 times, 0 wrong" \
    watch -u "$W/m" "$W/old" "$W/m"
cp "$W/doubt" "$W/m"
data "it was read in time" \
    "$in_doubt 1 differ, 1 read in time, read 1 times, 0 wrong" \
    watch -l "$W/d,0" -l "$W/moved,100" -u "$W/m" "$W/old" "$W/m"
cp "$W/doubt" "$W/m"
{
	while [ ! -e "$W/ready" ]; do
		sleep 0.1
	done
	put "$W/d" "$last" "$W/moved" $((last + 100))
	ln -s old "$W/later"
} &
data "it was read too late" \
    "$in_doubt 1 differ, 0 read in time, read 1 times, 0 wrong" \
    watch -l "$W/d,0" -l "$W/moved,100" -p "$W/ready" -u "$W/m" "$W/later" \
    "$W/m"
wait $!
data "nothing in doubt" "0 iocheck: 0 sectors in doubt, 0 differ, 0 read in \
time, read 0 times, 0 wrong" watch -u "$W/m" "$W/old" "$W/m"
cp "$W/doubt" "$W/m"
data "no device to watch" "5 iocheck: .*/nothing cannot be read: No such .*" \
    watch -w 1 -u "$W/m" "$W/nothing" "$W/m"
{ sleep 1; ln -s d "$W/late"; sleep 1; put "$W/old" "$last" "$W/d" "$last"; } &
data "it comes later, and changes" "$wrong $last stale, .* 1 sectors in \
doubt, .*, read [1-9][0-9]+ times, 1 wrong" watch -u "$W/nothing" "$W/late" \
    "$W/m"
wait $!
put /dev/zero 0 "$W/old" "$last"
cp "$W/doubt" "$W/m"
data "neither of them" "$wrong $last lost, .*" verify "$W/old" "$W/m"
cp "$W/doubt" "$W/m"
data "neither of them, watched" "$wrong $last lost, .* read 0 times, 1 wrong" \
    watch -u "$W/m" "$W/old" "$W/m"

again
data "a slow request" "5 iocheck: a request takes more than 1 s .*" run \
    -Z 3000 -w 1 -t 20 "$W/d" "$W/m"
data "a request that never ends" "5 .*requests never ended.*" run \
    -Z 50000 -w 1 -t 20 "$W/d" "$W/m"
again
got=$(trap '' XFSZ; ulimit -f 512; "$W/iocheck" run -r 0 -t 5 "$W/d" "$W/m" \
    2>&1)
expect "write errors" "$? $(echo $got)" "4 iocheck: write error at sector .*"
"$W/iocheck" run -Z 3000 -j 1 -t 3 "$W/d" "$W/m" >/dev/null &
sleep 1
data "two at the same time" "2 iocheck: .*/m: in use.*" verify "$W/d" "$W/m"
kill -9 $!
wait $! 2>/dev/null
data "a write that was cut off" "0 [1-9][0-9]* *" pending "$W/m"
data "after that" "$right" verify "$W/d" "$W/m"

dd if=/dev/zero of="$W/d" bs=512 count=$N msgfmt=quiet
data "fill, but not all" "0 iocheck: $((N - 100)) sectors written" fill \
    -x 1000,100 -n $N "$W/d" "$W/m"
data "what is not written" "0 .*, 0 left out, 100 never written" verify \
    "$W/d" "$W/m"
again
data "zeros that are none" "3 iocheck: sector 1000 does not hold zeros" fill \
    -x 1000,100 -n $N "$W/d" "$W/m"
data "a checksum" "0 [0-9a-f]+ $N *" sum "$W/good"
one=$("$W/iocheck" sum "$W/good")
again
dd if=/dev/zero of="$W/d" bs=1 seek=$((N * 512 - 8)) count=8 conv=notrunc \
    msgfmt=quiet
[ "$one" != "$("$W/iocheck" sum "$W/d")" ]
expect "another checksum" $? 0
data "less than was asked for" "4 iocheck: .*: cut short at sector $N" sum \
    -c $((N + 1)) "$W/good"
data "not a device" "2 iocheck: /dev/MAKEDEV: not a raw device" sum \
    /dev/MAKEDEV
data "no device" "4 iocheck: .*/nothing: No such file or directory" sum \
    "$W/nothing"
dd if="$W/good.model" of="$W/m" bs=512 count=20 msgfmt=quiet
data "half a model" "2 iocheck: .*: not a model, or cut short" verify \
    "$W/good" "$W/m"
data "no model" "2 iocheck: .*: not a model.*" verify "$W/good" "$W/good"
data "wrong use" "2 iocheck: wrong use, .*" verify "$W/good"
data "more than there is" "2 iocheck: wrong use, .*" verify -s 1 -c $N \
    "$W/good" "$W/good.model"

#
# limit
#

# limited <what> <status> <argument of limit>...
limited()
{
	local what="$1" want="$2" start

	shift 2
	start=$(date +%s)
	"$W/limit" "$@" >/dev/null 2>&1
	expect "$what" "$? $(($(date +%s) - start < 6))" "$want 1"
}

nobody_runs()
{
	sleep 0.2
	expect "$1" "$(pgrep -lf "$2" | wc -l | tr -d ' ')" 0
}

limited "the status of a command" 7 5 sh -c 'exit 7'
limited "a signal" 143 5 sh -c 'kill -TERM $$'
limited "a command that cannot be run" 127 5 "$W/nothing"
limited "a command that hangs" 124 1 sleep 100
limited "one that ignores signals" 124 1 sh -c 'trap "" HUP INT TERM
	sleep 31.7$ME; sleep 31.7$ME'
limited "one with children" 124 1 sh -c 'sleep 31.7$ME & wait'
exec 7>"$W/seven"
limited "a file that is not for the command" 9 5 sh -c \
    'if (: >&7) 2>/dev/null; then exit 8; else exit 9; fi'
exec 7>&-
nobody_runs "and they are gone" "sleep 31[.]7$ME"
"$W/limit" -p "$W/pid" 100 sleep 31.8$ME &
sleep 0.5
kill -INT -- "-$(cat "$W/pid")"
wait $!
expect "Ctrl-C for the command" $? 130
"$W/limit" 100 sleep 31.8$ME &
sleep 0.5
kill -TERM $!
wait $!
expect "a signal for limit" $? 143
nobody_runs "and the command is gone" "sleep 31[.]8$ME"

#
# What is read from lvm, dmsetup and dmesg.
#

# read_by <function of lvmenv.sh> [argument]...
read_by()
{
	(
		. "$LIB/lvmenv.sh"
		C=$W
		"$@" 2>&1 || echo "status $?"
	) | tr '\n' ';'
}

echo '
  lv0|lv0_mlog|mirror|0|409600|lv0_mimage_0(0),lv0_mimage_1(0)
  [lv0_mimage_0]||linear|0|409600|/dev/rccd0d(0)
  [lv0_mimage_1]||linear|0|204800|/dev/rccd1d(7)
  [lv0_mimage_1]||linear|25|204800|/dev/rccd2d(0)
  [lv0_mlog]||linear|0|8192|/dev/rccd3(50)
  lv1||linear|0|204800|/dev/rccd0d(50)
  lv1||linear|25|204800|/dev/rccd0d(90)
  lv2||striped|0|409600|/dev/rccd0d(75),/dev/rccd1d(75)' >"$W/lvs"
expect "a mirror, pieces and stripes" "$(read_by layout_words <"$W/lvs")" \
    'lv0=0\+1,2/3 lv1=0 lv2=0:1;'
echo '
  lv0|pvmove0_mlog|linear|0|409600|pvmove0(0)
  lv1||linear|0|8192|unknown device(5)
  [pvmove0]||mirror|0|409600|/dev/rccd0d(0),/dev/rccd1d(0)
  [lv7_mimage_1]||linear|0|409600|/dev/rccd2d(0)' | sed 's/pvmove0_mlog//' \
    >"$W/lvs2"
expect "a move, a missing disk, an orphan" \
    "$(read_by layout_words <"$W/lvs2")" 'lv0=0\+1 lv1=\? \?lv7_mimage_1;'
expect "no volume at all" "$(read_by layout_words </dev/null)" ';'
starts='  8192
  /dev/rccd0d|384
  /dev/rccd1d|384
  /dev/rccd2d|2048
  /dev/rccd3d|384'
expect "the pieces of a mirror" "$({ echo "$starts"; cat "$W/lvs"; } |
    read_by piece_words lv0)" '1 0 409600 0 384;2 0 204800 1 57728;2 204800 204800 2 2048;'
expect "the pieces of a plain volume" "$({ echo "$starts"; cat "$W/lvs"; } |
    read_by piece_words lv1)" '1 0 204800 0 409984;1 204800 204800 0 737664;'
expect "the pieces of a striped one" "$({ echo "$starts"; cat "$W/lvs"; } |
    read_by piece_words lv2)" '.*status 1;'
expect "pieces of nothing" "$({ echo "$starts"; cat "$W/lvs"; } |
    read_by piece_words lv5)" 'status 1;'
expect "pieces on a missing disk" "$({ echo "$starts"; cat "$W/lvs2"; } |
    read_by piece_words lv1)" '.*status 1;'

expect "a mirror" "$(echo '0 131072 mirror 2 169:3 169:4 512/1024 1 AD 3 disk' \
    '169:2 A' | read_by mirror_words)" '512 1024 AD A;'
expect "a mirror without a log" "$(echo '0 9 mirror 3 0:1 0:2 0:3 5/5 1 AAA 1' \
    'core' | read_by mirror_words)" '5 5 AAA core;'
expect "two pieces of a move" "$(printf '%s\n' '0 8 linear ' \
    '8 9 mirror 2 0:1 0:2 1/5 1 AA 1 core' \
    '17 9 mirror 2 0:1 0:2 2/5 1 AA 1 core' | read_by mirror_words)" \
    '3 10 AA core;'
expect "two pieces that differ" "$(printf '%s\n' \
    '0 9 mirror 2 0:1 0:2 1/5 1 AA 1 core' \
    '9 9 mirror 2 0:1 0:2 2/5 1 AD 1 core' | read_by mirror_words)" \
    '3 10 mixed mixed;'
expect "no mirror" "$(echo '0 9 linear ' | read_by mirror_words)" \
    '0 0 none none;'
expect "something else" "$(echo '0 9 mirror 2 0:1 0:2 broken' |
    read_by mirror_words)" 'status 1;'

echo "100 8" >"$W/x.odd"
expect "none of them is left out" "$(read_by _io_left_out x 0 100)" '0;'
expect "all of them are left out" "$(read_by _io_left_out x 0 1000)" '8;'
expect "some are left out" "$(read_by _io_left_out x 104 1)" '1;'
expect "a volume without problems" "$(read_by _io_left_out y 0 1000)" '0;'

printf '%s\n' '[ 1.0] a' '[ 2.0] b' >"$W/before"
printf '%s\n' '[ 1.0] a' '[ 2.0] b' '[ 3.0] c' '[ 4.0000] d e' >"$W/after"
expect "new messages" "$(read_by new_messages "$W/before" "$W/after")" 'c;d e;'
expect "no new messages" "$(read_by new_messages "$W/before" "$W/before")" ''
printf '%s\n' '.0] b' '[ 3.0] c' >"$W/after"
expect "the start of the buffer is gone" \
    "$(read_by new_messages "$W/before" "$W/after")" 'c;'
printf '%s\n' '[ 7.0] y' '[ 8.0] z' >"$W/after"
expect "all of it is gone" "$(read_by new_messages "$W/before" "$W/after")" \
    'status 3;'
printf '%s\n' '[ 1.0] a' '[ 20.123456] b' '[ 30.123456] c' >"$W/before"
for f in '0.1234567] b' '4567] b' '] b' ' b' 'b'; do
	printf '%s\n' "$f" '[ 30.123456] c' '[ 40.123456] d' >"$W/after"
	expect "the buffer starts with '$f'" \
	    "$(read_by new_messages "$W/before" "$W/after")" 'd;'
done
printf '%s\n' '0.1234567] x' '[ 30.123456] c' >"$W/after"
expect "the buffer starts with another message" \
    "$(read_by new_messages "$W/before" "$W/after")" 'status 3;'
printf '%s\n' '[ 1.0] a' '[ 3.0] a' '[ 1.0] a' >"$W/after"
printf '%s\n' '[ 1.0] a' >"$W/before"
expect "messages that repeat" "$(read_by new_messages "$W/before" \
    "$W/after")" 'a;a;'

#
# lvmenv.sh, with an lvm and a dmsetup that say what they are told to, and with
# files for disks.  lv0 has two copies.  The first one is on disk 0, and the
# second one in two pieces on the disks 1 and 2.
#

cat >"$W/says" <<'END'
#!/bin/sh
case "${0##*/} $*" in
*mirror_log*)		f=segments ;;
*vg_extent_size*)	f=extent ;;
*pe_start*)		f=starts ;;
*"-o lv_name "*)	f=names ;;
"dmsetup info "*)	f=dm ;;
"dmsetup status "*)	f=status ;;
"dmsetup ls")		f=ls ;;
*)			f=$1 ;;
esac
cat "$TELL/$f" || exit 99
[ ! -e "$TELL/$f.err" ] || cat "$TELL/$f.err" >&2
[ ! -e "$TELL/$f.status" ] || exit "$(cat "$TELL/$f.status")"
END
chmod +x "$W/says"

mkdir "$W/tell"
cat >"$W/tell/segments" <<'END'
  lv0|lv0_mlog|mirror|0|2048|lv0_mimage_0(0),lv0_mimage_1(0)
  [lv0_mimage_0]||linear|0|2048|/dev/rccd0d(3)
  [lv0_mimage_1]||linear|0|1280|/dev/rccd1d(7)
  [lv0_mimage_1]||linear|10|768|/dev/rccd2d(0)
  [lv0_mlog]||linear|0|128|/dev/rccd2d(50)
END
echo '  128' >"$W/tell/extent"
printf '  /dev/rccd%dd|%d\n' 0 384 1 384 2 2048 >"$W/tell/starts"
printf '  %s\n' lv0 '[lv0_mimage_0]' '[lv0_mimage_1]' '[lv0_mlog]' \
    >"$W/tell/names"
printf '%s L--w\n' disk7 dmtest-lv0 dmtest-lv0_mimage_0 dmtest-lv0_mimage_1 \
    dmtest-lv0_mlog >"$W/tell/dm"
echo '0 2048 mirror 2 169:3 169:4 16/16 1 AA 3 disk 169:2 A' >"$W/tell/status"
printf 'dmtest-lv0\t(169, 5)\ndisk7\t(169, 7)\n' >"$W/tell/ls"
: >"$W/tell/vgck"
printf '  %s\n' 'lv0: Converted: 50.0%' 'lv0: Converted: 100.0%' \
    'Logical volume lv0 converted.' >"$W/tell/lvconvert"

# "good" is what was there before "new".
again
data "new data" "0 iocheck: .*" run -r 10 -t 2 "$W/d" "$W/m"
cp "$W/d" "$W/new"
cp "$W/m" "$W/new.model"
for f in new good; do
	mkdir "$W/$f.disks"
	dd if="$W/$f" of="$W/$f.disks/disk0" seek=768 msgfmt=quiet
	dd if="$W/$f" of="$W/$f.disks/disk1" seek=1280 count=1280 msgfmt=quiet
	dd if="$W/$f" of="$W/$f.disks/disk2" seek=2048 skip=1280 msgfmt=quiet
done

cat >"$W/lvmstub.sh" <<'END'
. "$LIB/lvmenv.sh"
build_tools()
{
	cp "$W/limit" "$W/iocheck" "$T/bin/"
	cp "$W/says" "$T/bin/lvm"
	cp "$W/says" "$T/bin/dmsetup"
}
env_check() { :; }
env_finish() { :; }
env_left() { :; }
env_end() { :; }
kernel_mark() { :; }
kernel_new() { :; }
disk() { echo "$C/disk$1"; }

# Everything is as it should be, until it is told otherwise.
told()
{
	export TELL="$C/tell"
	cp -R "$W/tell" "$TELL"
	cp "$W"/new.disks/* "$C"
	cp "$W/new.model" "$C/lv0.model"
	echo 2048 >"$C/lv0.size"
	: >"$C/lv0.unseen"
}
old() { cp "$W/good.disks/disk$1" "$C"; }
tell() { local f="$TELL/$1"; shift; printf '%s\n' "$@" >"$f"; }
change() { sed "$2" "$TELL/$1" >"$C/changed"; mv "$C/changed" "$TELL/$1"; }
seen() { rm "$C/lv0.unseen"; }
END

STUB=lvmstub.sh
passes "two good copies" 3 <<'END'
	plan 3
	told
	copies_right lv0 2
END
fails "copies that nobody has looked at" \
    "nobody looked at the end of lv0.unseen" <<'END'
	plan 1
	told
	ok done
END
fails "a copy that is old" \
    "'iocheck verify .*/disk1 .* status 3: iocheck: wrong: sector 0 stale, .*" \
    <<'END'
	plan 3
	told
	old 1
	copies_right lv0 2
END
fails "a piece of a copy that is old" \
    "'iocheck verify .*/disk2 .* wrong: sector 1280 stale, .*" <<'END'
	plan 3
	told
	old 2
	copies_right lv0 2
END
fails "a copy that is somewhere else" \
    "'iocheck verify .*/disk1 .* wrong: sector 0 holds sector 128" <<'END'
	plan 3
	told
	change segments 's/rccd1d(7)/rccd1d(8)/'
	copies_right lv0 2
END
fails "a copy that is too short" \
    "sectors of copy 2 of lv0: '1280', not '2048'" <<'END'
	plan 3
	told
	change segments '/rccd2d(0)/d'
	copies_right lv0 2
END
fails "one copy instead of two" "copies of lv0: '1', not '2'" <<'END'
	plan 3
	told
	tell segments '  lv0||linear|0|2048|/dev/rccd0d(3)'
	copies_right lv0 2
END
fails "two copies instead of one" "copies of lv0: '2', not '1'" <<'END'
	plan 2
	told
	copies_right lv0 1
END
fails "a copy on a disk that is not there" "cannot tell where lv0 is" <<'END'
	plan 3
	told
	change segments 's,/dev/rccd1d,unknown device,'
	copies_right lv0 2
END
passes "an old copy that is given up" 3 <<'END'
	plan 3
	told
	old 1
	change status 's/ AA / AD /'
	copies_true lv0 2
END
fails "an old copy that is said to be good" \
    "'iocheck verify .*/disk1 .* wrong: sector 0 stale, .*" <<'END'
	plan 3
	told
	old 1
	copies_true lv0 2
END
fails "the good copy is given up, and the old one is not" \
    "'iocheck verify .*/disk1 .* wrong: sector 0 stale, .*" <<'END'
	plan 3
	told
	old 1
	change status 's/ AA / DA /'
	copies_true lv0 2
END
fails "all copies are given up" "lv0 has no good copy: DD" <<'END'
	plan 3
	told
	change status 's/ AA / DD /'
	copies_true lv0 2
END
passes "an old copy" 1 <<'END'
	plan 1
	told
	old 0
	copy_is_old lv0 1 0
	seen
END
fails "an old copy that is not old" \
    "'iocheck verify .*/disk0 .*' should have been refused" <<'END'
	plan 1
	told
	copy_is_old lv0 1 0
	seen
END
fails "an old copy that is empty" \
    "'iocheck verify .*/disk0 .*' is refused, but not because of '.*stale.*" \
    <<'END'
	plan 1
	told
	cp /dev/null "$C/disk0"
	copy_is_old lv0 1 0
	seen
END
fails "an old copy on another disk" "copy 1 of lv0 is not one piece of disk 2" \
    <<'END'
	plan 1
	told
	old 0
	copy_is_old lv0 1 2
	seen
END
passes "where a volume starts" 1 <<'END'
	plan 1
	told
	tell segments '  lv0||linear|0|2048|/dev/rccd0d(3)'
	is start "$(start_on_disk lv0)" 768
	seen
END
fails "where a volume in pieces starts" "lv0 is not in one piece" <<'END'
	plan 1
	told
	is start "$(start_on_disk lv0)" 768
	seen
END

passes "a volume group in order" 4 <<'END'
	plan 4
	told
	vg_is "lv0=0" "lv0=0+1,2/2"
	seen
END
fails "a volume in the wrong place" \
    "layout: 'lv0=0\+1,2/2', not 'lv0=0\+1/2' 'lv0=1'" <<'END'
	plan 4
	told
	vg_is "lv0=0+1/2" "lv0=1"
	seen
END
fails "vgck complains" "'lvm vgck dmtest' said: +Something is odd" <<'END'
	plan 4
	told
	tell vgck '  Something is odd'
	vg_is "lv0=0+1,2/2"
	seen
END
fails "vgck fails" "'lvm vgck dmtest' ended with status 5: .*" <<'END'
	plan 4
	told
	tell vgck.status 5
	vg_is "lv0=0+1,2/2"
	seen
END
for f in L-s LI- ---; do
	fails "a volume with the state $f" \
	    "volumes without a live table, .*: 'lv0_mlog none', not 'none'" <<END
	plan 4
	told
	change dm 's/\(mlog\) L--/\1 $f/'
	vg_is "lv0=0+1,2/2"
	seen
END
done
fails "a volume that should be gone" \
    "volumes that the driver has: '.*lv0_mlog pvmove0', not '.*lv0_mlog'" <<'END'
	plan 4
	told
	change dm 's/.*mlog/dmtest-pvmove0 L--w,&/' && change dm 'y/,/\n/'
	vg_is "lv0=0+1,2/2"
	seen
END
fails "a volume that the driver does not have" \
    "volumes that the driver has: 'lv0 lv0_mimage_0 lv0_mlog', not '.*'" <<'END'
	plan 4
	told
	change dm '/mimage_1/d'
	vg_is "lv0=0+1,2/2"
	seen
END
passes "no volume is left" 1 <<'END'
	plan 1
	told
	tell ls 'No devices found'
	is_no_volume_left
	ok done
	seen
END
fails "a volume is left" "the volume group is gone, but not dmtest-lv0" <<'END'
	plan 1
	told
	is_no_volume_left
	ok done
	seen
END

passes "lvm says what it should" 1 <<'END'
	plan 1
	told
	lvm_ok lvconvert -m1 $VG/lv0
	ok done
	seen
END
for f in 'Something is odd' 'Internal error: something' \
    'Volume group "dmtest" successfully created' \
    '/dev/rccd1d: read failed after 0 of 2048 at 0: Device not configured'; do
	fails "lvm says: $f" "'lvm lvconvert -m1 dmtest/lv0' said: +$f" <<END
	plan 1
	told
	tell lvconvert.err '  $f'
	lvm_ok lvconvert -m1 \$VG/lv0
	ok done
	seen
END
done
fails "lvm fails" "'lvm lvconvert .*' ended with status 5: +No way" <<'END'
	plan 1
	told
	tell lvconvert '  No way'
	tell lvconvert.status 5
	lvm_ok lvconvert -m1 $VG/lv0
	ok done
	seen
END
passes "a disk is missing, and lvm says so" 1 <<'END'
	plan 1
	told
	tell lvconvert.err "  /dev/rccd1d: read failed after 0 of 2048 at 0: \
Device not configured"
	missing_disk
	lvm_ok lvconvert -m1 $VG/lv0
	ok done
	seen
END
fails "a disk is missing for ever" \
    "'lvm lvconvert .*' said: +Couldn't find device .*" <<'END'
	plan 1
	told
	tell lvconvert.err "  Couldn't find device with uuid 'abc'."
	missing_disk
	forget_lost_disks
	lvm_ok lvconvert -m1 $VG/lv0
	ok done
	seen
END
passes "a dead disk is no longer in the group" 1 <<'END'
	plan 1
	told
	tell lvconvert.err "  /dev/rccd1d: read failed after 0 of 2048 at 0: \
Input/output error"
	missing_disk
	forget_lost_disks
	lvm_ok lvconvert -m1 $VG/lv0
	ok done
	seen
END
passes "lvm refuses" 1 <<'END'
	plan 1
	told
	tell lvconvert '  No way'
	tell lvconvert.status 5
	lvm_refused 'No w..' lvconvert -m1 $VG/lv0
	seen
END
fails "lvm refuses for another reason" \
    "'lvm lvconvert .*' is refused, but not because of ' +No room': +No way" \
    <<'END'
	plan 1
	told
	tell lvconvert '  No way'
	tell lvconvert.status 5
	lvm_refused 'No room' lvconvert -m1 $VG/lv0
	seen
END
fails "lvm does not refuse" "'lvm lvconvert .*' should have been refused" <<'END'
	plan 1
	told
	lvm_refused 'No room' lvconvert -m1 $VG/lv0
	seen
END
STUB=stub.sh

#
# The scripts themselves.
#

for f in "$LIB"/*.sh; do
	sh -n "$f" 2>&1 || echo "$f is wrong"
done >"$W/out"
expect "the syntax of all scripts" "$(head -1 "$W/out")" ''
# sh splits it at the spaces, and takes the rest for names of variables.
expect "values without quotes" "$(cd "$LIB" &&
    grep -nE '^[^#]*(local|export) [^#]*=\$([^(]|\([^(])' *.sh | head -1)" ''
# Nobody would look at how they end.
expect "commands past check.sh" "$(cd "$LIB" && grep -nE \
    '(^|[;&|(]|then|do|else)[[:space:]]*(dmsetup|lvm|vnconfig|mount|umount|newfs|iocheck|fakedm) ' \
    t_*.sh | head -1)" ''

#
# driver.sh: was it built, and from what is there now?
#

for f in external/gpl2/lvm2/README sys/dev/dm/a.c sys/modules/dm/Makefile \
    sys/rump/dev/lib/libdm/b.h lib/libdm/c.h; do
	mkdir -p "$W/src/${f%/*}"
	echo "$f" >"$W/src/$f"
done

driver()
{
	(NETBSDSRCDIR=$W/src MAKEOBJDIRPREFIX=$W/obj; . "$LIB/driver.sh"; "$@"
	    echo "status $?") 2>&1 | tr '\n' ';'
}

expect "a driver that was not built" \
    "$(driver up_to_date "$W/dm.kmod" "$W/src")" '.*/dm.kmod was not built;status 1;'
sleep 1
echo built >"$W/dm.kmod"
expect "a driver that was built" "$(driver up_to_date "$W/dm.kmod" "$W/src")" \
    'status 0;'
expect "a driver without sources" \
    "$(driver up_to_date "$W/dm.kmod" "$W/nothing")" \
    '.*cannot look for changes in .*/nothing;status 1;'
sleep 1
touch -t 200001010000 "$W/src/sys/dev/dm/a.c"
expect "other sources, but old ones" \
    "$(driver up_to_date "$W/dm.kmod" "$W/src")" \
    '.*/a\.c has changed since .*/dm\.kmod was built;status 1;'
sleep 1
echo built >"$W/dm.kmod"
sleep 1
echo changed >"$W/src/sys/modules/dm/Makefile"
expect "sources that have changed" \
    "$(driver up_to_date "$W/dm.kmod" "$W/src")" \
    '.*/Makefile has changed since .*/dm\.kmod was built;status 1;'
mkdir -p "$W/obj$W/src/sys/modules/dm"
for f in assert forget; do
	echo "void kern_$f(void); void f(void); void f(void) { kern_$f(); }" |
	    cc -c -x c -o "$W/obj$W/src/sys/modules/dm/dm.kmod" -
	expect "a driver that may $f" "$(driver module_has_assertions)" \
	    "status $([ $f = assert ]; echo $?);"
done
expect "the checksums of the sources" "$(driver sources)" \
    "$(cd "$W/src" && cksum external/gpl2/lvm2/README lib/libdm/c.h \
    sys/dev/dm/a.c sys/modules/dm/Makefile sys/rump/dev/lib/libdm/b.h |
    tr '\n' ';')status 0;"

#
# run.sh, with tests that only print something.
#

mkdir "$W/lib"
cp "$LIB/run.sh" "$LIB/driver.sh" "$LIB/check.sh" "$LIB/limit.c" "$W/lib/"
SOURCES=$W/src
for t in $(sed -n '/^ALL="/,/^"/p' "$LIB/run.sh" |
    awk 'NF == 2 { sub(/\..*/, "", $1); print $1 }' | sort -u) t_power; do
	cat >"$W/lib/$t.sh" <<'END'
case_a() { :; }
case_b() { :; }
name=$(basename "$0" .sh)${ON:+.$ON}
echo "$name" >>"$W/order"
case $name in
*.rump)
	;;
*)
	mkdir "$W/kernel" || echo "FAIL  a (0 checks made): not alone"
	sleep 0.05
	rmdir "$W/kernel" ;;
esac
echo "ok    a (2 checks)"
echo "      evidence"
echo "ok    b (30 checks)"
echo "PASS $name: 2 cases, 32 checks"
END
done
cat >"$W/lib/selftest.sh" <<'END'
echo "PASS selftest: 5 checks"
END
echo 'echo "PASS mutants: 5 mistakes"' >"$W/lib/mutants.sh"
cp "$W/lib/t_plain.sh" "$W/good.sh"

# runs <what> <line> <status and last line> [name of a test]...
runs()
{
	local what="$1" line="$2" want="$3" status

	shift 3
	: >"$W/order"
	env W="$W" LIB="$W/lib" WORK="$W/work" NETBSDSRCDIR="$SOURCES" \
	    "$W/limit" -p "$W/pid" 60 sh "$W/lib/run.sh" "$@" >"$W/out" 2>&1 \
	    </dev/null
	status=$?
	expect "$what" "$(grep -E '^(pass|FAIL) ' "$W/out" | sort | tail -1)" \
	    "$line"
	expect "$what, in the end" "$status $(tail -1 "$W/out")" "$want"
}

# rejects <what> <why>: with another t_plain.sh.  Not to be used in a pipeline,
# as nobody would count it there.
P=$W/lib/t_plain.sh
rejects()
{
	runs "$1" "FAIL  t_plain  *$2; see .*" "1 FAIL:  t_plain" t_plain
}

runs "all tests" "pass  t_suspend\.rump  *2 cases, 32 checks, [01] min" \
    "0 PASS: all 21 tests"
expect "they were all run" "$(sort -u "$W/order" | wc -l | tr -d ' ')" 21
expect "the tests of the tests" "$(grep -c '^PASS [sm]' "$W/out")" 2
runs "the same again" "pass  t_suspend\.rump .*" "0 PASS: all 21 tests"
expect "the tests of the tests, again" "$(grep '^selftest' "$W/out")" \
    "selftest and mutants: passed before, with the same tests"
echo '# changed' >>"$W/lib/check.sh"
runs "other tests" "pass  t_suspend\.rump .*" "0 PASS: all 21 tests"
expect "the tests of the tests, after a change" \
    "$(grep -c '^PASS [sm]' "$W/out")" 2
expect "what was tested" "$(cut -d ' ' -f 3 "$W/work/run/sources" |
    tr '\n' ' ')" "external/gpl2/lvm2/README lib/libdm/c.h sys/dev/dm/a.c \
sys/modules/dm/Makefile sys/rump/dev/lib/libdm/b.h "
runs "only one" "pass  t_plain .*" "3 PARTIAL: only 1 tests were run, .*" \
    t_plain
runs "all of them, three times" "pass  t_suspend\.rump .*" \
    "0 PASS: all 21 tests 3 times" -r 3
expect "each was run three times" \
    "$(sort "$W/order" | uniq -c | awk '$1 == 3' | wc -l | tr -d ' ')" 21
expect "a log for each round" "$(ls "$W"/work/run/t_plain.[123].log | wc -l |
    tr -d ' ')" 3
runs "no rounds" "" "1 FAIL: not a number of rounds: '0'" -r 0 t_plain
# It fails in the second round only.
{
	echo 'echo x >>"$W/times"; mkdir -p "$WORK/t_plain"'
	echo 'wc -l <"$W/times" >"$WORK/t_plain/which"'
	echo '[ $(wc -l <"$W/times") != 2 ] || echo "FAIL  a (1 checks made): luck"'
	cat "$W/good.sh"
} >"$P"
runs "a test that fails once in three times" "pass  t_plain .*" \
    "1 FAIL:  t_plain" -r 3 t_plain
expect "the round that failed" "$(grep '^FAIL ' "$W/out")" \
    "FAIL  t_plain  *a \(1 checks made\): luck; see .*/t_plain\.2\.log"
expect "what it left" "$(cat "$W"/work/run/kept/*/which | tr -d ' \n')" 2
cp "$W/good.sh" "$P"
SOURCES=$W/nothing
runs "nobody knows what was tested" "" "1 FAIL: cannot tell what is tested: .*" \
    t_plain
SOURCES=$W/src
runs "an unknown one" "" "1 FAIL: no such test: t_nothing" t_nothing
{ cat "$W/good.sh"; echo 'exit 1'; } >"$P"
rejects "a bad status" "status 1: .*"
{ echo 'echo hello >&2'; cat "$W/good.sh"; } >"$P"
rejects "a complaint" "it complains: hello"
grep -v PASS "$W/good.sh" >"$P"
rejects "no PASS" "no verdict: ok    b .*"
sed 's/PASS .*:/PASS t_boot:/' "$W/good.sh" >"$P"
rejects "the PASS of another test" "no verdict: PASS t_boot: .*"
sed 's/ 32 checks/ 33 checks/' "$W/good.sh" >"$P"
rejects "a wrong sum" "no verdict: PASS t_plain: 2 cases, 33 checks"
{ echo 'case_c() { :; }'; cat "$W/good.sh"; } >"$P"
rejects "a case that was not run" "2 cases are ok, but it has 3"
{ cat "$W/good.sh"; echo 'echo hello'; } >"$P"
rejects "something after the PASS" "no verdict: hello"
sed 's/^echo "ok    b/echo "FAIL  b/' "$W/good.sh" >"$P"
rejects "a PASS after a FAIL" "b \(30 checks\)"
sed 's/^echo "PASS.*/exit 3/' "$W/good.sh" >"$P"
rejects "a dry run" "status 3: ok    b .*"
echo 'kill -9 $(ps -o ppid= -p $PPID)' >"$P"
runs "nothing is known about it" "" "1 FAIL:  t_plain" t_plain

# Two that wait for each other, or for ever.
for t in plain:suspend suspend:plain; do
	{
		echo "me=${t%:*} other=${t#*:}"
		cat <<'END'
: >"$W/$me.on"
if [ -n "${LONG:-}" ]; then
	trap 'sleep 1; echo "$me" >>"$W/cleaned"; exit 1' INT
	sleep 31.6
fi
n=0
while [ ! -e "$W/$other.on" ] && [ $n -lt 200 ]; do
	sleep 0.1
	n=$((n + 1))
done
[ $n -lt 200 ] || echo "FAIL  a (0 checks made): the other one is not there"
END
		cat "$W/good.sh"
	} >"$W/lib/t_${t%:*}.sh"
done
runs "two at the same time" "pass  t_suspend\.rump .*" \
    "3 PARTIAL: only 2 tests were run, and passed" t_plain t_suspend.rump
rm "$W/plain.on" "$W/suspend.on"
{
	while [ ! -e "$W/plain.on" ] || [ ! -e "$W/suspend.on" ]; do
		sleep 0.1
	done
	kill -INT -- "-$(cat "$W/pid")"
} &
export LONG=1
runs "a Ctrl-C" "FAIL  t_suspend\.rump  *interrupted; .*" "1 FAIL: interrupted" \
    t_plain t_suspend.rump t_boot
unset LONG
wait $!
expect "both have cleaned up, once" "$(sort "$W/cleaned" | tr '\n' ' ')" \
    "plain suspend "
expect "no other one has begun" "$(grep -c boot "$W/order")" 0
holds "$W/work/run/lock"
runs "run.sh twice" "" "1 FAIL: run.sh is running already in .*" t_plain
lets_go
cp "$W/good.sh" "$W/lib/t_plain.sh"
cp "$W/good.sh" "$W/lib/t_suspend.sh"
echo 'echo "FAIL selftest"; exit 1' >"$W/lib/selftest.sh"
runs "tests that cannot be trusted" "" "1 FAIL: selftest.sh has not passed, .*"
runs "nor later" "" "1 FAIL: selftest.sh has not passed, .*"
echo 'echo "PASS selftest: 5 checks"' >"$W/lib/selftest.sh"
echo 'echo "PASS mutants: 5 mistakes"; exit 1' >"$W/lib/mutants.sh"
runs "tests that miss mistakes" "" "1 FAIL: mutants.sh has not passed, .*"
cp "$W/good.sh" "$W/lib/t_new.sh"
runs "a test that is not in the list" "" \
    "1 FAIL: the list of tests is not complete"

#
# mutants.sh, with a short list, and with a test that only prints something.  It
# says in the file $TRIES what it was asked for.
#

mkdir "$W/lib2"
cat >"$W/lib2/t_a.sh" <<'END'
case_x() { :; }
case_y() { :; }
echo "${MISTAKE:-none} ${ONLY:-all}" >>"$TRIES"
case ${MISTAKE:-none} in
none)
	echo "PASS t_a.fake: 2 cases, 7 checks" ;;
missed)
	echo "PARTIAL t_a.fake: only 1 of 2 cases" ;;
*)
	echo "FAIL  $ONLY (3 checks made): it is $MISTAKE"
	echo "FAIL t_a.fake: 1 of 1 cases: $ONLY" ;;
esac
END
echo 'WRONG("one") WRONG("two") WRONG("two")' >"$W/lib2/fakedm.c"
export TRIES="$W/tries"

# hunts <what> <results> <status and last line>: with the list on the standard
# input.
hunts()
{
	local status

	cat >"$W/list"
	: >"$TRIES"
	awk -v list="$W/list" '
	/^TESTS=/ { print "TESTS=t_a"; next }
	/^LIST="$/ {
		print
		while ((getline line <list) > 0)
			print line
		skip = 1
	}
	/^"$/ { skip = 0 }
	!skip { print }' "$LIB/mutants.sh" >"$W/lib2/mutants.sh"
	WORK="$W/work" sh "$W/lib2/mutants.sh" >"$W/out" 2>&1 </dev/null
	status=$?
	expect "$1" "$(sed '$d' "$W/out" | tr '\n' ';')" "$2"
	expect "$1, in the end" "$status $(tail -1 "$W/out")" "$3"
}

hunts "every mistake is found" "passed  PASS t_a\.fake: .*;found   one by \
t_a x: one;found   two by t_a x: two;found   two by t_a y: is two;" \
    "0 PASS mutants: 3 mistakes" <<'END'
one	t_a x	one|1
two	t_a x	two
two	t_a y	is two
END
expect "each of them was tried once" "$(sort "$TRIES" | tr '\n' ';')" \
    'none all;one x;two x;two y;'
hunts "found for another reason" ".*;WRONG   two by t_a y, not for \"no way\": \
FAIL  y .*;" "1 FAIL mutants: 1 of 3" <<'END'
one	t_a x	one
two	t_a y	no way
END
hunts "a mistake that is not in the list" "" \
    "1 FAIL mutants: not every mistake is in the list" <<'END'
one	t_a x	one
one	t_a y	one
END
hunts "a case that is not in the list" "" \
    "1 FAIL mutants: not every case is in the list" <<'END'
one	t_a x	one
two	t_a x	two
END
echo 'WRONG("one") WRONG("missed")' >"$W/lib2/fakedm.c"
hunts "a mistake that nobody finds" ".*;MISSED  missed by t_a y: PARTIAL .*;" \
    "1 FAIL mutants: 1 of 3" <<'END'
one	t_a x	one
missed	t_a y	missed
END
holds "$W/work/mutants.lock"
hunts "two at the same time" "" \
    "1 FAIL mutants: running already in $W/work/mutants" <<'END'
one	t_a x	one
missed	t_a y	missed
END
lets_go
sed 's/PASS t_a.fake[^"]*/FAIL  y (1 checks made): no reason/' \
    "$W/lib2/t_a.sh" >"$W/changed"
mv "$W/changed" "$W/lib2/t_a.sh"
hunts "it fails without a mistake" "WRONG   t_a has to pass: FAIL  y .*" \
    "1 FAIL mutants: 2 of 3" <<'END'
one	t_a x	one
missed	t_a y	missed
END

if [ $bad -ne 0 ] || [ $made -ne $PLANNED ]; then
	echo "FAIL selftest: $bad of $made are wrong, and $PLANNED were planned"
	exit 1
fi
echo "PASS selftest: $made checks"
