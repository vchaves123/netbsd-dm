export PATH=/sbin:/usr/sbin:/bin:/usr/bin
cd /dmtest/step5b/tests || exit 1
mkdir -p ../final
one()
{
	n=$1 t=$2
	shift 2
	echo "== $n start $(date +%T)"
	sh ../probe.sh "$t" "$@" > ../final/$n.log 2>&1 </dev/null
	echo "== $n status $? $(date +%T)"
	grep -E "^(FAIL|PARTIAL)|PASS" ../final/$n.log
	echo "cases ok $(grep -c '^ok ' ../final/$n.log), failed $(grep -c '^FAIL  ' ../final/$n.log)"
}
for n in ${RUNS:-repair1 daemon replace stale repair2 lvconvert lifecycle boot repair3 event hold selftest}; do
	case $n in
	repair*) one $n t_repair.sh ;;
	event|hold) one $n t_$n.sh ON=kernel ;;
	selftest) one $n selftest.sh ;;
	*) one $n t_$n.sh ;;
	esac
done
echo "ALL DONE"
