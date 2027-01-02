# Step 4, part 3: hold the writes when a copy fails

Instructions for the programmer (Sonnet). Status: draft, waiting for the user's
approval. Part 2 is commit b5976ab on `mirror-linux-bitmap`; work on top of it. The
rules "Programmer: how to work" in `dm-step4-part1-events.md` apply unchanged.

## Goal

With `block_on_error` in the table, **a write is acknowledged only when all legs of
the table have it**. If one leg fails, whichever it is, writes are held until there is
another table. So:

- whatever leg is taken out, each of the others has all that was acknowledged
  (once the first copy was complete);
- if the power fails before that and the dead disk comes back, the first leg, which
  then counts, has missed nothing either.

Today the first leg is given up and writes are acknowledged on the second one only.
The log cannot say so, and when the first disk is back its old data is taken.

**Without the word** (pvmove, old tables) nothing is held. But a write that the first
leg did not take fails then, always, instead of being acknowledged and lost later.

**Not in this part: the version number of the target stays 1.0.0.** That number is
what makes lvm ask for `block_on_error`. It is raised in step 5, together with the
daemon. Otherwise a dead disk would stop every mirrored volume until somebody types a
command.

## Verified in the code

- `mirror_needs_first()` is false with a disk log once all was copied. That is the
  defect.
- `mirror_write_finish()` does not clear `insync` with a complete core log. So a write
  that failed on the first leg can be read from the second one, and is gone after the
  next load. This is how `first_copy_dies_log_in_memory` fails today.
- libdm writes the word among the log arguments ("11.1" sorts before "2.6.22"), which
  is where our target takes it.
- Requests are handed back as in part 2, `dm_io_do_again()`; it works for reads too.
  A failed leg stays failed until a new table is loaded, also over a suspend and
  resume of the same one.

## Changes: `sys/dev/dm/dm_target_mirror.c` only

Say "blocking" for `mc->block && mc->failed != 0`, under `mtx`.

1. **The first leg always counts.** Remove `mirror_needs_first()`. `mirror_source()` is
   leg 0, or -1 if it has failed.
2. `mirror_write_start()`: if blocking, `mirror_block()` at once, before the other
   checks; nothing is issued. Mind that `mirror_block()` takes `mtx` itself.
3. `mirror_write_done()`, on an error:
   - with the word: `mirror_fail_leg()`, whichever leg it is;
   - without: leg 0 is `source_error` as now (message, not marked as failed), another
     leg fails as now.
4. `mirror_write_finish()`:
   - with the word: if not every leg of the table has it, mark its regions as **torn**
     (new bitmap `torn`, allocated like `recent`, never cleared) and, after `busy` was
     counted down and `mtx` released, `mirror_block()` the request instead of
     completing it. Do not touch `insync`.
   - without: as now, but after `source_error` always clear `insync`, also with a core
     log. Correct the comment.
5. `mirror_read_issue()`. Legs may differ in a torn region, and in one that has a write
   in flight while the first leg has failed: what is read from another leg could be
   gone later. So, with the word, if any region of the read is torn, or leg 0 has
   failed and a region is `busy`:
   - read it from leg 0 if that has neither failed nor been tried;
   - otherwise hold the read, with `mirror_block()`. Never EIO.
   All other reads as now.
6. `mirror_can_copy()`: false while blocking. `mirror_copy_next()`: if it is blocking
   after the copy, do not set `insync` for this run. Writes that waited for the copy
   then get to `mirror_write_start()` and are held there.
7. `dm_target_mirror_info()`: with the word, do not subtract one from the number of
   regions when a leg has failed. Then the state tells what may be taken out:

   | Regions | Health | Meaning |
   |---|---|---|
   | N/N | `DA` or `AD` | the other leg has everything |
   | N/N | `DD` | no leg may go; the table has to be loaded again when the disks are back |
   | k/N | `AD` | only the second leg may go |
   | k/N | `DA` | nothing may go: the second leg is not complete |

   Without the word as now, because of pvmove. Put this table in a comment.
8. The comment at the head of the file: what is held and why. Remove the XXX about
   failed legs, and say that a log without the word has the same rule, with an error
   instead of waiting.

Leave alone: the log disk (part 2), marks are kept while a leg has failed, the order
in suspend and resume.

Known limits, to be written down, not solved:
- A cache flush is an ioctl and cannot be held; with a dead leg it returns the error.
- A read error on a working first leg, in a region with a write in flight that then
  fails on the first leg too, and then a power failure.

If a request could hang, be lost or be completed twice and this does not cover it:
stop and report.

## Tests

### A stand-in for the daemon: `tests/dm-mirror/repair.sh`

A small program of the tests, started in the background like in `waiter_repairs`. It
knows a volume and its table. In a loop: note the number of the last event, read the
state, act, wait for the next event.

- It acts only on what the table above allows: takes out the legs that are `D`, and the
  log if that is `D` (then `core`; one leg left is a linear volume).
- If nothing may go, it changes nothing, and says so on its output.
- It writes the table that is in use now to a file, as lvm would into the group.

It must see a second failure that comes while it repairs the first one.

### `t_fail.sh`

