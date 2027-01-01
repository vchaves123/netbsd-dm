# Mirroring and pvmove for NetBSD 11.1 LVM

Patched parts of the NetBSD 11.1 sources, kept at their `/usr/src` paths.
The first commit of each imported file is the unmodified original.

## What works

- `lvm pvmove`, with the volume mounted and being written, including
  `pvmove --abort` and resuming after a power loss.
- `lvconvert -m1` / `-m2` on a volume in use, and dropping a chosen copy with
  `lvconvert -m0 VG/LV /dev/rvndX` (the named device is the one removed).
- `lvcreate -m1` with the default disk log.
- A mirror keeps working when a disk dies; after
  `vgreduce --removemissing --force` it can be mirrored again elsewhere.

## Limitations

- `dmeventd` can be built (see below), but nothing is done yet about a failed
  disk: it is shown by `dmsetup status` and on the console, and replacing it is
  manual.
- Tested on one amd64 virtual machine, mostly on file-backed `vnd` disks; one
  migration under load ran on its two SCSI disks.
- After an unclean shutdown only the regions marked in the log are copied.
  With `--mirrorlog core` the whole volume is copied on every activation.
- A write error on the first disk is returned to the caller, as on a plain
  volume, during the first copy (`pvmove` included) and always with
  `--mirrorlog core`: that disk is the source of the next copy.  So a core log
  mirror does not take writes once its first disk is dead; use the disk log.
- The bitmap on the disk has the format of LVM2 on Linux.  It does not say which
  disk has failed, so after a restart, or when a table is loaded again, a disk
  that failed and came back is taken for good, and its old data can replace what
  was written meanwhile.  Until the failed disk is taken out automatically, do
  not use this version for data that matters.
- Mirrors made with the older format are copied again in full, from their first
  disk.  Undo them, and let every `pvmove` end, before changing the driver.

## Parts

| Path | Change |
| --- | --- |
| `sys/dev/dm` | suspend/resume, stacked devices, mirror target, events, names in answers by uuid |
| `sys/modules/dm`, `sys/rump/dev/lib/libdm` | build the mirror target |
| `external/gpl2/lvm2` | dependency numbers, mirror log header, build of `dmeventd` |
| `tests/dm-mirror` | tests, and tests of the tests |

## Build

Copy the directories over `/usr/src` (the LVM sources are in `gnusrc.tgz`),
then, on NetBSD:

```sh
cd /usr/src/sys/modules/dm && make obj dependall
cd /usr/src/external/gpl2/lvm2 && make obj dependall
```

Installing is `make install` in the same two directories, followed by a
reboot.  The install step has not been tested; the tests load the module
with `modload` and run the new `lvm` from the object directory.

### dmeventd

The daemon, its client library, the mirror plugin and an `lvm` that hands volumes
over to the daemon are built only on request.  Without it the build is the same
as before:

```sh
cd /usr/src/external/gpl2/lvm2 && make LVM2_DMEVENTD=yes obj dependall
```

An `lvm` built this way starts `/sbin/dmeventd` when it needs it.  The places
of the daemon and of its files can be set with `LVM2_DMEVENTD_PATH`,
`LVM2_DMEVENTD_PIDFILE`, `LVM2_DMEVENTD_FIFO_CLIENT` and
`LVM2_DMEVENTD_FIFO_SERVER`.  `tests/dm-mirror/t_daemon.sh` needs such a build
with `LVM2_DMEVENTD_PATH` set to the daemon in the object directory; `run.sh`
fails it with a build without.  The new files are not in the sets of the
distribution, and installing them has not been tested.

## Tests

`sh tests/dm-mirror/run.sh` runs all of them and gives one verdict.  They load
the module, use `vnd0` to `vnd3`, and create and destroy the volume group
`dmtest`, so run them only on a test machine.  What a `PASS` means, and why it can
be trusted, is in [their README](tests/dm-mirror/README.md).

With the driver of the branch `master`, 110 of the 140 cases pass.  Most of the
other 30 show known defects of the mirror, and two are old defects of `lvm`.
