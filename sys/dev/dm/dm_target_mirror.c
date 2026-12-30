/*
 * Copyright (c) 2009 The NetBSD Foundation, Inc.
 * All rights reserved.
 *
 * This code is derived from software contributed to The NetBSD Foundation
 * by Adam Hamsik.
 *
 * Redistribution and use in source and binary forms, with or without
 * modification, are permitted provided that the following conditions
 * are met:
 * 1. Redistributions of source code must retain the above copyright
 *    notice, this list of conditions and the following disclaimer.
 * 2. Redistributions in binary form must reproduce the above copyright
 *    notice, this list of conditions and the following disclaimer in the
 *    documentation and/or other materials provided with the distribution.
 *
 * THIS SOFTWARE IS PROVIDED BY THE NETBSD FOUNDATION, INC. AND CONTRIBUTORS
 * ``AS IS'' AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED
 * TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR
 * PURPOSE ARE DISCLAIMED.  IN NO EVENT SHALL THE FOUNDATION OR CONTRIBUTORS
 * BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR
 * CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF
 * SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS
 * INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
 * CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE)
 * ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE
 * POSSIBILITY OF SUCH DAMAGE.
 */
#include <sys/cdefs.h>
__KERNEL_RCSID(0, "$NetBSD$");

/*
 * device-mapper mirror target.
 *
 * Every write goes to all legs; reads come from the first good leg.  A
 * kernel thread copies the first leg to the others, one region at a time.
 * Writes touching the region being copied are held until the copy is done,
 * so the legs cannot diverge.  The progress is kept in memory only ("core"
 * log): the copy starts over when the table is loaded again.
 *
 * Table line, as written by lvm(8):
 *   mirror core <#args> <region sectors> [nosync|sync] [block_on_error]
 *       <#legs> <device> <offset> ... [<#features> <feature> ...]
 */

#include <sys/types.h>
#include <sys/param.h>
#include <sys/buf.h>
#include <sys/bufq.h>
#include <sys/condvar.h>
#include <sys/dkio.h>
#include <sys/kmem.h>
#include <sys/kthread.h>
#include <sys/mutex.h>
#include <sys/queue.h>

#include "dm.h"

#define MIRROR_MAX_LEGS		8
#define MIRROR_NO_REGION	UINT64_MAX

struct mirror_leg {
	dm_pdev_t *pdev;
	uint64_t offset;		/* in DEV_BSIZE units */
	bool failed;			/* a write to it failed */
};

struct mirror_write;

struct mirror_part {
	struct mirror_write *mw;
	unsigned int leg;
};

/* A write in flight. */
struct mirror_write {
	struct mirror_config *mc;
	struct buf *bp;			/* request to complete */
	uint64_t first, last;		/* regions written */
	unsigned int pending;		/* legs not done yet */
	unsigned int good;		/* bitmap of legs written */
	TAILQ_ENTRY(mirror_write) entry;
	struct mirror_part part[MIRROR_MAX_LEGS];
};

struct mirror_config {
	unsigned int nlegs;
	struct mirror_leg leg[MIRROR_MAX_LEGS];
	uint64_t region_size;		/* in DEV_BSIZE units */
	uint64_t nregions;
	uint64_t length;		/* in DEV_BSIZE units */
	bool nosync;

	kmutex_t mtx;
	kcondvar_t cv;			/* a write or the copy ended */
	TAILQ_HEAD(, mirror_write) writes;
	struct bufq_state *held;	/* writes waiting for the copy */
	uint64_t synced;		/* regions [0, synced) are equal */
	uint64_t copying;		/* region being copied */
	bool copy_error;		/* reading the source failed */
	bool stop;
	bool copying_thread;		/* the copy thread is running */
};

static void mirror_write_start(struct mirror_config *, struct buf *);

/* The first leg a read may be served from, or -1. */
static int
mirror_read_leg(struct mirror_config *mc)
{
	unsigned int i;

	KASSERT(mutex_owned(&mc->mtx));

	if (!mc->leg[0].failed)
		return 0;
	if (mc->synced < mc->nregions)
		return -1;
	for (i = 1; i < mc->nlegs; i++)
		if (!mc->leg[i].failed)
			return i;
	return -1;
}

