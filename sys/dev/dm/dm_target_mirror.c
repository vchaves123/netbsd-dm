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
 * With "block_on_error", a write is acknowledged only when all legs of the
 * table have it.  If a leg fails, whichever it is, writes are held until there
 * is another table, and so is a write that cannot be marked because the log
 * device has failed.  So each of the other legs has all that was acknowledged
 * once the first copy was complete, and until then the first leg, which is the
 * one that counts when the table is loaded again, has missed nothing either.
 * A read of a region where the legs may differ then comes from the first leg,
 * or is held: what only another leg has could be gone later.
 *
 * With the "core" log the state is kept in memory only, and the first leg is
 * copied again whenever the table is loaded.  With the "disk" log a bitmap
 * of the regions that are equal is kept on the log device: a region is
 * marked there before it is written, and unmarked once it has been idle.
 * After a crash only the marked regions are copied.
 *
 * The log has the format of the mirrors of LVM2, so that it can be used by
 * other systems: a header, and from byte MIRROR_LOG_BITS_OFFSET one bit for
 * each region, the lowest bit first.  It is set if the region is equal, and
 * clear if it is marked.  Numbers are little endian.  What is between the
 * header and the bits is not ours and stays as it is.
 *
 * There is no place in it for the legs that failed, so the first leg always
 * counts: it is the source of the copy when the table is loaded again.  A log
 * without "block_on_error" has the same rule, with an error instead of waiting:
 * a write that the first leg did not take fails.
 *
 * Known limits:
 * - A cache flush is an ioctl and cannot be held: with a dead leg it returns
 *   the error of that leg.
 * - If a read fails on the first leg, which otherwise works, in a region with
 *   a write in flight that then fails on that leg too, and the power fails,
 *   the read may have given what is gone afterwards.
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

#define MIRROR_LOG_MAGIC	0x4d695272
#define MIRROR_LOG_VERSION	2
#define MIRROR_LOG_BITS_OFFSET	1024
#define MIRROR_LOG_BLOCK	4096	/* written at a time */
#define MIRROR_LOG_MAX_SIZE	\
	(MIRROR_LOG_BITS_OFFSET + MIRROR_MAX_REGIONS / NBBY)
/* A bitmap of the blocks of the log. */
#define MIRROR_LOG_DIRTY_SIZE	\
	howmany(howmany(MIRROR_LOG_MAX_SIZE, MIRROR_LOG_BLOCK), NBBY)
#define MIRROR_CLEAN_TICKS	(5 * hz)
/* Bytes copied at a time, with one request per MAXPHYS all in flight. */
#define MIRROR_COPY_WINDOW	(4 * 1024 * 1024)
#define MIRROR_COPY_REQS	(MIRROR_COPY_WINDOW / MAXPHYS)

struct mirror_log_header {
	uint32_t magic;
	uint32_t version;
	uint64_t nregions;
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
	bool source_error;		/* the first leg refused it, and the
					 *   table does not say block_on_error */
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

struct mirror_config {
	dm_dev_t *dm_dev;		/* whom to tell of events */
	unsigned int nlegs;
	struct mirror_leg leg[MIRROR_MAX_LEGS];
	dm_pdev_t *log;			/* NULL with the core log */
	uint64_t region_size;		/* in DEV_BSIZE units */
	uint64_t length;		/* in DEV_BSIZE units */
	uint32_t nregions;
	bool nosync;
	bool block;			/* block_on_error */

	kmutex_t mtx;
	kcondvar_t cv;			/* work for the worker, or progress */

	/* State, protected by mtx. */
	unsigned int failed;		/* bitmap of failed legs */
	bool initialized;
	bool log_failed;
	bool copy_error;
	bool handing_back;		/* hold nothing */
	uint8_t *insync;		/* bitmap: the region is equal */
	uint32_t nsynced;
	uint32_t copy_next;		/* no region below needs copying */
	uint64_t copy_first;		/* regions being copied, */
	uint64_t copy_last;		/*   empty if first > last */
	uint32_t *busy;			/* writes in flight per region */
	uint8_t *recent;		/* bitmap: written lately */
	uint8_t *torn;			/* bitmap: the legs may differ */
	uint8_t *image;			/* of the log device */
	size_t bitmap_size;		/* of insync, recent and torn */
	size_t image_size;		/* of image */

