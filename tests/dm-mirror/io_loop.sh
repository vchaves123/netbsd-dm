#!/bin/sh
# Continuous verified I/O on a mounted file system, until $state/stop exists.
#
#   io_loop.sh <mount point> <state directory>
#
# $state/sample.sha lists existing files as "<sha256> <path>"; they are read
# and compared over and over, while new files are written under
# <mount point>/io, read back and compared later.  $state/progress gets one
# line per second: time, files written, files read, errors.
mnt=$1
state=$2
mkdir -p $mnt/io $state/sums
rm -f $state/stop $state/errors $state/sums/*
echo 0 >$state/written
echo 0 >$state/read

error() { echo "$(date +%T) $*" >>$state/errors; }

writer()
{
	n=0
	while [ ! -f $state/stop ]; do
		f=f$((n % 200))
		if [ -f $state/sums/$f ] &&
		    [ "$(sha256 -q $mnt/io/$f)" != "$(cat $state/sums/$f)" ]; then
			error "$f changed"
		fi
		dd if=/dev/urandom of=$state/new bs=4k count=$((n * 37 % 512 + 1)) \
		    2>/dev/null
		if cp $state/new $mnt/io/$f; then
			sha256 -q $state/new >$state/sums/$f
		else
			error "write $f"
		fi
		n=$((n + 1))
		echo $n >$state/written.tmp && mv $state/written.tmp $state/written
	done
}

reader()
{
	n=0
	while [ ! -f $state/stop ]; do
		while read sum path; do
			[ -f $state/stop ] && break
			[ "$(sha256 -q "$path")" = "$sum" ] || error "read $path"
			n=$((n + 1))
			echo $n >$state/read.tmp && mv $state/read.tmp $state/read
		done <$state/sample.sha
	done
}

writer &
reader &
while [ ! -f $state/stop ]; do
	echo "$(date +%T) $(cat $state/written) $(cat $state/read) $(cat $state/errors 2>/dev/null | wc -l)"
	sleep 1
done >$state/progress
wait