static void
mirror_complete(struct buf *bp, int error)
{

	bp->b_error = error;
	bp->b_resid = error ? bp->b_bcount : 0;
	biodone(bp);
}

static void
mirror_write_finish(struct mirror_write *mw)
{
	struct mirror_config *mc = mw->mc;
	struct buf *bp = mw->bp;
	bool ok;

	mutex_enter(&mc->mtx);
	/*
	 * Where the legs are not equal yet only the source counts, elsewhere
	 * any good copy will do.
	 */
	if (mw->last >= mc->synced)
		ok = (mw->good & 1) != 0;
	else
		ok = mw->good != 0;
	TAILQ_REMOVE(&mc->writes, mw, entry);
	cv_broadcast(&mc->cv);
	mutex_exit(&mc->mtx);

	kmem_intr_free(mw, sizeof(*mw));
	mirror_complete(bp, ok ? 0 : EIO);
}

static void
mirror_write_done(struct buf *bp)
{
	struct mirror_part *part = bp->b_private;
	struct mirror_write *mw = part->mw;
	struct mirror_config *mc = mw->mc;
	const unsigned int leg = part->leg;
	bool last;

	mutex_enter(&mc->mtx);
	if (bp->b_error == 0 && bp->b_resid == 0)
		mw->good |= 1U << leg;
	else if (!mc->leg[leg].failed) {
		mc->leg[leg].failed = true;
		printf("dm mirror: write error on %s\n",
		    mc->leg[leg].pdev->udev_name);
	}
	last = --mw->pending == 0;
	mutex_exit(&mc->mtx);

	putiobuf(bp);
	if (last)
		mirror_write_finish(mw);
}

/*
 * Send a write to all legs, or hold it if its region is being copied.
 */
static void
mirror_write_start(struct mirror_config *mc, struct buf *bp)
{
	struct mirror_write *mw;
	struct buf *clone[MIRROR_MAX_LEGS];
	unsigned int legs[MIRROR_MAX_LEGS];
	uint64_t first, last;
	unsigned int i, n;

	first = bp->b_blkno / mc->region_size;
	last = (bp->b_blkno + howmany(bp->b_bcount, DEV_BSIZE) - 1) /
	    mc->region_size;

	mw = kmem_intr_alloc(sizeof(*mw), KM_SLEEP);
	mw->mc = mc;
	mw->bp = bp;
	mw->first = first;
	mw->last = last;
	mw->good = 0;

	mutex_enter(&mc->mtx);
	if (mc->copying >= first && mc->copying <= last) {
		bufq_put(mc->held, bp);
		mutex_exit(&mc->mtx);
		kmem_intr_free(mw, sizeof(*mw));
		return;
	}
	for (i = 0, n = 0; i < mc->nlegs; i++) {
		struct buf *nbp;

		if (mc->leg[i].failed)
			continue;
		mw->part[n].mw = mw;
		mw->part[n].leg = i;

		nbp = getiobuf(NULL, true);
		nbp->b_flags = bp->b_flags &
		    (B_READ | B_PHYS | B_RAW | B_MEDIA_FLAGS);
		nbp->b_cflags = BC_BUSY;
		nbp->b_data = bp->b_data;
		nbp->b_bcount = nbp->b_bufsize = bp->b_bcount;
		nbp->b_blkno = bp->b_blkno + mc->leg[i].offset;
		nbp->b_proc = bp->b_proc;
		nbp->b_iodone = mirror_write_done;
		nbp->b_private = &mw->part[n];
		BIO_COPYPRIO(nbp, bp);
		legs[n] = i;
		clone[n++] = nbp;
	}
	mw->pending = n;
	TAILQ_INSERT_TAIL(&mc->writes, mw, entry);
	mutex_exit(&mc->mtx);

	if (n == 0) {
		mirror_write_finish(mw);
		return;
	}
	/* mw may be gone as soon as the last clone was issued. */
	for (i = 0; i < n; i++)
		VOP_STRATEGY(mc->leg[legs[i]].pdev->pdev_vnode, clone[i]);
}

