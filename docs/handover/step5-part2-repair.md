# Step 5, part 2: a dead disk is taken out of the mirror by itself

Written by the reviewer for the programmer. Read all of it before you start.

## Goal

A disk of a mirror in use dies. The driver holds the writes and gives notice,
`dmeventd` has lvm take the copy out of **that one volume**, and the writes go on.
The program that writes sees a pause and no error. Nobody types a command.

Not in this part: a disk that still answers (bad sector, read-only disk), two disks
failing and coming back, the daemon being away when the disk fails, a mirror while
a leg is being added (`lvconvert -m2` and its temporary layer), renames. Write down
what you see of them.

## Rules

All the rules of `dm-step5-part1-build-dmeventd.md` hold: branch
`mirror-linux-bitmap` (clean at 2076239), no commit, no push, English, nothing
private in the repository, GPL files changed as little as possible, no GPL code in
`sys/`, no Linux kernel code read, nothing installed in system directories, no
weakened test, two attempts per problem and then stop. First machine: build only,
no module load or unload. Second machine: tests, never two of the kernel or lvm
lane together. At most four jobs.

Work directories: `/root/dm/step5b`, `/dmtest/step5b`. Objects: `/root/dm/obj5b`,
`/dmtest/obj5b`. Keep those of before. For every NetBSD file that you change and that
the repository does not have yet, keep the original in
`/root/dm/step5b/orig/<same path>`.

Kernel: the **only** change allowed is the version of the mirror target. If
something else seems needed, stop and report.

## How it works today (read in the code, not run unless said)

- lvm writes `block_on_error` into the table when the version of the mirror target is
  1.1 or later, never for pvmove (`lib/mirror/mirrored.c`). Tried with 1.1.0.
- The plugin (`dmeventd_mirror.c`) runs, inside the daemon,
  `lvconvert --config devices{ignore_suspended_devices=1} --repair
  --use-policies vg/lv`, and if that works `vgreduce --removemissing vg`.
- Policies by default: a dead leg is taken out (`remove`); a dead log is made again
  on another disk (`allocate`).
- `vgreduce --removemissing` without `--force` takes a missing disk out of the group
  only if **no** volume of the group still needs a missing disk; otherwise it says
  so, fails, and leaves the other volumes alone. That is what we want.
- Tried by hand with the log disk dead and writes held: that `lvconvert` let the writes
  go and put the log on a spare disk. **Not tried: a dead leg.**
- To repair, lvm suspends the volume, lets go of it in the daemon and hands it over
  again: a thread of the daemon talks to the daemon itself through the fifos.
- A thread starts with event number 0, so it also hears what happened earlier.

## Changes

1. **Version** of the mirror target 1.0.0 -> 1.1.0, with a comment: 1.1 is what tells
   lvm that `block_on_error` is known. `fakedm` and the tests that print it likewise.
2. **`LVM2_DMEVENTD` is now `yes` by default.** An lvm that asks for writes to be held
   without a daemon that lets them go would be a trap.
3. **A switch.** This lvm has no setting against watching. Later versions of LVM2 have
   `activation/monitoring` in `lvm.conf` (1 by default); give this one the same: the
   default of `--monitor` in `lvchange` and `vgchange`, and of every other command. Only
   the name and meaning are to be the same as there. Describe it in
   `doc/example.conf`, with the warning that without the daemon the writes of a mirror
   with a dead disk wait until somebody runs `lvconvert --repair`.
4. **Never take out the only complete copy.** `--repair` takes out whatever is missing,
   also the source of a first copy that is not finished, and would leave a volume
   with holes. `_get_mirror_event()` only looks for a `D`. In the plugin, before
   anything is run:
   - regions `n/n`: as now;
   - regions `k/n`, and leg 0 works: a later leg that is dead may go;
   - regions `k/n`, and leg 0 is dead: run **nothing**. Log that the only complete copy
     has failed and that writes are held;
   - regions `k/n`, and only the log is dead: see what `--repair` does. In a trial the
     table afterwards had `nosync`. If an unfinished copy is then taken for a
     complete one, data is lost. Show what happens, with the contents of both legs.
     If it is wrong, run nothing and log it, and report.
   The same check has to hold for more than two legs.
5. **The log tells the administrator what was done**, in the default
   `/etc/syslog.conf`, so at `LOG_ERR` or `LOG_WARNING`. One line before and one after:
   - which volume, and which part has failed: number of the leg or "log", its name
     (`lv0_mimage_1`, from major:minor) and major:minor;
   - what was done: taken out of this volume only, and how many copies are left (say it
     plainly when it is only one: **no longer mirrored**); log moved, or no place found
     for a log;
   - or that it did not work, that the writes are still held, and the command to run:
     `lvconvert --repair vg/lv`.
   The plugin says "Unable to remove failed PVs from VG" when other volumes still use
   the disk; that is no error. Say that other volumes of the group still use a missing
   disk and were not touched.
   If the log cannot be made again, `lvconvert` fails **after** the volume was already
   repaired. Do not report that as "failed": look at the state after the command, not
   only at its status.

