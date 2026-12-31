/*
 * iocheck: verified I/O, the judge of the tests in this directory.
 *
 * Every sector written holds its own number and the number of the write it
 * came from, and the rest of it is computed from those, so that data that is
 * stale, torn, misplaced or was never written gives itself away.  The model, a
 * file outside the device under test, tells what each sector must hold:
 *
 *	acked	the last write that was acknowledged
 *	issued	the last write that was sent
 *
 * They differ after a write that failed, or that was under way when the disks
 * or the machine went away.  Such a sector may hold either one; anything else
 * is a loss.  Once it was read the matter is settled: from then on it has to
 * hold what was read, as on any disk.  Number 0 stands for zeros, in sectors
 * that "fill" was told to leave alone.
 *
 * The model is mapped, so it survives the death of this program at any point,
 * and with -y that of the machine too.
 *
 *	iocheck fill [-y] [-o offset] [-x sector,count] -n sectors device model
 *		write every sector and start a new model; -x: leave this range
 *		alone, it must hold zeros
 *	iocheck run [-ey] [-j jobs] [-m sectors] [-o offset] [-p file]
 *	    [-r percent] [-S seed] [-t seconds] [-u file] [-w seconds]
 *	    [-x sector,count] device model
 *		random reads and writes, several at a time, for some seconds or
 *		until the file given with -u shows up; -m: largest request;
 *		-p: keep the counters there, and how often that was done; -r:
 *		how many are reads; -w: how long a request may take; -e: the
 *		device may give errors; -x: it may do so for requests that
 *		touch this range
 *	iocheck verify [-ky] [-c count] [-o offset] [-s first]
 *	    [-x sector,count] device model
 *		all sectors, or "count" from "first" on; -x: except these; -k:
 *		the matter is not settled by this, as another copy may differ
 *	iocheck watch [-l disk,start]... [-o offset] [-p file] [-w seconds]
 *	    -u file device model
 *		read the sectors that may hold either of two writes, again and
 *		again until this file shows up: what they hold must not change;
 *		it begins at the moment when the device can be read, so it can
 *		be started before there is one; -w: how long to wait for that;
 *		-p: this file shows up when it is ready; -l: a copy of the
 *		device starts here, to see where the copies differ, and which of
 *		these sectors were read before that was over
 *	iocheck where [-c count] -s sector device model
 *		where a sector is on the device below
 *	iocheck apart -l disk,start -l disk,start [-o offset] model
 *		one of the sectors that may hold either of two writes, and where
 *		these copies differ; nothing if there is none
 *	iocheck last model
 *		the sector that was written last
 *	iocheck pending model
 *		how many sectors may hold either of two writes
 *	iocheck sum [-c count] [-o offset] device
 *		a checksum, and how many sectors went into it
 *
 * All numbers are in sectors, and "offset" is where the first of them is on
 * the device.
 *
 * Exit status: 0 all is right; 2 wrong use, or nothing was done; 3 wrong data;
 * 4 the device gave errors; 5 a request took too long.  1 is never used: a
 * client of a rump server that went away exits with it.
 */

#include <sys/types.h>
#include <sys/file.h>
#include <sys/mman.h>
#include <sys/stat.h>

#include <err.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <pthread.h>
#include <sched.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define SECTOR		512
#define WORDS		(SECTOR / sizeof(uint64_t))
#define CHUNK		128		/* sectors per request, at most */
#define HEADER		4096		/* bytes before the tables of a model */
#define MAXJOBS		64
#define MAXCOPIES	8
#define SHOWN		10		/* problems told one by one */
#define ENOUGH		1000		/* read errors, before giving up */
#define BREAK		100		/* ms between an error and the next request */

#define MODEL_MAGIC	0x6c65646f4d434f49ULL
#define SECTOR_MAGIC	0x726f746365534f49ULL

enum { RIGHT = 0, USAGE = 2, WRONG = 3, IOERROR = 4, SLOW = 5 };

struct header {
	uint64_t magic;
	uint64_t id;			/* tells the sectors of this model */
	uint64_t nsectors;
	uint64_t check;			/* of the three above */
	uint64_t seq;			/* the last write number given out */
};

