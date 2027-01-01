/*
 * fakedm: what the driver has to do, done in the simplest way by an ordinary
 * process, to test the tests.  They have to pass with it, and if it makes a
 * mistake on purpose, they have to find it.  See fakeenv.sh and mutants.sh.
 *
 *	fakedm server [-m mistake] disk ...	the "kernel"; disks are files
 *	fakedm create|load name file		as dmsetup does
 *					create takes "-u uuid" as well
 *	fakedm suspend|resume|remove|status|table name
 *	fakedm rename name new_name
 *	fakedm info -c --noheadings -o attr|events|name name
 *					"-u uuid" may stand for the name; "-v" makes
 *					"status" and "wait" say "Name:" as dmsetup does
 *	fakedm wait name n		until the number of the last event is
 *					larger than n, as dmsetup does
 *	fakedm ls | halt
 *	fakedm strict			from now on a write that cannot be
 *					marked fails, as with the driver today,
 *					and unlike what t_fail wants of it
 *	fakedm disk n ok|dead
 *	fakedm disk n stall|pass	nothing gets done; "pass" lets what
 *					waits by now go on, but nothing later
 *	fakedm disk n bad|refuse first count	cannot be read or written, or
 *						only not be written
 *
 * With -DCLIENT this is the other end, for iocheck: "fake:name" is a volume.
 * The socket between them is in the environment, as FAKEDM.
 *
 * What a mirror has to do, and what it cannot know:
 *
 *   - The log cannot say which legs have failed, so after the next load of the
 *     table the first leg counts: it is the source of the copy, and of all
 *     reads where the legs may differ.
 *   - With "block_on_error" a write is acknowledged only when all legs have it.
 *     If one fails, writes are held until there is another table, and so is a
 *     write that cannot be marked as the log has failed.  A suspend hands it
 *     back, and it is done again, all of it, on the table that is used by then.
 *   - Without the word a write that the first leg did not take fails.
 *   - Nobody must see what only a leg other than the first one has, if it could
 *     be gone later: such a read is held with the word.
 *   - Marks are kept while a leg has failed, and then nothing is copied with the
 *     word.
 */

#include <sys/types.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>

#include <err.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define SECTOR		512
#define MAXDATA		(256 * SECTOR)		/* of one request */

struct request {
	uint32_t op;		/* 'c'ommand, 'o'pen, 'r'ead or 'w'rite */
	uint32_t len;		/* bytes that follow, or that are wanted */
	uint64_t at;		/* sector */
	char name[32];		/* of the volume */
};

struct reply {
	int32_t error;
	uint32_t len;		/* bytes that follow */
};

static bool
send_all(int s, const void *data, size_t len)
{
	const char *p = data;
	ssize_t n;

	for (; len > 0; p += n, len -= (size_t)n)
		if ((n = send(s, p, len, MSG_NOSIGNAL)) <= 0)
			return false;
	return true;
}

static bool
receive_all(int s, void *data, size_t len)
{
	char *p = data;
	ssize_t n;

	for (; len > 0; p += n, len -= (size_t)n)
		if ((n = recv(s, p, len, 0)) <= 0)
			return false;
	return true;
}

static struct sockaddr_un
address(void)
{
	struct sockaddr_un a = { .sun_family = AF_UNIX };
	const char *path = getenv("FAKEDM");

	if (path == NULL || strlen(path) >= sizeof(a.sun_path))
		errx(2, "FAKEDM has to be the name of a socket");
	strcpy(a.sun_path, path);
	return a;
}

static int
server(void)
{
	const struct sockaddr_un a = address();
	const int s = socket(AF_UNIX, SOCK_STREAM, 0);

	if (s == -1 || connect(s, (const void *)&a, sizeof(a)) == -1)
		err(1, "%s", a.sun_path);
	return s;
}

#ifdef CLIENT

int fake_open(const char *, int, ...);
ssize_t fake_pread(int, void *, size_t, off_t);
ssize_t fake_pwrite(int, const void *, size_t, off_t);

static char volume[32];
static int volume_fd = -1;
static __thread int sock = -1;

int
fake_open(const char *path, int flags, ...)
{
	va_list ap;
	int mode = 0;

	if (strncmp(path, "fake:", 5) != 0) {
		va_start(ap, flags);
		if ((flags & O_CREAT) != 0)
			mode = va_arg(ap, int);
		va_end(ap);
		return open(path, flags, mode);
	}
	snprintf(volume, sizeof(volume), "%s", path + 5);
	return volume_fd = open("/dev/null", O_RDWR);
}

/* Each thread has a connection of its own.  Without the server there is no point. */
static ssize_t
ask(uint32_t op, const void *out, void *in, size_t len, off_t at)
{
	struct request q = { .op = op, .len = (uint32_t)len,
	    .at = (uint64_t)at / SECTOR };
	struct reply a;

	snprintf(q.name, sizeof(q.name), "%s", volume);
	if (!send_all(sock, &q, sizeof(q)) ||
	    (out != NULL && !send_all(sock, out, len)) ||
	    !receive_all(sock, &a, sizeof(a)) ||
	    (a.len > 0 && (in == NULL || a.len > len ||
	    !receive_all(sock, in, a.len)))) {
		fprintf(stderr, "fakedm: the server has gone\n");
		exit(1);
	}
	if (a.error != 0) {
		errno = a.error;
		return -1;
	}
	return in != NULL ? (ssize_t)a.len : (ssize_t)len;
}

static bool
connected(void)
{

	const int error = errno;

	if (sock == -1) {
		sock = server();
		if (ask('o', NULL, NULL, 0, 0) == -1) {
			close(sock);
			sock = -1;
			errno = ENXIO;
			return false;
		}
	}
	errno = error;
	return true;
}

ssize_t
fake_pread(int fd, void *buf, size_t len, off_t at)
{

	if (fd != volume_fd)
		return pread(fd, buf, len, at);
	return connected() ? ask('r', NULL, buf, len, at) : -1;
}

ssize_t
fake_pwrite(int fd, const void *buf, size_t len, off_t at)
{

	if (fd != volume_fd)
		return pwrite(fd, buf, len, at);
	return connected() ? ask('w', buf, NULL, len, at) : -1;
}

#else /* !CLIENT */

#define MAXDISKS	8
#define MAXLEGS		8
#define MAXVOLUMES	8
#define MAXTARGETS	4
#define PACE		(4 << 11)		/* sectors to copy between two breaks */
#define LOG_MAGIC	0x4d695272		/* of LVM2 */
#define LOG_VERSION	2
#define LOG_BITS	(WRONG("own_place") ? 2048 : 1024)	/* byte */
#define HELD		(-1)			/* not an errno */

struct disk {
	int fd;
	uint64_t sectors;
	bool dead;
	bool stalled;				/* see log_header and stall */
	unsigned int passes;			/* let what waits go on */
	uint64_t bad, nbad;			/* neither reads nor writes */
	uint64_t refuse, nrefuse;		/* no writes */
};