	/* Queues for the worker. */
	struct bufq_state *held;	/* writes to the region being copied */
	struct bufq_state *unmarked;	/* writes to regions not marked yet */
	TAILQ_HEAD(, mirror_read) retry;
	struct bufq_state *blocked;	/* requests that are held */

	bool loaded;			/* the log was read */
	bool running;			/* the worker exists */
	bool stop;
};

static void mirror_write_start(struct mirror_config *, struct buf *);
static void mirror_block(struct mirror_config *, struct buf *);
static uint8_t *mirror_log_bits(uint8_t *);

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
	printf("dm mirror: %s failed\n", mc->leg[leg].pdev->udev_name);
	dm_dev_event(mc->dm_dev);
	cv_broadcast(&mc->cv);
}

/*
 * The leg that has the data of the regions which are not equal, or -1.  That
 * is the first one only: the log cannot say that it has missed anything, so it
 * is the source again when the table is loaded the next time.
 */
static int
mirror_source(struct mirror_config *mc)
{

	KASSERT(mutex_owned(&mc->mtx));

	return (mc->failed & 1) == 0 ? 0 : -1;
}

/* Are writes held until there is another table, as a leg has failed? */
static bool
mirror_blocking(struct mirror_config *mc)
{

	KASSERT(mutex_owned(&mc->mtx));

	return mc->block && mc->failed != 0;
}

/*
 * May what a leg other than the first one has in these regions be gone later?
 * The legs may differ where a write was not taken by all of them, and where one
 * is in flight while the first leg has failed.
 */
