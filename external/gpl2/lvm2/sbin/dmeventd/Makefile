# The daemon that waits for events of volumes, and hands them to plugins, which
# it opens with dlopen().  Built only with LVM2_DMEVENTD=yes, see
# ../../lvm2tools.mk.

USE_FORT?=	no
NOLINT=		#defined
MKMAN=		no

.include "../../lvm2tools.mk"

PROG=		dmeventd
BINDIR=		/sbin
SRCS=		dmeventd.c

CPPFLAGS+=	-I${LVM2_DISTDIR}/include -I${LIBDEVMAPPER_DISTDIR} \
		-I${LIBDEVMAPPER_DISTDIR}/misc -D__NetBSD__

LIBDEVMAPPER_OBJDIR!=	cd ${LIBDEVMAPPER_SRCDIR} && ${PRINTOBJDIR}
LDADD+=		-L${LIBDEVMAPPER_OBJDIR} -ldevmapper
DPADD+=		${LIBDEVMAPPER_OBJDIR}/libdevmapper.so

LIBDM_OBJDIR!=	cd ${LIBDM_SRCDIR} && ${PRINTOBJDIR}
LDADD+=		-L${LIBDM_OBJDIR} -ldm -lprop -lpthread
DPADD+=		${LIBDM_OBJDIR}/libdm.so

.PATH:	${LIBDMEVENT_DISTDIR}

.include <bsd.prog.mk>
