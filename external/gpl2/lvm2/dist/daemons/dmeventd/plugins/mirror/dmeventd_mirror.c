/*	$NetBSD: dmeventd_mirror.c,v 1.1.1.2 2009/12/02 00:27:12 haad Exp $	*/

/*
 * Copyright (C) 2005 Red Hat, Inc. All rights reserved.
 *
 * This file is part of LVM2.
 *
 * This copyrighted material is made available to anyone wishing to use,
 * modify, copy, or redistribute it subject to the terms and conditions
 * of the GNU Lesser General Public License v.2.1.
 *
 * You should have received a copy of the GNU Lesser General Public License
 * along with this program; if not, write to the Free Software Foundation,
 * Inc., 59 Temple Place, Suite 330, Boston, MA  02111-1307  USA
 */

#include "lvm2cmd.h"
#include "errors.h"

#include <libdevmapper.h>
#include <libdevmapper-event.h>
#include <errno.h>
#include <signal.h>
#include <string.h>
#include <stdio.h>
#include <stdlib.h>
#include <pthread.h>
#include <unistd.h>
#include <fcntl.h>
#include <limits.h>
#include <sys/types.h>

#include <syslog.h> /* FIXME Replace syslog with multilog */
/* FIXME Missing openlog? */

#define ME_IGNORE    0
#define ME_INSYNC    1
#define ME_FAILURE   2

/*
 * register_device() is called first and performs initialisation.
 * Only one device may be registered or unregistered at a time.
 */
static pthread_mutex_t _register_mutex = PTHREAD_MUTEX_INITIALIZER;

/*
 * Number of active registrations.
 */
static int _register_count = 0;

static struct dm_pool *_mem_pool = NULL;
static void *_lvm_handle = NULL;

/*
 * Currently only one event can be processed at a time.
 */
static pthread_mutex_t _event_mutex = PTHREAD_MUTEX_INITIALIZER;

static int _get_mirror_event(char *params)
{
	int i, r = ME_INSYNC;
	char **args = NULL;
	char *dev_status_str;
	char *log_status_str;
	char *sync_str;
	char *p = NULL;
	int log_argc, num_devs;

	/*
	 * dm core parms:	     0 409600 mirror
	 * Mirror core parms:	     2 253:4 253:5 400/400
	 * New-style failure params: 1 AA
	 * New-style log params:     3 cluster 253:3 A
	 *			 or  3 disk 253:3 A
	 *			 or  1 core
	 */

	/* number of devices */
	if (!dm_split_words(params, 1, 0, &p))
		goto out_parse;

	if (!(num_devs = atoi(p)))
		goto out_parse;
	p += strlen(p) + 1;

	/* devices names + "400/400" + "1 AA" + 1 or 3 log parms + NULL */
	args = dm_malloc((num_devs + 7) * sizeof(char *));
	if (!args || dm_split_words(p, num_devs + 7, 0, args) < num_devs + 5)
		goto out_parse;

	dev_status_str = args[2 + num_devs];
	log_argc = atoi(args[3 + num_devs]);
	log_status_str = args[3 + num_devs + log_argc];
	sync_str = args[num_devs];

	/* Check for bad mirror devices */
	for (i = 0; i < num_devs; i++)
		if (dev_status_str[i] == 'D') {
			syslog(LOG_ERR, "Mirror device, %s, has failed.\n", args[i]);
			r = ME_FAILURE;
		}

	/* Check for bad disk log device */
	if (log_argc > 1 && log_status_str[0] == 'D') {
		syslog(LOG_ERR, "Log device, %s, has failed.\n",
		       args[2 + num_devs + log_argc]);
		r = ME_FAILURE;
	}

	if (r == ME_FAILURE)
		goto out;

	p = strstr(sync_str, "/");
	if (p) {
		p[0] = '\0';
		if (strcmp(sync_str, p+1))
			r = ME_IGNORE;
		p[0] = '/';
	} else
		goto out_parse;

out:
	if (args)
		dm_free(args);
	return r;
	
out_parse:
	if (args)
		dm_free(args);
	syslog(LOG_ERR, "Unable to parse mirror status string.");
	return ME_IGNORE;
}

