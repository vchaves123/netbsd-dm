#!/bin/sh
# Mirror with a disk log: reload, failing legs, failing log.
. $(dirname $0)/failenv.sh
fail() { echo "FAIL: $*"; echo "status: $(dmsetup status m)"; exit 1; }

fresh || fail setup
mirror_create || fail create
waitsync
dmsetup table m
is_model /dev/rvnd1d || fail "initial copy"

# A clean log: nothing is copied again after a reload.
poke 1000 64 || fail write
dmsetup remove m
mirror_create || fail create2
[ "$(state)" = "$REGIONS/$REGIONS AA A" ] || fail "reload copied again: $(state)"
echo "ok reload"

# The second leg dies: writes go on, the failure is shown and remembered.
break_dev l1 || fail break
poke 2000 64 || fail "write with leg 1 dead"
poke 90000 64 || fail "write with leg 1 dead"
case "$(state)" in *" AD A") ;; *) fail "state $(state)";; esac
[ "$(state | cut -d' ' -f1)" != $REGIONS/$REGIONS ] || fail "degraded looks complete"
is_model $M || fail "read back degraded"
echo "ok leg 1 dead: $(state)"
dmsetup remove m
mend_dev l1 1 || fail mend
mirror_create || fail create3
sleep 1
case "$(state)" in *" AD A") ;; *) fail "failure forgotten: $(state)";; esac
# The stale leg must not be read: break the good one and nothing is left.
is_model $M || fail "stale data"
break_dev l0 || fail break0
dd if=$M bs=64k count=1 >/dev/null 2>&1 && fail "read the stale leg"
mend_dev l0 0 || fail mend0
echo "ok failure persists"
teardown

# The first leg dies: reads move to the second one, also after a reload.
fresh || fail setup4
mirror_create || fail create4
waitsync
break_dev l0 || fail break
is_model $M || fail "read with leg 0 dead"
poke 3000 128 || fail "write with leg 0 dead"
is_model $M || fail "read back with leg 0 dead"
is_model /dev/rvnd1d || fail "leg 1 content"
case "$(state)" in *" DA A") ;; *) fail "state $(state)";; esac
dmsetup remove m
mend_dev l0 0 || fail mend
mirror_create || fail create5
sleep 1
is_model $M || fail "stale first leg used after reload"
echo "ok leg 0 dead: $(state)"
poke 5000 8 || fail write5
break_dev l1 || fail break1
poke 7000 8 2>/dev/null && fail "write with no leg left"
echo "ok no leg left"
teardown

# The log dies: writes that cannot be marked are refused.
fresh || fail setup6
mirror_create || fail create6
waitsync
sleep 11		# let the marks be cleared
break_dev ml || fail break
poke 100 8 2>/dev/null && fail "write without a mark"
case "$(state)" in *" D") ;; *) fail "state $(state)";; esac
is_model $M || fail "read without log"
echo "ok log dead: $(state)"
teardown

# The destination dies during the first copy: never complete.
fresh || fail setup7
break_dev l1 || fail break
mirror_create || fail create7
sleep 2
case "$(state)" in *" AD A") ;; *) fail "state $(state)";; esac
[ "$(state | cut -d' ' -f1)" != $REGIONS/$REGIONS ] || fail "looks complete"
poke 100 8 || fail "write on the source"
echo "ok destination dead: $(state)"
teardown
lvm_cleanup
echo PASS
