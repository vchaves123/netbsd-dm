# io.sh: verified reads and writes, by iocheck.  Sourced by check.sh.
#
# What is read and written, a volume, a file or a part of a disk, is known by a
# short name.  $C/NAME.model knows what it has to hold.  $C/NAME.unseen is there
# while nobody has compared the two since the last write, and fails the case if
# that is how it ends.  The functions that make one check of the plan say so with
# "ok".

_io()
{
	cat "$C/$1.$2"
}

# io_except <name> <first> <count> [writes]: the disk has problems with these
# sectors, so from now on requests that touch them may fail, and nobody looks at
# what they hold.  With "writes" only writes fail, so what they hold counts, and
# that may be zeros.  With 0 0 it is all over.
io_except()
{
	alive
	echo "$2 $3" >"$C/$1.odd"
	[ "$3" -gt 0 ] || rm "$C/$1.odd"
	rm -f "$C/$1.writes"
	[ "${4:-}" != writes ] || : >"$C/$1.writes"
}

# The option for that, if needed.
_io_except()
{
	[ ! -e "$C/$1.odd" ] || sed 's/\(.*\) \(.*\)/-x \1,\2/' "$C/$1.odd"
}

# How many of these are among the sectors <first> <count>?
_io_left_out()
{
	[ -e "$C/$1.odd" ] || { echo 0; return; }
	awk -v a="$2" -v n="$3" '{
		from = $1 > a ? $1 : a
		to = $1 + $2 < a + n ? $1 + $2 : a + n
		print (to > from ? to - from : 0)
	}' "$C/$1.odd"
}

# io_in_doubt <name>: nobody can know that the copies differ where a write was
# cut off, so each of them may hold the old data or the new.
io_in_doubt()
{
	alive
	: >"$C/$1.doubt"
}

# io_new <name> <device> <sectors> [<offset>]: fill all of it.
io_new()
{
	alive
	rm -f "$C/$1.doubt"
	echo "$2" >"$C/$1.dev"
	echo "$3" >"$C/$1.size"
	echo "${4:-0}" >"$C/$1.at"
	: >"$C/$1.unseen"
	cmd -t 900 -o "iocheck: $(($3 - $(_io_left_out "$1" 0 "$3"))) sectors \
written" $(via "$2") iocheck fill -n "$3" -o "${4:-0}" $(_io_except "$1") \
	    "$2" "$C/$1.model"
}

# io_start <name> [option of iocheck run]...: use it from now on.  Without -e
# and io_except not a single error is allowed.
io_start()
{
	local name="$1" dev errors=0

	alive
	shift
	[ ! -e "$C/$name.doubt" ] ||
	    fail "the copies of $name may differ, so it needs io_new first"
	[ ! -e "$C/$name.odd" ] || set -- $(_io_except "$name") "$@"
	case " $* " in
	*" -e "*|*" -x "*) errors='[0-9]+' ;;
	esac
	dev=$(_io "$name" dev)
	rm -f "$C/$name.stop" "$C/$name.count"
	: >"$C/$name.unseen"
	start "io_$name" -o "iocheck: [0-9]+ writes, [0-9]+ reads, $errors \
write errors, $errors read errors, 0 wrong sectors, longest [0-9]+ ms, seed \
[0-9]+" $(via "$dev") iocheck run -o "$(_io "$name" at)" \
	    -p "$C/$name.count" -u "$C/$name.stop" "$@" "$dev" "$C/$name.model"
	wait_for 60 "reads and writes on $name to begin" io_did "$name" 20 20
}

# io_did <name> <writes> <reads> [<times>]: this many or more, and has it told so
# this many times?  (predicate)
io_did()
{
	if ! running "io_$1"; then
		cat "$C/io_$1.err" "$C/io_$1.out" >>"$C/log"
		fail "the reads and writes on $1 have ended: $(cat \
		    "$C/io_$1.err" "$C/io_$1.out" | head -1)"
	fi
	[ -s "$C/$1.count" ] || return 1
	awk -v w="$2" -v r="$3" -v t="${4:-0}" '
	{ exit !($1 >= w && $2 >= r && $6 >= t) }' "$C/$1.count"
}

# How many have been done: "<writes> <reads>".  What it told last may be from a
# moment ago, so wait for it to tell again, twice.
io_count()
{
	local w r e f x times

	if [ -n "$DRY" ]; then
		echo 0 0
		return
	fi
	read -r w r e f x times <"$C/$1.count"
	wait_for 30 "news about $1" io_did "$1" 0 0 $((times + 2))
	read -r w r e f x times <"$C/$1.count"
	echo "$w $r"
}