struct job {
	pthread_t thread;
	uint64_t random;
	uint64_t since;			/* start of the request, or 0 */
	uint64_t *buf;
	bool done;
};

static struct header *hdr;
static uint64_t *acked, *issued;

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static struct job job[MAXJOBS];
static uint8_t *busy;			/* sectors with a request under way */
static bool stopping, late;
static uint64_t nwrites, nreads, write_errors, read_errors, nwrong, longest;
static uint64_t nrefused;		/* errors that were not allowed */
static unsigned int shown;

static int fd;
static bool durable, tolerant, unsettled;	/* -y, -e, -k */
static uint64_t offset;			/* -o */
static uint64_t odd_first, odd_count;	/* -x */
static uint64_t max_sectors = CHUNK, read_percent = 50, max_wait = 30;
static uint64_t pretend;		/* -Z, self-test: ms of a slow write */

static struct {				/* -l */
	const char *disk;
	uint64_t start;
	int fd;
} copy[MAXCOPIES];
static unsigned int ncopies;

static void usage(void) __attribute__((__noreturn__));
static void
usage(void)
{

	fprintf(stderr, "iocheck: wrong use, see the comment in iocheck.c\n");
	exit(USAGE);
}

static void tell(const char *, ...) __attribute__((__format__(__printf__,
    1, 2)));
static void
tell(const char *fmt, ...)
{
	va_list ap;

	if (shown++ >= SHOWN)
		return;
	fprintf(stderr, "iocheck: ");
	va_start(ap, fmt);
	vfprintf(stderr, fmt, ap);
	va_end(ap);
	fprintf(stderr, "\n");
}

/* Milliseconds, never 0. */
static uint64_t
now(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (uint64_t)ts.tv_sec * 1000 + (uint64_t)ts.tv_nsec / 1000000 + 1;
}

static uint64_t
next_random(uint64_t *state)
{

	*state ^= *state >> 12;
	*state ^= *state << 25;
	*state ^= *state >> 27;
	return (*state * 2685821657736338717ULL) >> 16;
}

/* Does this touch the range given with -x? */
static bool
is_odd(uint64_t first, uint64_t count)
{

	return first < odd_first + odd_count && first + count > odd_first;
}

/*
 * The model.
 */

static uint64_t
header_check(const struct header *h)
{

	return (h->magic ^ (h->id * 3) ^ (h->nsectors * 5)) + 7;
}

/*
 * Two programs that change the same model would both be wrong, so "alone"
 * takes a lock.  It goes away with the program, however that ends.
 */
static void
model_map(const char *path, bool alone)
{
	struct stat st;
	char *map;
	int mfd;

	if ((mfd = open(path, O_RDWR)) == -1 || fstat(mfd, &st) == -1)
		err(USAGE, "%s", path);
	if (alone && flock(mfd, LOCK_EX | LOCK_NB) == -1)
		err(USAGE, "%s: in use", path);
	if (st.st_size <= HEADER)
		errx(USAGE, "%s: not a model", path);
	map = mmap(NULL, (size_t)st.st_size, PROT_READ | PROT_WRITE,
	    MAP_SHARED, mfd, 0);
	if (map == MAP_FAILED)
		err(USAGE, "%s", path);
	hdr = (void *)map;
	if (hdr->magic != MODEL_MAGIC || hdr->check != header_check(hdr) ||
	    (uint64_t)st.st_size != HEADER + 16 * hdr->nsectors)
		errx(USAGE, "%s: not a model, or cut short", path);
	acked = (void *)(map + HEADER);
	issued = acked + hdr->nsectors;
}

/* All its blocks are written, so that keeping it needs no allocation. */
static void
model_create(const char *path, uint64_t nsectors)
{
	static char block[65536];
	struct header h = { .magic = MODEL_MAGIC, .nsectors = nsectors };
	uint64_t left, n;
	int mfd;

	h.id = (uint64_t)arc4random() << 32 | arc4random();
	h.check = header_check(&h);
	mfd = open(path, O_RDWR | O_CREAT | O_TRUNC, 0644);
	if (mfd == -1)
		err(USAGE, "%s", path);
	for (left = HEADER + 16 * nsectors; left > 0; left -= n) {
		n = left < sizeof(block) ? left : sizeof(block);
		if (write(mfd, block, n) != (ssize_t)n)
			err(USAGE, "%s", path);
	}
	if (pwrite(mfd, &h, sizeof(h), 0) != sizeof(h) || fsync(mfd) == -1 ||
	    close(mfd) == -1)
		err(USAGE, "%s", path);
}

