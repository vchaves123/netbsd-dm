#!/bin/sh
# Performance profile of a raw disk with fio.  DESTROYS the data on it.
# On NetBSD fio needs fio-netbsd-chardev.patch, or threads that start at an
# offset of a raw disk silently do nothing.
# ONLY=<shell pattern> runs just the matching tests, without filling the disk.
#
#   disk-profile.sh <raw device> <output directory> [seconds per test]
FIO=${FIO:-fio}
dev=$1
out=$2
secs=${3:-20}
[ -c "$dev" ] && [ -n "$out" ] || { echo "usage: $0 <raw device> <outdir>"; exit 2; }
mkdir -p $out
size=20g

run() # <name> <rw> <block size> <concurrency> [extra fio options]
{
	_name=$1 _rw=$2 _bs=$3 _n=$4
	case $_name in ${ONLY:-*}) ;; *) return ;; esac
	shift 4
	case $_rw in
	rand*) _span="--size=$size" ;;
	# Separate streams, one per job.
	*) _span="--size=$((20480 / _n))m --offset_increment=$((20480 / _n))m" ;;
	esac
	$FIO --name=$_name --filename=$dev --ioengine=psync --thread \
	    --group_reporting --refill_buffers --randrepeat=0 --norandommap \
	    --time_based --ramp_time=3 --runtime=$secs --rw=$_rw --bs=$_bs \
	    --numjobs=$_n $_span --output-format=json \
	    --output=$out/$_name.json "$@" || echo "FAILED $_name"
}

# Real data first: reads of blocks never written are not real reads.
[ -n "$ONLY" ] || $FIO --name=fill --filename=$dev --ioengine=psync --thread --rw=write --bs=1m \
    --size=$size --refill_buffers --output-format=json --output=$out/fill.json ||
    exit 1

for bs in 4k 64k 1m; do
	for rw in read write randread randwrite; do
		for n in 1 8 32; do
			run $rw-$bs-$n $rw $bs $n
		done
	done
done
# A database-like mix, and writes that must be on stable storage.
for n in 1 8 32; do
	run randrw-8k-$n randrw 8k $n --rwmixread=70
done
run syncwrite-4k-1 randwrite 4k 1 --fsync=1
run syncwrite-4k-8 randwrite 4k 8 --fsync=1
echo DONE
