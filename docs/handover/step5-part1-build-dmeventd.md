# Step 5, part 1: build dmeventd on NetBSD

Written by the reviewer for the programmer. Read all of it before you start.

## Goal

`dmeventd`, its client library, its mirror plugin and an `lvm` that hands volumes
over to it are built on NetBSD 11.1, and events of our driver reach a plugin.
Nothing else changes: **a normal build gives the same `lvm` as today.**

Not in this part: the version of the mirror target (stays 1.0.0), the kernel, what
the daemon does about a dead disk, bad sectors. Write down what you notice.

## Rules

- Branch `mirror-linux-bitmap` of this repository.
  **No commit, no push.** Do not switch branches or stash.
- Code, comments and docs in English. No company name, address or machine name in
  the repository: it is public.
- The tools are GPL: keep their licence headers, and copy nothing from them to
  `sys/`. Do not read Linux kernel code. Manuals are fine.
- Edit GPL files as little as possible; each change gets a short comment if its
  reason is not plain.
- Never weaken a test. Two attempts per problem, then stop and report.
- Commands over 2 minutes go to the background.
- Nothing is installed in `/sbin`, `/lib` or `/usr/lib` of any machine: everything
  runs from the object directory or the work directory of the test.
- First machine: **build here**. No kernel test and no
  module load or unload: a mounted volume is in use there.
- Second machine: **test here**, in `/dmtest`. Its source
  tree is partial, so copy the objects, as `/dmtest/obj` was. Do not touch
  files of other work outside `/dmtest`, `sd0`, its kernels, `/usr/src`, `sd1`.
  Nothing else may use `vnd0`-`vnd3` while a kernel test runs.
- Keep the present objects: use a new object directory, `/root/dm/obj5` on the
  first machine and `/dmtest/obj5` on the second.

## What is there

In `/usr/src/external/gpl2/lvm2`:

| Path | What |
| --- | --- |
| `dist/daemons/dmeventd/dmeventd.c`, `.h` | the daemon |
| `dist/daemons/dmeventd/libdevmapper-event.c`, `.h` | client library, used by `lvm` |
| `dist/daemons/dmeventd/plugins/mirror/dmeventd_mirror.c` | plugin; runs lvm commands in the process |
| `dist/tools/lvmcmdlib.c`, `lvm2cmd.c` | lvm as a library (`lvm2_init`, `lvm2_run`) |
| `dist/lib/mirror/mirrored.c`, `dist/lib/activate/activate.c` | `#ifdef DMEVENTD` |
| `dist/include/configure.h` | `DMEVENTD`, `DMEVENTD_PATH`, `DMEVENTD_PIDFILE` undefined |

`.exported_symbols` next to each library names its symbols.

## What to build

1. `lib/libdevmapper-event`: shared library `devmapper-event`.
2. `sbin/dmeventd`: the daemon. It opens plugins with `dlopen`, so it is dynamic.
3. `lib/dmeventd-mirror` (or a better name): `libdevmapper-event-lvm2mirror.so`,
   holding the plugin, the objects of `dist/tools` that `lvm` has, but
   `lvmcmdlib.c` and `lvm2cmd.c` instead of `lvm.c`, and the code of `liblvm`, all
   position independent. `liblvm` is private (`LIBISPRIVATE`): see in
   `bsd.lib.mk` how a private library gives a `_pic.a`.
4. `lvm` with `-DDMEVENTD`, linked with `devmapper-event`.

All of it only with the make variable `LVM2_DMEVENTD=yes`; the default is no.
Give the macros in the makefiles, not in `configure.h`: path `/sbin/dmeventd`, pid
file `/var/run/dmeventd.pid`. Both must be possible to override with a make
variable, for tests. So must the two fifos of `dmeventd.h`: wrap these in
`#ifndef`.

The daemon and the plugin must use **the same** shared `libdevmapper`; check with
`ldd`. Zero new compiler warnings, or each one explained.

Update `lvm2tools.mk`, the `SUBDIR` lists and the README. Keep files in the
repository at their `/usr/src` paths. For each file that exists in NetBSD and is
not in the repository yet, keep the original too, in
`/root/dm/step5a/orig/<same path>`: the reviewer commits originals first.

## Where NetBSD probably differs

Found by reading, not by running. Confirm each one, and say in the report what was
true. Fix only what is real.

1. `_start_daemon()` calls `execvp(DMEVENTD_PATH, NULL)`. NetBSD should refuse a
   null argument list, so `lvm` could never start the daemon. Pass
   `{ "dmeventd", NULL }`.
2. `main()` sets `optind = 0`. In BSD `getopt` that is likely to look at the name of
   the program first and to ignore every option, `-d` included. It should be 1.
3. The thread stack is 300 KB (`THREAD_STACK_SIZE`), and lvm touches 256 KB of stack
   with `alloca` (`memlock.c`, `reserved_stack`), besides buffers of `PATH_MAX`.
   Measure or reason how much is left; enlarge it with a good margin.
4. `_event_wait()` needs the right `errno` after `dm_task_run()` fails: `EINTR`
   ends a thread, `ENXIO` means that the volume is gone. See whether
   `libdm-nbsd-iface.c` keeps it up to there (logging, freeing, prop_dictionary).
   If it is lost the thread turns round without sleeping. **Measure the processor
   time of an idle daemon.**
5. The thread waits by uuid alone, and the plugin needs the **name**
   (`dm_task_get_name`) in the answer. See that `waitevent` and `status` by uuid
   give it. If the kernel does not, stop and report: no kernel change here.