/* Put a part of the tables on stable storage. */
static void
model_keep(const uint64_t *from, uint64_t count)
{
	const uintptr_t page = (uintptr_t)sysconf(_SC_PAGESIZE);
	const uintptr_t start = (uintptr_t)from & ~(page - 1);

	if (msync((void *)start, (uintptr_t)(from + count) - start,
	    MS_SYNC) == -1)
		err(USAGE, "msync");
}

/*
 * Sectors.
 */

static void
sector_make(uint64_t *p, uint64_t sector, uint64_t seq)
{
	uint64_t state = (hdr->id ^ sector * 0x9e3779b97f4a7c15ULL ^
	    seq * 0xc2b2ae3d27d4eb4fULL) | 1;
	unsigned int i;

	p[0] = SECTOR_MAGIC;
	p[1] = hdr->id;
	p[2] = sector;
	p[3] = seq;
	for (i = 4; i < WORDS; i++)
		p[i] = next_random(&state);
}

static bool
all_zeros(const uint64_t *p)
{
	unsigned int i;

	for (i = 0; i < WORDS && p[i] == 0; i++)
		continue;
	return i == WORDS;
}

/* Does the sector hold what it must? */
static bool
sector_right(const uint64_t *p, uint64_t sector)
{
	const uint64_t lo = acked[sector], hi = issued[sector];
	uint64_t want[WORDS];
	char why[160];

	if (all_zeros(p)) {
		if (lo == 0)
			return true;
		snprintf(why, sizeof(why), "lost, holds zeros, but write %"
		    PRIu64 " was acknowledged", lo);
	} else if (p[0] != SECTOR_MAGIC || p[1] != hdr->id)
		snprintf(why, sizeof(why), "holds none of our data");
	else if (p[2] != sector)
		snprintf(why, sizeof(why), "holds sector %" PRIu64, p[2]);
	else if (p[3] < lo)
		snprintf(why, sizeof(why), "stale, holds write %" PRIu64
		    ", but %" PRIu64 " was acknowledged or read before", p[3],
		    lo);
	else if (p[3] > hi)
		snprintf(why, sizeof(why), "holds write %" PRIu64
		    ", but %" PRIu64 " was the last one, or read before", p[3],
		    hi);
	else {
		sector_make(want, sector, p[3]);
		if (memcmp(want, p, SECTOR) == 0)
			return true;
		snprintf(why, sizeof(why), "torn");
	}
	tell("wrong: sector %" PRIu64 " %s", sector, why);
	return false;
}

/* What was read of a sector that is right counts from now on. */
static void
settle(const uint64_t *p, uint64_t sector)
{

	if (acked[sector] != issued[sector])
		acked[sector] = issued[sector] = all_zeros(p) ? 0 : p[3];
}

/* "at" counts from the start of the device, not from "offset". */
static bool
read_sectors(int from, uint64_t *buf, uint64_t at, uint64_t count)
{
	const size_t want = count * SECTOR;

	errno = 0;
	return pread(from, buf, want, (off_t)(at * SECTOR)) == (ssize_t)want;
}

static bool
write_sectors(const uint64_t *buf, uint64_t at, uint64_t count)
{
	const size_t want = count * SECTOR;

	errno = 0;
	return pwrite(fd, buf, want, (off_t)(at * SECTOR)) == (ssize_t)want;
}

static const char *
why_short(void)
{

	return errno != 0 ? strerror(errno) : "cut short";
}

static uint64_t *
buffer(void)
{
	void *p;

	if (posix_memalign(&p, 4096, CHUNK * SECTOR) != 0)
		errx(USAGE, "no memory");
	return p;
}

/*
 * dd(1) to a volume that is gone leaves a file with its name in /dev, and what
 * is written to that file later never gets to any disk, but looks fine.
 */
