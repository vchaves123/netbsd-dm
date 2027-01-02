# Handover

State of 2027-01-02. Written so that somebody else, or another chat, can go on
without the conversation in which this was made. Facts that were only read in the
code, or only suspected, are marked as such.

## Where we are

Goal: `lvm` mirrors and `pvmove` that can be trusted on NetBSD 11.1. Branch
`mirror-linux-bitmap`; `master` is the older driver and gets steps 3 to 5 together.

| Step | What | State |
| --- | --- | --- |
| 1 | Correct the tests, run everything | done |
| 2 | Look at the bitmap format on a real Linux, as a black box | done |
| 3 | Driver: bitmap on disk in the format of LVM2 on Linux | done |
| 4 | Driver: hold writes and give notice when a disk fails | done (1d4dd65) |
| **5** | **`dmeventd` has lvm take the dead disk out** | **part 2 of 5** |
| 6 | lvm: a complete mirror with only two disks | to do |
| 7 | The defects that remain | to do |
| 8 | Copy in pieces of 64 KB | to do |
| 9 | Mark the bitmap without waiting for the copy | to do |
| 10 | The copy yields to programs, with a minimum and a maximum pace | to do |
| 11 | Run everything again, compare the speed | to do |

Step 5:

1. Build `dmeventd`, hear the events: done and reviewed (2076239).
2. A dead disk is taken out by itself: **programmed, NOT reviewed, tests not all
   right**. 32bb020 has the unmodified originals, 9b245ba and the commit that adds
   this file have the work.
3. A disk that still answers (bad sector, turned read-only): take the copy out of
   only that volume, and log it. Needs a patch of ours in the plugin.
4. Hard cases, see below.
5. Exchange with Linux, the complete run, then steps 3 to 5 go to `master`.

## What to do next

1. Review part 2 against `step5-part2-repair.md`. The programmer wrote it, the
   reviewer has not read it with care yet. Look at:
   - `dmeventd_mirror.c`: `_handle_failure()`, `_leg_answers()` (reads the start of
     every piece of leg 0 during the first copy), `_read_state()`;
   - `libdevmapper-event.c`: only a registration starts the daemon now;
   - `activation/monitoring` in `lvmcmdline.c`, `lvchange.c`, `vgchange.c`;
   - every expectation that was changed in an old test (list below);
   - the memory of the daemon, and `lvs` with `types = [ "dm", 1 ]` (both below): real
     problems of the program that are not fixed.
2. Settle the failures below: is the test wrong, or the program?
3. Run what is missing, then commit, with the yes of the owner.
4. Parts 3, 4 and 5, one at a time.

## Results of part 2

Good, on the kernel driver:

| Test | Result |
| --- | --- |
| `t_repair` | 12 of 12, 223 checks, 3 clean runs |
| `t_daemon` | 10 of 10, 67 checks |
| `t_event` | 13 of 13 |
| `t_hold` | 23 of 23 |
| `t_replace` | 5 of 5, after the test was changed for the log disk |
| `selftest` | **No clean full run with the final files.** At 2076239 all 443 pass. One run with part 2 had 2 wrong: one was a line in `t_repair.sh`, fixed; the other is "a piece of a copy that is old" (sector 1440 reported, 1280 expected), cause unknown. To be repeated |

Failures that are open:

| Case | What was seen | What is known |
| --- | --- | --- |
| `t_stale`, all 8 | expects writes to go on with a dead disk; now they are held, so it waits in vain | The test has to get its old copy in another way. Two attempts that loaded a table without `block_on_error` ended in write errors, also with the target at 1.0.0, and the file was put back as it was at 2076239. Without the word, a write that the first leg does not take fails, and here the first leg is the dead one. So the programmer thinks that the test has lost its sense. Idea of the reviewer, not tried: let leg 1 die. The cases after the first do not run, as it leaves held writes behind |
| `t_boot disk_is_back` | writes on lv0 do not begin after `vgchange -a y --partial` | The writes are held, since the disk is missing. A table without `block_on_error` gave write errors, also with 1.0.0. What the case should expect now is open. Important: a disk that comes back has to work, if need be after a command by hand |
| `t_lifecycle extend`, `t_stale larger` | `lvextend` of a mirror: reload fails with errno 22 | The same with 1.0.0, and known since step 1. Suspected, not confirmed: `leg->offset + mc->length > numblks` in `dm_target_mirror.c` uses an old, cached size of the leg. Step 7 |
| `t_lvconvert drop_source_too_early` | `lvconvert -m0` on the source is accepted during the first copy, and **data is lost** | Old defect, the same with 1.0.0 and with the driver of before. Step 7. Until then: never drop the source during the first copy |
| `t_lvconvert drop_any_too_early`, `drop_new_copy_early` | once "log header not written", `/dev/dmtest/rlv0_mlog` not found | Both passed when repeated, with 1.1.0 and 1.0.0. Suspected: timing. Not analysed |

