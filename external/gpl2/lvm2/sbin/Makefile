#	$NetBSD: Makefile,v 1.1 2008/12/22 00:57:58 haad Exp $

SUBDIR= dmsetup	lvm

.include <bsd.own.mk>

.if ${LVM2_DMEVENTD:Uyes} == "yes"
SUBDIR+=	dmeventd
.endif

.include <bsd.subdir.mk>