static int
open_device(const char *path, int flags)
{
	const int d = open(path, flags);
	struct stat st;

	if (d == -1 || fstat(d, &st) == -1)
		err(IOERROR, "%s", path);
	if (strncmp(path, "/dev/", 5) == 0 && !S_ISCHR(st.st_mode))
		errx(USAGE, "%s: not a raw device", path);
	return d;
}

static uint64_t
at_most(uint64_t left)
{

	return left < CHUNK ? left : CHUNK;
}

/*
 * Subcommands.
 */

static int
fill(const char *device)
{
	uint64_t *buf = buffer(), at, n, i, written = 0;
	const uint64_t seq = ++hdr->seq;

	fd = open_device(device, O_RDWR);
	for (at = 0; at < hdr->nsectors; at += n) {
		n = at_most(hdr->nsectors - at);
		if (is_odd(at, n))
			n = 1;
		if (is_odd(at, 1)) {
			if (!read_sectors(fd, buf, offset + at, 1))
				errx(IOERROR, "read error at sector %" PRIu64
				    ": %s", at, why_short());
			if (!all_zeros(buf))
				errx(WRONG, "sector %" PRIu64
				    " does not hold zeros", at);
			continue;
		}
		for (i = 0; i < n; i++) {
			sector_make(buf + i * WORDS, at + i, seq);
			issued[at + i] = seq;
		}
		if (!write_sectors(buf, offset + at, n))
			errx(IOERROR, "write error at sector %" PRIu64 ": %s",
			    at, why_short());
		for (i = 0; i < n; i++)
			acked[at + i] = seq;
		written += n;
	}
	if (fsync(fd) == -1)
		err(IOERROR, "%s", device);
	if (durable)
		model_keep(acked, 2 * hdr->nsectors);
	printf("iocheck: %" PRIu64 " sectors written\n", written);
	return RIGHT;
}

/* These five are called, and return, with the lock held. */
static void
request_begin(struct job *j)
{

	j->since = now();
	pthread_mutex_unlock(&lock);
}

static void
request_end(struct job *j)
{
	uint64_t took;

	pthread_mutex_lock(&lock);
	took = now() - j->since;
	j->since = 0;
	if (took > longest)
		longest = took;
}

static void
request_failed(const char *what, uint64_t first, uint64_t count, int error)
{

	if (tolerant || is_odd(first, count))
		return;
	nrefused++;
	errno = error;
	tell("%s error at sector %" PRIu64 "+%" PRIu64 ": %s", what, first,
	    count, why_short());
}

static bool
one_write(struct job *j, uint64_t first, uint64_t count)
{
	const uint64_t seq = ++hdr->seq;
	uint64_t i;
	bool ok;
	int error;

	for (i = 0; i < count; i++)
		issued[first + i] = seq;
	request_begin(j);
	for (i = 0; i < count; i++)
		sector_make(j->buf + i * WORDS, first + i, seq);
	if (durable)
		model_keep(issued + first, count);
	if (pretend != 0 && j == &job[0])
		usleep((useconds_t)pretend * 1000);
	ok = write_sectors(j->buf, offset + first, count);
	error = errno;
	request_end(j);

	if (!ok) {
		write_errors++;
		request_failed("write", first, count, error);
		return false;
	}
	for (i = 0; i < count; i++)
		acked[first + i] = seq;
	if (durable) {
		pthread_mutex_unlock(&lock);
		model_keep(acked + first, count);
		pthread_mutex_lock(&lock);
	}
	nwrites++;
	return true;
}

static bool
one_read(struct job *j, uint64_t first, uint64_t count)
{
	const uint64_t *p;
	uint64_t i;
	bool ok;
	int error;

	request_begin(j);
	ok = read_sectors(fd, j->buf, offset + first, count);
	error = errno;
	request_end(j);

	if (!ok) {
		read_errors++;
		request_failed("read", first, count, error);
		return false;
	}
	for (i = 0; i < count; i++) {
		p = j->buf + i * WORDS;
		if (sector_right(p, first + i))
			settle(p, first + i);
		else
			nwrong++;
	}
	nreads++;
	return true;
}