struct target {
	uint64_t start, length;
	bool mirror;
	unsigned int nlegs;
	unsigned int disk[MAXLEGS];
	uint64_t at[MAXLEGS];
	int log;				/* its disk, or -1 */
	uint64_t region;			/* sectors */
	bool nosync;
	bool block;				/* block_on_error */
};

struct table {
	unsigned int n;
	struct target t[MAXTARGETS];
	char text[1024];
};

struct log_header {
	uint32_t magic, version;
	uint64_t nregions;
};

struct mirror {
	struct volume *v;
	const struct target *t;
	uint64_t nregions, nsame;
	uint8_t *same;			/* the legs are, but for writes under way */
	uint8_t *writers;
	uint8_t *hopeless;		/* cannot be copied */
	uint8_t *torn;			/* the legs may differ */
	uint64_t copying;		/* region + 1, or 0 */
	unsigned int failed;		/* legs that have failed */
	bool complete;			/* all was the same once */
	bool copy_stopped;		/* for an error */
	bool log_failed, stop;
	bool log_unknown;		/* nobody may change it */
	bool unreadable;		/* it was dead when loaded */
	uint8_t *bits;			/* as they are on the log */
	size_t nbits;			/* bytes */
	pthread_t copier;
};

struct volume {
	bool used, suspended, twice, has_next;
	char name[32];
	char uuid[64];
	struct table now, next;
	struct mirror *m[MAXTARGETS];
	unsigned int open, inflight;
	bool handing_back;		/* hold nothing */
	unsigned int handbacks, resumes;
	uint32_t events;		/* number of the last one */
	unsigned int waiters;		/* for an event */
	uint64_t generation;		/* the slot may be used again */
};

/* Everything but the disks is protected by "lock"; "change" is for any change. */
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t change = PTHREAD_COND_INITIALIZER;
static pthread_cond_t woken = PTHREAD_COND_INITIALIZER;	/* who waits */
static unsigned int wakeups;	/* how often "woken" was signalled */
static uint64_t volumes_made;
static pthread_mutex_t disk_lock = PTHREAD_MUTEX_INITIALIZER;
static struct disk disk[MAXDISKS];
static unsigned int ndisks;
static struct volume vol[MAXVOLUMES];
static const char *mistake = "";
static bool strict;			/* see "fakedm strict" */

#define WRONG(what)	(strcmp(mistake, what) == 0)

static void
say(const char *fmt, ...)
{
	va_list ap;

	if (WRONG("silent"))
		return;
	va_start(ap, fmt);
	vprintf(fmt, ap);
	va_end(ap);
	fflush(stdout);
}

static uint64_t
smaller(uint64_t a, uint64_t b)
{

	return a < b ? a : b;
}

/*
 * Events, such as a leg that fails.  With the lock held.
 */

static void
wake_all(void)
{

	wakeups++;
	pthread_cond_broadcast(&woken);
}

static void
event(struct volume *v)
{

	if (WRONG("no_event"))
		return;
	v->events++;
	if (WRONG("no_wakeup"))
		return;
	/* Not counted for "wakes_one", or the others would look again too. */
	if (WRONG("wakes_one"))
		pthread_cond_signal(&woken);
	else
		wake_all();
}

/*
 * Disks.
 */

static bool
touches(uint64_t at, uint64_t n, uint64_t from, uint64_t count)
{

	return at < from + count && at + n > from;
}

static bool
moved(int fd, bool write, void *data, uint64_t at, uint64_t n)
{
	const size_t len = n * SECTOR;
	const off_t where = (off_t)(at * SECTOR);

	return (write ? pwrite(fd, data, len, where) :
	    pread(fd, data, len, where)) == (ssize_t)len;
}

/* Wait as long as the disk does nothing. */
static void
stall(unsigned int n)
{
	unsigned int passes;

	pthread_mutex_lock(&lock);
	passes = disk[n].passes;
	while (disk[n].stalled && disk[n].passes == passes)
		pthread_cond_wait(&change, &lock);
	pthread_mutex_unlock(&lock);
}

/* Of a request that touches a bad sector, the rest is done all the same. */
static int
disk_io(unsigned int n, bool write, uint8_t *data, uint64_t at, uint64_t count)
{
	struct disk d;
	uint64_t i;
	int error = 0;

	stall(n);
	pthread_mutex_lock(&disk_lock);
	d = disk[n];
	pthread_mutex_unlock(&disk_lock);

	if (WRONG("cut32"))
		at &= 0xffffffff;
	if (d.dead || at + count > d.sectors)
		return EIO;
	if (!touches(at, count, d.bad, d.nbad) &&
	    !(write && touches(at, count, d.refuse, d.nrefuse)))
		return moved(d.fd, write, data, at, count) ? 0 : EIO;
	for (i = 0; i < count; i++)
		if (touches(at + i, 1, d.bad, d.nbad) ||
		    (write && touches(at + i, 1, d.refuse, d.nrefuse)) ||
		    !moved(d.fd, write, data + i * SECTOR, at + i, 1))
			error = EIO;
	return error;
}

/* The power may fail here. */
static void
nap(void)
{

	if (arc4random_uniform(4) == 0)
		usleep(1000);
}

/*
 * The log of a mirror: a header, and a bit for each region, 1 if the legs are
 * the same there.  With the lock held.
 */

static bool
log_write(struct mirror *m, const void *data, size_t len, uint64_t at)
{
	bool ok;

	if (m->t->log < 0)
		return true;
	pthread_mutex_lock(&disk_lock);
	ok = !disk[m->t->log].dead &&
	    pwrite(disk[m->t->log].fd, data, len, (off_t)at) == (ssize_t)len;
	pthread_mutex_unlock(&disk_lock);
	if (!ok && !m->log_failed) {
		say("dm mirror: log device 0:%d failed\n", m->t->log);
		m->log_failed = true;
		event(m->v);
	}
	return ok;
}

static void
set_bit(struct mirror *m, uint64_t region, uint8_t same)
{
	const unsigned int n = region % 8;
	const uint8_t bit = (uint8_t)(1U << (WRONG("highest_first") ? 7 - n :
	    n));

	if ((same != 0) != WRONG("wrong_sense"))
		m->bits[region / 8] |= bit;
	else
		m->bits[region / 8] &= (uint8_t)~bit;
}

static bool
get_bit(const struct mirror *m, uint64_t region)
{
	const unsigned int n = region % 8;

	return ((m->bits[region / 8] >> (WRONG("highest_first") ? 7 - n : n) &
	    1) != 0) != WRONG("wrong_sense");
}

static void
log_region(struct mirror *m, uint64_t region, uint8_t same)
{

	if (m->log_failed || m->t->log < 0 ||
	    (WRONG("short_log") && region >= 4096))
		return;
	set_bit(m, region, same);
	log_write(m, &m->bits[region / 8], 1, LOG_BITS + region / 8);
}