static void _temporary_log_fn(int level,
			      const char *file __attribute((unused)),
			      int line __attribute((unused)),
			      int dm_errno __attribute((unused)),
			      const char *format)
{
	if (!strncmp(format, "WARNING: ", 9) && (level < 5))
		syslog(LOG_CRIT, "%s", format);
	else
		syslog(LOG_DEBUG, "%s", format);
}

static int _remove_failed_devices(const char *device)
{
	int r;
#define CMD_SIZE 256	/* FIXME Use system restriction */
	char cmd_str[CMD_SIZE];
	char *vg = NULL, *lv = NULL, *layer = NULL;

	if (strlen(device) > 200)  /* FIXME Use real restriction */
		return -ENAMETOOLONG;	/* FIXME These return code distinctions are not used so remove them! */

	if (!dm_split_lvm_name(_mem_pool, device, &vg, &lv, &layer)) {
		syslog(LOG_ERR, "Unable to determine VG name from %s",
		       device);
		return -ENOMEM;	/* FIXME Replace with generic error return - reason for failure has already got logged */
	}

	/* FIXME Is any sanity-checking required on %s? */
	if (CMD_SIZE <= snprintf(cmd_str, CMD_SIZE, "lvconvert --config devices{ignore_suspended_devices=1} --repair --use-policies %s/%s", vg, lv)) {
		/* this error should be caught above, but doesn't hurt to check again */
		syslog(LOG_ERR, "Unable to form LVM command: Device name too long");
		dm_pool_empty(_mem_pool);  /* FIXME: not safe with multiple threads */
		return -ENAMETOOLONG; /* FIXME Replace with generic error return - reason for failure has already got logged */
	}

	r = lvm2_run(_lvm_handle, cmd_str);

	dm_pool_empty(_mem_pool);  /* FIXME: not safe with multiple threads */
	return (r == ECMD_PROCESSED) ? 0 : -1;
}

/*
 * What the driver says of a mirror right now.  The status of the event may be
 * old, as another volume may have been repaired in the meantime, and it does
 * not tell what is there after a repair.
 */
#define MAX_LEGS	8
#define NAME_SIZE	256	/* of a dm device */

struct mirror_state {
	int legs;		/* 0: the volume is not a mirror (any more) */
	char leg_dev[MAX_LEGS][32];
	char health[MAX_LEGS + 1];
	unsigned long long synced, regions;
	char log_dev[32];	/* "" with a log in memory */
	int log_failed;
};

static int _parse_state(const char *params, struct mirror_state *ms)
{
	char log_type[16], log_health;
	int i, used, features, log_args;

	if (sscanf(params, "%d%n", &ms->legs, &used) != 1 ||
	    ms->legs < 1 || ms->legs > MAX_LEGS)
		return 0;
	params += used;
	for (i = 0; i < ms->legs; i++) {
		if (sscanf(params, "%31s%n", ms->leg_dev[i], &used) != 1)
			return 0;
		params += used;
	}
	if (sscanf(params, "%llu/%llu %d %8s %d %15s%n", &ms->synced,
		   &ms->regions, &features, ms->health, &log_args, log_type,
		   &used) != 6 || (int) strlen(ms->health) != ms->legs)
		return 0;
	params += used;
	if (log_args > 1) {
		if (sscanf(params, "%31s %c", ms->log_dev, &log_health) != 2)
			return 0;
		ms->log_failed = (log_health == 'D');
	}

	return 1;
}