static bool
mirror_range_unsure(struct mirror_config *mc, uint64_t first, uint64_t last)
{

	KASSERT(mutex_owned(&mc->mtx));

	for (; first <= last; first++)
		if (bit_get(mc->torn, first) ||
		    ((mc->failed & 1) != 0 && mc->busy[first] != 0))
			return true;

	return false;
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

/*
 * Issue a read on a leg not tried yet, or complete it with an error.  Where
 * only the first leg may be used and it cannot be, the read is held.
 */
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
	if (mc->block && mirror_range_unsure(mc, first, last)) {
		if (((mc->failed | mr->tried) & 1) != 0) {
			mutex_exit(&mc->mtx);
			kmem_intr_free(mr, sizeof(*mr));
			mirror_block(mc, bp);
			return;
		}
		leg = 0;
	} else if (mirror_range_insync(mc, first, last)) {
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
	struct buf *bp = mw->bp;
	uint64_t region;
	bool hold = false;
	int source;

	mutex_enter(&mc->mtx);
	/*
	 * With "block_on_error" all legs of the table have to have it.
	 * Without, where the legs are not equal yet only the source counts,
	 * elsewhere any good copy will do.
	 */
	if (mc->block) {
		mw->ok = true;
		if (mw->good != (1U << mc->nlegs) - 1) {
			hold = true;
			for (region = mw->first; region <= mw->last; region++)
				bit_put(mc->torn, region);
		}
	} else if (mw->source_error) {
		/*
		 * The other legs may have it: copy the regions again, from
		 * the first leg, which is what will be there after the next
		 * load of the table.  If that leg is dead, they cannot be read
		 * until it is back.
		 */
		mw->ok = false;
		for (region = mw->first; region <= mw->last; region++) {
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
	mutex_exit(&mc->mtx);

	/* Only now: the request is not ours any more once it is given away. */
	if (hold) {
		kmem_intr_free(mw, sizeof(*mw));
		mirror_block(mc, bp);
		return;
	}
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
	else if (leg == 0 && !mc->block) {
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
 * copied, or until the region is marked on the log.  While writes are held,
 * nothing is issued.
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
	if (mirror_blocking(mc)) {
		mutex_exit(&mc->mtx);
		kmem_intr_free(mw, sizeof(*mw));
		mirror_block(mc, bp);
		return;
	}
	if (mc->copy_first <= last && mc->copy_last >= first) {
		bufq_put(mc->held, bp);
		goto queued;
	}
	for (region = first; mc->log != NULL && region <= last; region++) {
		if (!bit_get(mirror_log_bits(mc->image), region))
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

	if (mc->log_failed)
		return;
	mc->log_failed = true;
	printf("dm mirror: log device %s failed\n", mc->log->udev_name);
	dm_dev_event(mc->dm_dev);
}

/* The bits of the regions in an image of the log. */
static uint8_t *
mirror_log_bits(uint8_t *image)
{

	return image + MIRROR_LOG_BITS_OFFSET;
}

/* The block of the log that has the bit of this region. */
static uint32_t
mirror_log_block(uint32_t region)
{

	return (MIRROR_LOG_BITS_OFFSET + region / NBBY) / MIRROR_LOG_BLOCK;
}

/* Write the blocks of the log set in "dirty" from "image". */
static int
mirror_log_write(struct mirror_config *mc, const uint8_t *image,
    const uint8_t *dirty)
{
	size_t off;
	int error;

	for (off = 0; off < mc->image_size; off += MIRROR_LOG_BLOCK) {
		if (!bit_get(dirty, off / MIRROR_LOG_BLOCK))
			continue;
		error = mirror_io(mc->log, B_WRITE, off / DEV_BSIZE,
		    __UNCONST(image + off),
		    MIN(MIRROR_LOG_BLOCK, mc->image_size - off));
		if (error)
			return error;
	}

	return mirror_flush(mc->log);
}

/*
 * Hold a request that must not be done as things are, or, while nothing is to
 * be held, give it back to be done again.  The caller does not touch it after.
 */
static void
mirror_block(struct mirror_config *mc, struct buf *bp)
{

	mutex_enter(&mc->mtx);
	if (mc->handing_back) {
		mutex_exit(&mc->mtx);
		dm_io_do_again(bp);
	} else {
		bufq_put(mc->blocked, bp);
		mutex_exit(&mc->mtx);
	}
}

/*
 * Mark the regions of the queued writes, and only then issue them: a write
 * must never reach a leg before its mark is on stable storage.
 */
static void
mirror_mark_and_issue(struct mirror_config *mc)
{
	struct bufq_state *batch;
	uint8_t *image, dirty[MIRROR_LOG_DIRTY_SIZE];
	uint64_t first, last, region;
	struct buf *bp;
	bool failed;
	int error = 0;

	memset(dirty, 0, sizeof(dirty));
	image = kmem_alloc(mc->image_size, KM_SLEEP);
	bufq_alloc(&batch, "fcfs", 0);

	mutex_enter(&mc->mtx);
	memcpy(image, mc->image, mc->image_size);
	while ((bp = bufq_get(mc->unmarked)) != NULL) {
		mirror_range(mc, bp, &first, &last);
		for (region = first; region <= last; region++) {
			bit_clear(mirror_log_bits(image), region);
			bit_put(dirty, mirror_log_block(region));
		}
		bufq_put(batch, bp);
	}
	failed = mc->log_failed;
	mutex_exit(&mc->mtx);

	if (!failed)
		error = mirror_log_write(mc, image, dirty);

	mutex_enter(&mc->mtx);
	if (error)
		mirror_log_fail(mc);
	failed = mc->log_failed;
	if (!failed)
		memcpy(mc->image, image, mc->image_size);
	mutex_exit(&mc->mtx);

	while ((bp = bufq_get(batch)) != NULL) {
		if (!failed)
			mirror_write_start(mc, bp);
		else if (mc->block)
			mirror_block(mc, bp);
		else
			mirror_complete(bp, EIO);
	}

	bufq_free(batch);
	kmem_free(image, mc->image_size);
}

/*
 * Remove the marks of the regions that are equal and have no write in
 * flight; unless "all", only of those not written since the last call.
 */
static void
mirror_unmark(struct mirror_config *mc, bool all)
{
	uint8_t *image, dirty[MIRROR_LOG_DIRTY_SIZE];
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
		if (bit_get(mirror_log_bits(mc->image), region) ||
		    !bit_get(mc->insync, region) || mc->busy[region] != 0 ||
		    (!all && bit_get(mc->recent, region)))
			continue;
		bit_put(mirror_log_bits(mc->image), region);
		bit_put(dirty, mirror_log_block(region));
		n++;
	}
	memset(mc->recent, 0, mc->bitmap_size);
	mutex_exit(&mc->mtx);

	if (n == 0)
		return;

	image = kmem_alloc(mc->image_size, KM_SLEEP);
	/* The data must be stable before its mark goes away. */
	error = mirror_flush_legs(mc);
	if (error == 0) {
		mutex_enter(&mc->mtx);
		memcpy(image, mc->image, mc->image_size);
		mutex_exit(&mc->mtx);
		error = mirror_log_write(mc, image, dirty);
		if (error) {
			mutex_enter(&mc->mtx);
			mirror_log_fail(mc);
			mutex_exit(&mc->mtx);
		}
	}
	kmem_free(image, mc->image_size);
}

/*
 * Nothing is known about the regions: copy nothing, and refuse writes, which
 * could not be marked.
 */
static void
mirror_log_unusable(struct mirror_config *mc)
{

	mutex_enter(&mc->mtx);
	mirror_log_fail(mc);
	mc->copy_error = true;
	memset(mc->image, 0xff, mc->image_size);
	memset(mc->insync, 0, mc->bitmap_size);
	mc->nsynced = 0;
	mutex_exit(&mc->mtx);
}

/*
 * Read the log, or start a new one if there is none.  The log does not say
 * which legs have failed, nor whether the legs were ever equal: that is only
 * known if all regions are.
 */
static void
mirror_log_load(struct mirror_config *mc)
{
	struct mirror_log_header *h = (void *)mc->image;
	uint8_t *bits = mirror_log_bits(mc->image);
	uint8_t dirty[MIRROR_LOG_DIRTY_SIZE];
	uint64_t known;
	uint32_t region, format, tail;
	int error;

	error = mirror_io_window(mc->log, B_READ, 0, mc->image,
	    mc->image_size);
	if (error) {
		mirror_log_unusable(mc);
		return;
	}

	if (le32toh(h->magic) == MIRROR_LOG_MAGIC) {
		format = le32toh(h->version);
		if (format != 1 && format != MIRROR_LOG_VERSION) {
			/* It is not ours to change. */
			printf("dm mirror: log device %s has the unknown "
			    "version %u\n", mc->log->udev_name, format);
			mirror_log_unusable(mc);
			return;
		}
		/* A new one of lvm has the largest number here. */
		known = le64toh(h->nregions);
	} else {
		/* Every region needs a copy, unless told otherwise. */
		memset(bits, mc->nosync ? 0xff : 0, mc->bitmap_size);
		known = mc->nregions;
	}

	/* The volume may have grown.  What follows the bits is cleared. */
	tail = roundup((uint64_t)mc->nregions, 64);
	for (region = MIN(known, mc->nregions); region < mc->nregions;
	    region++)
		bit_clear(bits, region);
	for (region = mc->nregions; region < tail; region++)
		bit_clear(bits, region);

	mutex_enter(&mc->mtx);
	mc->nsynced = 0;
	memset(mc->insync, 0, mc->bitmap_size);
	for (region = 0; region < mc->nregions; region++)
		if (bit_get(bits, region)) {
			bit_put(mc->insync, region);
			mc->nsynced++;
		}
	mc->initialized = mc->nsynced == mc->nregions;
	mutex_exit(&mc->mtx);

	/* The header makes the bits valid, so it has to come after them. */
	memset(dirty, 0xff, sizeof(dirty));
	error = mirror_log_write(mc, mc->image, dirty);
	if (error == 0) {
		h->magic = htole32(MIRROR_LOG_MAGIC);
		h->version = htole32(MIRROR_LOG_VERSION);
		h->nregions = htole64(mc->nregions);
		memset(dirty, 0, sizeof(dirty));
		bit_put(dirty, 0);
		error = mirror_log_write(mc, mc->image, dirty);
	}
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

	if (mc->copy_error || mc->nsynced == mc->nregions || mirror_blocking(mc))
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
	/* A write that was waited for may have failed a leg. */
	if (mirror_blocking(mc))
		goto release;
	/* Without the word the first leg is never marked as failed. */
	KASSERT((mc->failed & 1) == 0);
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
			if (!mc->copy_error) {
				mc->copy_error = true;
				dm_dev_event(mc->dm_dev);
			}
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
	/* If a leg failed meanwhile, it may not have this run. */
	if (error == 0 && !mirror_blocking(mc)) {
		for (region = first; region <= last; region++)
			bit_put(mc->insync, region);
		mc->nsynced += last - first + 1;
		if (mc->nsynced == mc->nregions && !mc->initialized) {
			mc->initialized = true;
			dm_dev_event(mc->dm_dev);
		}
	}
release:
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
	bool nosync = false, block = false;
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
		else if (strcmp(argv[ai], "block_on_error") == 0)
			block = true;
		else if (strcmp(argv[ai], "sync") != 0)
			return EINVAL;
	}
	nlegs = atoi64(argv[ai++]);
	if (nlegs < 2 || nlegs > MIRROR_MAX_LEGS ||
	    argc < ai + 2 * (int)nlegs)
		return EINVAL;
	if (howmany(table_en->length, region_size) > MIRROR_MAX_REGIONS)
		return EINVAL;

	mc = kmem_zalloc(sizeof(*mc), KM_SLEEP);
	mc->dm_dev = table_en->dm_dev;
	mc->region_size = region_size;
	mc->length = table_en->length;
	mc->nregions = howmany(mc->length, region_size);
	mc->nosync = nosync;
	mc->block = block;
	mc->copy_first = MIRROR_NO_REGION;
	mc->copy_last = 0;
	mutex_init(&mc->mtx, MUTEX_DEFAULT, IPL_NONE);
	cv_init(&mc->cv, "dmmirror");
	bufq_alloc(&mc->held, "fcfs", 0);
	bufq_alloc(&mc->unmarked, "fcfs", 0);
	TAILQ_INIT(&mc->retry);
	bufq_alloc(&mc->blocked, "fcfs", 0);
	mc->bitmap_size = howmany(mc->nregions, NBBY);
	mc->insync = kmem_zalloc(mc->bitmap_size, KM_SLEEP);
	mc->recent = kmem_zalloc(mc->bitmap_size, KM_SLEEP);
	mc->torn = kmem_zalloc(mc->bitmap_size, KM_SLEEP);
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
		/* Not more than needed: lvm makes the device no larger. */
		if (mc->log->pdev_secsize < DEV_BSIZE ||
		    mc->log->pdev_secsize > MIRROR_LOG_BLOCK)
			return EINVAL;
		mc->image_size = roundup(MIRROR_LOG_BITS_OFFSET +
		    mc->bitmap_size, mc->log->pdev_secsize);
		mc->image = kmem_zalloc(mc->image_size, KM_SLEEP);
		if (mc->image_size / DEV_BSIZE > numblks)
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
 *
 * With "block_on_error" and two legs the state tells what may be taken out
 * while writes are held:
 *
 *	regions	health	meaning
 *	N/N	DA, AD	the other leg has everything
 *	N/N	DD	no leg may go; the table has to be loaded again when
 *			the disks are back
 *	k/N	AD	only the second leg may go
 *	k/N	DA	nothing may go: the second leg is not complete
 *
 * Without the word a degraded mirror never looks complete, for pvmove(8).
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
	if (!mc->block && mc->failed != 0 && synced == mc->nregions)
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
		    1 + mc->nosync + mc->block);
	else
		off = snprintf(params, DM_MAX_PARAMS_SIZE, "disk %u %s",
		    2 + mc->nosync + mc->block, mc->log->udev_name);
	off += snprintf(params + off, DM_MAX_PARAMS_SIZE - off,
	    " %" PRIu64 "%s%s %u", mc->region_size,
	    mc->nosync ? " nosync" : "",
	    mc->block ? " block_on_error" : "", mc->nlegs);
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

	mutex_enter(&mc->mtx);
	mc->handing_back = false;
	mutex_exit(&mc->mtx);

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

/* See the hand_back member of struct dm_target. */
void
dm_target_mirror_hand_back(dm_table_entry_t *table_en, bool on)
{
	struct mirror_config *mc = table_en->target_config;
	struct buf *bp;

	mutex_enter(&mc->mtx);
	mc->handing_back = on;
	while (on && (bp = bufq_get(mc->blocked)) != NULL) {
		mutex_exit(&mc->mtx);
		dm_io_do_again(bp);
		mutex_enter(&mc->mtx);
	}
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
		KASSERT(bufq_peek(mc->blocked) == NULL);
		bufq_free(mc->blocked);
		kmem_free(mc->insync, mc->bitmap_size);
		kmem_free(mc->recent, mc->bitmap_size);
		kmem_free(mc->torn, mc->bitmap_size);
		if (mc->image != NULL)
			kmem_free(mc->image, mc->image_size);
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