/* The header comes last, as it says that the rest is right. */
static bool
log_all(struct mirror *m)
{
	const struct log_header h = { LOG_MAGIC, LOG_VERSION, m->nregions };
	uint8_t zeros[1024 - sizeof(h)] = { 0 };
	uint64_t i;

	if (m->t->log < 0)
		return true;
	memset(m->bits, 0, m->nbits);
	for (i = 0; i < m->nregions; i++)
		set_bit(m, i, m->same[i]);
	return log_write(m, m->bits, WRONG("short_log") ? smaller(m->nbits,
	    512) : m->nbits, LOG_BITS) &&
	    (!WRONG("clears_rest") ||
	    log_write(m, zeros, sizeof(zeros), sizeof(h))) &&
	    log_write(m, &h, sizeof(h), 0);
}

static void
log_read(struct mirror *m)
{
	struct log_header h;
	uint64_t i;
	const int fd = m->t->log < 0 ? -1 : disk[m->t->log].fd;

	if (fd == -1 && WRONG("core_is_clean")) {
		memset(m->same, 1, m->nregions);
		m->complete = true;
	} else if (fd == -1 || WRONG("ignores_log") || disk[m->t->log].dead ||
	    pread(fd, &h, sizeof(h), 0) != sizeof(h) ||
	    (h.magic != LOG_MAGIC && !WRONG("any_magic")) ||
	    pread(fd, m->bits, m->nbits, LOG_BITS) != (ssize_t)m->nbits) {
		m->unreadable = fd != -1 && disk[m->t->log].dead;
		memset(m->same, m->t->nosync, m->nregions);
		m->complete = m->t->nosync;
		log_all(m);
	} else if (h.version != LOG_VERSION &&
	    (h.version != 1 || WRONG("no_old_version")) &&
	    !WRONG("any_version")) {
		say("dm mirror: log device 0:%d has the unknown version %u\n"
		    "dm mirror: log device 0:%d failed\n", m->t->log,
		    h.version, m->t->log);
		m->log_failed = m->log_unknown = true;
	} else {
		for (i = 0; i < m->nregions; i++)
			m->same[i] = (i < h.nregions || WRONG("any_number")) &&
			    get_bit(m, i);
		if (WRONG("trusts_half_a_copy"))
			memset(m->same, 1, m->nregions);
		m->complete = memchr(m->same, 0, m->nregions) == NULL;
		if (!WRONG("trusts_half_a_copy"))
			log_all(m);
	}
	for (i = 0; i < m->nregions; i++)
		m->nsame += m->same[i];
}

/*
 * Mirrors.
 */

static unsigned int
all_legs(const struct mirror *m)
{

	return (1U << m->t->nlegs) - 1;
}

/* These legs have failed.  With the lock held. */
static void
fail_legs(struct mirror *m, unsigned int legs)
{
	const unsigned int news = legs & ~m->failed;
	unsigned int i;

	if (news == 0)
		return;
	if (WRONG("event_too_early")) {
		event(m->v);
		pthread_mutex_unlock(&lock);
		usleep(500000);
		pthread_mutex_lock(&lock);
	}
	m->failed |= news;
	for (i = 0; i < m->t->nlegs; i++)
		if ((news & 1U << i) != 0)
			say("dm mirror: 0:%u failed\n", m->t->disk[i]);
	if (!WRONG("event_too_early"))
		event(m->v);
}

/* Which of these legs, if they miss a write, make it wait? */
static unsigned int
waited_for(unsigned int legs)
{

	if (WRONG("holds_first_only"))
		return legs & 1;
	if (WRONG("holds_second_only"))
		return legs & ~1U;
	return legs;
}

/* Are writes held until there is another table, as a leg has failed? */
static bool
blocking(const struct mirror *m)
{

	return m->t->block && !WRONG("acks_on_one_leg") &&
	    waited_for(m->failed) != 0;
}

static void
not_same(struct mirror *m, uint64_t region)
{

	if (m->same[region]) {
		m->same[region] = 0;
		m->nsame--;
	}
}

static int
mirror_write(struct mirror *m, uint8_t *data, uint64_t at, uint64_t n,
    bool returned, unsigned int *seen)
{
	const struct target *t = m->t;
	const uint64_t first = at / t->region, last = (at + n - 1) / t->region;
	unsigned int i, tried, bad, good = 0;
	uint64_t r;
	bool spoiled = false, new_mark = false, held = false;
	int error = 0;

	if (WRONG("half_request") && first != last)
		n = (first + 1) * t->region - at;
	pthread_mutex_lock(&lock);
	while (m->copying > first && m->copying <= last + 1 &&
	    !WRONG("copy_race"))
		pthread_cond_wait(&change, &lock);
	if (blocking(m)) {
		*seen = m->v->handbacks;
		pthread_mutex_unlock(&lock);
		return WRONG("fails_without_need") ? EIO : HELD;
	}
	for (r = first; r <= last; r++) {
		if (m->writers[r] == 0 && (m->same[r] || m->unreadable))
			new_mark = true;
		if (m->writers[r]++ == 0 && m->same[r] && !WRONG("log_late") &&
		    !(WRONG("logs_first_only") && r != first))
			log_region(m, r, 0);
	}
	if (m->log_failed && (WRONG("needs_log") ||
	    WRONG("drops_without_log"))) {
		for (r = first; r <= last; r++)
			m->writers[r]--;
		pthread_cond_broadcast(&change);
		pthread_mutex_unlock(&lock);
		return WRONG("needs_log") ? EIO : 0;
	}
	if (m->log_failed && new_mark &&
	    ((t->block && !WRONG("acks_on_one_leg")) ||
	    WRONG("holds_unasked")) &&
	    !(WRONG("leaks_held") && returned)) {
		for (r = first; r <= last; r++)
			m->writers[r]--;
		*seen = m->v->handbacks;
		pthread_cond_broadcast(&change);
		pthread_mutex_unlock(&lock);
		if (WRONG("leg_before_mark"))
			disk_io(t->disk[0], true, data, t->at[0] + at, n);
		return HELD;
	}
	if (m->log_failed && new_mark && strict) {
		for (r = first; r <= last; r++)
			m->writers[r]--;
		pthread_cond_broadcast(&change);
		pthread_mutex_unlock(&lock);
		return EIO;
	}
	tried = all_legs(m) & ~m->failed;
	if (WRONG("one_leg") && m->complete)
		tried = 1;
	if (m->log_unknown)
		tried = 0;
	pthread_mutex_unlock(&lock);

	for (i = 0; i < t->nlegs; i++) {
		if ((tried & 1U << i) == 0)
			continue;
		if (disk_io(t->disk[i], true, data, t->at[i] + at, n) == 0)
			good |= 1U << i;
		else
			say("dm mirror: write error on 0:%u\n", t->disk[i]);
		nap();
	}

	pthread_mutex_lock(&lock);
	if (WRONG("hides_write_errors") && good != 0)
		good = tried;
	bad = tried & ~good;
	if (t->block) {
		fail_legs(m, bad);
		if (waited_for(all_legs(m) & ~good) != 0 &&
		    !(WRONG("acks_on_one_leg") && good != 0)) {
			for (r = first; r <= last; r++)
				m->torn[r] = 1;
			if (WRONG("fails_without_need"))
				error = EIO;
			else
				held = true;
		}
	} else {
		if (((bad & 1) != 0 && !WRONG("acks_first_dead")) ||
		    good == 0) {
			error = EIO;
			spoiled = true;
		}
		fail_legs(m, WRONG("acks_first_dead") ? bad : bad & ~1U);
	}
	for (r = first; r <= last; r++) {
		if (WRONG("log_late") && m->same[r])
			log_region(m, r, 0);
		if (spoiled)
			not_same(m, r);
		if ((--m->writers[r] == 0 || WRONG("cleans_early")) &&
		    m->same[r] && m->failed == 0 && !WRONG("never_cleans"))
			log_region(m, r, 1);
	}
	if (held)
		*seen = m->v->handbacks;
	pthread_cond_broadcast(&change);
	pthread_mutex_unlock(&lock);
	return held ? HELD : error;
}

