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
 * Every write goes to all good legs.  A worker thread per active mirror
 * copies the regions that are not equal yet, keeps the log, repeats failed
 * reads on another leg and records failed legs.
 *
 * Table line, as written by lvm(8):
 *   mirror <log> <#args> [<log device>] <region sectors> [nosync|sync]
 *       [block_on_error] <#legs> <device> <offset> ...
 *       [<#features> <feature> ...]
 *
 * With the "core" log the state is kept in memory only, and the first leg is
 * copied again whenever the table is loaded.  With the "disk" log a bitmap
 * of the regions that may differ is kept on the log device: a region is
 * marked there before it is written, and unmarked once it has been idle.
 * After a crash only the marked regions are copied.  The log also records
 * the legs that failed, so that a stale leg is never used again.
 *
 * Layout of the log device, in blocks of MIRROR_LOG_BLOCK bytes: block 0 is
 * the header, the bitmap follows.  Numbers are little endian.
 */

#include <sys/types.h>
#include <sys/param.h>
#include <sys/buf.h>
#include <sys/bufq.h>
#include <sys/condvar.h>
#include <sys/dkio.h>
#include <sys/endian.h>
#include <sys/kernel.h>
#include <sys/kmem.h>
#include <sys/kthread.h>
#include <sys/mutex.h>
#include <sys/queue.h>

#include "dm.h"

#define MIRROR_MAX_LEGS		8
#define MIRROR_NO_REGION	UINT64_MAX
#define MIRROR_MAX_REGIONS	(1U << 24)

#define MIRROR_LOG_MAGIC	0x524f52524d44424eULL	/* "NBDMRROR" */
#define MIRROR_LOG_VERSION	1
#define MIRROR_LOG_BLOCK	4096
#define MIRROR_LOG_BITS		(MIRROR_LOG_BLOCK * NBBY)
#define MIRROR_CLEAN_TICKS	(5 * hz)
/* Bytes copied at a time, with one request per MAXPHYS all in flight. */
#define MIRROR_COPY_WINDOW	(4 * 1024 * 1024)
#define MIRROR_COPY_REQS	(MIRROR_COPY_WINDOW / MAXPHYS)

struct mirror_log_header {
	uint64_t magic;
	uint32_t version;
	uint32_t nlegs;
	uint64_t region_size;
	uint64_t length;
	uint64_t offset[MIRROR_MAX_LEGS];
	uint32_t failed;		/* bitmap of failed legs */
	uint32_t initialized;		/* the legs were made equal once */
};

struct mirror_leg {
	dm_pdev_t *pdev;
	uint64_t offset;		/* in DEV_BSIZE units */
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
	bool ok;
	bool source_error;		/* the first leg refused it */
	TAILQ_ENTRY(mirror_write) entry;
	struct mirror_part part[MIRROR_MAX_LEGS];
};

/* A read in flight. */
struct mirror_read {
	struct mirror_config *mc;
	struct buf *bp;			/* request to complete */
	unsigned int leg;
	unsigned int tried;		/* bitmap of legs tried */
	TAILQ_ENTRY(mirror_read) entry;
};

TAILQ_HEAD(mirror_writes, mirror_write);

struct mirror_config {
	unsigned int nlegs;
	struct mirror_leg leg[MIRROR_MAX_LEGS];
	dm_pdev_t *log;			/* NULL with the core log */
	uint64_t region_size;		/* in DEV_BSIZE units */
	uint64_t length;		/* in DEV_BSIZE units */
	uint32_t nregions;
	bool nosync;

	kmutex_t mtx;
	kcondvar_t cv;			/* work for the worker, or progress */

	/* State, protected by mtx. */
	unsigned int failed;		/* bitmap of failed legs */
	bool initialized;
	bool log_failed;
	bool header_dirty;		/* failed legs not recorded yet */
	bool copy_error;
	uint8_t *insync;		/* bitmap: the region is equal */
	uint32_t nsynced;
	uint32_t copy_next;		/* no region below needs copying */
	uint64_t copy_first;		/* regions being copied, */
	uint64_t copy_last;		/*   empty if first > last */
	uint32_t *busy;			/* writes in flight per region */
	uint8_t *recent;		/* bitmap: written lately */
	uint8_t *marks;			/* bitmap on the log device */
	size_t bitmap_size;		/* of insync and recent */
	size_t marks_size;		/* of marks */

	/* Queues for the worker. */
	struct bufq_state *held;	/* writes to the region being copied */
	struct bufq_state *unmarked;	/* writes to regions not marked yet */
	TAILQ_HEAD(, mirror_read) retry;
	struct mirror_writes unrecorded; /* done, waiting for the header */

	bool loaded;			/* the log was read */
	bool running;			/* the worker exists */
	bool stop;
};

static void mirror_write_start(struct mirror_config *, struct buf *);

static bool
bit_get(const uint8_t *map, uint32_t n)
{

	return (map[n / NBBY] & (1U << (n % NBBY))) != 0;
}

static void
bit_put(uint8_t *map, uint32_t n)
{

	map[n / NBBY] |= 1U << (n % NBBY);
}

static void
bit_clear(uint8_t *map, uint32_t n)
{

	map[n / NBBY] &= ~(1U << (n % NBBY));
}

/* Synchronous transfer, only from thread context. */
static int
mirror_io(dm_pdev_t *pdev, int rw, uint64_t blkno, void *data, size_t len)
{
	struct buf *bp;
	int error;

	bp = getiobuf(NULL, true);
	bp->b_flags = rw;
	bp->b_cflags = BC_BUSY;
	bp->b_data = data;
	bp->b_bcount = bp->b_bufsize = bp->b_resid = len;
	bp->b_blkno = blkno;
	VOP_STRATEGY(pdev->pdev_vnode, bp);
	error = biowait(bp);
	if (error == 0 && bp->b_resid != 0)
		error = EIO;
	putiobuf(bp);

	return error;
}

/*
 * Transfer "len" bytes as requests of at most MAXPHYS, all issued at once.
 * Only from thread context.
 */
static int
mirror_io_window(dm_pdev_t *pdev, int rw, uint64_t blkno, uint8_t *data,
    size_t len)
{
	struct buf *bp[MIRROR_COPY_REQS];
	size_t off, n;
	unsigned int i, nreqs;
	int error = 0;

	KASSERT(len <= MIRROR_COPY_WINDOW);

	for (off = 0, nreqs = 0; off < len; off += n, nreqs++) {
		n = MIN(len - off, MAXPHYS);
		bp[nreqs] = getiobuf(NULL, true);
		bp[nreqs]->b_flags = rw;
		bp[nreqs]->b_cflags = BC_BUSY;
		bp[nreqs]->b_data = data + off;
		bp[nreqs]->b_bcount = n;
		bp[nreqs]->b_bufsize = bp[nreqs]->b_resid = n;
		bp[nreqs]->b_blkno = blkno + off / DEV_BSIZE;
		VOP_STRATEGY(pdev->pdev_vnode, bp[nreqs]);
	}
	for (i = 0; i < nreqs; i++) {
		int e = biowait(bp[i]);

		if (e == 0 && bp[i]->b_resid != 0)
			e = EIO;
		if (e != 0)
			error = e;
		putiobuf(bp[i]);
	}

	return error;
}

static int
mirror_flush(dm_pdev_t *pdev)
{
	int cmd = 1;

	return VOP_IOCTL(pdev->pdev_vnode, DIOCCACHESYNC, &cmd,
	    FREAD|FWRITE, kauth_cred_get());
}

static int
mirror_flush_legs(struct mirror_config *mc)
{
	unsigned int i;
	int error, r = 0;

	for (i = 0; i < mc->nlegs; i++) {
		if (mc->failed & (1U << i))
			continue;
		if ((error = mirror_flush(mc->leg[i].pdev)) != 0)
			r = error;
	}

	return r;
}

/*
 * Legs.
 */

static void
mirror_fail_leg(struct mirror_config *mc, unsigned int leg)
{

	KASSERT(mutex_owned(&mc->mtx));

	if (mc->failed & (1U << leg))
		return;
	mc->failed |= 1U << leg;
	if (mc->log != NULL)
		mc->header_dirty = true;
	printf("dm mirror: %s failed\n", mc->leg[leg].pdev->udev_name);
	cv_broadcast(&mc->cv);
}

/*
 * The leg that has the data of the regions which are not equal, or -1.
 * Until the legs were made equal once, that is the first one only.
 */
static int
mirror_source(struct mirror_config *mc)
{
	unsigned int i;

	KASSERT(mutex_owned(&mc->mtx));

	for (i = 0; i < mc->nlegs; i++) {
		if ((mc->failed & (1U << i)) == 0)
			return i;
		if (!mc->initialized)
			break;
	}

	return -1;
}

/*
 * Must every write reach the first leg?  It is the source of the copy until
 * the legs were made equal once and, with nothing recorded by a core log,
 * again after every load of the table.  Dropping it on a write error would
 * lose the regions not copied yet, and the writes acknowledged meanwhile when
 * the table is loaded again or a move is aborted.
 */
static bool
mirror_needs_first(const struct mirror_config *mc)
{

	return mc->log == NULL || !mc->initialized;
}

static bool
mirror_range_insync(struct mirror_config *mc, uint64_t first, uint64_t last)
{

	for (; first <= last; first++)
		if (!bit_get(mc->insync, first))
			return false;

	return true;
}

static void
mirror_range(struct mirror_config *mc, struct buf *bp, uint64_t *first,
    uint64_t *last)
{

	*first = bp->b_blkno / mc->region_size;
	*last = (bp->b_blkno + howmany(bp->b_bcount, DEV_BSIZE) - 1) /
	    mc->region_size;
}

static void
mirror_complete(struct buf *bp, int error)
{

	bp->b_error = error;
	bp->b_resid = error ? bp->b_bcount : 0;
	biodone(bp);
}

/* A clone of bp for one leg. */
static struct buf *
mirror_clone(struct mirror_config *mc, struct buf *bp, unsigned int leg)
{
	struct buf *nbp;

	nbp = getiobuf(NULL, true);
	nbp->b_flags = bp->b_flags &
	    (B_READ | B_PHYS | B_RAW | B_MEDIA_FLAGS);
	nbp->b_cflags = BC_BUSY;
	nbp->b_data = bp->b_data;
	nbp->b_bcount = nbp->b_bufsize = nbp->b_resid = bp->b_bcount;
	nbp->b_blkno = bp->b_blkno + mc->leg[leg].offset;
	nbp->b_proc = bp->b_proc;
	BIO_COPYPRIO(nbp, bp);

	return nbp;
}

/*
 * Reads.
 */

static void mirror_read_done(struct buf *);

/* Issue a read on a leg not tried yet, or complete it with an error. */
static void
mirror_read_issue(struct mirror_read *mr)
{
	struct mirror_config *mc = mr->mc;
	struct buf *bp = mr->bp, *nbp;
	uint64_t first, last;
	int leg = -1;
	unsigned int i;

	mirror_range(mc, bp, &first, &last);

	mutex_enter(&mc->mtx);
	if (mirror_range_insync(mc, first, last)) {
		for (i = 0; i < mc->nlegs; i++)
			if (((mc->failed | mr->tried) & (1U << i)) == 0) {
				leg = i;
				break;
			}
	} else {
		leg = mirror_source(mc);
		if (leg >= 0 && (mr->tried & (1U << leg)))
			leg = -1;
	}
	mutex_exit(&mc->mtx);

	if (leg < 0) {
		kmem_intr_free(mr, sizeof(*mr));
		mirror_complete(bp, EIO);
		return;
	}
	mr->leg = leg;
	mr->tried |= 1U << leg;

	nbp = mirror_clone(mc, bp, leg);
	nbp->b_iodone = mirror_read_done;
	nbp->b_private = mr;
	VOP_STRATEGY(mc->leg[leg].pdev->pdev_vnode, nbp);
}

static void
mirror_read_done(struct buf *nbp)
{
	struct mirror_read *mr = nbp->b_private;
	struct mirror_config *mc = mr->mc;
	const bool ok = nbp->b_error == 0 && nbp->b_resid == 0;

	putiobuf(nbp);

	if (ok) {
		struct buf *bp = mr->bp;

		kmem_intr_free(mr, sizeof(*mr));
		mirror_complete(bp, 0);
		return;
	}
	/* The next leg cannot be tried from here: leave it to the worker. */
	mutex_enter(&mc->mtx);
	printf("dm mirror: read error on %s\n",
	    mc->leg[mr->leg].pdev->udev_name);
	TAILQ_INSERT_TAIL(&mc->retry, mr, entry);
	cv_broadcast(&mc->cv);
	mutex_exit(&mc->mtx);
}

/*
 * Writes.
 */

static void
mirror_write_complete(struct mirror_write *mw)
{
	struct buf *bp = mw->bp;
	const bool ok = mw->ok;

	kmem_intr_free(mw, sizeof(*mw));
	mirror_complete(bp, ok ? 0 : EIO);
}

static void
mirror_write_finish(struct mirror_write *mw)
{
	struct mirror_config *mc = mw->mc;
	uint64_t region;
	int source;

	mutex_enter(&mc->mtx);
	/*
	 * Where the legs are not equal yet only the source counts, elsewhere
	 * any good copy will do.
	 */
	if (mw->source_error) {
		/*
		 * The other legs may have it: copy the regions again.  Not
		 * once all is copied with a core log: if the first leg is
		 * dead, the regions could then not be read any more.
		 */
		mw->ok = false;
		for (region = mw->first; region <= mw->last &&
		    (mc->log != NULL || !mc->initialized); region++) {
			if (!bit_get(mc->insync, region))
				continue;
			bit_clear(mc->insync, region);
			mc->nsynced--;
		}
		mc->copy_next = MIN(mc->copy_next, mw->first);
	} else if (mirror_range_insync(mc, mw->first, mw->last))
		mw->ok = mw->good != 0;
	else {
		source = mirror_source(mc);
		mw->ok = source >= 0 && (mw->good & (1U << source)) != 0;
	}
	for (region = mw->first; region <= mw->last; region++)
		mc->busy[region]--;
	cv_broadcast(&mc->cv);
	/*
	 * A write that did not reach every leg must not be acknowledged
	 * before the failure is on the log.
	 */
	if (mc->header_dirty) {
		TAILQ_INSERT_TAIL(&mc->unrecorded, mw, entry);
		mutex_exit(&mc->mtx);
		return;
	}
	mutex_exit(&mc->mtx);

	mirror_write_complete(mw);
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
	else if (leg == 0 && mirror_needs_first(mc)) {
		printf("dm mirror: write error on %s\n",
		    mc->leg[leg].pdev->udev_name);
		mw->source_error = true;
	} else
		mirror_fail_leg(mc, leg);
	last = --mw->pending == 0;
	mutex_exit(&mc->mtx);

	putiobuf(bp);
	if (last)
		mirror_write_finish(mw);
}

/*
 * Send a write to all good legs, or queue it: while its region is being
 * copied, or until the region is marked on the log.
 */
static void
mirror_write_start(struct mirror_config *mc, struct buf *bp)
{
	struct mirror_write *mw;
	struct buf *clone[MIRROR_MAX_LEGS];
	unsigned int legs[MIRROR_MAX_LEGS];
	uint64_t first, last, region;
	unsigned int i, n;

	mirror_range(mc, bp, &first, &last);

	mw = kmem_intr_alloc(sizeof(*mw), KM_SLEEP);
	mw->mc = mc;
	mw->bp = bp;
	mw->first = first;
	mw->last = last;
	mw->good = 0;
	mw->source_error = false;

	mutex_enter(&mc->mtx);
	if (mc->copy_first <= last && mc->copy_last >= first) {
		bufq_put(mc->held, bp);
		goto queued;
	}
	for (region = first; mc->log != NULL && region <= last; region++) {
		if (bit_get(mc->marks, region))
			continue;
		bufq_put(mc->unmarked, bp);
		cv_broadcast(&mc->cv);
		goto queued;
	}
	for (region = first; region <= last; region++) {
		mc->busy[region]++;
		bit_put(mc->recent, region);
	}
	for (i = 0, n = 0; i < mc->nlegs; i++) {
		if (mc->failed & (1U << i))
			continue;
		mw->part[n].mw = mw;
		mw->part[n].leg = i;
		clone[n] = mirror_clone(mc, bp, i);
		clone[n]->b_iodone = mirror_write_done;
		clone[n]->b_private = &mw->part[n];
		legs[n++] = i;
	}
	mw->pending = n;
	mutex_exit(&mc->mtx);

	if (n == 0) {
		mirror_write_finish(mw);
		return;
	}
	/* mw may be gone as soon as the last clone was issued. */
	for (i = 0; i < n; i++)
		VOP_STRATEGY(mc->leg[legs[i]].pdev->pdev_vnode, clone[i]);
	return;

queued:
	mutex_exit(&mc->mtx);
	kmem_intr_free(mw, sizeof(*mw));
}

/*
 * The log.  Only the worker, and the resume routine before it starts the
 * worker, write it.
 */

static void
mirror_log_fail(struct mirror_config *mc)
{

	KASSERT(mutex_owned(&mc->mtx));

	if (!mc->log_failed)
		printf("dm mirror: log device %s failed\n",
		    mc->log->udev_name);
	mc->log_failed = true;
}

static int
mirror_log_write_header(struct mirror_config *mc)
{
	struct mirror_log_header *h;
	unsigned int i;
	void *block;
	int error;

	block = kmem_zalloc(MIRROR_LOG_BLOCK, KM_SLEEP);
	h = block;
	h->magic = htole64(MIRROR_LOG_MAGIC);
	h->version = htole32(MIRROR_LOG_VERSION);
	h->nlegs = htole32(mc->nlegs);
	h->region_size = htole64(mc->region_size);
	h->length = htole64(mc->length);
	for (i = 0; i < mc->nlegs; i++)
		h->offset[i] = htole64(mc->leg[i].offset);
	mutex_enter(&mc->mtx);
	h->failed = htole32(mc->failed);
	h->initialized = htole32(mc->initialized);
	mc->header_dirty = false;
	mutex_exit(&mc->mtx);

	error = mirror_io(mc->log, B_WRITE, 0, block, MIRROR_LOG_BLOCK);
	if (error == 0)
		error = mirror_flush(mc->log);
	kmem_free(block, MIRROR_LOG_BLOCK);

	return error;
}

/* Write the blocks of the bitmap set in "dirty" from "image". */
static int
mirror_log_write_marks(struct mirror_config *mc, const uint8_t *image,
    const uint8_t *dirty)
{
	const uint32_t nblocks = mc->marks_size / MIRROR_LOG_BLOCK;
	uint32_t i;
	int error;

	for (i = 0; i < nblocks; i++) {
		if (!bit_get(dirty, i))
			continue;
		error = mirror_io(mc->log, B_WRITE,
		    (1 + (uint64_t)i) * (MIRROR_LOG_BLOCK / DEV_BSIZE),
		    __UNCONST(image + (size_t)i * MIRROR_LOG_BLOCK),
		    MIRROR_LOG_BLOCK);
		if (error)
			return error;
	}

	return mirror_flush(mc->log);
}

/*
 * Mark the regions of the queued writes, and only then issue them: a write
 * must never reach a leg before its mark is on stable storage.
 */
static void
mirror_mark_and_issue(struct mirror_config *mc)
{
	struct bufq_state *batch;
	uint8_t *image, dirty[howmany(MIRROR_MAX_REGIONS,
	    MIRROR_LOG_BITS * NBBY)];
	uint64_t first, last, region;
	struct buf *bp;
	bool failed;
	int error = 0;

	memset(dirty, 0, sizeof(dirty));
	image = kmem_alloc(mc->marks_size, KM_SLEEP);
	bufq_alloc(&batch, "fcfs", 0);

	mutex_enter(&mc->mtx);
	memcpy(image, mc->marks, mc->marks_size);
	while ((bp = bufq_get(mc->unmarked)) != NULL) {
		mirror_range(mc, bp, &first, &last);
		for (region = first; region <= last; region++) {
			bit_put(image, region);
			bit_put(dirty, region / MIRROR_LOG_BITS);
		}
		bufq_put(batch, bp);
	}
	failed = mc->log_failed;
	mutex_exit(&mc->mtx);

	if (!failed)
		error = mirror_log_write_marks(mc, image, dirty);

	mutex_enter(&mc->mtx);
	if (error)
		mirror_log_fail(mc);
	failed = mc->log_failed;
	if (!failed)
		memcpy(mc->marks, image, mc->marks_size);
	mutex_exit(&mc->mtx);

	while ((bp = bufq_get(batch)) != NULL) {
		if (failed)
			mirror_complete(bp, EIO);
		else
			mirror_write_start(mc, bp);
	}

	bufq_free(batch);
	kmem_free(image, mc->marks_size);
}

/*
 * Remove the marks of the regions that are equal and have no write in
 * flight; unless "all", only of those not written since the last call.
 */
static void
mirror_unmark(struct mirror_config *mc, bool all)
{
	uint8_t *image, dirty[howmany(MIRROR_MAX_REGIONS,
	    MIRROR_LOG_BITS * NBBY)];
	uint32_t region, n = 0;
	int error;

	memset(dirty, 0, sizeof(dirty));

	mutex_enter(&mc->mtx);
	/* With a leg missing the marks are kept. */
	if (mc->log == NULL || mc->log_failed || mc->failed != 0) {
		mutex_exit(&mc->mtx);
		return;
	}
	for (region = 0; region < mc->nregions; region++) {
		if (!bit_get(mc->marks, region) ||
		    !bit_get(mc->insync, region) || mc->busy[region] != 0 ||
		    (!all && bit_get(mc->recent, region)))
			continue;
		bit_clear(mc->marks, region);
		bit_put(dirty, region / MIRROR_LOG_BITS);
		n++;
	}
	memset(mc->recent, 0, mc->bitmap_size);
	mutex_exit(&mc->mtx);

	if (n == 0)
		return;

	image = kmem_alloc(mc->marks_size, KM_SLEEP);
	/* The data must be stable before its mark goes away. */
	error = mirror_flush_legs(mc);
	if (error == 0) {
		mutex_enter(&mc->mtx);
		memcpy(image, mc->marks, mc->marks_size);
		mutex_exit(&mc->mtx);
		error = mirror_log_write_marks(mc, image, dirty);
		if (error) {
			mutex_enter(&mc->mtx);
			mirror_log_fail(mc);
			mutex_exit(&mc->mtx);
		}
	}
	kmem_free(image, mc->marks_size);
}

/* Record the failed legs, then acknowledge the writes waiting for that. */
static void
mirror_record(struct mirror_config *mc)
{
	struct mirror_writes done = TAILQ_HEAD_INITIALIZER(done);
	struct mirror_write *mw;
	int error;

	error = mirror_log_write_header(mc);

	mutex_enter(&mc->mtx);
	if (error)
		mirror_log_fail(mc);
	TAILQ_CONCAT(&done, &mc->unrecorded, entry);
	mutex_exit(&mc->mtx);

	while ((mw = TAILQ_FIRST(&done)) != NULL) {
		TAILQ_REMOVE(&done, mw, entry);
		if (error)
			mw->ok = false;
		mirror_write_complete(mw);
	}
}

/*
 * Read the log, or start a new one if it does not describe this mirror.
 */
static void
mirror_log_load(struct mirror_config *mc)
{
	struct mirror_log_header *h;
	uint8_t *all;
	uint32_t region, i;
	void *block;
	bool valid;
	int error;

	block = kmem_alloc(MIRROR_LOG_BLOCK, KM_SLEEP);
	h = block;
	error = mirror_io(mc->log, B_READ, 0, block, MIRROR_LOG_BLOCK);
	valid = error == 0 &&
	    le64toh(h->magic) == MIRROR_LOG_MAGIC &&
	    le32toh(h->version) == MIRROR_LOG_VERSION &&
	    le32toh(h->nlegs) == mc->nlegs &&
	    le64toh(h->region_size) == mc->region_size &&
	    le64toh(h->length) == mc->length;
	for (i = 0; valid && i < mc->nlegs; i++)
		valid = le64toh(h->offset[i]) == mc->leg[i].offset;

	if (valid) {
		error = mirror_io(mc->log, B_READ,
		    MIRROR_LOG_BLOCK / DEV_BSIZE, mc->marks, MIRROR_LOG_BLOCK);
		for (i = 1; error == 0 &&
		    i < mc->marks_size / MIRROR_LOG_BLOCK; i++)
			error = mirror_io(mc->log, B_READ,
			    (1 + (uint64_t)i) * (MIRROR_LOG_BLOCK / DEV_BSIZE),
			    mc->marks + (size_t)i * MIRROR_LOG_BLOCK,
			    MIRROR_LOG_BLOCK);
	}

	mutex_enter(&mc->mtx);
	if (error) {
		/*
		 * Neither the marks nor the failed legs are known: copy
		 * nothing, and refuse writes, which could not be marked.
		 */
		mirror_log_fail(mc);
		mc->copy_error = true;
		memset(mc->marks, 0, mc->marks_size);
		mc->nsynced = 0;
		memset(mc->insync, 0, mc->bitmap_size);
	} else if (valid) {
		mc->failed = le32toh(h->failed);
		mc->initialized = le32toh(h->initialized) != 0;
		mc->nsynced = 0;
		memset(mc->insync, 0, mc->bitmap_size);
		for (region = 0; region < mc->nregions; region++)
			if (!bit_get(mc->marks, region)) {
				bit_put(mc->insync, region);
				mc->nsynced++;
			}
	}
	mutex_exit(&mc->mtx);
	kmem_free(block, MIRROR_LOG_BLOCK);

	if (error || valid)
		return;

	/* A new log: every region needs a copy, unless told otherwise. */
	memset(mc->marks, mc->nosync ? 0 : 0xff, mc->marks_size);
	all = kmem_alloc(howmany(MIRROR_MAX_REGIONS, MIRROR_LOG_BITS * NBBY),
	    KM_SLEEP);
	memset(all, 0xff,
	    howmany(MIRROR_MAX_REGIONS, MIRROR_LOG_BITS * NBBY));
	error = mirror_log_write_marks(mc, mc->marks, all);
	if (error == 0)
		error = mirror_log_write_header(mc);
	kmem_free(all, howmany(MIRROR_MAX_REGIONS, MIRROR_LOG_BITS * NBBY));
	if (error) {
		mutex_enter(&mc->mtx);
		mirror_log_fail(mc);
		mutex_exit(&mc->mtx);
	}
}

/*
 * Copying.
 */

/* Is there a region to copy, a leg to copy from and one to copy to? */
static bool
mirror_can_copy(struct mirror_config *mc)
{
	unsigned int i, good = 0;

	if (mc->copy_error || mc->nsynced == mc->nregions)
		return false;
	for (i = 0; i < mc->nlegs; i++)
		if ((mc->failed & (1U << i)) == 0)
			good++;

	return good >= 2 && mirror_source(mc) >= 0;
}

/*
 * Copy the next run of regions that need it, up to a window of them (or one,
 * if larger).  Called and returns with mtx held.
 */
static void
mirror_copy_next(struct mirror_config *mc, void *data)
{
	uint64_t blkno, end;
	uint32_t first, last, region, max;
	unsigned int i, source, failed;
	struct buf *bp;
	size_t len;
	int error = 0;

	for (first = mc->copy_next; first < mc->nregions; first++)
		if (!bit_get(mc->insync, first))
			break;
	if (first == mc->nregions) {
		mc->copy_next = 0;
		return;
	}
	mc->copy_next = first;
	max = MAX(1, MIRROR_COPY_WINDOW / DEV_BSIZE / mc->region_size);
	for (last = first; last + 1 < mc->nregions && last - first + 1 < max &&
	    !bit_get(mc->insync, last + 1); last++)
		continue;

	/* Hold new writes and let the running ones finish. */
	mc->copy_first = first;
	mc->copy_last = last;
	for (region = first; region <= last; region++)
		while (mc->busy[region] != 0)
			cv_wait(&mc->cv, &mc->mtx);
	source = mirror_source(mc);
	failed = mc->failed;
	mutex_exit(&mc->mtx);

	blkno = first * mc->region_size;
	end = MIN((last + 1) * mc->region_size, mc->length);

	for (; error == 0 && blkno < end; blkno += len / DEV_BSIZE) {
		len = MIN((end - blkno) * DEV_BSIZE, MIRROR_COPY_WINDOW);

		error = mirror_io_window(mc->leg[source].pdev, B_READ,
		    mc->leg[source].offset + blkno, data, len);
		if (error) {
			printf("dm mirror: read error on %s, copy stopped\n",
			    mc->leg[source].pdev->udev_name);
			mutex_enter(&mc->mtx);
			mc->copy_error = true;
			mutex_exit(&mc->mtx);
			break;
		}
		for (i = 0; i < mc->nlegs; i++) {
			if (i == source || (failed & (1U << i)))
				continue;
			if (mirror_io_window(mc->leg[i].pdev, B_WRITE,
			    mc->leg[i].offset + blkno, data, len) == 0)
				continue;
			mutex_enter(&mc->mtx);
			mirror_fail_leg(mc, i);
			mutex_exit(&mc->mtx);
			failed |= 1U << i;
		}
	}

	mutex_enter(&mc->mtx);
	if (error == 0) {
		for (region = first; region <= last; region++)
			bit_put(mc->insync, region);
		mc->nsynced += last - first + 1;
		if (mc->nsynced == mc->nregions && !mc->initialized) {
			mc->initialized = true;
			if (mc->log != NULL)
				mc->header_dirty = true;
		}
	}
	mc->copy_first = MIRROR_NO_REGION;
	mc->copy_last = 0;
	while ((bp = bufq_get(mc->held)) != NULL) {
		mutex_exit(&mc->mtx);
		mirror_write_start(mc, bp);
		mutex_enter(&mc->mtx);
	}
}

static void
mirror_worker(void *arg)
{
	struct mirror_config *mc = arg;
	struct mirror_read *mr;
	void *data = NULL;	/* copy buffer, only while copying */
	int cleaned;

	cleaned = getticks();

	mutex_enter(&mc->mtx);
	for (;;) {
		if ((mr = TAILQ_FIRST(&mc->retry)) != NULL) {
			TAILQ_REMOVE(&mc->retry, mr, entry);
			mutex_exit(&mc->mtx);
			mirror_read_issue(mr);
			mutex_enter(&mc->mtx);
		} else if (mc->header_dirty ||
		    !TAILQ_EMPTY(&mc->unrecorded)) {
			mutex_exit(&mc->mtx);
			mirror_record(mc);
			mutex_enter(&mc->mtx);
		} else if (bufq_peek(mc->unmarked) != NULL) {
			mutex_exit(&mc->mtx);
			mirror_mark_and_issue(mc);
			mutex_enter(&mc->mtx);
		} else if (mc->stop) {
			break;
		} else if (mc->log != NULL &&
		    getticks() - cleaned >= MIRROR_CLEAN_TICKS) {
			mutex_exit(&mc->mtx);
			mirror_unmark(mc, false);
			cleaned = getticks();
			mutex_enter(&mc->mtx);
		} else if (mirror_can_copy(mc)) {
			if (data == NULL) {
				mutex_exit(&mc->mtx);
				data = kmem_alloc(MIRROR_COPY_WINDOW,
				    KM_SLEEP);
				mutex_enter(&mc->mtx);
				continue;
			}
			mirror_copy_next(mc, data);
		} else if (data != NULL) {
			mutex_exit(&mc->mtx);
			kmem_free(data, MIRROR_COPY_WINDOW);
			data = NULL;
			mutex_enter(&mc->mtx);
		} else {
			cv_timedwait(&mc->cv, &mc->mtx,
			    mc->log != NULL ? MIRROR_CLEAN_TICKS : 0);
		}
	}
	mutex_exit(&mc->mtx);

	/* The device is quiet: leave a clean log behind. */
	mirror_unmark(mc, true);
	if (data != NULL)
		kmem_free(data, MIRROR_COPY_WINDOW);

	mutex_enter(&mc->mtx);
	mc->running = false;
	cv_broadcast(&mc->cv);
	mutex_exit(&mc->mtx);
	/* mc may be freed from here on. */
	kthread_exit(0);
}

/*
 * Target interface.
 */

int
dm_target_mirror_init(dm_table_entry_t *table_en, int argc, char **argv)
{
	struct mirror_config *mc;
	unsigned int i, nargs, nlegs, fixed;
	uint64_t region_size, numblks;
	const char *logdev = NULL;
	bool nosync = false;
	int ai;

	if (argc < 3)
		return EINVAL;
	if (strcmp(argv[0], "core") == 0)
		fixed = 1;
	else if (strcmp(argv[0], "disk") == 0)
		fixed = 2;
	else {
		printf("dm mirror: unsupported log type %s\n", argv[0]);
		return EINVAL;
	}
	nargs = atoi64(argv[1]);
	if (nargs < fixed || nargs > fixed + 2 || argc < 3 + (int)nargs)
		return EINVAL;
	ai = 2;
	if (fixed == 2)
		logdev = argv[ai++];
	region_size = atoi64(argv[ai++]);
	if (region_size < 8 || region_size > (1 << 22) ||
	    !powerof2(region_size))
		return EINVAL;
	for (; ai < 2 + (int)nargs; ai++) {
		if (strcmp(argv[ai], "nosync") == 0)
			nosync = true;
		else if (strcmp(argv[ai], "sync") != 0 &&
		    strcmp(argv[ai], "block_on_error") != 0)
			return EINVAL;
	}
	nlegs = atoi64(argv[ai++]);
	if (nlegs < 2 || nlegs > MIRROR_MAX_LEGS ||
	    argc < ai + 2 * (int)nlegs)
		return EINVAL;
	if (howmany(table_en->length, region_size) > MIRROR_MAX_REGIONS)
		return EINVAL;

	mc = kmem_zalloc(sizeof(*mc), KM_SLEEP);
	mc->region_size = region_size;
	mc->length = table_en->length;
	mc->nregions = howmany(mc->length, region_size);
	mc->nosync = nosync;
	mc->copy_first = MIRROR_NO_REGION;
	mc->copy_last = 0;
	mutex_init(&mc->mtx, MUTEX_DEFAULT, IPL_NONE);
	cv_init(&mc->cv, "dmmirror");
	bufq_alloc(&mc->held, "fcfs", 0);
	bufq_alloc(&mc->unmarked, "fcfs", 0);
	TAILQ_INIT(&mc->retry);
	TAILQ_INIT(&mc->unrecorded);
	mc->bitmap_size = howmany(mc->nregions, NBBY);
	mc->marks_size = howmany(mc->nregions, MIRROR_LOG_BITS) *
	    (size_t)MIRROR_LOG_BLOCK;
	mc->insync = kmem_zalloc(mc->bitmap_size, KM_SLEEP);
	mc->recent = kmem_zalloc(mc->bitmap_size, KM_SLEEP);
	mc->marks = kmem_zalloc(mc->marks_size, KM_SLEEP);
	mc->busy = kmem_zalloc(mc->nregions * sizeof(*mc->busy), KM_SLEEP);
	if (nosync) {
		memset(mc->insync, 0xff, mc->bitmap_size);
		mc->nsynced = mc->nregions;
		mc->initialized = true;
	}
	/*
	 * From here on the caller, which destroys the entry if we fail,
	 * cleans up through dm_target_mirror_destroy().
	 */
	table_en->target_config = mc;

	if (logdev != NULL) {
		if ((mc->log = dm_pdev_insert(logdev)) == NULL)
			return ENOENT;
		dm_table_add_deps(table_en, mc->log);
		numblks = mc->log->pdev_numsec *
		    (mc->log->pdev_secsize / DEV_BSIZE);
		if ((MIRROR_LOG_BLOCK + mc->marks_size) / DEV_BSIZE > numblks)
			return EINVAL;
	}
	for (i = 0; i < nlegs; i++) {
		struct mirror_leg *leg = &mc->leg[i];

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

/*
 * Status line:
 *   <#legs> <device> ... <synced>/<regions> 1 <health> <#> <log> [<dev> <h>]
 */
char *
dm_target_mirror_info(void *target_config)
{
	struct mirror_config *mc = target_config;
	char health[MIRROR_MAX_LEGS + 1];
	uint32_t synced;
	unsigned int i;
	bool log_failed;
	char *params;
	size_t off;

	params = kmem_alloc(DM_MAX_PARAMS_SIZE, KM_SLEEP);
	off = snprintf(params, DM_MAX_PARAMS_SIZE, "%u", mc->nlegs);
	for (i = 0; i < mc->nlegs; i++)
		off += snprintf(params + off, DM_MAX_PARAMS_SIZE - off, " %s",
		    mc->leg[i].pdev->udev_name);

	mutex_enter(&mc->mtx);
	synced = mc->nsynced;
	/* A degraded mirror must never look complete to pvmove(8). */
	if (mc->failed != 0 && synced == mc->nregions)
		synced--;
	for (i = 0; i < mc->nlegs; i++)
		health[i] = (mc->failed & (1U << i)) ? 'D' :
		    (i == 0 && mc->copy_error) ? 'R' : 'A';
	health[i] = '\0';
	log_failed = mc->log_failed;
	mutex_exit(&mc->mtx);

	off += snprintf(params + off, DM_MAX_PARAMS_SIZE - off,
	    " %u/%u 1 %s", synced, mc->nregions, health);
	if (mc->log == NULL)
		snprintf(params + off, DM_MAX_PARAMS_SIZE - off, " 1 core");
	else
		snprintf(params + off, DM_MAX_PARAMS_SIZE - off,
		    " 3 disk %s %c", mc->log->udev_name,
		    log_failed ? 'D' : 'A');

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
	if (mc->log == NULL)
		off = snprintf(params, DM_MAX_PARAMS_SIZE, "core %u",
		    mc->nosync ? 2 : 1);
	else
		off = snprintf(params, DM_MAX_PARAMS_SIZE, "disk %u %s",
		    mc->nosync ? 3 : 2, mc->log->udev_name);
	off += snprintf(params + off, DM_MAX_PARAMS_SIZE - off,
	    " %" PRIu64 "%s %u", mc->region_size,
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
	struct mirror_read *mr;

	if (!BUF_ISREAD(bp)) {
		mirror_write_start(mc, bp);
		return 0;
	}

	mr = kmem_intr_alloc(sizeof(*mr), KM_SLEEP);
	mr->mc = mc;
	mr->bp = bp;
	mr->tried = 0;
	mirror_read_issue(mr);

	return 0;
}

int
dm_target_mirror_sync(dm_table_entry_t *table_en)
{

	return mirror_flush_legs(table_en->target_config);
}

/* The table became active. */
void
dm_target_mirror_resume(dm_table_entry_t *table_en)
{
	struct mirror_config *mc = table_en->target_config;

	if (mc->running)
		return;

	/*
	 * The log is read here, not when the table is loaded: until now the
	 * previous table may have been writing it.
	 */
	if (mc->log != NULL && !mc->loaded)
		mirror_log_load(mc);
	mc->loaded = true;

	mc->stop = false;
	mc->running = true;
	if (kthread_create(PRI_NONE, KTHREAD_MPSAFE, NULL, mirror_worker, mc,
	    NULL, "dmmirror") != 0) {
		printf("dm mirror: cannot create the worker thread\n");
		mc->running = false;
	}
}

/* The device is being suspended and has no I/O left. */
void
dm_target_mirror_suspend(dm_table_entry_t *table_en)
{
	struct mirror_config *mc = table_en->target_config;

	mutex_enter(&mc->mtx);
	mc->stop = true;
	cv_broadcast(&mc->cv);
	while (mc->running)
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
		if (mc->log != NULL)
			dm_pdev_decr(mc->log);
		bufq_free(mc->held);
		bufq_free(mc->unmarked);
		kmem_free(mc->insync, mc->bitmap_size);
		kmem_free(mc->recent, mc->bitmap_size);
		kmem_free(mc->marks, mc->marks_size);
		kmem_free(mc->busy, mc->nregions * sizeof(*mc->busy));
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