/* Synchronous transfer used by the copy thread. */
static int
mirror_copy_io(struct mirror_leg *leg, int rw, uint64_t blkno, void *data,
    size_t len)
{
	struct buf *bp;
	int error;

	bp = getiobuf(NULL, true);
	bp->b_flags = rw;
	bp->b_cflags = BC_BUSY;
	bp->b_data = data;
	bp->b_bcount = bp->b_bufsize = bp->b_resid = len;
	bp->b_blkno = leg->offset + blkno;
	VOP_STRATEGY(leg->pdev->pdev_vnode, bp);
	error = biowait(bp);
	if (error == 0 && bp->b_resid != 0)
		error = EIO;
	putiobuf(bp);

	return error;
}

/*
 * Copy one region from the first leg to the others.  Returns false if the
 * copy cannot go on.
 */
static bool
mirror_copy_region(struct mirror_config *mc, uint64_t region, void *data)
{
	uint64_t blkno, end;
	unsigned int i;
	size_t len;

	blkno = region * mc->region_size;
	end = MIN(blkno + mc->region_size, mc->length);

	for (; blkno < end; blkno += len / DEV_BSIZE) {
		len = MIN((end - blkno) * DEV_BSIZE, MAXPHYS);

		if (mirror_copy_io(&mc->leg[0], B_READ, blkno, data, len)) {
			printf("dm mirror: read error on %s\n",
			    mc->leg[0].pdev->udev_name);
			mutex_enter(&mc->mtx);
			mc->copy_error = true;
			mutex_exit(&mc->mtx);
			return false;
		}
		for (i = 1; i < mc->nlegs; i++) {
			if (mirror_copy_io(&mc->leg[i], B_WRITE, blkno, data,
			    len) == 0)
				continue;
			printf("dm mirror: write error on %s\n",
			    mc->leg[i].pdev->udev_name);
			mutex_enter(&mc->mtx);
			mc->leg[i].failed = true;
			mutex_exit(&mc->mtx);
			return false;
		}
	}

	return true;
}

static bool
mirror_region_busy(struct mirror_config *mc, uint64_t region)
{
	struct mirror_write *mw;

	TAILQ_FOREACH(mw, &mc->writes, entry)
		if (mw->first <= region && region <= mw->last)
			return true;
	return false;
}

static bool
mirror_degraded(struct mirror_config *mc)
{
	unsigned int i;

	for (i = 0; i < mc->nlegs; i++)
		if (mc->leg[i].failed)
			return true;
	return false;
}

static void
mirror_copy_thread(void *arg)
{
	struct mirror_config *mc = arg;
	struct buf *bp;
	uint64_t region;
	void *data;
	bool ok = true;

	data = kmem_alloc(MAXPHYS, KM_SLEEP);

	mutex_enter(&mc->mtx);
	while (ok && !mc->stop && mc->synced < mc->nregions &&
	    !mirror_degraded(mc)) {
		/* Hold new writes and let the running ones finish. */
		region = mc->copying = mc->synced;
		while (mirror_region_busy(mc, region))
			cv_wait(&mc->cv, &mc->mtx);
		mutex_exit(&mc->mtx);

		ok = mirror_copy_region(mc, region, data);

		mutex_enter(&mc->mtx);
		if (ok && !mirror_degraded(mc))
			mc->synced++;
		mc->copying = MIRROR_NO_REGION;
		while ((bp = bufq_get(mc->held)) != NULL) {
			mutex_exit(&mc->mtx);
			mirror_write_start(mc, bp);
			mutex_enter(&mc->mtx);
		}
	}
	mutex_exit(&mc->mtx);

	kmem_free(data, MAXPHYS);

	mutex_enter(&mc->mtx);
	mc->copying_thread = false;
	cv_broadcast(&mc->cv);
	mutex_exit(&mc->mtx);
	/* mc may be freed from here on. */
	kthread_exit(0);
}