static int _read_state(const char *device, struct mirror_state *ms)
{
	struct dm_task *dmt;
	struct dm_info info;
	void *next = NULL;
	uint64_t start, length;
	char *type = NULL, *params = NULL;
	int r = 0;

	memset(ms, 0, sizeof(*ms));
	if (!(dmt = dm_task_create(DM_DEVICE_STATUS)))
		return 0;
	if (!dm_task_set_name(dmt, device) || !dm_task_run(dmt) ||
	    !dm_task_get_info(dmt, &info) || !info.exists)
		goto out;

	r = 1;
	do {
		next = dm_get_next_target(dmt, next, &start, &length, &type,
					  &params);
		if (type && !strcmp(type, "mirror"))
			r = _parse_state(params, ms);
	} while (next);

      out:
	dm_task_destroy(dmt);
	return r;
}

static int _failed_parts(const struct mirror_state *ms)
{
	return ms->log_failed + (ms->legs && strchr(ms->health, 'D'));
}

/* The name of the dm device with the number "major:minor". */
static int _dm_name(const char *dev, char *name, size_t size)
{
	struct dm_task *dmt;
	struct dm_names *names;
	unsigned maj, min, next = 0;
	int r = 0;

	if (sscanf(dev, "%u:%u", &maj, &min) != 2 || !dm_is_dm_major(maj))
		return 0;
	if (!(dmt = dm_task_create(DM_DEVICE_LIST)))
		return 0;
	if (dm_task_run(dmt) && (names = dm_task_get_names(dmt)) &&
	    names->dev)
		do {
			names = (struct dm_names *) ((char *) names + next);
			if (minor((dev_t) names->dev) == min) {
				r = snprintf(name, size, "%s", names->name) <
				    (int) size;
				break;
			}
			next = names->next;
		} while (next);
	dm_task_destroy(dmt);

	return r;
}

/*
 * Do the disks below a leg still answer?  The driver only knows that one does
 * not once it has tried, but "lvconvert --repair" takes out every disk that it
 * cannot read.  Every piece of the leg is read, past the cache.
 */
static int _leg_answers(const char *dev)
{
	struct dm_task *dmt;
	void *next = NULL;
	uint64_t start, length;
	char *type, *params, name[NAME_SIZE], path[PATH_MAX];
	void *buf = NULL;
	int fd, r = 0;

	if (!_dm_name(dev, name, sizeof(name)) ||
	    snprintf(path, sizeof(path), "%s/r%s", dm_dir(), name) >=
	    (int) sizeof(path))
		return 0;
	if ((fd = open(path, O_RDONLY)) < 0)
		return 0;
	if (posix_memalign(&buf, 4096, 4096) ||
	    !(dmt = dm_task_create(DM_DEVICE_TABLE)))
		goto out;
	if (dm_task_set_name(dmt, name) && dm_task_run(dmt)) {
		r = 1;
		do {
			type = NULL;
			next = dm_get_next_target(dmt, next, &start, &length,
						  &type, &params);
			/* Anything else may hold the read: do not try. */
			if (!type || (strcmp(type, "linear") &&
				      strcmp(type, "striped")) ||
			    pread(fd, buf, 4096, (off_t) start * 512) != 4096)
				r = 0;
		} while (r && next);
	}
	dm_task_destroy(dmt);

      out:
	free(buf);
	close(fd);
	return r;
}

/* "name, major:minor" of a part, for the log. */
static void _describe(const char *dev, char *text, size_t size)
{
	char name[NAME_SIZE], *vg, *lv, *layer;

	if (_dm_name(dev, name, sizeof(name)) &&
	    dm_split_lvm_name(_mem_pool, name, &vg, &lv, &layer))
		snprintf(text, size, "%s%s%s, %s", lv, *layer ? "-" : "",
			 layer, dev);
	else
		snprintf(text, size, "%s", dev);
}

static void _describe_failed(const struct mirror_state *ms, char *text,
			     size_t size)
{
	char part[NAME_SIZE + 40];
	size_t len = 0;
	int i;

	text[0] = '\0';
	for (i = 0; i < ms->legs && len < size; i++)
		if (ms->health[i] == 'D') {
			_describe(ms->leg_dev[i], part, sizeof(part));
			len += snprintf(text + len, size - len, "%sleg %d (%s)",
					len ? ", " : "", i, part);
		}
	if (ms->log_failed && len < size) {
		_describe(ms->log_dev, part, sizeof(part));
		snprintf(text + len, size - len, "%slog (%s)",
			 len ? ", " : "", part);
	}
}

