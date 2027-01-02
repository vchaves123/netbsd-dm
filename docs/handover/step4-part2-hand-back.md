# Step 4, part 2: hand held writes back when the table changes

Instructions for the programmer (Sonnet). Status: draft, waiting for the user's
approval. Part 1 (events) is commit 7001ba9 on `mirror-linux-bitmap`; work on top
of it. The working rules of part 1 ("Programmer: how to work" in
`dm-step4-part1-events.md`) apply unchanged.

## Goal

A target may hold a write for as long as it likes. When the device is suspended,
or gets another table, held writes must neither hang that nor be lost: they go
back to the device and are done again on the table that is active afterwards.

Today `dm_io_suspend()` waits until nothing is in flight. A write held inside the
mirror counts as in flight, so the command that takes the dead disk out would wait
for the write, and the write for the command: for ever.

To have something real to hold, this part also brings the simplest case: **the log
device has failed, and the table says `block_on_error`**. Writes that need a new
mark are then held instead of failing with EIO. No write of this kind has reached
any leg, so nothing else has to be thought about.

Not in this part: what happens when a leg fails (part 3), and the version number of
the target, which is what makes lvm ask for `block_on_error` (part 3 too). So lvm
sees no difference yet; the tests write `block_on_error` into the table themselves.

## Background, as verified in the code