/*
 * Read a part of one region.  "whole" is the leg that all of it came from, or
 * -1 if some sectors had to be taken from another one.
 */
static int
region_read(struct mirror *m, uint64_t region, uint8_t *data, uint64_t at,
    uint64_t n, int *whole, bool unsure)
{
	const struct target *t = m->t;
	unsigned int legs, i, first = 0;
	uint64_t s;

	pthread_mutex_lock(&lock);
	legs = all_legs(m) & ~m->failed;
	if (unsure || (!m->same[region] && !WRONG("mixed_reads")))
		legs &= 1;
	else if (m->same[region] || WRONG("mixed_reads"))
		first = arc4random_uniform(t->nlegs);
	pthread_mutex_unlock(&lock);

	if (legs == 0)
		return EIO;
	while ((legs & 1U << first) == 0)
		first = (first + 1) % t->nlegs;
	*whole = (int)first;
	if (disk_io(t->disk[first], false, data, t->at[first] + at, n) == 0)
		return 0;
	say("dm mirror: read error on 0:%u\n", t->disk[first]);
	if (WRONG("no_second_try"))
		return EIO;
	if (WRONG("hides_errors"))
		return 0;
	*whole = -1;
	for (s = 0; s < n; s++) {
		for (i = 0; i < t->nlegs; i++) {
			const unsigned int leg = (first + i) % t->nlegs;

			if ((legs & 1U << leg) != 0 && disk_io(t->disk[leg],
			    false, data + s * SECTOR, t->at[leg] + at + s, 1) ==
			    0)
				break;
		}
		if (i == t->nlegs)
			return EIO;
	}
	return 0;
}

static int
mirror_read(struct mirror *m, uint8_t *data, uint64_t at, uint64_t n,
    unsigned int *seen)
{
	const uint64_t first = at / m->t->region;
	const uint64_t last = (at + n - 1) / m->t->region;
	uint64_t region, count;
	int error, whole;
	bool hold, unsure = false;

	pthread_mutex_lock(&lock);
	hold = WRONG("holds_reads") && m->t->block && m->log_failed;
	if (m->t->block && !WRONG("reads_torn"))
		for (region = first; region <= last; region++)
			if (m->torn[region] || ((m->failed & 1) != 0 &&
			    m->writers[region] != 0))
				unsure = true;
	if (unsure && (m->failed & 1) != 0)
		hold = true;
	*seen = m->v->handbacks;
	pthread_mutex_unlock(&lock);
	if (hold)
		return unsure && WRONG("torn_read_fails") ? EIO : HELD;

	for (; n > 0; n -= count, at += count, data += count * SECTOR) {
		region = at / m->t->region;
		count = smaller(n, (region + 1) * m->t->region - at);
		error = region_read(m, region, data, at, count, &whole,
		    unsure);
		if (error != 0 && unsure && !WRONG("torn_read_fails"))
			return HELD;
		if (error != 0)
			return error;
	}
	return 0;
}

/* Returns the legs that could not be written, or -1 if it cannot be read. */
static int
copy_region(struct mirror *m, uint64_t region, uint8_t *data)
{
	const struct target *t = m->t;
	const uint64_t at = region * t->region;
	uint64_t n = smaller(t->region, t->length - at);
	unsigned int i, legs;
	int bad = 0, whole;

	if (WRONG("skips_last") && region == m->nregions - 1)
		return 0;
	if (region_read(m, region, data, at, n, &whole, false) != 0)
		return -1;
	if (WRONG("copy_race"))
		usleep(20000);
	if (WRONG("past_end"))
		n = t->region;
	pthread_mutex_lock(&lock);
	legs = all_legs(m) & ~m->failed;
	pthread_mutex_unlock(&lock);
	for (i = 0; i < (WRONG("two_only") ? 2 : t->nlegs); i++)
		if ((legs & 1U << i) != 0 && (int)i != whole &&
		    disk_io(t->disk[i], true, data, t->at[i] + at, n) != 0)
			bad |= 1 << i;
	return WRONG("hides_write_errors") ? 0 : bad;
}

/* The next region to copy, from "from" on, or m->nregions if there is none. */
static uint64_t
to_copy(const struct mirror *m, uint64_t from)
{
	unsigned int legs = all_legs(m) & ~m->failed;
	uint64_t i, r;

	if (WRONG("copies_while_held"))
		legs = all_legs(m);
	else if (m->t->block && m->failed != 0)
		return m->nregions;
	if ((legs & (legs - 1)) == 0 || (legs & 1) == 0 ||
	    m->nsame == m->nregions || m->log_unknown)
		return m->nregions;
	for (i = 0; i < m->nregions; i++) {
		r = (from + i) % m->nregions;
		if (!m->same[r] && !m->hopeless[r] &&
		    (m->writers[r] == 0 || WRONG("copy_race")))
			return r;
	}
	return m->nregions;
}