6. A volume that does not exist gives `ENOENT`, which our driver hides, so the call
   seems to work. See whether a thread can then loop without sleeping (removed
   between two waits). Report it; a fix in the daemon is fine, in the kernel not.
7. `mlockall()` at the start: limits, and failure is a silent `exit`.
8. `/var/lock` does not exist on NetBSD. Is `DM_EVENT_LOCKFILE` used at all?
9. Fifos opened for reading and writing, and `select` on them.
10. `_control_fd` of libdevmapper is shared by all threads, and
    `dm_lib_release()` closes it. Can a command in one thread close it under a
    thread that waits? Report what you find.
11. `_handle_request()` ends its loop at `requests + sizeof(requests)`, which is
    bytes, not entries: it reads past the table for a command it does not know. Fix.
12. `SIGTERM` is refused while volumes are watched. That is how it is meant.

## Tests

New `tests/dm-mirror/t_daemon.sh`, lane `lvm`, in the style of the others (read
`README.md`, `check.sh`, `lvmenv.sh`, `t_event.sh` first): every case has a plan,
waits for a condition and not for a time, and cleans up, the daemon included.
The daemon of the test has its own pid file and fifos in the work directory, if
the overrides above allow it at build time; otherwise the test refuses to run when
another daemon is there.

A small plugin for tests, `tests/dm-mirror/h_events.c` (ours, BSD licence),
exports `register_device`, `unregister_device`, `process_event` and appends one
line for each call to a file: what, name, uuid and, for an event, the target lines.
It is chosen with `dmeventd/mirror_library` in the `lvm.conf` of the test. So the
daemon is tested apart from lvm.

Cases with the test plugin:

| Case | Must show |
| --- | --- |
| `starts_by_itself` | no daemon; `lvcreate -m1` starts it, and the volume is registered once |
| `hears_a_dead_leg` | mirror in sync, a disk is pulled, one write: an event with the right **name** and `AD`; the volume goes on without errors |
| `hears_a_dead_log` | the same for the disk of the bitmap, `D` in its place |
| `only_its_volume` | two mirrors on the same disks; only one is written: no event for the other |
| `hears_again` | a second event after the first one is still heard |
| `forgets` | `lvchange --monitor n` and, apart, removing the volume: unregistered, the thread is gone, `SIGTERM` then ends the daemon |
| `idle_is_idle` | watching two mirrors for 20 s takes less than 0.2 s of processor time |
| `by_hand` | `-d` stays in the foreground, `-V` prints the version |

One case with the real plugin, `mirror_plugin_loads`: it is opened,
`lvm2_init` works, and after the first copy the log says "is now in-sync". Say how
you read the log without changing `/etc/syslog.conf` (`LOG_PERROR` with `-d` is a
small change that would do). **Do not pull a disk with the real plugin**: what it
does then is part 2.

Each check has to be able to fail. Show it for at least these: a plugin that does
not write the name, a daemon that turns round without sleeping (put the fault of
point 4 in by hand), an `lvm` built without `DMEVENTD`. Write what each one gave.

Then, to show that nothing else changed:

- default build: `lvm`, `libdevmapper` and `dmsetup` have the same code as before
  (compare with the present objects, e.g. `objdump -d`), or explain the difference;
- `t_event` in the kernel and in rump; `selftest.sh`; `t_lvconvert` once with the
  default `lvm`.

Do not run the whole suite.

## Report

In `/root/dm/step5a/REPORT.md` and in your last message, short: files changed and
added; the 12 points, one line each, true or not; results of each test with its
numbers; the three deliberate faults; what you could not verify; anything odd that
you saw and left alone. No claim without the command that shows it.

## Stopped at point 5 (reviewer, 2027-01-01)

Confirmed by reading: `dm_dev_status_ioctl()` gives the uuid only, and
`dm_table_status_ioctl()` neither. Proposed, **waiting for the user's yes**: both
give `dmv->name` and `dmv->uuid`. In the second one do it after the last use of the
local `name`, which belongs to the dictionary. Test: two cases in `t_event`, by
uuid, for `info`, `status` and `wait`, kernel and rump; `fakedm` and a mistake.

For part 4: a rename wakes a waiter with `ENXIO`, and the daemon then lets go of the
volume ("disappeared"). Does `lvrename` register it again?

## Go on (the user said yes to the driver change, 2027-01-01)

1. **Driver first.** Only what is proposed above, in `sys/dev/dm/dm_ioctl.c`. Nothing
   else in the kernel. Mind that a rename may run at the same time: see what
   protects `dmv->name` in `dm_dev_list_ioctl`/line 747 and do no worse; say so in
   the report.
   Tests in `t_event.sh`, asked by uuid only: `info` and `status` give the name;
   `wait` gives it when it is woken. Also after a rename: the new name. `fakedm` has
   to pass them, and a mistake "answers without the name" has to be found by
   them (`mutants.sh`, only the lines concerned). Show that the new cases fail with the
   driver of before.
   Build rump library and module without warnings; then `t_event`, `t_hold` and
   `t_plain` in the kernel on the second machine, `t_event` and `t_hold` in rump.
   Expected: all pass but `t_plain` `in_use`, an old defect.
2. **Then all of part 1** as written above.
   - Point 6: in the daemon, a wait or status that says the volume does not exist
     means that it is gone: detach, as for `ENXIO`.
   - `-d` must not signal the parent process; only the forked child may.
   - `dm_event_handler_set_uuid()` that always fails: fix it, one line.
   - `.exported_symbols`: use the real name in our list of symbols.
   - Points 3, 4, 7 and 9 have to be measured now that there is a daemon.
   - If a further kernel change seems needed, stop again and report.