- `dm_io_submit()` clones the caller's request (`orig`) into `bp`, with a `struct
  dm_io` in `bp->b_private`, and gives each table entry a nested piece of `bp`.
  `nestiobuf_setup()` sets `nestbuf->b_private = bp`.
- A request may cross table entries. Then one piece can be held while another one
  is done. So the unit that is handed back is always the whole `orig`.
- Doing a write again is harmless: it was not acknowledged, its data is still there.
- `dmv->deferred` holds the `orig`s that came while the device was suspended;
  `dm_io_resume()` submits them again. Handed back requests go there too.

## Changes in the generic part (revised after the programmer's first look)

A request that is to be done again may be completed at any time: one of its pieces
can be on a stalled disk or held by another target, long after the suspend was
interrupted. So nobody waits for it. Whoever finds the device running again when
such a request comes back lets a worker submit it.

`dm.h`, `device-mapper.c`, `dm_table.c`:

1. `struct dm_io`: `bool again`, under `io_mtx`. `struct dm_dev`: a `struct work` and
   `bool work_queued`, under `io_mtx`.
2. `void dm_io_do_again(struct buf *nestbuf)`: called by a target, with no lock held,
   INSTEAD of completing a piece. Find `io` through the two `b_private`, set `again`
   under `io_mtx`, release it, then complete the piece with EIO.
3. `dm_io_done()`: if `io->again`, whatever the error, do not touch or complete
   `orig`. In ONE section under `io_mtx`: put it on `deferred`, `inflight--`,
   broadcast `io_cv` if that is 0, and if the device is not `suspended` and not
   `work_queued`, set `work_queued` and enqueue the work. Free `bp` and `io` as now.
4. One workqueue for the driver (`WQ_MPSAFE`, `PRI_BIO`, `IPL_NONE`), made when the
   driver starts and destroyed when it ends, on every error path too; also when dm is
   built into the kernel and in rump. Its function: under `io_mtx` clear
   `work_queued`, then while not `suspended` and `deferred` is not empty, take one,
   `inflight++`, release, `dm_io_submit()`, and so on.
5. New optional target routine `void (*hand_back)(dm_table_entry_t *, bool on)`, and
   `dm_table_hand_back(dm_table_head_t *, bool)`, which calls it for the active
   table, like `dm_table_suspend_targets()`.
   `on`: give back everything held now, and from now on whatever would be held.
   `off`: hold again.
6. `dm_io_suspend()`:
   - set `suspended` under `io_mtx`, release it;
   - `dm_table_hand_back(on)`, with no lock held;
   - wait for `inflight == 0` as now;
   - interrupted: `dm_table_hand_back(off)`, then `dm_io_resume()`, return the error.
7. `dm_io_resume()`: as now. Emptying `deferred` and `suspended = false` are already
   in one section, so a request comes back either before that and is taken by the
   loop, or after it and is left to the worker.
8. `dm_io_abort()` (the device goes away): set `suspended`, hand back (on), wait for
   `inflight == 0`, `workqueue_wait()` for the work of this device, and only then fail
   all of `deferred` with ENXIO. Today it fails `deferred` first; then a request
   handed back later would be left there.

Known limit, leave it and say so in a comment at `dm_io_suspend()`: two ioctls that
change the state of the same device at the same time. A resume by one process can
make the suspend of another wait for held writes until it is interrupted. That was
not safe before either, and lvm has a lock of its own for it.

Lock order: target lock, then `io_mtx`. Never call into a target, `biodone()` or a
strategy routine with `io_mtx` held.

## Changes in the mirror

1. `struct mirror_config`: `bool block` (the table says `block_on_error`),
   `bool handing_back`, `struct bufq_state *blocked`. State under `mtx`.
   KASSERT in destroy that `blocked` is empty, then free it.
2. Init: remember `block_on_error`. `dm_target_mirror_table()` prints it, where lvm
   puts it (after `sync`/`nosync`), and counts it in the number of arguments. What
   is printed must be accepted again and mean the same.
3. New `mirror_block(mc, bp)`: under `mtx`, if `handing_back` release and call
   `dm_io_do_again(bp)`; else put it on `blocked`.
4. `mirror_mark_and_issue()`: with the log failed, `mirror_block()` if `mc->block`,
   EIO otherwise, as today. Writes to regions that are marked already go on.
5. `dm_target_mirror_hand_back(table_en, on)`: under `mtx` set `handing_back`; if
   `on`, empty `blocked`: take one, release `mtx`, `dm_io_do_again()`, take `mtx` again.
6. `dm_target_mirror_resume()`: clear `handing_back`, before the early return for a
   running worker.
7. Nothing else changes. The worker still runs while `dm_io_suspend()` waits; it is
   stopped afterwards by `dm_target_mirror_suspend()`. Do not change that order.

If the same table is resumed without a change, the log is still failed, so the
writes come again and are held again. That is right.

If you find a case where a held or handed back write can hang, get lost, or be
completed twice, and this design does not cover it: stop and report.

## The test: `tests/dm-mirror/t_hold.sh`

Lanes rump, kernel and fake, as `t_event.sh`. Volumes with `block_on_error`; give
`mirror()` in `dm.sh` a way to ask for it that leaves other callers alone. To get
there: first copy done, then wait until no region is marked (as `log_dies` in
`t_event.sh` does), then the log disk fails while `io_start -j 32` is running.

| Case | What has to be shown |
|---|---|
| `log_dies` | no write fails; writes stop; `io_pending` is at least 1 and does not change in 3 s; the log is `D`; a reader of its own goes on and reads right data |
| `another_log` | table with a good log on another disk: within 20 s the writes go on, all data right, legs equal |
| `no_log` | the same with a `core` log |
| `one_leg_left` | the same with a plain linear volume on the first leg |
| `same_table` | suspend and resume without a new table, 20 times: no write is lost, fails or gets through; then a good table releases all |
| `crosses_targets` | the volume is mirror + linear, a write goes over the border while it is held; after the change both parts are right |
| `without_the_word` | no `block_on_error`: writes fail with EIO, as today |
| `table_is_told` | `table` prints `block_on_error`; what it prints can be loaded and holds writes again |
| `in_use_not_removed` | removal is refused while writes are held, and nothing is lost by trying |
| `waiter_repairs` | a shell waits with `wait`, and when woken puts in the table without the dead log: all goes on by itself. That is the daemon of step 5 in small |
| `power_cut` | the machine dies while writes are held: everything acknowledged is there. Rump and fake; in the kernel lane only if `power_off` can do it with held writes, otherwise say so in the test |
| `suspend_interrupted` | a leg is stalled (`disk_stalls`), suspend gets Ctrl-C, the leg goes on: the held writes are still held, none is lost, and a good table releases them. Kernel lane; in others if possible, otherwise say so |
| `comes_back_late` | mirror + linear; a write over the border is held by the mirror while the linear disk is stalled; suspend gets Ctrl-C and ends within 5 s; only then the disk goes on. The write is done again by the worker, is held again, and a good table releases it. Two such volumes, or one with two mirrors, if that is easy |

Every wait has a limit, and each case ends with `io_right` and, where there are two
legs, `legs_right`.

`fakedm.c`: hold and hand back in the same sense, and these mistakes, each with its
line in `mutants.sh`:
`held_blocks_suspend` (suspend waits for held writes),
`drops_held` (acknowledged at the change without being done),
`fails_held` (EIO at the change),
`redoes_on_old_table`, `redoes_only_the_piece` (crossing request),
`leaks_held` (a held write gets through on `same_table`),
`forgets_returned` (left on the queue after the resume),
`holds_reads`, `holds_unasked` (without the word),
`hides_block` (not printed by `table`).
All must be found. Add the test to `run.sh`, `mutants.sh`, `selftest.sh`, README.

## Quick check (programmer)

At the same time, in separate work directories, each under a few minutes:
`t_hold` fake and rump; the new mistakes; `t_suspend.rump`; `t_event.rump`;
`selftest.sh`; the list check of `mutants.sh`. Not the kernel lane.
Build as before (`/root/dm/step4/build.sh`), with `DIAGNOSTIC` assertions on if the
module Makefile has them already; do not add flags to it.

Work in this order, and stop after each step that does not work:
1. the generic part and the mirror, built, `t_suspend.rump` still passes;
2. `another_log` alone, in rump;
3. the other cases, then `fakedm` and its mistakes.

Report, 30 lines at most, as for part 1. Name every place that completes or queues
a request and say why it can happen only once.

## Long tests (reviewer's script, results listed by the script)

| Machine | At the same time |
|---|---|
| second | `t_hold.kernel`, then `t_suspend.kernel`, `t_event.kernel`, `t_fail.kernel`; beside them `t_hold.rump` five times |
| first | `t_mirror.rump`; beside it the mistakes of `t_suspend` in fake |

and then `t_plain` on the second machine. `t_suspend`, `t_mirror` and `t_event` must
pass completely, `t_fail` must keep its 11 of 24. `t_mirror` is here because it
changes tables all the time while there is I/O.

## What the reviewer looks at

- no request is completed twice, or never: every path of `dm_io_done`;
- `inflight`, `deferred` and `work_queued` change in one section; the worker and the
  removal;
- the lock order, and nothing called with `io_mtx` held;
- the interrupted suspend and the removal;
- the tests: would each of them fail if the write were dropped?

Then the user is asked before anything is committed.
