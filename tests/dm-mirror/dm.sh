# dm.sh: volumes made with dmsetup.  Sourced by rumpenv.sh and kernelenv.sh.
#
# Both provide the following, so that the same test runs on both:
#
#	disks <how many> <MiB>	new disks, with the power on
#	dev <n>			disk n, as the driver knows it
#	disk <n>		disk n for a program, past the driver
#	vol <name> <line>...	make a volume with this table, and with the
#				uuid $UUID if that is set
#	vol_gone <name>		remove it
#	node <name>		its raw device
#	exists <name>		is it there?  (predicate)
#	power_off		the disks stop at once, as if the plug was pulled
#	power_on		they are back; the volumes have to be made again
#	io_cut <name>		the end of "io_start name -e" after power_off (ok)
#	$DM			the words for dmsetup
#	$NOISE			something it always says
#
# The tables of a mirror and what the driver says about it are an interface, as
# lvm depends on them.  The functions that make one check of the plan say so
# with "ok".

dm()
{
	cmd -x "$NOISE" -o 'create and load called ?' $DM "$@"
}

dm_out()
{
	out -x "$NOISE" $DM "$@"
}

# dm_refused [-w reason] <argument>...  (ok)
dm_refused()
{
	local why=

	case $1 in
	-w) why=$2; shift 2 ;;
	esac
	refused -x "$NOISE" -w "$why" $DM "$@"
}

dm_either()
{
	either -x "$NOISE" $DM "$@"
}

# table <line>...: in a file, as dmsetup takes only one line as an argument.
table()
{
	printf '%s\n' "$@" >"$C/table"
	sed 's/^/	/' "$C/table" >>"$C/log"
}

load()
{
	local name="$1"

	shift
	table "$@"
	dm load "$name" "$C/table"
}

# load_refused <name> <line>...  (ok)
load_refused()
{
	local name="$1"

	shift
	table "$@"
	dm_refused load "$name" "$C/table"
}

# switch <name> <line>...: put another table in place, with the volume in use.
switch()
{
	dm suspend "$1"
	load "$@"
	dm resume "$1"
}

# mirror <sectors> <log> <region> <leg>...: the table of a mirror.  The log is
# "core" or the number of a disk, and a leg is <disk>:<first sector>.  With
# BLOCK set the table says "block_on_error".
mirror()
{
	local sectors="$1" log="$2" region="$3" legs= leg n=0 word=

	[ -z "${BLOCK:-}" ] || { n=1 word=" block_on_error"; }

	shift 3
	for leg; do
		legs="$legs $(dev "${leg%:*}") ${leg#*:}"
	done
	case $log in
	core)
		echo "0 $sectors mirror core $((1 + n)) $region$word $#$legs" ;;
	*)
		echo "0 $sectors mirror disk $((2 + n)) $(dev "$log") $region$word $#$legs" ;;
	esac
}

# linear <sectors> <leg>
linear()
{
	echo "0 $1 linear $(dev "${2%:*}") ${2#*:}"
}

# The state of a volume: has it a (L)ive table, an (I)nactive one, is it
# (s)uspended, and is it (w)ritable or (r)ead-only?
attr()
{
	dm_out info -c --noheadings -o attr "$1" | tr -d ' '
}

# From the status of a volume to "<regions copied> <regions> <health of the
# legs> <health of the log>", where a memory log is "core".  Only its mirrors
# count, as pvmove has other pieces as well.
mirror_words()
{
	awk '
	{
		for (i = 1; i <= NF && $i != "mirror"; i++)
			;
		if (i > NF)
			next
		p = i + 2 + $(i + 1)
		if ($p !~ /^[0-9]+\/[0-9]+$/ || $(p + 2) !~ /^[A-Z]+$/)
			bad = 1
		split($p, n, "/")
		copied += n[1]
		all += n[2]
		now = $(p + 2) " " ($(p + 4) == "core" ? "core" : $NF)
		health = health == "" || health == now ? now : "mixed mixed"
	}
	END {
		if (bad)
			exit 1
		print copied + 0, all + 0, \
		    (health == "" ? "none none" : health)
	}'
}

mirror_state()
{
	local words

	words=$(dm_out status "$1" | mirror_words) ||
	    fail "cannot understand the status of $1"
	echo "$words"
}

# Predicates.
copied_some()
{
	exists "$1" || return 1
	set -- $(mirror_state "$1")
	[ "$1" -gt 0 ]
}

copied_all()
{
	set -- $(mirror_state "$1")
	[ "$2" -gt 0 ] && [ "$1" = "$2" ]
}

copying()
{
	exists "$1" || return 1
	set -- $(mirror_state "$1")
	[ "$1" -lt "$2" ]
}

# Nothing more will be copied: all of it was, or a leg has failed.
copy_over()
{
	set -- $(mirror_state "$1")
	[ "$2" -gt 0 ] || return 1
	case $3 in
	*[!A]*) return 0 ;;
	esac
	[ "$1" = "$2" ]
}