# Reads and writes still get done, after this was called.  (ok)
io_goes_on()
{
	alive
	if [ -z "$DRY" ]; then
		set -- "$1" $(io_count "$1")
		wait_for 30 "reads and writes on $1 to go on" io_did "$1" \
		    $(($2 + 20)) $(($3 + 20))
	fi
	ok "reads and writes on $1 go on"
}

# The end of io_start.  (ok)
io_stop()
{
	alive
	: >"$C/$1.stop"
	finish "io_$1"
	[ -n "$DRY" ] || evidence "$1: $(sed 's/^iocheck: //' "$C/out")"
	ok "all reads and writes on $1 were right"
}

# io_verify <name> <device> <offset> <first> <count>: "offset" is where the first
# one is on the device.
io_verify()
{
	local name="$1" dev="$2" at="$3" first="$4" n="$5"
	local left=0 never=0 except=

	alive
	if [ -e "$C/$name.writes" ]; then
		never='[0-9]+'
	else
		left=$(_io_left_out "$name" "$first" "$n")
		except=$(_io_except "$name")
	fi
	[ ! -e "$C/$name.doubt" ] || except="-k $except"
	cmd -t 900 -o "iocheck: $((n - left)) of $n sectors right, 0 wrong, 0 \
read errors, $left left out, $never never written" $(via "$dev") \
	    iocheck verify -o "$at" -s "$first" -c "$n" $except "$dev" \
	    "$C/$name.model"
}

# All of it was compared since the last write.
io_seen()
{
	rm -f "$C/$1.unseen"
}

# io_right <name> [<what>]: everything written to it is there.  (ok)
io_right()
{
	io_verify "$1" "$(_io "$1" dev)" "$(_io "$1" at)" 0 "$(_io "$1" size)"
	io_seen "$1"
	ok "${2:-$1}: $(_io "$1" size) sectors are right"
}

# io_insist <name> <first> <count>: read this part again and again, so that every
# copy has its turn.  (ok)
io_insist()
{
	local i=0 dev at

	dev=$(_io "$1" dev)
	at=$(_io "$1" at)
	while [ $i -lt 40 ]; do
		io_verify "$1" "$dev" $((at + $2)) "$2" "$3"
		i=$((i + 1))
	done
	ok "$1: sectors $2 to $(($2 + $3 - 1)) are right, $i times"
}

# io_copy_right <name> <what> <device> <offset>: so it is in this copy.  (ok)
io_copy_right()
{
	io_verify "$1" "$3" "$4" 0 "$(_io "$1" size)"
	io_seen "$1"
	ok "$2: $(_io "$1" size) sectors are right"
}

# io_watch <name> [<copy>...]: after a crash, before the device is there again.
# From its first moment on nobody may read one thing and then another, so the
# sectors in doubt are read all the time until io_watched.  That proves nothing
# if the copies were the same already, so with <disk>:<start> of each of them it
# counts in IN_TIME the sectors that were read while they were not.
io_watch()
{
	local name="$1" dev copy copies=

	alive
	dev=$(_io "$name" dev)
	shift
	for copy; do
		copies="$copies -l $(disk "${copy%:*}"),${copy#*:}"
	done
	rm -f "$C/$name.watched" "$C/$name.ready"
	start "watch_$name" -o "iocheck: [0-9]+ sectors in doubt, [0-9]+ \
differ, [0-9]+ read in time, read [0-9]+ times, 0 wrong" $(via "$dev") \
	    iocheck watch -o "$(_io "$name" at)" $copies \
	    -p "$C/$name.ready" -u "$C/$name.watched" "$dev" "$C/$name.model"
	wait_for 60 "a watch on $name" _io_ready "$name"
}

_io_ready()
{
	running "watch_$1" || {
		finish "watch_$1"
		fail "the watch on $1 has ended"
	}
	[ -e "$C/$1.ready" ]
}

# (ok)
io_watched()
{
	alive
	: >"$C/$1.watched"
	finish "watch_$1"
	IN_TIME=$((${IN_TIME:-0} + $(awk '{ print $8 }
	    END { if (NR != 1) print 0 }' "$C/out")))
	ok "the sectors in doubt on $1 have not changed since they were read"
}

# How many sectors may hold either of two writes.
io_pending()
{
	out iocheck pending "$C/$1.model"
}

# io_apart <name> <copy>...: a sector where a write was cut off between these
# copies, each of them <disk>:<start>, or nothing if there is none.
io_apart()
{
	local name="$1" copy copies=

	shift
	for copy; do
		copies="$copies -l $(disk "${copy%:*}"),${copy#*:}"
	done
	out iocheck apart -o "$(_io "$name" at)" $copies "$C/$name.model"
}
