#!/bin/sh
# repair.sh <volume> <file>: a stand-in for the daemon that repairs a mirror
# which holds writes, started in the background by the tests.  <file> has the
# table of the volume, one line, and gets each table that is put in place, as
# lvm would write it into the volume group.  DMCMD has the words of dmsetup.
#
# It acts only on what the state of the volume allows:
#
#	regions	health	what is taken out
#	N/N	DA, AD	the dead leg
#	N/N	DD	nothing
#	k/N	AD	the second leg
#	k/N	DA	nothing: the second leg is not complete
#
# and the same for more legs: all dead legs, if one is left, and only if the
# first one is if not all regions are equal.  A dead log is replaced by a log in
# memory.  If one leg is left, the volume is a linear one.
#
# It notes the number of the last event before it looks at the state, so that a
# failure that comes while it repairs an earlier one is not lost.

set -u

volume=$1 file=$2

dm()
{
	$DMCMD "$@" 2>/dev/null | sed 's/sysctlbyname failed//g'
}

say()
{
	echo "repair: $*"
}

# look: sets health, log (A, D or core), synced, all, devices (the legs, in the
# order of the table) and logdev.  False if there is no mirror to look at.
look()
{
	local words n i

	words=$(dm status "$volume" | grep ' mirror ') || return 1
	set -- $words
	shift 3
	n=$1
	shift
	devices=
	i=0
	while [ $i -lt "$n" ]; do
		devices="$devices $1"
		shift
		i=$((i + 1))
	done
	synced=${1%/*}
	all=${1#*/}
	health=$3
	if [ "$5" = core ]; then
		log=core
		logdev=
	else
		log=$7
		logdev=$6
	fi
	return 0
}

# allowed: may the dead legs (and a dead log) be taken out?
allowed()
{
	local dead alive

	dead=$(printf '%s' "$health" | tr -dc D | wc -c)
	alive=$((${#health} - dead))
	[ $dead -gt 0 ] || [ "$log" = D ] || return 1
	[ $dead -eq 0 ] && return 0
	[ $alive -gt 0 ] || return 1
	[ "$synced" = "$all" ] && return 0
	case $health in
	D*) return 1 ;;
	esac
	return 0
}

# Something is dead.
dead()
{
	case $health in
	*D*) return 0 ;;
	esac
	[ "$log" = D ]
}

# Make $new, the table without what is dead, and $kept, what is written down.
# $what says what was taken out.
compose()
{
	local line start length kind nargs region nlegs i pairs= n=0 word= letter
	local logwords newlog rest

	line=$(cat "$file")
	set -- $line
	start=$1 length=$2 kind=$4 nargs=$5
	shift 5
	if [ "$kind" = disk ]; then
		logwords=$1
		shift
		nargs=$((nargs - 1))
	fi
	region=$1
	shift
	nargs=$((nargs - 1))
	while [ $nargs -gt 0 ]; do
		shift
		nargs=$((nargs - 1))
	done
	nlegs=$1
	shift
	what=
	i=0
	while [ $i -lt "$nlegs" ]; do
		letter=$(printf '%s' "$health" | cut -c $((i + 1)))
		if [ "$letter" = D ]; then
			what="$what took out $1"
		else
			pairs="$pairs $1 $2"
			n=$((n + 1))
		fi
		shift 2
		i=$((i + 1))
	done
	newlog=$kind
	if [ "$log" = D ]; then
		what="$what took out the log $logdev"
		newlog=core
	fi
	if [ $n -eq 1 ]; then
		new="$start $length linear$pairs"
		kept=$new
		return
	fi
	if [ "$newlog" = core ]; then
		new="core 2 $region"
		# A new log in memory knows nothing; the legs that stay are
		# known to be equal if all regions were.  Only for now: what is
		# written down does not say it, so the next load copies.
		if [ "$log" = D ] && [ "$synced" = "$all" ]; then
			rest="core 3 $region nosync"
		else
			rest=$new
		fi
	else
		new="disk 3 $logwords $region"
		rest=$new
	fi
	kept="$start $length mirror $new block_on_error $n$pairs"
	new="$start $length mirror $rest block_on_error $n$pairs"
}

repair()
{
	local state

	look || return 0
	dead || return 0
	state="$health $synced/$all"
	[ "$log" = D ] && state="$state, log $log"
	if ! allowed; then
		say "$state: nothing may go"
		return 0
	fi
	# Nothing is in flight afterwards, so this is what is true by then.
	dm suspend "$volume"
	look
	state="$health $synced/$all"
	[ "$log" = D ] && state="$state, log $log"
	if ! allowed; then
		say "$state: nothing may go"
		dm resume "$volume"
		return 0
	fi
	compose
	printf '%s\n' "$new" >"$file.new"
	dm load "$volume" "$file.new" | grep -v 'create and load called' || :
	dm resume "$volume"
	printf '%s\n' "$kept" >"$file"
	say "$state:$what"
}

while :; do
	number=$(dm info -c --noheadings -o events "$volume" | tr -d ' ')
	[ -n "$number" ] || break
	repair
	$DMCMD wait "$volume" "$number" >/dev/null 2>&1 || break
done