With `BLOCK=y` and `repair.sh` running. **What the cases promise stays**: the program
that uses the volume gets no error, and nothing acknowledged is lost. What changes is
only what the format cannot have:

- After a repair the volume is made again from the repaired table, as lvm would do it,
  not from the old one.
- `health` is that of the new table. That the right leg was reported as dead is checked
  in the output of `repair.sh`.
- A disk that comes back is added as a new copy, and copied in full; then both legs are
  right. It must be shown that it was old before (`copy_is_old` does it for lvm).
- If nothing may go (`both_copies_die`, `all_disks_die`,
  `source_dies_during_the_first_copy`): the writes wait, the disks come back, the same
  table is loaded again by the test, and everything goes on.
- `*_then_the_power` and `first_copy_dies_before_it_is_recorded`: **without**
  `repair.sh`, and made again from the old table. That is the proof of holding.
- `bad_sector_after_a_crash`: the log cannot say that the legs were equal once, so the
  other leg may not be used for a region that is marked. New promise: that sector
  gives an error or right data, never wrong data; all others are right; after the
  disk has recovered all is right.

Any other promise that would have to change: stop and report.

Let `t_fail` run in the rump lane too, with `under.sh`, as far as the disks allow it.
Name the cases that cannot, in the test.

### `t_hold.sh`, new cases

| Case | What has to be shown |
|---|---|
| `first_copy_dies` | writes stop, none fails; nothing changes in 3 s; `DA A`, N/N; a reader of other sectors goes on; linear on the second leg releases all |
| `second_copy_dies` | the same for `AD A` and the first leg |
| `old_table_again` | first leg dead while in use, held, disk back, the **same** table loaded: all acknowledged data is there, legs equal. The heart of this part |
| `old_disk_after_power` | the same, with the power failing instead |
| `torn_read` | one write while the first leg is dead: the second leg has it. A read of it waits, one of other sectors does not. The table without the first leg: write and read end, new data |
| `torn_then_power` | the same, but power off, disk back, old table: whoever was waiting for the read got nothing, and all later reads agree |
| `copy_is_held` | the new leg dies during the first copy: `AD`, k/N, held; linear on the first leg releases |
| `both_die` | `DD`, writes wait; disks back, same table: all goes on, no write failed |
| `three_legs` | the first of three dies: the other two stay, equal, no full copy needed if the log is kept |
| `first_copy_without_the_word` | core and disk log: the write gets EIO; after the disk is back, what was read before is still there |

### `fakedm.c` and `mutants.sh`

`fakedm` keeps a record of its own about failed legs, which no real log has. Remove it;
it holds as described here. Mistakes that only made sense with the record go
(`forgets_failed`, `acks_unrecorded`, `not_recorded`), others take their places so that
every case of `t_fail` and `t_hold` still has one that it finds. New ones, at least:
`acks_on_one_leg`, `holds_first_only`, `holds_second_only`, `reads_torn`,
`torn_read_fails`, `copies_while_held`, `looks_complete` (N/N too early),
`looks_incomplete` (N-1), `fails_without_need` (EIO with the word),
`acks_first_dead` (without the word).

README: G5 now reads "One dead disk gives no error: writes wait until the mirror is
repaired, reads go on". Correct the paragraphs about decisions, `t_fail` and
`repair.sh`. `selftest.sh` and the lists as always.

## Order, and the quick check

1. The driver; `t_hold.rump` with the old cases still 13 of 13, `t_event.rump` 11 of 11.
2. `old_table_again` and `torn_read` in rump.
3. The other cases of `t_hold`.
4. `repair.sh`, `t_fail` in rump.
5. `fakedm`, the mistakes, `selftest.sh`.

Stop after a step that does not work. Run independent tests at the same time, in
separate work directories. Not the kernel lane, not the long tests.

Report, 30 lines at most. Also: every place that completes, holds or hands back a
request, and why only once; every promise of a test that is not what it was before.

## Long tests (reviewer's script)

| Machine | At the same time |
|---|---|
| second | in this order `t_hold`, `t_fail`, `t_refusing`, `t_event`, `t_suspend`, `t_crash` in the kernel, then `t_plain`; beside them `t_hold.rump` three times |
| first | `t_mirror.rump`, `t_crash.rump` and all of `mutants.sh` |

Expected: everything passes, but for the two old defects (`t_suspend`
`bad_table_after_good`, `t_plain` `in_use`). `t_crash` and `t_refusing` are compared with
their results after step 3.

**Trial of the reviewer, not committed:** a module with the version 1.1.0 on the
second machine. A mirror made by lvm, in use; each of the disks dies in turn; writes
wait; `vgreduce --removemissing --force` typed by hand has to end, and the writes go on.
It shows early whether lvm can work while it is held, before the daemon is written.

## What the reviewer looks at

- is there any path that acknowledges a write which a leg has missed;
- is there any path that reads a torn region from a leg other than the first;
- `mirror_block()` and `mtx`, `busy` counted down before the request is given away;
- the copy and a leg that fails in the middle of it;
- the promises of `t_fail`, case by case, against the version of today.

Then the user is asked before anything is committed.