static void *
worker(void *arg)
{
	struct job *j = arg;
	uint64_t first, count, i, r;
	bool ok;

	pthread_mutex_lock(&lock);
	while (!stopping) {
		/* Many small requests, some large, and the edges for sure. */
		r = next_random(&j->random);
		count = r % 2 != 0 && max_sectors > 8 ? 8 : max_sectors;
		count = 1 + next_random(&j->random) % count;
		if (count > hdr->nsectors)
			count = hdr->nsectors;
		first = next_random(&j->random) % (hdr->nsectors - count + 1);
		if (r % 64 == 2)
			first = 0;
		else if (r % 64 == 4)
			first = hdr->nsectors - count;

		/* What a sector must hold is only known with one at a time. */
		for (i = 0; i < count && !busy[first + i]; i++)
			continue;
		if (i < count) {
			pthread_mutex_unlock(&lock);
			sched_yield();
			pthread_mutex_lock(&lock);
			continue;
		}
		memset(busy + first, 1, count);
		if (next_random(&j->random) % 100 < read_percent)
			ok = one_read(j, first, count);
		else
			ok = one_write(j, first, count);
		memset(busy + first, 0, count);
		/* A dead disk is no reason to flood the kernel messages. */
		if (!ok) {
			pthread_mutex_unlock(&lock);
			usleep(BREAK * 1000);
			pthread_mutex_lock(&lock);
		}
	}
	j->done = true;
	pthread_mutex_unlock(&lock);
	return NULL;
}

/* Is a request taking too long?  With the lock held. */
static void
look_for_late(unsigned int jobs)
{
	const uint64_t t = now();
	unsigned int i;

	for (i = 0; i < jobs && !late; i++)
		if (job[i].since != 0 && t > job[i].since + max_wait * 1000) {
			late = true;
			tell("a request takes more than %" PRIu64 " s",
			    max_wait);
		}
}

static void
save_progress(int pfd)
{
	static uint64_t times;
	char line[128];
	const int n = snprintf(line, sizeof(line), "%12" PRIu64 " %12" PRIu64
	    " %8" PRIu64 " %8" PRIu64 " %8" PRIu64 " %8" PRIu64 "\n", nwrites,
	    nreads, write_errors, read_errors, nwrong, ++times);

	if (pwrite(pfd, line, (size_t)n, 0) != n)
		err(USAGE, "progress file");
}

static int
run(const char *device, unsigned int jobs, uint64_t seconds,
    const char *stop_file, const char *progress, uint64_t seed)
{
	const struct timespec tick = { 0, 50 * 1000 * 1000 };
	uint64_t start, stopped = 0, s;
	unsigned int i, running;
	int pfd = -1;

	if ((seconds == 0) == (stop_file == NULL))
		usage();
	/* The counter may have been lost in a crash. */
	for (s = 0; s < hdr->nsectors; s++)
		if (issued[s] > hdr->seq)
			hdr->seq = issued[s];
	if (progress != NULL && (pfd = open(progress,
	    O_WRONLY | O_CREAT | O_TRUNC, 0644)) == -1)
		err(USAGE, "%s", progress);
	fd = open_device(device, O_RDWR | O_SYNC);
	if ((busy = calloc(1, hdr->nsectors)) == NULL)
		errx(USAGE, "no memory");
	start = now();
	for (i = 0; i < jobs; i++) {
		job[i].random = (seed + i + 1) * 0x9e3779b97f4a7c15ULL | 1;
		job[i].buf = buffer();
		if (pthread_create(&job[i].thread, NULL, worker, &job[i]) != 0)
			errx(USAGE, "no thread");
	}

	for (running = jobs; running > 0; ) {
		nanosleep(&tick, NULL);
		pthread_mutex_lock(&lock);
		look_for_late(jobs);
		if (pfd != -1)
			save_progress(pfd);
		/* The first problem ends it, while its traces are fresh. */
		if (stopped == 0 && (nwrong != 0 || nrefused != 0 || late ||
		    (seconds != 0 && now() >= start + seconds * 1000) ||
		    (stop_file != NULL && access(stop_file, F_OK) == 0))) {
			stopping = true;
			stopped = now();
		}
		for (i = 0, running = 0; i < jobs; i++)
			running += !job[i].done;
		if (running > 0 && stopped != 0 &&
		    now() > stopped + max_wait * 1000) {
			printf("iocheck: %u requests never ended\n", running);
			fflush(stdout);
			_exit(nwrong != 0 ? WRONG : SLOW);
		}
		pthread_mutex_unlock(&lock);
	}
	if (pfd != -1)
		save_progress(pfd);

	printf("iocheck: %" PRIu64 " writes, %" PRIu64 " reads, %" PRIu64
	    " write errors, %" PRIu64 " read errors, %" PRIu64
	    " wrong sectors, longest %" PRIu64 " ms, seed %" PRIu64 "\n",
	    nwrites, nreads, write_errors, read_errors, nwrong, longest, seed);
	if (nwrong != 0)
		return WRONG;
	if (nrefused != 0)
		return IOERROR;
	if (late)
		return SLOW;
	if ((nwrites == 0 && read_percent < 100) ||
	    (nreads == 0 && read_percent > 0)) {
		printf("iocheck: nothing was done\n");
		return USAGE;
	}
	return RIGHT;
}

