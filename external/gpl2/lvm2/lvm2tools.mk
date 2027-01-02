#	$NetBSD: lvm2tools.mk,v 1.7 2020/06/01 00:34:25 kamil Exp $

.include <bsd.own.mk>

LVM2_SRCDIR=	${NETBSDSRCDIR}/external/gpl2/lvm2
LVM2_DISTDIR=	${NETBSDSRCDIR}/external/gpl2/lvm2/dist

LIBDEVMAPPER_SRCDIR=		${LVM2_SRCDIR}/lib/libdevmapper
LIBDEVMAPPER_DISTDIR=		${LVM2_DISTDIR}/libdm
LIBDEVMAPPER_INCLUDE=		${LVM2_DISTDIR}/include

LIBDM_SRCDIR=			${NETBSDSRCDIR}/lib/libdm

# root:operator [cb]rw-r-----
CPPFLAGS+=-DDM_DEVICE_UID=0 -DDM_DEVICE_GID=5 -DDM_DEVICE_MODE=0640 \
	  -DDM_CONTROL_DEVICE_MODE=0660 -DLVM_LOCKDIR_MODE=0770

#
#LIBDEVMAPPER_OBJDIR.libdevmapper=${LIBDEVMAPPER_SRCDIR}/lib/libdevmapper/
#
#.if !defined(LVM2OBJDIR.liblvm)
#LVM2OBJDIR.liblvm!=	cd ${LVM2_SRCDIR}/lib/liblvm && ${PRINTOBJDIR}
#.MAKEOVERRIDES+=	LVM2OBJDIR.liblvm 
#.endif
#
#LVM2.liblvm=	${LVM2OBJDIR.liblvm}/liblvm.a

# dmeventd, its client library and mirror plugin, and an lvm that hands volumes
# over to it.  With it "no" none of that is built.  The default is "yes", as
# lvm asks the driver to hold the writes of a mirror with a dead disk, and the
# daemon is what lets them go.
LVM2_DMEVENTD?=		yes

# The sources of the lvm commands but for lvm.c, which has main().
LVM2_TOOL_SRCS=	dumpconfig.c formats.c lvchange.c lvconvert.c lvcreate.c \
		lvdisplay.c lvextend.c lvmchange.c lvmcmdline.c \
		lvmdiskscan.c lvreduce.c lvremove.c lvrename.c lvresize.c \
		lvscan.c polldaemon.c pvchange.c pvck.c pvcreate.c \
		pvdisplay.c pvmove.c pvremove.c pvresize.c pvscan.c \
		reporter.c segtypes.c toollib.c vgcfgbackup.c \
		vgcfgrestore.c vgchange.c vgck.c vgconvert.c vgcreate.c \
		vgdisplay.c vgexport.c vgextend.c vgimport.c vgmerge.c \
		vgmknodes.c vgreduce.c vgremove.c vgrename.c vgscan.c \
		vgsplit.c

.if ${LVM2_DMEVENTD} == "yes"
# Where the daemon and its files are; a test puts them elsewhere.
LVM2_DMEVENTD_PATH?=		/sbin/dmeventd
LVM2_DMEVENTD_PIDFILE?=		/var/run/dmeventd.pid
LVM2_DMEVENTD_FIFO_CLIENT?=	/var/run/dmeventd-client
LVM2_DMEVENTD_FIFO_SERVER?=	/var/run/dmeventd-server

LIBDMEVENT_SRCDIR=	${LVM2_SRCDIR}/lib/libdevmapper-event
LIBDMEVENT_DISTDIR=	${LVM2_DISTDIR}/daemons/dmeventd

CPPFLAGS+=	-DDMEVENTD -I${LIBDMEVENT_DISTDIR} \
		-DDMEVENTD_PATH=\"${LVM2_DMEVENTD_PATH}\" \
		-DDMEVENTD_PIDFILE=\"${LVM2_DMEVENTD_PIDFILE}\" \
		-DDM_EVENT_FIFO_CLIENT=\"${LVM2_DMEVENTD_FIFO_CLIENT}\" \
		-DDM_EVENT_FIFO_SERVER=\"${LVM2_DMEVENTD_FIFO_SERVER}\"
.endif
