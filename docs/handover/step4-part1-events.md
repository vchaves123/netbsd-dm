# Step 4, part 1: tell user space that something happened

Instructions for the programmer (Sonnet) and the test reader (Haiku).
Status: draft, waiting for the user's approval. Nothing is programmed yet.

## Goal

A program can sleep until something happens to a `dm` volume, for example a disk
of a mirror fails. `dmsetup wait <volume> <n>` returns as soon as the event
number of the volume is greater than `n`, and at once if it already is.

This part does NOT change what the mirror does with reads and writes. Holding
writes and letting them go again are parts 2 and 3. Do not start them.

## Where

- Repository: this repository, branch
  `mirror-linux-bitmap`, commit 5c2c251. Stay on that branch.
- Kernel: `sys/dev/dm/{dm.h,dm_dev.c,dm_ioctl.c,device-mapper.c,dm_target_mirror.c}`
- User space, in the NetBSD 11.1 source tree of the test machine (`/usr/src`):
  `lib/libdm/libdm_ioctl.c`, `dm.h`, `dm.expsym`, `dm.3` and
  `external/gpl2/lvm2/dist/libdm/ioctl/libdm-nbsd-iface.c`.
  Keep the changed files in the repository under the same paths, as is done for
  the three lvm files that are there already. Add the originals of 11.1 first,
  unchanged, and tell the reviewer, so that the diff shows only our change.

## Changes in the kernel

1. `dm.h`, `struct dm_dev`: add `kcondvar_t event_cv` and `bool going`.
   `event_nr` exists. All three are protected by `dev_mtx`; say so in a comment.
2. `dm_dev.c`: `cv_init` in `dm_dev_alloc`, `cv_destroy` in `dm_dev_free`.
3. `dm_dev.c`: new `void dm_dev_event(dm_dev_t *)`: take `dev_mtx`, add one to
   `event_nr`, `cv_broadcast(&event_cv)`, release. Nothing else, no sleeping.
4. `dm_dev.c`, `disable_dev()`: after taking `dev_mtx` and BEFORE waiting for
   `ref_cnt` to become 0, set `going = true` and broadcast `event_cv`. A waiter
   holds a reference, so without this removing the volume would hang.
5. `dm_ioctl.c`: new `dm_dev_wait_ioctl()`:
   - look the device up as `dm_table_status_ioctl` does (ENOENT if missing);
   - read `DM_IOCTL_EVENT` from the dictionary, 0 if it is not there;
   - with `dev_mtx` held, while `!going && event_nr <= wanted`, sleep with
     `cv_wait_sig(&event_cv, &dev_mtx)`. Compare so that it survives the number
     wrapping around: `(int32_t)(event_nr - wanted) <= 0`;
   - release `dev_mtx`, then `dm_dev_unbusy()`, on every path;
   - interrupted: return EINTR (turn ERESTART into EINTR);
   - `going`: return ENXIO. Not ENOENT, which `dmioctl` hides from the caller;
   - otherwise return `dm_table_status_ioctl(dm_dict)`.
   Hold no other lock while asleep, in particular not `dm_dev_mutex`.
6. `dm_table_status_ioctl` and `dm_dev_status_ioctl`: put `event_nr` into the
   dictionary. Read it (under `dev_mtx`) BEFORE the state of the targets. Then the
   number can only be older than the state, and the worst case is one wakeup too
   many; the other way round an event could be lost.
7. `device-mapper.c`: `{ .cmd = "waitevent", .fn = dm_dev_wait_ioctl, .allowed = 0 }`.
8. `dm_target_mirror.c`: keep `table_en->dm_dev` in `struct mirror_config`, set
   in init. Call `dm_dev_event()` right AFTER the state was changed, still under
   `mc->mtx`, and only when it really changes:
   - a leg fails (`mirror_fail_leg`, which already returns early if known);
   - the log fails (`mirror_log_fail`, only from false to true);
   - the copy stops for an error (`copy_error`, only from false to true);
   - all copies became equal for the first time (`initialized` from false to true
     in the copy routine; not when a table is set up).

Lock order: `mc->mtx`, then `dev_mtx`. Never the other way round. Check every
place that takes `dev_mtx` and write in the report that you did.

## Changes in user space

1. `libdm_ioctl.c`: add `{"waitevent", {4, 0, 0}}` to `cmd_ver[]`. Without it the
   command is sent without a version.
2. `libdm_ioctl.c`, `dm.h`, `dm.expsym`, `dm.3`: new
   `void libdm_task_set_event_num(uint32_t, libdm_task_t)`, next to the existing
   `libdm_task_get_event_num`. Let the getter return 0 if there is no number; it
   returns an uninitialised variable today.
