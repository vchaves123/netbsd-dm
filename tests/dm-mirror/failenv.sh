# Sourced by the failure tests (real kernel): the two legs and the log of a
# mirror are dm linear devices over vnd disks, so that one can be "broken"
# by loading an error table into it.
. $(dirname $0)/lvmenv.sh
SECT=131072		# 64 MiB
REGIONS=1024		# of 128 sectors each
M=/dev/mapper/rm
MODEL=$W/model

attach()
{
	lvm_attach
}

# part <name> <vnd number>
part()
{
	dmsetup create $1 --table "0 $SECT linear /dev/vnd$2d 0" >/dev/null
}

devno()
{
	echo "$(dmsetup info -c --noheadings -o major $1 | tr -d ' '):$(dmsetup info -c --noheadings -o minor $1 | tr -d ' ')"
}

swap()
{
	dmsetup suspend $1 && dmsetup load $1 --table "$2" && dmsetup resume $1
}
break_dev() { swap $1 "0 $SECT error"; }
mend_dev() { swap $1 "0 $SECT linear /dev/vnd$2d 0"; }

mirror_create()
{
	dmsetup create m --table \
	    "0 $SECT mirror disk 2 $(devno ml) 128 2 $(devno l0) 0 $(devno l1) 0" \
	    >/dev/null
}

# "synced/total health loghealth"
state()
{
	dmsetup status m | awk '{ print $(NF-6), $(NF-4), $NF }'
}

waitsync()
{
	_n=0
	until [ "$(state | cut -d' ' -f1)" = $REGIONS/$REGIONS ]; do
		_n=$((_n + 1))
		[ $_n -lt 600 ] || fail "sync stuck: $(dmsetup status m)"
		sleep 0.1
	done
}

teardown()
{
	for d in m l0 l1 ml; do dmsetup remove $d 2>/dev/null; done
}

# poke <sector> <count>: random data into the mirror and into the model.
poke()
{
	dd if=/dev/urandom of=$W/chunk bs=512 count=$2 2>/dev/null
	dd if=$W/chunk of=$M bs=512 seek=$1 2>/dev/null || return 1
	dd if=$W/chunk of=$MODEL bs=512 seek=$1 conv=notrunc 2>/dev/null
}

sum() { dd if=$1 bs=64k count=1024 2>/dev/null | sha256 -q; }
is_model() { [ "$(sum $1)" = "$(sum $MODEL)" ]; }

fresh()
{
	teardown
	lvm_cleanup
	mkdir -p $W
	for i in 0 1 2; do
		dd if=/dev/zero of=$W/pv$i.img bs=1m count=64 2>/dev/null
	done
	dd if=/dev/urandom of=$MODEL bs=1m count=64 2>/dev/null
	cp $MODEL $W/pv0.img
	attach
	part l0 0 && part l1 1 && part ml 2
}