static void *
copier(void *arg)
{
	struct mirror *m = arg;
	uint8_t *data = malloc(m->t->region * SECTOR);
	uint64_t r = 0, since = 0;
	int bad;

	pthread_mutex_lock(&lock);
	while (!m->stop) {
		if ((m->v->suspended && !WRONG("copies_suspended")) ||
		    (r = to_copy(m, r)) == m->nregions) {
			r = 0;
			pthread_cond_wait(&change, &lock);
			continue;
		}
		m->copying = r + 1;
		m->v->inflight += !WRONG("copies_suspended");
		pthread_mutex_unlock(&lock);
		bad = copy_region(m, r, data);
		if (WRONG("bad_copy_passes") && bad == -1)
			bad = 0;
		pthread_mutex_lock(&lock);
		if (bad == -1) {
			say("dm mirror: read error on 0:%u, copy stopped\n",
			    m->t->disk[0]);
			m->hopeless[r] = 1;
			if (!m->copy_stopped) {
				m->copy_stopped = true;
				if (!WRONG("silent_stop"))
					event(m->v);
			}
		} else {
			fail_legs(m, (unsigned int)bad);
			if (!m->same[r] && (!m->t->block || m->failed == 0 ||
			    WRONG("copies_while_held"))) {
				m->same[r] = 1;
				m->nsame++;
				if (m->writers[r] == 0 && m->failed == 0)
					log_region(m, r, 1);
				if (m->nsame == m->nregions && !m->complete) {
					m->complete = true;
					event(m->v);
				}
			}
		}
		m->copying = 0;
		m->v->inflight -= !WRONG("copies_suspended");
		pthread_cond_broadcast(&change);
		if ((since += m->t->region) >= PACE) {
			since = 0;
			pthread_mutex_unlock(&lock);
			usleep(10000);
			pthread_mutex_lock(&lock);
		}
	}
	pthread_mutex_unlock(&lock);
	free(data);
	return NULL;
}

/* With the lock held, and no request under way.  So is mirror_end. */
static struct mirror *
mirror_begin(struct volume *v, const struct target *t)
{
	struct mirror *m = calloc(1, sizeof(*m));

	m->v = v;
	m->t = t;
	m->nregions = (t->length + t->region - 1) / t->region;
	m->same = calloc(1, m->nregions);
	m->nbits = (m->nregions + 63) / 64 * 8;
	m->bits = calloc(1, m->nbits);
	m->writers = calloc(1, m->nregions);
	m->hopeless = calloc(1, m->nregions);
	m->torn = calloc(1, m->nregions);
	log_read(m);
	if (pthread_create(&m->copier, NULL, copier, m) != 0)
		errx(1, "no thread");
	return m;
}

static void
mirror_end(struct mirror *m)
{

	m->stop = true;
	pthread_cond_broadcast(&change);
	pthread_mutex_unlock(&lock);
	pthread_join(m->copier, NULL);
	pthread_mutex_lock(&lock);
	free(m->torn);
	free(m->same);
	free(m->bits);
	free(m->writers);
	free(m->hopeless);
	free(m);
}

/*
 * Volumes.  All but volume_io are called with the lock held.
 */

static int
volume_io(struct volume *v, bool write, uint8_t *data, uint64_t at, uint64_t n)
{
	const struct table before = v->now;
	const struct table *table = &v->now;
	uint8_t *const all = data;
	const uint64_t from = at, length = n;
	uint64_t count, held_at = 0, held_n = 0;
	unsigned int i, seen = 0, resumes;
	int error;
	bool waited = false, returned = false, held;

again:
	data = all;
	at = from;
	n = length;
	error = 0;
	held = false;
	pthread_mutex_lock(&lock);
	while ((v->suspended && !WRONG("suspend_leaks")) ||
	    (waited && WRONG("never_wakes"))) {
		pthread_cond_wait(&change, &lock);
		waited = true;
	}
	v->inflight++;
	pthread_mutex_unlock(&lock);

	if (WRONG("drops_waiting") && waited && write)
		n = 0;
	if ((WRONG("old_table") && waited) ||
	    (WRONG("redoes_on_old_table") && returned))
		table = &before;
	if (WRONG("redoes_only_the_piece") && returned) {
		data += (held_at - from) * SECTOR;
		at = held_at;
		n = held_n;
	}
	/* What is not held of a request is done, as in the driver. */
	for (; n > 0 && error == 0; n -= count, at += count,
	    data += count * SECTOR) {
		const struct target *t = table->t;

		for (i = 0; i < table->n && at >= t->start + t->length; i++)
			t++;
		if (i == table->n) {
			error = EIO;
			break;
		}
		count = smaller(n, t->start + t->length - at);
		if (!t->mirror)
			error = disk_io(t->disk[0], write, data, t->at[0] + at -
			    (WRONG("adds_start") ? 0 : t->start), count);
		else if (v->m[i] == NULL)
			error = EIO;
		else if (write)
			error = mirror_write(v->m[i], data, at - t->start,
			    count, returned, &seen);
		else
			error = mirror_read(v->m[i], data, at - t->start, count,
			    &seen);
		if (error == HELD) {
			held = true;
			held_at = at;
			held_n = count;
			error = 0;
		}
	}

	pthread_mutex_lock(&lock);
	while (held && !v->handing_back && v->handbacks == seen)
		pthread_cond_wait(&change, &lock);
	v->inflight--;
	pthread_cond_broadcast(&change);
	if (held && error == 0) {
		returned = true;
		resumes = v->resumes;
		while (WRONG("forgets_returned") && !v->suspended &&
		    v->resumes == resumes)
			pthread_cond_wait(&change, &lock);
		pthread_mutex_unlock(&lock);
		if (WRONG("drops_held"))
			return 0;
		if (WRONG("fails_held"))
			return EIO;
		goto again;
	}
	pthread_mutex_unlock(&lock);
	return error;
}

/* Has the other end gone, as after Ctrl-C? */
static bool
gone(int s)
{
	char c;

	return recv(s, &c, 1, MSG_PEEK | MSG_DONTWAIT) == 0;
}

/* Wait on "change", but not for long.  With the lock held. */
static void
change_wait_a_while(void)
{
	struct timespec until;

	clock_gettime(CLOCK_REALTIME, &until);
	until.tv_nsec += 100000000;
	if (until.tv_nsec >= 1000000000) {
		until.tv_sec++;
		until.tv_nsec -= 1000000000;
	}
	pthread_cond_timedwait(&change, &lock, &until);
}

/* "s" is who asked, if he may interrupt it, or -1. */
static int
volume_suspend(struct volume *v, int s)
{

	v->twice = v->suspended && WRONG("counts_suspends");
	v->suspended = true;
	if (!WRONG("held_blocks_suspend")) {
		v->handing_back = true;
		v->handbacks++;
		pthread_cond_broadcast(&change);
	}
	while (v->inflight > 0 && !WRONG("suspend_leaks")) {
		if (s >= 0 && gone(s)) {
			v->handing_back = false;
			v->suspended = WRONG("stays_suspended");
			pthread_cond_broadcast(&change);
			return EINTR;
		}
		change_wait_a_while();
	}
	return 0;
}

static void
volume_table_end(struct volume *v)
{
	unsigned int i;

	for (i = 0; i < v->now.n; i++)
		if (v->m[i] != NULL) {
			mirror_end(v->m[i]);
			v->m[i] = NULL;
		}
}

static void
volume_resume(struct volume *v)
{
	const bool copied = WRONG("forgets_the_copy") && v->m[0] != NULL;
	unsigned int i;

	if (v->twice) {
		v->twice = false;
		return;
	}
	if (v->has_next) {
		if (!v->suspended)
			volume_suspend(v, -1);
		volume_table_end(v);
		v->now = v->next;
		v->has_next = false;
		for (i = 0; i < v->now.n; i++)
			if (v->now.t[i].mirror) {
				if (copied)
					v->now.t[i].nosync = true;
				v->m[i] = mirror_begin(v, &v->now.t[i]);
			}
	}
	v->suspended = v->handing_back = false;
	v->resumes++;
	pthread_cond_broadcast(&change);
}