int
dm_target_mirror_init(dm_table_entry_t *table_en, int argc, char **argv)
{
	struct mirror_config *mc;
	unsigned int i, nargs, nlegs;
	uint64_t region_size;
	bool nosync = false;
	int ai;

	/* Only the in-memory log is supported. */
	if (argc < 3 || strcmp(argv[0], "core") != 0) {
		printf("dm mirror: unsupported log type\n");
		return EINVAL;
	}
	nargs = atoi64(argv[1]);
	if (nargs < 1 || nargs > 3 || argc < 3 + (int)nargs)
		return EINVAL;
	region_size = atoi64(argv[2]);
	if (region_size < 8 || region_size > (1 << 22) ||
	    !powerof2(region_size))
		return EINVAL;
	for (i = 1; i < nargs; i++) {
		if (strcmp(argv[2 + i], "nosync") == 0)
			nosync = true;
		else if (strcmp(argv[2 + i], "sync") != 0 &&
		    strcmp(argv[2 + i], "block_on_error") != 0)
			return EINVAL;
	}
	ai = 2 + nargs;
	nlegs = atoi64(argv[ai++]);
	if (nlegs < 2 || nlegs > MIRROR_MAX_LEGS ||
	    argc < ai + 2 * (int)nlegs)
		return EINVAL;

	mc = kmem_zalloc(sizeof(*mc), KM_SLEEP);
	mc->region_size = region_size;
	mc->length = table_en->length;
	mc->nregions = howmany(mc->length, region_size);
	mc->nosync = nosync;
	mc->synced = nosync ? mc->nregions : 0;
	mc->copying = MIRROR_NO_REGION;
	mutex_init(&mc->mtx, MUTEX_DEFAULT, IPL_NONE);
	cv_init(&mc->cv, "dmmirror");
	TAILQ_INIT(&mc->writes);
	bufq_alloc(&mc->held, "fcfs", 0);
	/*
	 * From here on the caller, which destroys the entry if we fail,
	 * cleans up through dm_target_mirror_destroy().
	 */
	table_en->target_config = mc;

	for (i = 0; i < nlegs; i++) {
		struct mirror_leg *leg = &mc->leg[i];
		uint64_t numblks;

		if ((leg->pdev = dm_pdev_insert(argv[ai++])) == NULL)
			return ENOENT;
		leg->offset = atoi64(argv[ai++]);
		mc->nlegs++;
		dm_table_add_deps(table_en, leg->pdev);

		numblks = leg->pdev->pdev_numsec *
		    (leg->pdev->pdev_secsize / DEV_BSIZE);
		if (leg->offset + mc->length > numblks)
			return EINVAL;
	}

	return 0;
}

/* Status line: <#legs> <device> ... <synced>/<regions> 1 <health> 1 core */
char *
dm_target_mirror_info(void *target_config)
{
	struct mirror_config *mc = target_config;
	char health[MIRROR_MAX_LEGS + 1];
	uint64_t synced;
	unsigned int i;
	char *params;
	size_t off;

	params = kmem_alloc(DM_MAX_PARAMS_SIZE, KM_SLEEP);
	off = snprintf(params, DM_MAX_PARAMS_SIZE, "%u", mc->nlegs);
	for (i = 0; i < mc->nlegs; i++)
		off += snprintf(params + off, DM_MAX_PARAMS_SIZE - off, " %s",
		    mc->leg[i].pdev->udev_name);

	mutex_enter(&mc->mtx);
	synced = mc->synced;
	/* A degraded mirror must never look complete to pvmove(8). */
	if (mirror_degraded(mc) && synced == mc->nregions)
		synced--;
	for (i = 0; i < mc->nlegs; i++)
		health[i] = mc->leg[i].failed ? 'D' :
		    (i == 0 && mc->copy_error) ? 'R' : 'A';
	health[i] = '\0';
	mutex_exit(&mc->mtx);

	snprintf(params + off, DM_MAX_PARAMS_SIZE - off,
	    " %" PRIu64 "/%" PRIu64 " 1 %s 1 core", synced, mc->nregions,
	    health);

	return params;
}