static int
verify(const char *device, uint64_t first, uint64_t count)
{
	uint64_t *buf = buffer(), *p, at, n, i, s;
	uint64_t good = 0, left_out = 0, never = 0;
	bool whole;

	if (first >= hdr->nsectors)
		usage();
	if (count == 0)
		count = hdr->nsectors - first;
	if (count > hdr->nsectors - first)
		usage();
	fd = open_device(device, O_RDONLY);
	for (at = 0; at < count && read_errors < ENOUGH; at += n) {
		n = at_most(count - at);
		whole = !is_odd(first + at, n) &&
		    read_sectors(fd, buf, offset + at, n);
		for (i = 0; i < n; i++) {
			s = first + at + i;
			p = buf + i * WORDS;
			if (is_odd(s, 1)) {
				left_out++;
				continue;
			}
			/* One by one, to find out which ones fail. */
			if (!whole && !read_sectors(fd, p, offset + at + i,
			    1)) {
				read_errors++;
				tell("read error at sector %" PRIu64 ": %s", s,
				    why_short());
				continue;
			}
			if (!sector_right(p, s)) {
				nwrong++;
				continue;
			}
			if (!unsettled)
				settle(p, s);
			good++;
			if (acked[s] == 0)
				never++;
		}
	}
	if (durable)
		model_keep(acked, 2 * hdr->nsectors);
	printf("iocheck: %" PRIu64 " of %" PRIu64 " sectors right, %" PRIu64
	    " wrong, %" PRIu64 " read errors, %" PRIu64 " left out, %" PRIu64
	    " never written\n", good, count, nwrong, read_errors, left_out,
	    never);
	if (nwrong != 0)
		return WRONG;
	if (read_errors != 0)
		return IOERROR;
	return good != 0 && good + left_out == count ? RIGHT : USAGE;
}

/* Do the copies hold something different here? */
static bool
copies_differ(uint64_t sector)
{
	static uint64_t *buf;
	unsigned int i;
	bool differ = false;

	if (buf == NULL)
		buf = buffer();
	for (i = 0; i < ncopies; i++) {
		if (!read_sectors(copy[i].fd, buf + i * WORDS, copy[i].start +
		    offset + sector, 1))
			errx(IOERROR, "%s: read error at sector %" PRIu64
			    ": %s", copy[i].disk, sector, why_short());
		if (memcmp(buf, buf + i * WORDS, SECTOR) != 0)
			differ = true;
	}
	return differ;
}

static void
open_copies(void)
{
	unsigned int i;

	for (i = 0; i < ncopies; i++)
		copy[i].fd = open_device(copy[i].disk, O_RDONLY);
}

static int
apart(void)
{
	uint64_t s;

	if (ncopies < 2)
		usage();
	open_copies();
	for (s = 0; s < hdr->nsectors; s++)
		if (acked[s] != issued[s] && copies_differ(s)) {
			printf("%" PRIu64 "\n", s);
			break;
		}
	return RIGHT;
}