static struct volume *
volume_find(const char *name)
{
	unsigned int i;

	for (i = 0; i < MAXVOLUMES; i++)
		if (vol[i].used && (name[0] == '='
		    ? strcmp(vol[i].uuid, name + 1) == 0
		    : strcmp(vol[i].name, name) == 0))
			return &vol[i];
	return NULL;
}

/*
 * Tables.
 */

static char *
word(char **text)
{
	char *w;

	while ((w = strsep(text, " \t")) != NULL && *w == '\0')
		continue;
	return w;
}

static bool
number(char **text, uint64_t *n)
{
	const char *w = word(text);
	char *end;

	if (w == NULL || *w < '0' || *w > '9')
		return false;
	*n = strtoull(w, &end, 10);
	return *end == '\0';
}

static bool
device(char **text, unsigned int *n)
{
	const char *w = word(text);

	if (w == NULL || strncmp(w, "0:", 2) != 0 || w[2] < '0' ||
	    w[2] >= '0' + (char)ndisks || w[3] != '\0') {
		*n = 0;
		return WRONG("no_checks");
	}
	*n = (unsigned int)(w[2] - '0');
	return true;
}

static bool
parse_mirror(char **text, struct target *t)
{
	const char *w = word(text);
	uint64_t n, legs;
	unsigned int d;

	if (w == NULL || !number(text, &n))
		return false;
	t->log = -1;
	if (strcmp(w, "disk") == 0) {
		if (!device(text, &d) || n-- < 1)
			return false;
		t->log = (int)d;
	} else if (strcmp(w, "core") != 0)
		return false;
	if (!number(text, &t->region) || t->region < 8 ||
	    (t->region & (t->region - 1)) != 0 || n < 1 || n > 3)
		return false;
	while (--n > 0) {
		if ((w = word(text)) == NULL)
			return false;
		if (strcmp(w, "nosync") == 0)
			t->nosync = true;
		else if (strcmp(w, "block_on_error") == 0)
			t->block = true;
		else
			return false;
	}
	if (!number(text, &legs) || legs < 2 || legs > MAXLEGS)
		return false;
	t->nlegs = (unsigned int)legs;
	return true;
}

static bool
parse_line(char *text, struct target *t)
{
	const char *w;
	unsigned int i;

	memset(t, 0, sizeof(*t));
	if (!number(&text, &t->start) || !number(&text, &t->length) ||
	    t->length == 0 || (w = word(&text)) == NULL)
		return false;
	t->mirror = strcmp(w, "mirror") == 0;
	t->nlegs = 1;
	if (t->mirror ? !parse_mirror(&text, t) : strcmp(w, "linear") != 0)
		return false;
	for (i = 0; i < t->nlegs; i++)
		if (!device(&text, &t->disk[i]) || !number(&text, &t->at[i]) ||
		    (t->at[i] + t->length > disk[t->disk[i]].sectors &&
		    !WRONG("no_checks")))
			return false;
	return word(&text) == NULL;
}

static bool
parse_table(const char *text, struct table *table)
{
	char copy[sizeof(table->text)], *rest = copy, *line;
	uint64_t end = 0;

	memset(table, 0, sizeof(*table));
	if (strlen(text) >= sizeof(copy))
		return false;
	strcpy(table->text, text);
	strcpy(copy, text);
	while ((line = strsep(&rest, "\n")) != NULL) {
		if (*line == '\0')
			continue;
		if (table->n == MAXTARGETS ||
		    !parse_line(line, &table->t[table->n]) ||
		    table->t[table->n].start != end)
			return false;
		end += table->t[table->n++].length;
	}
	return table->n > 0;
}

/*
 * Commands.  They leave what they have to say in "out", and return an error.
 */

static void
status_line(const struct volume *v, unsigned int n, char *out, size_t size)
{
	const struct target *t = &v->now.t[n];
	const struct mirror *m = v->m[n];
	uint64_t copied;
	unsigned int i;
	size_t len;

	if (m == NULL) {
		snprintf(out, size, "%" PRIu64 " %" PRIu64 " linear \n",
		    t->start, t->length);
		return;
	}
	copied = m->nsame;
	if (WRONG("early_complete") && copied * 10 >= m->nregions)
		copied = m->nregions;
	if (WRONG("looks_complete") && m->failed != 0)
		copied = m->nregions;
	if (m->failed != 0 && copied == m->nregions &&
	    (!t->block || WRONG("looks_incomplete")))
		copied--;
	len = (size_t)snprintf(out, size, "%" PRIu64 " %" PRIu64 " mirror %u",
	    t->start, t->length, t->nlegs);
	for (i = 0; i < t->nlegs; i++)
		len += (size_t)snprintf(out + len, size - len, " 0:%u",
		    t->disk[i]);
	len += (size_t)snprintf(out + len, size - len, " %" PRIu64 "/%" PRIu64
	    " 1 ", copied, m->nregions);
	for (i = 0; i < t->nlegs; i++)
		out[len++] = (m->failed & 1U << i) != 0 &&
		    !WRONG("claims_health") ? 'D' :
		    i == 0 && m->copy_stopped ? 'R' : 'A';
	if (t->log < 0)
		snprintf(out + len, size - len, " 1 core\n");
	else
		snprintf(out + len, size - len, " 3 disk 0:%d %c\n", t->log,
		    m->log_failed ? 'D' : 'A');
}

static int
disk_command(char *args)
{
	uint64_t n, first = 0, count = 0;
	const char *what;
	struct disk *d;
	int error = 0;

	if (!number(&args, &n) || n >= ndisks || (what = word(&args)) == NULL)
		return EINVAL;
	d = &disk[n];
	pthread_mutex_lock(&disk_lock);
	if (strcmp(what, "ok") == 0) {
		d->dead = d->stalled = false;
		d->nbad = d->nrefuse = 0;
	} else if (strcmp(what, "dead") == 0)
		d->dead = true;
	else if (strcmp(what, "stall") == 0)
		d->stalled = true;
	else if (strcmp(what, "pass") == 0)
		d->passes++;
	else if (!number(&args, &first) || !number(&args, &count))
		error = EINVAL;
	else if (strcmp(what, "bad") == 0) {
		d->bad = first;
		d->nbad = count;
	} else if (strcmp(what, "refuse") == 0) {
		d->refuse = first;
		d->nrefuse = count;
	} else
		error = EINVAL;
	pthread_mutex_unlock(&disk_lock);
	pthread_cond_broadcast(&change);
	return error;
}

