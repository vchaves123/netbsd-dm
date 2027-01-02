# Takes down what a failed case of this directory has left.
export PATH=/sbin:/usr/sbin:/bin:/usr/bin
for n in $(dmsetup ls | awk "/^dmtest-lv[0-9]\t/ { print \$1 }"); do
	set -- $(dmsetup table $n)
	echo "0 $2 error" >/tmp/p5b.tl
	dmsetup reload $n /tmp/p5b.tl && dmsetup resume $n
	rm /tmp/p5b.tl
done
sleep 3
for i in 1 2 3; do
	for n in $(dmsetup ls | awk "/^dmtest-/ { print \$1 }"); do dmsetup remove $n; done
done
for i in 0 1 2 3; do ccdconfig -u ccd$i 2>/dev/null; done
for n in $(dmsetup ls | awk "/^disk[0-9]\t/ { print \$1 }"); do dmsetup remove $n; done
for i in 0 1 2 3; do vnconfig -u vnd$i 2>/dev/null; done
dmsetup ls; ccdconfig -g 2>&1; ls /dev/mapper; modunload dm && modload dm; modstat -n dm
ps ax -o pid,command | egrep "iocheck|dmeventd|limit -p|lvm " | grep -v "grep\|tail"