static int
watch(const char *device, const char *stop_file, const char *ready)
{
	const struct timespec tick = { 0, 200 * 1000 };
	uint64_t *buf = buffer(), *at, s, i, j, n, found = 0, times = 0;
	uint64_t start, differ = 0, in_time = 0;
	bool *was;

	if (stop_file == NULL)
		usage();
	if ((at = calloc(hdr->nsectors, sizeof(*at))) == NULL ||
	    (was = calloc(hdr->nsectors, sizeof(*was))) == NULL)
		errx(USAGE, "no memory");
	open_copies();
	for (s = 0; s < hdr->nsectors; s++)
		if (acked[s] != issued[s]) {
			was[found] = copies_differ(s);
			differ += was[found];
			at[found++] = s;
		}
	if (ready != NULL && open(ready, O_CREAT | O_WRONLY, 0600) == -1)
		err(USAGE, "%s", ready);
	start = now();
	while (found > 0 && ((fd = open(device, O_RDONLY)) == -1 ||
	    !read_sectors(fd, buf, offset + at[0], 1))) {
		if (now() > start + max_wait * 1000)
			errx(SLOW, "%s cannot be read: %s", device,
			    why_short());
		if (fd != -1)
			close(fd);
		nanosleep(&tick, NULL);
	}
	if (found > 0) {
		if (sector_right(buf, at[0]))
			settle(buf, at[0]);
		else
			nwrong++;
		fd = open_device(device, O_RDONLY);
	}
	while (found > 0 && nwrong == 0) {
		for (i = 0; i < found; i += n) {
			for (n = 1; i + n < found && n < CHUNK &&
			    at[i + n] == at[i] + n; n++)
				continue;
			if (!read_sectors(fd, buf, offset + at[i], n))
				errx(IOERROR, "read error at sector %" PRIu64
				    ": %s", at[i], why_short());
			for (j = 0; j < n; j++)
				if (sector_right(buf + j * WORDS, at[i] + j))
					settle(buf + j * WORDS, at[i] + j);
				else
					nwrong++;
		}
		if (times++ == 0)
			for (i = 0; i < found; i++)
				in_time += was[i] && copies_differ(at[i]);
		if (access(stop_file, F_OK) == 0)
			break;
		nanosleep(&tick, NULL);
	}
	printf("iocheck: %" PRIu64 " sectors in doubt, %" PRIu64
	    " differ, %" PRIu64 " read in time, read %" PRIu64 " times, %"
	    PRIu64 " wrong\n", found, differ, in_time, times, nwrong);
	return nwrong != 0 ? WRONG : RIGHT;
}

/*
 * One request.  Returns the sectors read, 0 at the end of the device or of
 * the "count" sectors asked for, if that is not 0.
 */
static uint64_t
read_on(const char *device, uint64_t *buf, uint64_t at, uint64_t count)
{
	const uint64_t want = count == 0 ? CHUNK : at_most(count - at);
	ssize_t n;

	if (want == 0)
		return 0;
	n = pread(fd, buf, want * SECTOR, (off_t)((offset + at) * SECTOR));
	if (n == -1)
		err(IOERROR, "%s, sector %" PRIu64, device, at);
	if (n % SECTOR != 0 || (n == 0 && count != 0))
		errx(IOERROR, "%s: cut short at sector %" PRIu64, device, at);
	return (uint64_t)n / SECTOR;
}

static int
where(const char *device, uint64_t sector, uint64_t count)
{
	uint64_t *buf = buffer(), *p, at, i, n, found = 0;

	fd = open_device(device, O_RDONLY);
	for (at = 0; (n = read_on(device, buf, at, count)) != 0; at += n)
		for (i = 0; i < n; i++) {
			p = buf + i * WORDS;
			if (p[0] == SECTOR_MAGIC && p[1] == hdr->id &&
			    p[2] == sector) {
				printf("%" PRIu64 "\n", at + i);
				found++;
			}
		}
	if (found == 0)
		errx(WRONG, "sector %" PRIu64 " is nowhere on %s", sector,
		    device);
	return RIGHT;
}

static int
last(void)
{
	uint64_t s, found = 0;

	for (s = 1; s < hdr->nsectors; s++)
		if (acked[s] >= acked[found])
			found = s;
	printf("%" PRIu64 "\n", found);
	return RIGHT;
}

static int
pending(void)
{
	uint64_t s, n = 0;

	for (s = 0; s < hdr->nsectors; s++)
		n += acked[s] != issued[s];
	printf("%" PRIu64 "\n", n);
	return RIGHT;
}

