/* SPDX-License-Identifier: BSD-2-Clause */

/*
 * h_events: a plugin of dmeventd for t_daemon.sh.  It does nothing but write
 * one line for each call to the file that H_EVENTS in the environment of the
 * daemon names:
 *
 *	register|name|uuid
 *	unregister|name|uuid
 *	event|name|uuid|start length type parameters
 *
 * While there is a file with the same name and ".slow" after it, an event takes
 * some seconds, so that something can be done to the volume meanwhile.
 *
 * With -DNO_NAME it leaves the name out: the test has to notice.
 */

#include <err.h>
#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include <libdevmapper.h>
#include <libdevmapper-event.h>

static FILE *
events(void)
{
	const char *path = getenv("H_EVENTS");
	FILE *f;

	if (path == NULL || (f = fopen(path, "a")) == NULL)
		return NULL;
	/* A line at once, as the threads of the daemon share the file. */
	setvbuf(f, NULL, _IOLBF, BUFSIZ);
	return f;
}

static const char *
named(const char *name)
{

#ifdef NO_NAME
	name = "";
#endif
	return name != NULL ? name : "";
}

static int
note(const char *what, const char *name, const char *uuid)
{
	FILE *f = events();

	if (f == NULL)
		return 0;
	fprintf(f, "%s|%s|%s\n", what, named(name), uuid);
	return fclose(f) == 0;
}

int
register_device(const char *name, const char *uuid, int major __unused,
    int minor __unused, void **user __unused)
{

	return note("register", name, uuid);
}

int
unregister_device(const char *name, const char *uuid, int major __unused,
    int minor __unused, void **user __unused)
{

	return note("unregister", name, uuid);
}

void
process_event(struct dm_task *dmt, enum dm_event_mask mask __unused,
    void **user __unused)
{
	const char *path = getenv("H_EVENTS");
	char slow[1024], *type, *params;
	uint64_t start, length;
	void *next = NULL;
	FILE *f;

	if ((f = events()) == NULL)
		return;
	do {
		type = params = NULL;
		next = dm_get_next_target(dmt, next, &start, &length, &type,
		    &params);
		if (type == NULL)
			continue;
		fprintf(f, "event|%s|%s|%" PRIu64 " %" PRIu64 " %s %s\n",
		    named(dm_task_get_name(dmt)), dm_task_get_uuid(dmt), start,
		    length, type, params);
	} while (next != NULL);
	if (fclose(f) != 0)
		warn("h_events");

	snprintf(slow, sizeof(slow), "%s.slow", path);
	if (access(slow, F_OK) == 0)
		sleep(5);
}