/*
 * Take what has failed out of this volume, unless that would remove the only
 * complete copy, and tell the administrator what was done.
 */
static void _handle_failure(const char *device)
{
	struct mirror_state before, after;
	char *split_vg, *split_lv, *split_layer;
	char vg[NAME_SIZE], name[2 * NAME_SIZE], cmd_str[CMD_SIZE];
	char failed[512], part[NAME_SIZE + 40], log_says[128];
	char copying[80];
	int i, alive = 0, gone;
	const char *group_says;

	if (!dm_split_lvm_name(_mem_pool, device, &split_vg, &split_lv,
			       &split_layer)) {
		syslog(LOG_ERR, "Unable to determine VG name from %s", device);
		return;
	}
	snprintf(vg, sizeof(vg), "%s", split_vg);
	snprintf(name, sizeof(name), "%s/%s", split_vg, split_lv);

	if (!_read_state(device, &before)) {
		syslog(LOG_ERR, "%s: cannot read the state of the mirror; "
		       "nothing is done, writes are held", name);
		goto out;
	}
	/* Repaired since the event was sent. */
	if (!_failed_parts(&before))
		goto out;
	_describe_failed(&before, failed, sizeof(failed));

	for (i = 0; i < before.legs; i++)
		if (before.health[i] != 'D')
			alive++;
	if (!alive) {
		syslog(LOG_ERR, "%s: failed: %s. No copy works: nothing is "
		       "done, writes are held. When the disks are back, load "
		       "the table again: dmsetup table %s | dmsetup reload %s "
		       "&& dmsetup resume %s", name, failed, device, device,
		       device);
		goto out;
	}
	/* Until the first copy is done only leg 0 is complete. */
	if (before.synced != before.regions &&
	    (before.health[0] == 'D' || !_leg_answers(before.leg_dev[0]))) {
		_describe(before.leg_dev[0], part, sizeof(part));
		syslog(LOG_ERR, "%s: failed: %s. The only complete copy, leg 0 "
		       "(%s), is lost while the first copy is not done (%llu of "
		       "%llu regions): nothing is done, writes are held. Do NOT "
		       "run lvconvert --repair. When the disk is back, load the "
		       "table again: dmsetup table %s | dmsetup reload %s && "
		       "dmsetup resume %s", name, failed, part,
		       before.synced, before.regions, device, device, device);
		goto out;
	}

	copying[0] = '\0';
	if (before.synced != before.regions)
		snprintf(copying, sizeof(copying),
			 " (first copy not done: %llu of %llu regions)",
			 before.synced, before.regions);
	syslog(LOG_ERR, "%s: failed: %s%s. Repairing; writes are held "
	       "meanwhile", name, failed, copying);
	/* It may fail after the volume was repaired, so look at the volume. */
	_remove_failed_devices(device);

	if (!_read_state(device, &after) || _failed_parts(&after)) {
		syslog(LOG_ERR, "%s: repair did not work, writes are still "
		       "held. Run: lvconvert --repair %s", name, name);
		goto out;
	}

	log_says[0] = '\0';
	if (before.log_failed && after.legs) {
		if (after.log_dev[0])
			snprintf(log_says, sizeof(log_says),
				 "; a new log was made on another disk");
		else
			snprintf(log_says, sizeof(log_says),
				 "; no place found for a log, it is now kept "
				 "in memory");
	}
	/* Refused while another volume uses a missing disk; that is fine. */
	gone = CMD_SIZE > snprintf(cmd_str, CMD_SIZE,
				   "vgreduce --removemissing %s", vg) &&
	    lvm2_run(_lvm_handle, cmd_str) == ECMD_PROCESSED;
	group_says = gone ? "the missing disk was taken out of the group" :
	    "other volumes of the group still use a missing disk, they were "
	    "not touched";
	if (after.legs > 1)
		syslog(LOG_WARNING, "%s: repaired, this volume only: %s taken "
		       "out; %d copies left%s; %s", name, failed, after.legs,
		       log_says, group_says);
	else
		syslog(LOG_WARNING, "%s: repaired, this volume only: %s taken "
		       "out; 1 copy left: no longer mirrored; %s", name, failed,
		       group_says);

      out:
	dm_pool_empty(_mem_pool);  /* FIXME: not safe with multiple threads */
}