static int
volume_create(const char *name, const char *uuid, const char *text)
{
	struct volume *v;
	unsigned int i;

	if (volume_find(name) != NULL)
		return EEXIST;
	for (i = 0; i < MAXVOLUMES && vol[i].used; i++)
		continue;
	if (i == MAXVOLUMES)
		return ENOSPC;
	v = &vol[i];
	memset(v, 0, sizeof(*v));
	v->generation = ++volumes_made;
	if (!parse_table(text, &v->next))
		return EINVAL;
	snprintf(v->name, sizeof(v->name), "%s", name);
	snprintf(v->uuid, sizeof(v->uuid), "%s", uuid);
	v->used = v->has_next = true;
	volume_resume(v);
	return 0;
}

static int
volume_load(struct volume *v, const char *text)
{
	struct table table;

	if (!parse_table(text, &table)) {
		if (WRONG("refused_empties")) {
			memset(&v->next, 0, sizeof(v->next));
			v->has_next = true;
		}
		return EINVAL;
	}
	v->next = table;
	v->has_next = true;
	return 0;
}

/* A program that has just ended may still be on its way out. */
static int
volume_remove(struct volume *v)
{
	struct timespec until;

	clock_gettime(CLOCK_REALTIME, &until);
	until.tv_sec++;
	while (v->open > 0 && pthread_cond_timedwait(&change, &lock,
	    &until) == 0)
		continue;
	if (v->open > 0 && !WRONG("removes_in_use"))
		return EBUSY;
	while (v->waiters > 0 && WRONG("removal_hangs"))
		pthread_cond_wait(&change, &lock);
	volume_suspend(v, -1);
	volume_table_end(v);
	v->used = false;
	v->suspended = false;
	pthread_cond_broadcast(&change);
	wake_all();
	return 0;
}

/* The name as the driver tells it to who has asked this way. */
static const char *
answered_name(const struct volume *v, const char *asked)
{

	return asked[0] == '=' && WRONG("nameless") ? "" : v->name;
}

static int
volume_rename(struct volume *v, const char *name)
{

	if (volume_find(name) != NULL)
		return EEXIST;
	snprintf(v->name, sizeof(v->name), "%s", name);
	/* As in the driver, who waits is sent away. */
	v->generation = ++volumes_made;
	wake_all();
	return 0;
}

static int
command(int s, char *args, char *out, size_t size)
{
	char *rest = args, *what, *name;
	struct volume *v;
	unsigned int i;
	size_t len;

	what = strsep(&rest, "\n");
	*out = '\0';
	if (strcmp(what, "ls") == 0) {
		for (i = 0; i < MAXVOLUMES; i++)
			if (vol[i].used) {
				len = strlen(out);
				snprintf(out + len, size - len, "%s\t(0, %u)\n",
				    vol[i].name, i);
			}
		if (*out == '\0')
			snprintf(out, size, "No devices found\n");
		return 0;
	}
	if (strcmp(what, "strict") == 0) {
		strict = true;
		return 0;
	}
	if (rest == NULL)
		return EINVAL;
	if (strcmp(what, "disk") == 0)
		return disk_command(rest);
	name = strsep(&rest, "\n");
	if (strcmp(what, "create") == 0)
	{
		const char *uuid = strsep(&rest, "\n");

		return volume_create(name, uuid, rest);
	}
	if ((v = volume_find(name)) == NULL ||
	    (WRONG("no_answer") && v->suspended && strcmp(what, "status") == 0))
		return ENXIO;
	if (strcmp(what, "rename") == 0)
		return volume_rename(v, strsep(&rest, "\n"));
	if (strcmp(what, "load") == 0)
		return volume_load(v, rest);
	if (strcmp(what, "suspend") == 0)
		return volume_suspend(v, s);
	else if (strcmp(what, "resume") == 0)
		volume_resume(v);
	else if (strcmp(what, "remove") == 0)
		return volume_remove(v);
	else if (strcmp(what, "table") == 0) {
		char *word_at;

		snprintf(out, size, "%s", v->now.text);
		while (WRONG("hides_block") &&
		    (word_at = strstr(out, " block_on_error")) != NULL)
			memmove(word_at, word_at + 15, strlen(word_at + 15) + 1);
	}
	else if (strcmp(what, "name") == 0)
		snprintf(out, size, "%s\n", answered_name(v, name));
	else if (strcmp(what, "status") == 0 ||
	    strcmp(what, "vstatus") == 0) {
		if (what[0] == 'v')
			snprintf(out, size, "Name: %s\n", answered_name(v, name));
		for (i = 0; i < v->now.n; i++) {
			len = strlen(out);
			status_line(v, i, out + len, size - len);
		}
	} else if (strcmp(what, "events") == 0)
		snprintf(out, size, "%" PRIu32 "\n", v->events);
	else if (strcmp(what, "info") == 0)
		snprintf(out, size, "L%c%cw\n", v->has_next ? 'I' : '-',
		    v->suspended ? 's' : '-');
	else
		return EINVAL;
	return 0;
}

/*
 * "name\nnumber\n": sleep until there is a later event.  With the lock held.
 */
static int
volume_wait(int s, char *args, char *out, size_t size)
{
	const char *name = strsep(&args, "\n");
	struct volume *v = volume_find(name);
	struct timespec until;
	uint64_t generation;
	uint32_t wanted;
	unsigned int seen;
	int error = 0;

	if (v == NULL || args == NULL)
		return ENXIO;
	wanted = (uint32_t)strtoul(args, NULL, 10);
	if (WRONG("returns_at_once"))
		return 0;
	generation = v->generation;
	v->waiters++;
	while (error == 0) {
		if (!v->used || v->generation != generation)
			error = ENXIO;
		else if ((int32_t)(v->events - wanted) > 0)
			break;
		else {
			/*
			 * Only a wakeup makes it look again, so that one that
			 * is missing is not made up for.  One that comes as the
			 * time is up gives ETIMEDOUT, hence the count.
			 */
			seen = wakeups;
			while (seen == wakeups) {
				clock_gettime(CLOCK_REALTIME, &until);
				until.tv_nsec += 100000000;
				if (until.tv_nsec >= 1000000000) {
					until.tv_sec++;
					until.tv_nsec -= 1000000000;
				}
				if (pthread_cond_timedwait(&woken, &lock,
				    &until) != ETIMEDOUT)
					break;
				if (gone(s) && !WRONG("removal_hangs")) {
					error = EINTR;
					break;
				}
			}
		}
	}
	if (error == 0 && out != NULL)
		snprintf(out, size, "Name: %s\n", answered_name(v, name));
	v->waiters--;
	pthread_cond_broadcast(&change);
	return error;
}

/*
 * The server.
 */