Once a case leaves a held mirror behind, every later test fails with "modunload: dm:
Device busy". That says nothing about the later tests: run `scripts/clean.sh`, and
the later ones again.

Measured (by the programmer, on the second machine):

- **`lvs` can block the repair.** With the default filter, also one that accepts
  `/dev/mapper`, `lvs` ends and the repair works: lvm refuses dm devices ("Unrecognised
  LVM device type 194"). With `devices { types = [ "dm", 1 ] }` in `lvm.conf`, `lvs`
  hangs with the lock of the group, and `lvconvert --repair` hangs as well; only
  `dmsetup resume` of the suspended images got out. **Not fixed.** Idea: the plugin
  gives a `--config` that leaves `/dev/mapper` out.
- Another `lvm` command that waits for an answer (`y/n`) holds the lock of the group,
  and the repair waits for it. It was done 8 s after the answer, the longest write
  took 36 s, 0 errors. The other command, `lvremove`, then failed with "metadata is
  inconsistent".
- Longest wait of a program: 1.7 s for leg 0, leg 1 and the log; 2.4 s at most over 20
  repairs. In `t_repair` it is longer, as the test makes pauses on purpose, but
  `log_moves` had 12.7 s, and 17.3 s once. Not looked at.
- **Memory of the daemon: 24 MB to 406 MB in 20 repairs**, about 19 MB each (resident).
  Threads (2) and descriptors (10) stay. **Not fixed.** `vgs --config ...` in the library
  grows about 9.4 MB each time, `vgs` without `--config` does not, and the command of
  the plugin has `--config`. Suspected: a leak in `refresh_toolcontext()`, which runs
  twice for such a command. See `scripts/leak.c`.
- Stack: 258 KB for an lvm command in a thread, of 1 MB. The frames of the plugin
  itself were not measured.
- After a repair the volume is watched if it is still a mirror, and let go if not.
- The log disk dies during the first copy and there is no spare: the table becomes
  `mirror core 2 1024 block_on_error`, without `nosync`, and the copy goes on to the
  end. So an unfinished copy was not taken for a complete one.

Deliberate faults:

- Plugin that does nothing: 11 of 12 cases fail; `not_watched` needs no plugin.
- Without the check for the only complete copy: `only_complete_copy` fails, and the
  harm was shown. The volume became linear on the unfinished leg, and a read at 900 MiB
  gave other data **without an error**. With the check, the writes are held.
  `lvconvert --repair` **by hand has no such check**.
- `vgreduce --removemissing --force`: `only_that_volume` fails.
- Target at 1.0.0: `first_leg` fails, no `block_on_error` in the table.

Expectations changed in old tests, all because writes are held now:

- `t_replace`: after a disk is pulled, "goes on" is now "is held until `vgreduce`,
  then goes on with 0 errors". For the log disk, more messages of lvm are allowed.
- `t_daemon`: the plugin of the test repairs nothing, so the test repairs by hand;
  `hears_again` loads the same table again to have the second disk noticed.
- `t_boot`: a volume started with `--partial` is repaired by hand before it is
  written.
- `daemon.sh`: a failed case loads an `error` table, so that held writes end.
- The lvm tests are not watched (`activation/monitoring = 0` in `lvmenv.sh`) unless
  they ask for it.

Look at these with suspicion: a changed test must still be able to fail.

Not done in part 2: installing and the sets of the distribution; `rc.d` at boot; the
policy `allocate` for legs; the daemon after a start with `--partial`; `t_daemon` with
`DRY=1` still fails 5 cases (10 at 2076239). One change went beyond the instructions:
in `libdevmapper-event.c` a question no longer starts the daemon, only a registration.

## How it works

- `lvm` asks for the word `block_on_error` in the table if the target says 1.1 or
  later; never for `pvmove`. With it, a write is acknowledged only when **all** legs
  have it. If a leg or the log fails, the driver holds writes without a time limit,
  and wakes who waits in the `waitevent` ioctl.
- Status `n/n ... AD`: the other leg is complete, the dead one may go. `k/n` with leg
  0 dead: nothing may be taken out, leg 0 is the only complete copy. `k/n` with a
  later leg dead: that leg may go.
- A new table does the held writes again on that table (`dm` deferred queue). A
  suspend does not wait for them.
- A thread of `dmeventd` per volume waits for events and calls the mirror plugin. It
  runs `lvconvert --repair --use-policies vg/lv` inside the process, then
  `vgreduce --removemissing vg` without `--force`, which takes the disk out of the
  group only if no other volume needs it.
- Policies: a dead leg is removed, a dead log is made again on another disk, or in
  memory if there is none. If the log cannot be made again, `lvconvert` fails
  **after** it has repaired the volume.
- Bitmap on disk: bytes 0-3 magic 0x4D695272, 4-7 version 2, 8-15 number of regions,
  from byte 1024 one bit per region, lowest first, 1 = equal; little endian. It has
  no room for which leg has failed: that is why steps 3, 4 and 5 belong together.
  Samples of a real Linux: `tests/dm-mirror/linux-bitmaps`.
- A limit of that format: after a loss of power, an unreadable sector of the first
  disk in a marked region gives a read error, even if the other copy has it.

## For parts 3 and 4

Part 3. `lvconvert --repair` of this lvm only takes out disks that are missing. A
disk that still answers gives "The mirror is consistent, nothing to repair". Decided:
the plugin finds the failed leg in the status (`_mimage_N`), finds its disk, and
runs `lvconvert -m-1 vg/lv <disk>`. Only the volume that gave notice is touched,
and the log says what was done, so that the administrator decides about the disk.
Test: a disk that only refuses writes.

Part 4:

- Leg 0 fails during the first copy but still answers. Proposal, **not decided**: give
  up the new copy and go back to a plain volume on leg 0.
- A second disk is dead and nobody has noticed: the first is taken out, and the dead
  one stays.
- Both legs fail and come back (`DD`): somebody has to load the same table again.
- The daemon is away when the disk fails: a thread starts with event 0, so it should
  hear of it when it is back.
- `lvrename` wakes the waiter with ENXIO, and the daemon lets go of the volume. Is it
  watched again?
- `lvconvert -m2` and its temporary layer.
- A cache flush with a dead leg returns an error.

Part 5: a mirror of NetBSD opened on Linux, and the other way round (type `mirror`,
not `raid1`), also after a crash in mid-write, without a full copy. The disks are
files, so copying them is enough. The Linux machine needs the word of the owner.

## Later steps

**6, two disks.** lvm wants a third disk for the log (`lib/metadata/lv_manip.c`, came
with the import). Accept by default the log on one of the two, the new one. It needs
one free extent there.

**7, known defects:**

- `lvconvert -m0` on the source during the first copy loses data (above).
- `pvmove` freezes for good if the disk has two or more volumes in use: lvm suspends
  the first volume together with `pvmove0`, then waits for the second one. Reproduced.
  By hand: `dmsetup resume <vg>-pvmove0`. Fix: suspend all volumes above first.
- `lvextend` of a mirror: EINVAL (above).
- `t_suspend bad_table_after_good`: a refused table after a good one empties the
  volume; `DM_INACTIVE_PRESENT_FLAG` stays set in `dm_table_load_ioctl`.
- `t_plain in_use`: a refused removal takes the node in `/dev/mapper` away.
- A sector that cannot be read stops the copy, and `pvmove` waits in silence.
- Two ioctls at the same time on one volume.

Two patches for lvm itself, for the owner to look at and send; not urgent, one commit
each, with a test. Never send anything to NetBSD oneself.

- `tools/polldaemon.c`, `_become_daemon()` closes 0, 1 and 2 without opening
  `/dev/null`: the next disk gets descriptor 2, and messages are written **to the
  disk**. Way around: no `-b`.
- `libdm/libdm-deptree.c`, `_deactivate_node()`: `rm_dev_node()` even if the removal
  failed.

**8 to 10, the copy.** Today one thread copies windows of 4 MB, holds the writes to
the whole window, and marks the log as well, so any write to an unmarked region
waits. Measured: a program is 4 times slower during the copy, with pauses of 6 to
10 s. Plan: 8 to 16 slots of 64 KB, asynchronous; a write waits only for a slot that
it overlaps; a region counts as equal once all its pieces are; a write that fails on
the source meanwhile makes the region start again; few slots while programs use the
volume, all when it is idle, never none. One request at a time is no solution: 20 GB
took 41 minutes. Good to read: FreeBSD `g_mirror.c` (BSD licence), RAIDframe. First a
test that fails on a long pause.

## Requirements of the owner

1. Mirror a normal volume and undo it, choosing which copy goes, while it is used.
2. `pvmove` while it is used.
3. Two disks are enough.
4. What is on disk is the standard format of LVM2. Nothing invented.
5. When a disk fails the driver holds writes and gives notice; a daemon has lvm take
   the disk out. Only the volume that gave notice is touched. Everything is logged.
6. Never take out the only complete copy.
7. A disk that comes back is copied in full.
8. Starting the machine with a dead disk stays manual. Booting from LVM is out of
   scope.
9. Copy in pieces of 64 KB. 10. Mark the bitmap without waiting. 11. Min/max pace.
12. Every change has its test, and a PASS has to be solid.
13. Internal project, the driver is not proposed to NetBSD.

## Rules

- The chat with the owner is in simple, short Portuguese; code, comments, docs and
  commits are in English. Say "bitmap" to the owner, not "log".
- Work of several steps: a short numbered list first, wait for the yes, then one step
  at a time. Ask before writing instructions, before the programming, and before each
  commit and push.
- To save credit: the strongest model writes instructions and reviews, a cheaper one
  (Sonnet) programs, builds and tests. Only tests that belong to the change; the
  complete run once, at the end of step 5. The files `step*-part*.md` are the
  instructions that were given; the rules in them still hold.
- Never weaken a test. Two attempts per problem, then stop and report.
- No GPL code in `sys/`. **Never read the Linux kernel source**; manuals, and the
  user-space lvm in the NetBSD tree, are fine.
- Import the unmodified NetBSD file in a commit of its own before changing it.
- This repository is public: no names of companies, machines, people or addresses.
- Tables of progress carry the time.

## Machines and building

Two NetBSD 11.1 amd64 machines; addresses are not in this repository.

- **First machine: build only.** A volume of other work is mounted there, so never
  load or unload the `dm` module. Full sources in `/usr/src`. Work in
  `/root/dm/step5b` (`src`, `orig`, `mut`), objects in `/root/dm/obj5b`.
- **Second machine: tests.** Only in `/dmtest`. `/dmtest/step5b` has `src`, `tests`,
  `final` (the logs), `mut` (faulty modules and plugins), `run`; objects in
  `/dmtest/obj5b`. Needs `PATH=/sbin:/usr/sbin:/bin:/usr/bin`. `obj5` is part 1.
- Nothing is installed in system directories. The daemon and its fifos are in the
  objects and in `run`. **Do not read the fifos in `run`**, for example with
  `tail run/*`: that takes messages away from the daemon.
- After copying files, compare `cksum` on both sides.
- Long commands in the background; never two tests of the kernel or lvm lane at once.

`scripts/` has what was used, with the paths of those machines:

| Script | For |
| --- | --- |
| `build.sh dme` | build with the paths for the tests (first machine) |
| `mut.sh` | the faulty plugins, and the module that says 1.0.0 |
| `probe.sh t_x.sh [ONLY=case]` | run one test (second machine, in `tests`) |
| `all.sh`, `RUNS="..."` | a list of tests, logs in `final` |
| `clean.sh` | take down what a failed case has left |
| `faults.sh` | the deliberate faults |
| `stack.sh`, `leak.sh`, `leak.c` | stack and memory of a repair |

To build elsewhere, see the top README. What the tests mean and need is in
`tests/dm-mirror/README.md`. `mutants.sh` takes its whole list even with
`ONLY_MISTAKES`.
