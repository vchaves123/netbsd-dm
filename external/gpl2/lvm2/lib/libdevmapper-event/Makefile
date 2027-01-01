# The client library of dmeventd, used by lvm.  Built only with
# LVM2_DMEVENTD=yes, see ../../lvm2tools.mk.

USE_SHLIBDIR=	yes
USE_FORT?=	no
NOLINT=		#defined
MKPROFILE=	no

.include "../../lvm2tools.mk"

LIB=		devmapper-event

CPPFLAGS+=	-I${LIBDEVMAPPER_DISTDIR} \
		-I${LIBDEVMAPPER_DISTDIR}/misc \
		-I${LVM2_DISTDIR}/include \
		-D__NetBSD__

LIBDPLIBS+=	devmapper ${LIBDEVMAPPER_SRCDIR}

SRCS=		libdevmapper-event.c

.PATH:	${LIBDMEVENT_DISTDIR}

.include <bsd.lib.mk>
