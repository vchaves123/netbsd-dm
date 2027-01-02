#	$NetBSD: Makefile,v 1.1 2008/12/22 00:57:58 haad Exp $

SUBDIR=	libdevmapper liblvm 

.include <bsd.own.mk>

.if ${LVM2_DMEVENTD:Uyes} == "yes"
SUBDIR+=	.WAIT libdevmapper-event .WAIT dmeventd-mirror
.endif

.include <bsd.subdir.mk>
