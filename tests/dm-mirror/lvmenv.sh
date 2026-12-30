# Sourced by the LVM tests, which run on the real kernel: three file-backed
# vnd disks and an LVM configuration that sees nothing else.
# Needs root, the new dm module loaded and vnd0-vnd2 free.
# An lvm built from the patched sources, if present, goes first.
PATH=/root/dm/bin:$PATH:/sbin:/usr/sbin
W=${W:-/root/dm/lvm}
export LVM_SYSTEM_DIR=$W/etc
VG=dmtest
PV0=/dev/rvnd0d PV1=/dev/rvnd1d PV2=/dev/rvnd2d
RLV=/dev/mapper/r$VG-lv0
LV=/dev/mapper/$VG-lv0

lvm_attach()
{
	mkdir -p $LVM_SYSTEM_DIR $W/mnt
	printf 'devices {\n    filter = [ "a|^/dev/rvnd[0-9]d$|", "r|.*|" ]\n}\n' \
	    >$LVM_SYSTEM_DIR/lvm.conf
	for i in 0 1 2; do
		vnconfig -l vnd$i | grep -q 'not in use' &&
		    vnconfig vnd$i $W/pv$i.img
	done
	return 0
}

lvm_cleanup()
{
	umount $W/mnt 2>/dev/null
	lvm vgremove -f $VG >/dev/null 2>&1
	for i in 0 1 2; do vnconfig -u vnd$i 2>/dev/null; done
	rm -f $W/pv?.img
}

# lvm_setup <size of lv0> <MiB per disk>
lvm_setup()
{
	lvm_cleanup
	mkdir -p $W
	for i in 0 1 2; do
		dd if=/dev/zero of=$W/pv$i.img bs=1m count=$2 2>/dev/null
	done
	lvm_attach
	lvm pvcreate -ff -y $PV0 $PV1 $PV2 >/dev/null &&
	lvm vgcreate $VG $PV0 $PV1 $PV2 >/dev/null &&
	lvm lvcreate -L $1 -n lv0 $VG $PV0 >/dev/null
}

# The disks lv0 currently lives on, e.g. "/dev/rvnd1(0)".
lv_devices()
{
	lvm lvs --noheadings -o devices $VG/lv0 2>/dev/null | tr -d ' ' |
	    tr '\n' ' ' | sed 's/ $//'
}