3. `libdm-nbsd-iface.c`, line 776 (commented out): call the new function, only if
   `dmt->type == DM_DEVICE_WAITEVENT`. For other commands lvm keeps other
   things in the upper bits of that field.

Do not install anything into `/lib` or `/sbin`. Build into `/root/dm/obj`, copy
the two libraries to a directory of their own, and use `LD_LIBRARY_PATH`. Look at
`tests/dm-mirror/driver.sh` (`tools_up_to_date`, `use_tools`) first: the tests
check which tools they use, and that check has to stay honest.

## The test: `tests/dm-mirror/t_event.sh`

Lanes: rump, kernel and fake. Follow `t_bitmap.sh` and `check.sh`; each case has a
`plan`. Nothing may wait without a limit.

| Case | What has to be shown |
|---|---|
| `waits` | on a healthy volume the wait is still asleep after 3 s, and reads and writes go on |
| `second_copy_dies` | a waiter is woken when the disk fails, and the status it prints already has `D` for that leg |
| `log_dies` | the same for the log device |
| `copy_finished` | a waiter is woken when the first copy is done, and the status shows all regions |
| `was_earlier` | the disk fails while nobody waits; `wait <v> 0` returns at once, and waiting for the current number sleeps |
| `two_waiters` | both are woken by one event |
| `two_events` | after the first event, waiting with the number just reported sleeps until the second |
| `removed` | removing the volume ends the wait with an error, within 5 s, and the removal succeeds |
| `interrupted` | Ctrl-C ends the wait and the volume can be removed afterwards (kernel lane only, if rump cannot do it: say so) |
| `new_table` | loading another table while somebody waits does not hang and does not lose the waiter |

`fakedm.c` gets a `wait` command and an event number. Mistakes to add, each with
its line in `mutants.sh`: `no_event` (never counted), `no_wakeup` (counted, but
nobody woken), `event_too_early` (woken before the status shows it),
`wakes_one` (only one waiter), `returns_at_once` (does not sleep),
`removal_hangs` (the waiter keeps the volume). Every mistake must be found.

Add the test to `run.sh`, `mutants.sh`, `selftest.sh` (the number of tests is
in there several times) and `tests/dm-mirror/README.md`.

## Programmer: how to work

1. Edit in the repository, copy to the first test machine, and build the module,
   the rump library and the two libraries. `USETOOLS=no`,
   `MAKEOBJDIRPREFIX=/root/dm/obj`. No new warnings.
2. Quick check only: `t_event` in the fake and rump lanes, and the new mistakes.
   The long tests are not yours.
3. Run commands of more than 2 minutes in the background, through a script that
   writes to a log. Do not sit and poll.
4. At most two attempts at the same problem. Then stop and report what you saw.
5. Never make a test weaker to get a PASS. If an existing test seems wrong, stop
   and report.
6. Do not commit, push, switch branches or stash.
7. Code, comments and messages in English. NetBSD style (KNF), like the code
   around. Never read or copy Linux kernel code, and copy no GPL code into the
   kernel. Manuals are fine.
8. Leave alone: everything outside the files named here; on the first machine the
   volume group `a mounted volume of other work` (the kernel lane needs it taken down, so that lane is
   not for you); on the second one files of other work outside `/dmtest`, `sd0`, `sd1`,
   its kernels, `/usr/src`.

Report, 30 lines at most: files changed, what was built, results of the quick
check, where you departed from these instructions and why, what you are not sure of.

## Long tests, after the reviewer has read the code

Started by a script of the reviewer, not by the programmer:

| Machine | At the same time |
|---|---|
| first | `t_event.kernel` and `t_event.rump` |
| second | `t_fail.kernel` |

Only these: this part touches the event number, the wait, the removal of a volume
and the four places where the mirror notices something. `t_event` covers the first
three, and `t_fail` the fourth under real failures.

`t_fail` passes 11 of 24 on 5c2c251. The same 11 have to pass afterwards. The other
13 are expected to fail until steps 4 and 5 are complete.

## Test reader (Haiku)

Read the logs once the script has ended. Change nothing, run nothing again, and
explain nothing. Report:

- passed: number and names;
- failed: name, and the exact line that says why;
- differences from the earlier result given to you: newly passing, newly failing;
- cases in the plan without a result, and logs that end in the middle.

A missing result is "no result", never "passed".

## Done when

- `t_event` passes in all lanes, and every new mistake is found;
- `t_fail` has lost none of its 11;
- the reviewer has read the whole diff, above all the lock order, the removal with
  a waiter, and the order of number and state.

Then the user is asked before anything is committed.
