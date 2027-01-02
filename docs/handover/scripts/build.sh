#!/bin/sh
# build.sh dme|def: build from the copy in /root/dm/step5b/src
export PATH=/sbin:/usr/sbin:/bin:/usr/bin
S=/root/dm/step5b/src
export NETBSDSRCDIR=$S
BASE="-I$S/lib/libdm"
case $1 in
dme)
	export MAKEOBJDIRPREFIX=/root/dm/obj5b
	T=/dmtest/obj5b/dmtest/step5b/src/external/gpl2/lvm2
	export LVM2_DMEVENTD=yes
	export LVM2_DMEVENTD_PATH=$T/sbin/dmeventd/dmeventd
	export LVM2_DMEVENTD_PIDFILE=/dmtest/step5b/run/dmeventd.pid
	export LVM2_DMEVENTD_FIFO_CLIENT=/dmtest/step5b/run/dmeventd-client
	export LVM2_DMEVENTD_FIFO_SERVER=/dmtest/step5b/run/dmeventd-server
	DIRS="sys/modules/dm sys/rump/dev/lib/libdm lib/libprop lib/libdm external/gpl2/lvm2" ;;
def)
	export MAKEOBJDIRPREFIX=/root/dm/step5b/objdefault
	BASE="$BASE -fmacro-prefix-map=$S=/usr/src"
	DIRS="lib/libprop lib/libdm external/gpl2/lvm2" ;;
*)	exit 2 ;;
esac
mkdir -p $MAKEOBJDIRPREFIX
for d in $DIRS; do
	echo "== $d"
	(cd $S/$d && env CPPFLAGS="$BASE" make -j2 USETOOLS=no obj &&
	    env CPPFLAGS="$BASE" make -j2 USETOOLS=no dependall) ||
	    { echo "FAILED in $d"; exit 1; }
done
echo BUILD OK