## To find out, by measuring

Each with the command and the output, in the report.

1. **lvm reading a held volume.** While a mirror holds, somebody runs `lvs` or `pvs`. Does
   lvm open and read logical volumes when it looks for disks? (`filter_netbsd.c`: is
   the major of dm accepted?) The reads of a region that may differ are held too, if the
   first leg is the dead one. If `lvs` then sleeps with the lock of the group, the
   daemon waits for ever for that lock, and nobody lets the writes go. Try it with a
   filter that lets `/dev/mapper` through, writes on the first sectors, leg 0 dead.
   If it happens: stop, report, propose.
2. Another lvm command that holds the lock for a while when the disk dies: the repair
   must come after it, not get lost.
3. Time from the failure to the writes going on.
4. Stack used by a repair in the thread (1 MB now), and whether memory or descriptors
   of the daemon grow with 20 repairs.
5. Is the volume watched again after the repair, when it is still a mirror? Is it let go
   when it is not?

## Tests

New `tests/dm-mirror/t_repair.sh`, lane `lvm`, with the real plugin and its own pid file
and fifos, in the style of `t_daemon.sh` (share what both need, do not copy it). In every
case a program reads and writes all the time, and its report must say **0 errors**;
then contents are checked (`io_right`, `copies_right`), the layout (`vg_is`), and the
table of the kernel. No lvm command is run by the test between the failure and the check.

| Case | Must show |
| --- | --- |
| `first_leg` | leg 0 dies: held, then goes on; `lv0=1`; linear; no longer watched; the log lines |
| `second_leg` | the same for leg 1 |
| `log_moves` | the disk of the log dies, a spare is there: still two copies, log on the spare, watched |
| `log_has_no_place` | no spare: still two copies and a log in memory; writes go on; the log says so |
| `three_legs` | one of three dies, then, after the repair, another: both are taken out |
| `leg_and_log` | one disk with a leg and the log dies |
| `only_that_volume` | **two volumes on the same disks**, only `lv0` is written: `lv0` loses the copy; `lv1` stays mirrored, its table is the same, its copies are equal, the dead disk stays in the group. Then `lv1` is written: it is repaired as well, and now the disk leaves the group |
| `only_complete_copy` | leg 0 dies during the first copy: nothing is taken out, writes stay held, the log says why |
| `unfinished_copy_dies` | leg 1 dies during the first copy: `lv0=0`, all data right |
| `log_dies_while_copying` | see change 4; in the end no unfinished copy counts as complete |
| `not_watched` | `activation/monitoring = 0`: no daemon, writes are held; `lvconvert --repair` by hand lets them go |
| `survives_restart` | after a repair, `machine_off`/`machine_on`: volume and data are right |

Each case has to be able to fail. Show at least: a daemon whose plugin does nothing; the
check of change 4 taken out (`only_complete_copy` must fail, **and say what it did to
the data**); a plugin that runs `vgreduce --removemissing --force`
(`only_that_volume` must fail); version 1.0.0 (a case must see that nothing was held).

Changed by this part, since writes are held now:

- `t_daemon`: `hears_a_dead_log` required a write error. Now no error, and the write is
  held until the table changes. Look at the other cases in the same way.
- `t_replace`: by hand and not watched. After `pull`, "goes on" becomes "is held until
  `vgreduce`, then goes on with 0 errors".
- `t_stale`: a disk that was away cannot have missed an acknowledged write any more, so
  how the test gets an old copy has to change. Do not delete a case because of it; if one
  has lost its sense, leave it, and say so in the report.

Every changed expectation is listed in the report with its reason. The others of the lvm
lane are not watched (`activation/monitoring = 0` in `lvmenv.sh`), unless they ask for
it.

Run: `t_repair` three times; `t_daemon`, `t_replace`, `t_stale`, `t_lvconvert`,
`t_lifecycle`, `t_boot` once; `t_event` and `t_hold` in the kernel once; `selftest`.
Known failures: `t_lvconvert` `drop_source_too_early`. Compare any other failure with the
build of before, and say which defects are old. Not the whole suite, and not
`mutants.sh` as a whole: it takes its whole list even with `ONLY_MISTAKES`.

## Report

`/root/dm/step5b/REPORT.md` and your last message, short: files; the five changes; the
five measurements; each test with its numbers; the deliberate faults; expectations that
were changed; what was not verified; anything odd. No claim without the command that
shows it. Do not end your turn while your own work still runs on a machine.