char *
dm_target_mirror_table(void *target_config)
{
	struct mirror_config *mc = target_config;
	unsigned int i;
	char *params;
	size_t off;

	params = kmem_alloc(DM_MAX_PARAMS_SIZE, KM_SLEEP);
	off = snprintf(params, DM_MAX_PARAMS_SIZE,
	    "core %u %" PRIu64 "%s %u", mc->nosync ? 2 : 1, mc->region_size,
	    mc->nosync ? " nosync" : "", mc->nlegs);
	for (i = 0; i < mc->nlegs; i++)
		off += snprintf(params + off, DM_MAX_PARAMS_SIZE - off,
		    " %s %" PRIu64, mc->leg[i].pdev->udev_name,
		    mc->leg[i].offset);

	return params;
}

int
dm_target_mirror_strategy(dm_table_entry_t *table_en, struct buf *bp)
{
	struct mirror_config *mc = table_en->target_config;
	int leg;

	if (!BUF_ISREAD(bp)) {
		mirror_write_start(mc, bp);
		return 0;
	}

	mutex_enter(&mc->mtx);
	leg = mirror_read_leg(mc);
	mutex_exit(&mc->mtx);

	if (leg < 0) {
		mirror_complete(bp, EIO);
		return 0;
	}
	bp->b_blkno += mc->leg[leg].offset;
	VOP_STRATEGY(mc->leg[leg].pdev->pdev_vnode, bp);

	return 0;
}

int
dm_target_mirror_sync(dm_table_entry_t *table_en)
{
	struct mirror_config *mc = table_en->target_config;
	unsigned int i;
	int cmd, error, r = 0;

	for (i = 0; i < mc->nlegs; i++) {
		if (mc->leg[i].failed)
			continue;
		cmd = 1;
		error = VOP_IOCTL(mc->leg[i].pdev->pdev_vnode, DIOCCACHESYNC,
		    &cmd, FREAD|FWRITE, kauth_cred_get());
		if (error)
			r = error;
	}

	return r;
}

/* The table became active: copy what is not equal yet. */
void
dm_target_mirror_resume(dm_table_entry_t *table_en)
{
	struct mirror_config *mc = table_en->target_config;

	mutex_enter(&mc->mtx);
	if (mc->copying_thread || mc->copy_error ||
	    mc->synced == mc->nregions) {
		mutex_exit(&mc->mtx);
		return;
	}
	mc->stop = false;
	mc->copying_thread = true;
	mutex_exit(&mc->mtx);

	if (kthread_create(PRI_NONE, KTHREAD_MPSAFE, NULL,
	    mirror_copy_thread, mc, NULL, "dmmirror") != 0) {
		printf("dm mirror: cannot create the copy thread\n");
		mutex_enter(&mc->mtx);
		mc->copying_thread = false;
		mutex_exit(&mc->mtx);
	}
}

/* Stop copying.  The next resume goes on where this one stopped. */
void
dm_target_mirror_suspend(dm_table_entry_t *table_en)
{
	struct mirror_config *mc = table_en->target_config;

	mutex_enter(&mc->mtx);
	mc->stop = true;
	while (mc->copying_thread)
		cv_wait(&mc->cv, &mc->mtx);
	mutex_exit(&mc->mtx);
}

int
dm_target_mirror_destroy(dm_table_entry_t *table_en)
{
	struct mirror_config *mc = table_en->target_config;
	unsigned int i;

	if (mc != NULL) {
		dm_target_mirror_suspend(table_en);
		for (i = 0; i < mc->nlegs; i++)
			dm_pdev_decr(mc->leg[i].pdev);
		bufq_free(mc->held);
		cv_destroy(&mc->cv);
		mutex_destroy(&mc->mtx);
		kmem_free(mc, sizeof(*mc));
	}
	dm_target_unbusy(table_en->target);

	return 0;
}

int
dm_target_mirror_secsize(dm_table_entry_t *table_en, unsigned int *secsizep)
{
	struct mirror_config *mc = table_en->target_config;
	unsigned int i, secsize = 0;

	if (mc != NULL)
		for (i = 0; i < mc->nlegs; i++)
			secsize = MAX(secsize, mc->leg[i].pdev->pdev_secsize);
	*secsizep = secsize;

	return 0;
}
