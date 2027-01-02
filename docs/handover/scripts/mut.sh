#!/bin/sh
# mut.sh: the two deliberately broken plugins, and the module of version 1.0.0.
# The sources are put back, and what is right is built again at the end.
set -e
export PATH=/sbin:/usr/sbin:/bin:/usr/bin
S=/root/dm/step5b/src
P=external/gpl2/lvm2/dist/daemons/dmeventd/plugins/mirror/dmeventd_mirror.c
O=/root/dm/obj5b/root/dm/step5b/src
SO=external/gpl2/lvm2/lib/dmeventd-mirror/libdevmapper-event-lvm2mirror.so
mkdir -p /root/dm/step5b/mut
cd /root/dm/step5b
cp -p $S/$P mut/plugin.good
cp -p $S/sys/dev/dm/dm_target.c mut/dm_target.good

sed 's/if (before.synced != before.regions \&\&$/if (0 \&\&/' mut/plugin.good >$S/$P
! cmp -s mut/plugin.good $S/$P
sh build.sh dme >mut/build-noguard.log 2>&1
cp $O/$SO mut/noguard.so

sed 's/"vgreduce --removemissing %s"/"vgreduce --removemissing --force %s"/' mut/plugin.good >$S/$P
! cmp -s mut/plugin.good $S/$P
sh build.sh dme >mut/build-force.log 2>&1
cp $O/$SO mut/force.so
cp mut/plugin.good $S/$P

awk '/dm_target_alloc\("mirror"\)/ { m = 1 } m && /version\[1\] = 1;/ { sub(/= 1;/, "= 0;"); m = 0 } { print }' mut/dm_target.good >$S/sys/dev/dm/dm_target.c
! cmp -s mut/dm_target.good $S/sys/dev/dm/dm_target.c
sh build.sh dme >mut/build-v100.log 2>&1
cp $O/sys/modules/dm/dm.kmod mut/dm-v100.kmod
cp mut/dm_target.good $S/sys/dev/dm/dm_target.c

sh build.sh dme >mut/build-back.log 2>&1
cp $O/sys/modules/dm/dm.kmod mut/dm-good.kmod
tail -q -n1 mut/build-*.log
ls -l mut
