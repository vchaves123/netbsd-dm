# Tests of mirrors, pvmove and lvconvert

These tests know what a mirror is for, not how the driver does it.  When one of
them fails, the driver, `lvm` or the test may be wrong, but a `PASS` has to mean
that everything was looked at.

## Running them

```sh
sh run.sh              # everything; needs root and some hours
sh run.sh t_fail.kernel t_pvmove    # only these
sh run.sh -r 5         # everything, five times: for defects that need bad luck
sh run.sh -n           # only show whether the plans of the tests add up
sh t_power.sh start    # by hand: the machine goes down
sh t_power.sh resume   # when it is back
```

They run what was built in the object directory, never what is installed, and
refuse to start if a source file has changed since then.  They need a NetBSD
machine that nobody else uses, with `vnd0` to `vnd3` and all `ccd` free: the `dm`
module is loaded again, and the volume group `dmtest` comes and goes.  About 17 GB
are used in `/var/tmp/dm-mirror`, where the logs are as well; set `WORK` for another
place.

### At the same time

`run.sh` runs two tests at a time: one with the driver in a rump server and one
with the driver in the kernel.  Each test has a directory of its own, with its
disks and all that it says, so nothing gets mixed up.  Locks see to the rest:

| | Together? |
| --- | --- |
| tests in a rump server, `selftest.sh`, tests with `-n` or `DRY=1` | any number |
| tests in the kernel, and all that use `lvm` | one per machine: they load the driver again, use the same `vnd` and `ccd` disks and look at every message of the kernel |
| the same test twice, `run.sh` twice, `mutants.sh` twice | not with the same `WORK` |

What cannot run now says so and fails, after five seconds.  To save more time, take
several machines and give each of them some of the names.  On a busy machine a
test may fail because something took too long, or came too late to be seen: run it
again on its own.

`run.sh` begins with `selftest.sh` and `mutants.sh`, which take about 25 minutes
on four processors, but not again as long as the tests and the kernel stay the
same.

### What was tested

A verdict is about the sources whose checksums are in `run/sources` there.  In the
repository, this shows the files that are not the same:

```sh
git ls-files sys external | xargs cksum | grep -vxFf sources
```

One `PASS` may be luck.  With `-r` a test passes only if it does so in every round;
the log of each round stays in `run`, and the files of those that failed are in
`run/kept`.

## What has to be true

| | Guarantee | Shown by |
| --- | --- | --- |
| G1 | No acknowledged write is lost. | all of them |
| G2 | A write that was cut off, or failed, is there or not; once somebody has read one of the two, it stays. | `t_crash` `t_fail` `t_lvm_crash` |
| G3 | Nothing outside of the volume is touched. | `t_mirror` `t_size` |
| G4 | Copies that are said to be equal are equal, and right. | `t_mirror` `t_crash` `t_lvconvert` |
| G5 | One dead disk gives no error: writes wait until the mirror is repaired, reads go on, and the kernel says so. | `t_fail` `t_hold` `t_replace` |
| G6 | If all disks are away for a moment, nothing is lost. | `t_fail` |
| G7 | A volume can be used while it is copied, moved or converted. | `t_mirror` `t_pvmove` `t_lvconvert` |
| G8 | A crash at any moment is harmless. | `t_crash` `t_lvm_crash` `t_power` |
| G9 | The machine starts without one of the disks, and mirrored volumes do after a command by hand. | `t_boot` |
| G10 | The copy on a new disk is as good as the one it replaces. | `t_replace` |
| G11 | A command tells the truth, comes to an end, and changes nothing if it refuses. | all with `lvm` |
| G12 | No command removes the only complete copy. | `t_lvconvert` `t_stale` |
| G13 | What was interrupted can be continued or given up. | `t_pvmove` `t_lvconvert` `t_lvm_crash` |
| G14 | Nothing is left behind. | all of them |
| G15 | Volumes without a mirror work as before. | `t_suspend` `t_plain` |
| G16 | A sector that cannot be read is taken from the other copy.  If there is none, only that sector is lost, and `pvmove` says that it cannot go on. | `t_fail` `t_refusing` `t_pvmove` |
| G17 | The bitmap on the disk is the one of LVM2 on Linux. | `t_bitmap` |
| G18 | Who waits for an event of a volume, such as a disk that fails or a copy that stops, is woken, and then sees it. | `t_event` |
| G19 | What a target holds back is done again on the table that is used next: a suspend does not wait for it, and it is neither lost nor failed. | `t_hold` |
| G20 | A dead disk of a mirror in use is taken out of each volume without a command; the only complete copy is not taken out, and the log of the system says what was done. | `t_repair` |

