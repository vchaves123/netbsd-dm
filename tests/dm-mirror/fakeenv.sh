# fakeenv.sh: no driver at all, but a program that does what one has to do, to
# test the tests.  Sourced by them with ON=fake; see dm.sh for what it provides,
# and fakedm.c.  They have to pass with it, and with MISTAKE=<name> it makes this
# mistake, and they have to find it: see mutants.sh.
#
# It is a server like the rump one, so most of it is the same.

ON=fake
. "${LIB:-$(dirname "$0")}/rumpenv.sh"

DM=fakedm
NOISE=
HALT="fakedm halt"
export FAKEDM="$SOCK"

env_check()
{
	local cc="cc -std=gnu11 -O2 -Wall -Wextra -Werror" b="$T/bin"

	$cc -o "$b/fakedm" "$LIB/fakedm.c" -lpthread &&
	    $cc -DCLIENT -c -o "$b/client.o" "$LIB/fakedm.c" &&
	    $cc -Dopen=fake_open -Dpread=fake_pread -Dpwrite=fake_pwrite \
	    -c -o "$b/iocheck.o" "$LIB/iocheck.c" &&
	    $cc -o "$b/iocheck" "$b/iocheck.o" "$b/client.o" -lpthread ||
	    die "cannot build fakedm"
}

env_begin()
{
	:
}

env_left()
{
	:
}

via()
{
	:
}

dev()
{
	echo "0:$1"
}

# With <at>, disk 0 refuses all writes to the MiB that starts there.
disks()
{
	files "$1" "$2"
	power_on
	[ -z "${3:-}" ] || cmd fakedm disk 0 refuse $(($3 * 2048)) 2048
}

_server_answers()
{
	running server || {
		finish_any server
		fail "the server died with status $RC: $(_first_words)"
	}
	[ -S "$SOCK" ] && limit 10 fakedm ls >/dev/null 2>&1
}

power_on()
{
	local i=0 all=

	alive
	while [ $i -lt $DISKS ]; do
		all="$all $C/disk$i"
		i=$((i + 1))
	done
	rm -f "$SOCK"
	start server fakedm server ${MISTAKE:+-m $MISTAKE} $all
	wait_for 30 "the server" _server_answers
}

disk_fails()
{
	cmd fakedm disk "$1" dead
}

disk_stalls()
{
	cmd fakedm disk "$1" stall
}

disk_has_bad_sectors()
{
	cmd fakedm disk "$1" bad "$2" "$3"
}

disk_is_back()
{
	cmd fakedm disk "$1" ok
}

vol()
{
	local name="$1"

	shift
	table "$@"
	dm create "$name" ${UUID:+-u "$UUID"} "$C/table"
}

vol_gone()
{
	dm remove "$1"
}

node()
{
	echo "fake:$1"
}