void process_event(struct dm_task *dmt,
		   enum dm_event_mask event __attribute((unused)),
		   void **unused __attribute((unused)))
{
	void *next = NULL;
	uint64_t start, length;
	char *target_type = NULL;
	char *params;
	const char *device = dm_task_get_name(dmt);

	if (pthread_mutex_trylock(&_event_mutex)) {
		syslog(LOG_NOTICE, "Another thread is handling an event.  Waiting...");
		pthread_mutex_lock(&_event_mutex);
	}
	do {
		next = dm_get_next_target(dmt, next, &start, &length,
					  &target_type, &params);

		if (!target_type) {
			syslog(LOG_INFO, "%s mapping lost.\n", device);
			continue;
		}

		if (strcmp(target_type, "mirror")) {
			syslog(LOG_INFO, "%s has unmirrored portion.\n", device);
			continue;
		}

		switch(_get_mirror_event(params)) {
		case ME_INSYNC:
			/* FIXME: all we really know is that this
			   _part_ of the device is in sync
			   Also, this is not an error
			*/
			syslog(LOG_NOTICE, "%s is now in-sync\n", device);
			break;
		case ME_FAILURE:
			syslog(LOG_ERR, "Device failure in %s\n", device);
			_handle_failure(device);
			/* Should check before warning user that device is now linear
			else
				syslog(LOG_NOTICE, "%s is now a linear device.\n",
					device);
			*/
			break;
		case ME_IGNORE:
			break;
		default:
			/* FIXME Provide value then! */
			syslog(LOG_INFO, "Unknown event received.\n");
		}
	} while (next);

	pthread_mutex_unlock(&_event_mutex);
}

int register_device(const char *device,
		    const char *uuid __attribute((unused)),
		    int major __attribute((unused)),
		    int minor __attribute((unused)),
		    void **unused __attribute((unused)))
{
	int r = 0;

	pthread_mutex_lock(&_register_mutex);

	/*
	 * Need some space for allocations.  1024 should be more
	 * than enough for what we need (device mapper name splitting)
	 */
	if (!_mem_pool && !(_mem_pool = dm_pool_create("mirror_dso", 1024)))
		goto out;

	if (!_lvm_handle) {
		lvm2_log_fn(_temporary_log_fn);
		if (!(_lvm_handle = lvm2_init())) {
			dm_pool_destroy(_mem_pool);
			_mem_pool = NULL;
			goto out;
		}
		lvm2_log_level(_lvm_handle, LVM2_LOG_SUPPRESS);
		/* FIXME Temporary: move to dmeventd core */
		lvm2_run(_lvm_handle, "_memlock_inc");
	}

	syslog(LOG_INFO, "Monitoring mirror device %s for events\n", device);

	_register_count++;
	r = 1;

out:
	pthread_mutex_unlock(&_register_mutex);

	return r;
}

int unregister_device(const char *device,
		      const char *uuid __attribute((unused)),
		      int major __attribute((unused)),
		      int minor __attribute((unused)),
		      void **unused __attribute((unused)))
{
	pthread_mutex_lock(&_register_mutex);

	syslog(LOG_INFO, "No longer monitoring mirror device %s for events\n",
	       device);

	if (!--_register_count) {
		dm_pool_destroy(_mem_pool);
		_mem_pool = NULL;
		lvm2_run(_lvm_handle, "_memlock_dec");
		lvm2_exit(_lvm_handle);
		_lvm_handle = NULL;
	}

	pthread_mutex_unlock(&_register_mutex);

	return 1;
}
