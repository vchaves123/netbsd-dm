# under.sh: disks that can be made to fail, stall and come back, also with the
# driver in a rump server.  Sourced after the environment, by the tests that
# need it.

# A rump server has no disk that could be made to fail.  So in front of each one
# there is a linear volume, as the tests in the kernel have it.
if [ "$ON" = rump ]; then
	disks()
	{
		files "$1" "$2"
		power_on
		volumes_under
	}

	# Also after the power was off.
	volumes_under()
	{
		local i=0

		kernel_may 'Error target init function called!!'
		while [ $i -lt "$DISKS" ]; do
			vol "disk$i" "0 $((MB * 2048)) linear /d$i 0"
			i=$((i + 1))
		done
	}

	# Nothing in there can tell the block major of dm, which is the fixed one.
	dev()
	{
		echo "169:$(dm_out info -c --noheadings -o minor "disk$1" |
		    tr -d ' ')"
	}

	disk_fails()
	{
		switch "disk$1" "0 $((MB * 2048)) error"
	}

	# disk_has_bad_sectors <disk> <first> <count>
	disk_has_bad_sectors()
	{
		switch "disk$1" "0 $2 linear /d$1 0" "$2 $3 error" \
		    "$(($2 + $3)) $((MB * 2048 - $2 - $3)) linear /d$1 $(($2 + $3))"
	}

	# Requests to this disk are neither done nor refused.
	disk_stalls()
	{
		dm suspend "disk$1"
	}

	# It works again, with what it had when it failed.
	disk_is_back()
	{
		switch "disk$1" "0 $((MB * 2048)) linear /d$1 0"
	}
else
	volumes_under()
	{
		return 0
	}
fi

# The end of a case that still has volumes, but for "v".  The environment of the
# kernel takes its disks away by itself.
disks_gone()
{
	local i=0

	[ "$ON" = rump ] || return 0
	while [ $i -lt "$DISKS" ]; do
		vol_gone "disk$i"
		i=$((i + 1))
	done
}

all_gone()
{
	vol_gone v
	disks_gone
}