static int
sum(const char *device, uint64_t count)
{
	uint64_t *buf = buffer(), at, i, n, hash = 0xcbf29ce484222325ULL;

	fd = open_device(device, O_RDONLY);
	for (at = 0; (n = read_on(device, buf, at, count)) != 0; at += n)
		for (i = 0; i < n * WORDS; i++) {
			hash = (hash ^ buf[i]) * 0x100000001b3ULL;
			hash ^= hash >> 29;
		}
	if (at == 0)
		errx(IOERROR, "%s: empty", device);
	printf("%016" PRIx64 " %" PRIu64 "\n", hash, at);
	return RIGHT;
}

static uint64_t
number(const char *s)
{
	unsigned long long v;
	char *end;

	errno = 0;
	v = strtoull(s, &end, 10);
	if (*s < '0' || *s > '9' || *end != '\0' || errno != 0)
		errx(USAGE, "not a number: %s", s);
	return v;
}

int
main(int argc, char **argv)
{
	uint64_t count = 0, first = 0, nsectors = 0, jobs = 8;
	uint64_t seconds = 0, seed = arc4random();
	const char *what, *stop_file = NULL, *progress = NULL;
	char *comma;
	int c;

	if (argc < 2)
		usage();
	what = argv[1];
	argc--;
	argv++;
	while ((c = getopt(argc, argv, "c:ej:kl:m:n:o:p:r:s:S:t:u:w:x:yZ:")) !=
	    -1)
		switch (c) {
		case 'c':
			count = number(optarg);
			break;
		case 'e':
			tolerant = true;
			break;
		case 'j':
			jobs = number(optarg);
			if (jobs == 0 || jobs > MAXJOBS)
				usage();
			break;
		case 'k':
			unsettled = true;
			break;
		case 'l':
			if ((comma = strchr(optarg, ',')) == NULL ||
			    ncopies == MAXCOPIES)
				usage();
			*comma = '\0';
			copy[ncopies].disk = optarg;
			copy[ncopies++].start = number(comma + 1);
			break;
		case 'm':
			max_sectors = number(optarg);
			if (max_sectors == 0 || max_sectors > CHUNK)
				usage();
			break;
		case 'n':
			nsectors = number(optarg);
			break;
		case 'o':
			offset = number(optarg);
			break;
		case 'p':
			progress = optarg;
			break;
		case 'r':
			read_percent = number(optarg);
			break;
		case 's':
			first = number(optarg);
			break;
		case 'S':
			seed = number(optarg);
			break;
		case 't':
			seconds = number(optarg);
			break;
		case 'u':
			stop_file = optarg;
			break;
		case 'w':
			max_wait = number(optarg);
			break;
		case 'x':
			if ((comma = strchr(optarg, ',')) == NULL)
				usage();
			*comma = '\0';
			odd_first = number(optarg);
			odd_count = number(comma + 1);
			if (odd_count == 0)
				usage();
			break;
		case 'y':
			durable = true;
			break;
		case 'Z':
			pretend = number(optarg);
			break;
		default:
			usage();
		}
	argc -= optind;
	argv += optind;

	if (argc == 1) {
		if (strcmp(what, "sum") == 0)
			return sum(argv[0], count);
		if (strcmp(what, "apart") != 0 && strcmp(what, "last") != 0 &&
		    strcmp(what, "pending") != 0)
			usage();
		model_map(argv[0], false);
		return *what == 'a' ? apart() : *what == 'l' ? last() :
		    pending();
	}
	if (argc != 2)
		usage();
	if (strcmp(what, "fill") == 0) {
		if (nsectors == 0)
			usage();
		model_create(argv[1], nsectors);
		model_map(argv[1], true);
		return fill(argv[0]);
	}
	if (strcmp(what, "where") == 0) {
		model_map(argv[1], false);
		return where(argv[0], first, count);
	}
	if (strcmp(what, "run") != 0 && strcmp(what, "verify") != 0 &&
	    strcmp(what, "watch") != 0)
		usage();
	model_map(argv[1], true);
	if (*what == 'w')
		return watch(argv[0], stop_file, progress);
	if (*what == 'r')
		return run(argv[0], (unsigned int)jobs, seconds, stop_file,
		    progress, seed);
	return verify(argv[0], first, count);
}