static void *
serve(void *arg)
{
	const int s = (int)(intptr_t)arg;
	uint8_t *data = malloc(MAXDATA + 1);
	struct volume *v = NULL;
	struct request q;
	struct reply a;
	char out[4096];

	while (receive_all(s, &q, sizeof(q)) && q.len <= MAXDATA &&
	    ((q.op != 'w' && q.op != 'c') || receive_all(s, data, q.len))) {
		a.error = 0;
		a.len = 0;
		switch (q.op) {
		case 'c':
			data[q.len] = '\0';
			if (strcmp((char *)data, "halt") == 0) {
				send_all(s, &a, sizeof(a));
				exit(0);
			}
			pthread_mutex_lock(&lock);
			if (strncmp((char *)data, "wait\n", 5) == 0 ||
			    strncmp((char *)data, "vwait\n", 6) == 0) {
				*out = '\0';
				a.error = volume_wait(s,
				    strchr((char *)data, '\n') + 1,
				    data[0] == 'v' ? out : NULL, sizeof(out));
			} else
				a.error = command(s, (char *)data, out,
				    sizeof(out));
			pthread_mutex_unlock(&lock);
			a.len = a.error != 0 ? 0 : (uint32_t)strlen(out);
			break;
		case 'o':
			pthread_mutex_lock(&lock);
			if (v == NULL && (v = volume_find(q.name)) != NULL)
				v->open++;
			pthread_mutex_unlock(&lock);
			a.error = v == NULL ? ENXIO : 0;
			break;
		default:
			a.error = v == NULL ? EBADF : volume_io(v,
			    q.op == 'w', data, q.at, q.len / SECTOR);
			a.len = q.op == 'w' || a.error != 0 ? 0 : q.len;
			break;
		}
		if (!send_all(s, &a, sizeof(a)) || (a.len > 0 &&
		    !send_all(s, q.op == 'c' ? (void *)out : data, a.len)))
			break;
	}
	pthread_mutex_lock(&lock);
	if (v != NULL)
		v->open--;
	pthread_cond_broadcast(&change);
	pthread_mutex_unlock(&lock);
	close(s);
	free(data);
	return NULL;
}

static void
run_server(int argc, char **argv)
{
	const struct sockaddr_un a = address();
	const int s = socket(AF_UNIX, SOCK_STREAM, 0);
	struct stat st;
	pthread_t thread;
	int c;

	if (argc > 2 && strcmp(argv[0], "-m") == 0) {
		mistake = argv[1];
		argc -= 2;
		argv += 2;
	}
	if (argc < 1 || argc > MAXDISKS)
		errx(2, "wrong number of disks");
	for (; ndisks < (unsigned int)argc; ndisks++) {
		if ((disk[ndisks].fd = open(argv[ndisks], O_RDWR)) == -1 ||
		    fstat(disk[ndisks].fd, &st) == -1)
			err(2, "%s", argv[ndisks]);
		disk[ndisks].sectors = (uint64_t)st.st_size / SECTOR;
	}
	if (s == -1 || bind(s, (const void *)&a, sizeof(a)) == -1 ||
	    listen(s, 64) == -1)
		err(2, "%s", a.sun_path);
	signal(SIGPIPE, SIG_IGN);
	while ((c = accept(s, NULL, NULL)) != -1)
		if (pthread_create(&thread, NULL, serve,
		    (void *)(intptr_t)c) != 0 || pthread_detach(thread) != 0)
			errx(2, "no thread");
	err(2, "accept");
}

/* Put a command into words that the server understands. */
static size_t
compose(int argc, char **argv, char *text, size_t size)
{
	const char *what = argv[1], *name = argv[argc - 1];
	size_t len, n;
	FILE *f;
	int i;
	const char *uuid = "", *verbose = "";
	static char by_uuid[80];
	char *words[8];
	int j = 0;

	for (i = 0; i < argc; i++)
		if (strcmp(argv[i], "-v") == 0)
			verbose = "v";
		else if (strcmp(argv[i], "-u") == 0 && i + 1 < argc)
			uuid = argv[++i];
		else if (j < 7)
			words[j++] = argv[i];
		else
			break;
	/* "=uuid" stands where the name would. */
	if (*uuid != '\0' && strcmp(what, "create") != 0 && j < 7) {
		snprintf(by_uuid, sizeof(by_uuid), "=%s", uuid);
		if (strcmp(what, "wait") == 0) {
			words[3] = words[2];
			words[2] = by_uuid;
			j++;
		} else
			words[j++] = by_uuid;
	}
	/* What follows sees the command without these options. */
	if (strcmp(what, "disk") != 0) {
		argc = j;
		argv = words;
		name = argv[argc - 1];
	}

	if (strcmp(what, "disk") == 0) {
		len = (size_t)snprintf(text, size, "disk\n");
		for (i = 2; i < argc; i++)
			len += (size_t)snprintf(text + len, size - len, "%s ",
			    argv[i]);
		return len;
	}
	if (argc == 2)
		return (size_t)snprintf(text, size, "%s", what);
	if (strcmp(what, "wait") == 0) {
		if (argc != 4)
			errx(1, "%s needs a name and a number", what);
		return (size_t)snprintf(text, size, "%s%s\n%s\n%s\n", verbose,
		    what,
		    argv[2], argv[3]);
	}
	if (strcmp(what, "rename") == 0) {
		if (argc != 4)
			errx(1, "%s needs two names", what);
		return (size_t)snprintf(text, size, "%s\n%s\n%s\n", what,
		    argv[2], argv[3]);
	}
	if (strcmp(what, "info") == 0 && strcmp(argv[argc - 2], "name") == 0)
		what = "name";
	if (strcmp(what, "info") == 0 && strcmp(argv[argc - 2], "events") == 0)
		what = "events";
	if (strcmp(what, "create") != 0 && strcmp(what, "load") != 0)
		return (size_t)snprintf(text, size, "%s%s\n%s\n",
		    strcmp(what, "status") == 0 ? verbose : "", what, name);
	if (argc != 4 || (f = fopen(argv[3], "r")) == NULL)
		errx(1, "%s needs a name and a file", what);
	len = (size_t)snprintf(text, size, "%s\n%s\n", what, argv[2]);
	if (strcmp(what, "create") == 0)
		len += (size_t)snprintf(text + len, size - len, "%s\n", uuid);
	while ((n = fread(text + len, 1, size - len, f)) > 0)
		len += n;
	fclose(f);
	return len;
}

int
main(int argc, char **argv)
{
	static char text[8192];
	struct request q = { .op = 'c' };
	struct reply a;
	int s;

	if (argc < 2)
		errx(2, "wrong use, see the comment in fakedm.c");
	if (strcmp(argv[1], "server") == 0)
		run_server(argc - 2, argv + 2);
	q.len = (uint32_t)compose(argc, argv, text, sizeof(text) - 1);
	s = server();
	if (!send_all(s, &q, sizeof(q)) || !send_all(s, text, q.len) ||
	    !receive_all(s, &a, sizeof(a)) || a.len >= sizeof(text) ||
	    !receive_all(s, text, a.len))
		errx(1, "the server has gone");
	if (a.error != 0)
		errx(1, "%s: %s", argv[1], strerror(a.error));
	text[a.len] = '\0';
	fputs(text, stdout);
	return 0;
}

#endif /* !CLIENT */