Some of this is a decision, and others are possible:

- If a disk is missing when the machine starts, the mirrored volumes wait for
  somebody to start them with `vgchange -a y --partial`.  Booting from a mirrored
  volume is not a matter of these tests.
- The volume goes on when the disk with the log dies, once the log is taken out.
  Then nobody can know which writes a crash has cut off, so in that case the
  copies may differ there; all that was acknowledged is on both of them.
- No log can say which legs have failed, so the first copy is the source of the
  next one.  With `block_on_error` in the table no write is acknowledged that a
  leg has missed: writes wait until there is another table, and reads of what
  may differ come from the first leg, or wait.  Without the word (`pvmove`, older
  tables) a write that the first copy did not take fails.
- A command may refuse to work on a volume with a dead disk, or while a copy is
  being made, but not harm the data.

`t_fail` asks for `block_on_error` and has `repair.sh` running, which stands for
the daemon: it waits for the events of a volume, takes out the dead legs and a
dead log where the state allows it, and writes down the table in use.  After a
repair the volume is made again from that table, and a disk that is back is added
as a new copy.  Where nothing may be taken out, the test loads the same table
again once the disks are back.  Only `bad_sector_on_the_source` is without the word.

## Why a PASS can be trusted

`check.sh` starts from the opposite: a case has failed unless it reaches its end
with exactly the checks it had planned, no command said anything that was not
expected, the kernel neither, all data was compared after the last write, and
nothing is left on the machine.  A command that is refused has to be refused for
the expected reason, and a disk that is said to be gone, or old, is looked at to
make sure that it is.  `iocheck` writes sectors that can be told from
each other, keeps a model of what has to be where, outside of the volume, and
compares it with the volume and with every copy on its disk.

The tests are tested as well, and `run.sh` does nothing before that has worked:

- `selftest.sh` puts the parts they are made of in front of something wrong, such
  as a command that hangs, a sector that is stale, a check that was not made, or
  a driver that was built from other sources.
- `mutants.sh` runs `t_suspend`, `t_mirror`, `t_bitmap`, `t_crash`, `t_size`,
  `t_fail`, `t_refusing`, `t_event` and `t_hold` with `fakedm`, a program that
  does what the driver has to do.
  They have to pass.  Then it makes one mistake after the other, and each time
  the right case has to fail, for the right reason.

Some mistakes show only for a moment, such as when a copy is made equal again
after a crash.  A test that comes too late for that has seen nothing, so it has to
prove that it was there in time, or it fails.  `t_crash` goes on for some more
rounds until it has seen enough, but not for ever.

`t_daemon` and `t_repair` run `dmeventd`, which a build with `LVM2_DMEVENTD=no`
does not have; with such a build they fail.  `t_repair` runs the mirror plugin of
`lvm`.  The other tests with `lvm` set `activation/monitoring` to 0, so that no
daemon changes what they look at.

The tests with `lvm` have no such counterpart: only their parts are tested, and
their plans.

## What they do not show

- Disks that lose what they have acknowledged when the power fails.  Here the
  disks are files, and `t_power` does not turn off the storage below.
- What only the assertions of the driver would notice, unless the module was built
  with `DIAGNOSTIC`; `run.sh` says so.  The rump kernel has them.
- How fast it is, and what happens when memory runs out.
- Other machines than amd64, other sector sizes than 512 bytes.

## Files

| | |
| --- | --- |
| `run.sh` | all tests, and the verdict |
| `check.sh` | plans, commands, kernel messages, verdicts |
| `io.sh` `iocheck.c` | reads and writes that are verified |
| `limit.c` | ends commands that hang |
| `dm.sh` | volumes made with `dmsetup` |
| `repair.sh` | takes the place of the daemon in `t_fail` |
| `h_events.c` | plugin of `dmeventd` that writes down what it is told, for `t_daemon` |
| `daemon.sh` | what `t_daemon` and `t_repair` share |
| `under.sh` | disks in a rump server that can fail and stall |
| `driver.sh` | finds, checks and loads what is tested |
| `rumpenv.sh` | the driver in a rump kernel, disks are files |
| `kernelenv.sh` | the driver in the kernel, on `vnd` disks that can fail |
| `lvmenv.sh` | the same with `lvm`, which finds each disk as a `ccd` of one part |
| `fakeenv.sh` `fakedm.c` | no driver, to test the tests |
| `selftest.sh` `mutants.sh` | the tests of the tests |
| `linux-bitmaps` | written by a real Linux |
| `io_loop.sh` | load on a file system, to be used by hand |
