export PATH=/sbin:/usr/sbin:/bin:/usr/bin
cd /dmtest/step5b/tests || exit 1
M=/dmtest/step5b/mut
K=/dmtest/obj5b/dmtest/step5b/src/sys/modules/dm/dm.kmod
while pgrep -f t_repair.sh >/dev/null; do sleep 10; done
echo "== noguard"
ONLY=only_complete_copy sh ../probe.sh t_repair.sh REPAIR_PLUGIN=$M/noguard.so
echo "== noguard, the data"
rm -f ../probe/g.log
WORK=/dmtest/step5b/work-g REPAIR_PLUGIN=$M/noguard.so sh ../probe.sh ../probe/t_g.sh REPAIR_PLUGIN=$M/noguard.so
cut -c1-600 ../probe/g.log
echo "== force"
ONLY=only_that_volume sh ../probe.sh t_repair.sh REPAIR_PLUGIN=$M/force.so
echo "== version 1.0.0"
cp -p $K $M/dm-good.kmod && cp $M/dm-v100.kmod $K
ONLY=first_leg sh ../probe.sh t_repair.sh
cp $M/dm-good.kmod $K
cmp $K $M/dm-good.kmod && echo "module put back"
