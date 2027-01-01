# The mirror plugin of dmeventd.  It runs lvm commands inside the daemon, so it
# holds all of lvm but lvm.c, and lvmcmdlib.c and lvm2cmd.c instead of that.
# Built only with LVM2_DMEVENTD=yes, see ../../lvm2tools.mk.

USE_SHLIBDIR=	yes
USE_FORT?=	no
NOLINT=		#defined
MKPROFILE=	no
MKSTATICLIB=	no
MKPICINSTALL=	no

.include "../../lvm2tools.mk"

LIB=		devmapper-event-lvm2mirror

CWARNFLAGS.clang+=	-Wno-parentheses

CPPFLAGS+=	-I${LVM2_DISTDIR}/lib -I${LVM2_DISTDIR}/include \
		-I. -I${LIBDEVMAPPER_INCLUDE} -I${LVM2_DISTDIR}/tools \
		-I${LIBDEVMAPPER_DISTDIR}
CPPFLAGS+=	-DLVM_SHARED_PATH=\"/sbin/lvm\"

.include <bsd.own.mk>

# As for lvm itself, because of its use of alloca().
.if defined(USE_SSP) && (${USE_SSP} != "no")
CPPFLAGS+=	-Wno-stack-protector
.endif

SRCS=		dmeventd_mirror.c lvmcmdlib.c lvm2cmd.c ${LVM2_TOOL_SRCS}

LIBLVM_OBJDIR!=	cd ${LVM2_SRCDIR}/lib/liblvm && ${PRINTOBJDIR}
LDADD+=		${LIBLVM_OBJDIR}/liblvm_pic.a
DPADD+=		${LIBLVM_OBJDIR}/liblvm_pic.a

# The same shared libdevmapper as the daemon has.
LIBDPLIBS+=	devmapper-event	${LIBDMEVENT_SRCDIR}
LIBDPLIBS+=	devmapper	${LIBDEVMAPPER_SRCDIR}
LIBDPLIBS+=	dm		${LIBDM_SRCDIR}
LIBDPLIBS+=	prop		${NETBSDSRCDIR}/lib/libprop

.PATH:	${LVM2_DISTDIR}/tools ${LIBDMEVENT_DISTDIR}/plugins/mirror

.include <bsd.lib.mk>
