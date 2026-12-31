#!/bin/sh
# The whole machine goes down at once, by "reboot -n -q", with a mirror in use and
# in the middle of a pvmove.  The other tests only take the power from the disks;
# here the kernel starts from nothing as well.  It takes two steps:
#
#	t_power.sh start	prepares it all, and then the machine goes down
#	t_power.sh resume	when it is back: this gives the verdict
#
# Only "resume" can pass.  Until then nothing was tested.

. "$(dirname "$0")/lvmenv.sh"

SAVED=$WORK/power
MOVE=$(dmname pvmove0)

boot_time()
{
	out sysctl -n kern.boottime
}

prepare()
{
	local job

	plan 5
	disks 4 700
	mirrored_lv lv0 256 2 0 1
	linear_lv lv1 512 0
	lv_io lv0 256
	lv_io lv1 512
	in_sync "$(dmname lv0)"
	boot_time >"$C/boot"
	cmd sync
	pause 5
	cmd sync
	io_start lv0 -y -e
	io_start lv1 -y -e
	lvm_start pvmove pvmove -i 1 -n lv1 "$(pv 0)" "$(pv 3)"
	half_way "$MOVE"
	io_goes_on lv0
	io_goes_on lv1
	still_copying "$MOVE"
	cmd reboot -n -q
	pause 60
	[ -n "$DRY" ] || fail "the machine is still there"
	for job in io_lv0 io_lv1 pvmove; do
		finish_any $job
	done
	rm -f "$C"/*.unseen
}

case_resume()
{
	local before now name

	plan 22
	complaints_allowed
	[ -n "$DRY" ] || [ -s "$SAVED/boot" ] || fail "nothing was started"
	before=$([ -n "$DRY" ] || cat "$SAVED/boot")
	now=$(boot_time)
	[ -n "$DRY" ] || [ "$now" != "$before" ] ||
	    fail "the machine was not started again since $before"
	ok "the machine was started again"

	# The same disks, and what is known of them.
	DISKS=4 MB=700
	for name in vnd0 vnd1 vnd2 vnd3 lv0.model lv0.dev lv0.size lv0.at \
	    lv1.model lv1.dev lv1.size lv1.at; do
		[ -z "$DRY" ] || echo 0 >"$C/$name"
		cmd cp "$SAVED/$name" "$C/$name"
	done
	: >"$C/lv0.unseen"
	: >"$C/lv1.unseen"
	only_our_disks
	machine_on
	system_start
	like "layout" "$(layout)" "lv0=0+1/2 lv1=0+3"
	io_right lv0
	io_right lv1
	io_start lv0
	io_start lv1
	lvm_ok -t 600 pvmove -i 1
	lvm_idle
	in_sync "$(dmname lv0)"
	vg_is "lv0=0+1/2 lv1=3"
	io_goes_on lv0
	io_goes_on lv1
	io_stop lv0
	io_stop lv1
	copies_right lv0 2
	copies_right lv1 1
	again
	io_right lv0
	io_right lv1
	is "copies of lv1 in the driver" "$(mirror_state "$(dmname lv1)")" \
	    "0 0 none none"
	nothing_to_copy "$(dmname lv0)"
	cmd rm -r "$SAVED"
}

case ${1:-} in
start)
	echo "The machine goes down in a minute.  When it is back: $0 resume"
	eval 'case_start() { prepare; }'
	cases start ;;
resume)
	if [ -z "$DRY" ] && [ -d "$T/start" ]; then
		rm -rf "$SAVED"
		mv "$T/start" "$SAVED" || die "cannot keep $T/start"
	fi
	cases resume ;;
*)
	die "first \"t_power.sh start\", and then \"t_power.sh resume\"" ;;
esac