health_like()
{
	local pattern="$2"

	set -- $(mirror_state "$1")
	case "$3 $4" in
	$pattern) return 0 ;;
	esac
	return 1
}

# half_way <name>: wait until a part of it is copied.  If all of it already is,
# the case would test nothing.  (ok)
half_way()
{
	local name="$1"

	alive
	if [ -z "$DRY" ]; then
		wait_for 60 "the copy of $name to begin" copied_some "$name"
		set -- $(mirror_state "$name")
		[ "$1" -lt "$2" ] ||
		    fail "$name was copied too fast, so nothing is tested"
		evidence "$name: $1 of $2 regions were copied by then"
	fi
	ok "$name is being copied"
}

# Whatever was done since half_way was done during the copy.  (ok)
still_copying()
{
	local name="$1"

	alive
	if [ -z "$DRY" ]; then
		exists "$name" || fail "the copy of $name was over too soon"
		set -- $(mirror_state "$name")
		[ "$1" -lt "$2" ] || fail "the copy of $name was over too soon"
	fi
	ok "$name is still being copied"
}

# Wait until the driver says that all is copied.  Whether it really is, the
# test has to find out on the disks.  (ok)
in_sync()
{
	wait_for 300 "the copy of $1 to end" copied_all "$1"
	ok "$1 is in sync"
}

# health <name> <pattern>: of the legs and the log, "AA A" if all is well.  A
# failure may take a moment to show.  (ok)
health()
{
	wait_for 30 "$1 to be '$2'" health_like "$1" "$2"
	ok "the health of $1 is $2"
}

# legs_right <name for io> <leg>...: read directly from the disks.  (ok, one for
# each)
legs_right()
{
	local name="$1" leg

	shift
	for leg; do
		io_copy_right "$name" "the copy on disk ${leg%:*}" \
		    "$(disk "${leg%:*}")" "${leg#*:}"
	done
}

# truth <name for io> <volume> <leg>...: a copy that is said to be good is good,
# and there is one.  (ok, one for each leg)
truth()
{
	local name="$1" vol="$2" letters leg

	shift 2
	wait_for 300 "the copy of $vol to end" copy_over "$vol"
	letters=$([ -n "$DRY" ] || mirror_state "$vol" | cut -d ' ' -f 3)
	case $DRY$letters in
	[12]|*A*) ;;
	*) fail "$vol has no good copy: '$letters'" ;;
	esac
	for leg; do
		case $letters in
		A*)
			legs_right "$name" "$leg" ;;
		*)
			ok "the copy on disk ${leg%:*} is not in use" ;;
		esac
		letters=${letters#?}
	done
}

# guard <disk> <first> <sectors>: nobody may write to this disk outside of this
# area.
guard()
{
	io_new "before$1" "$(disk "$1")" "$2" 0
	io_new "after$1" "$(disk "$1")" $((MB * 2048 - $2 - $3)) $(($2 + $3))
}

# (ok, twice)
guards_right()
{
	io_right "before$1" "disk $1, before the volume"
	io_right "after$1" "disk $1, after the volume"
}

# The checksum of a disk, and how many sectors went into it.
disk_sum()
{
	out -t 300 iocheck sum -c $((MB * 2048)) "$(disk "$1")"
}

# Something that no volume has written.
scribble()
{
	cmd -t 300 dd if=/dev/urandom of="$(disk "$1")" bs=1m count="$MB" \
	    conv=notrunc msgfmt=quiet
}

# The kernel messages about disks that fail.  Whether there are any is up to the
# test: see kernel_must.
mirror_complaints_allowed()
{
	kernel_may 'dm mirror: (log device )?[0-9:]+ failed'
	kernel_may 'dm mirror: (read|write) error on [0-9:]+(, copy stopped)?'
}

complaints_allowed()
{
	mirror_complaints_allowed
}

# Nobody can repair what nobody knows of.
complaint_wanted()
{
	complaints_allowed
	kernel_must '.*mirror.*(fail|error).*'
}

# Wait until nothing more will be copied, be it that all is, or that a disk has
# failed.  (ok)
copy_ends()
{
	wait_for 300 "the copy of $1 to end" copy_over "$1"
	ok "the copy of $1 has ended"
}

# asked <name> <command> [argument]...: the same question all the time, as from a
# monitoring program, until "asked_enough name".
asked()
{
	local name="$1"

	shift
	start "asked_$name" sh -c 'while [ ! -e "$0" ]; do
		"$@" >/dev/null 2>&1 || { echo "no answer"; exit 1; }
	done' "$C/enough_$name" "$@"
}

# It was answered every time.  (ok)
asked_enough()
{
	: >"$C/enough_$1"
	finish "asked_$1"
	ok "every question about $1 was answered"
}

# The log knows that all copies are equal, so there is nothing to do.  (ok)
nothing_to_copy()
{
	set -- "$1" $(mirror_state "$1")
	alive
	[ -n "$DRY" ] || [ "$3" -gt 0 ] || fail "$1 is not mirrored"
	is "regions of $1 that are equal" "$2" "$3"
}
