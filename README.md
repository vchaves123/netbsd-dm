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

- No `dmeventd`: a failed disk is shown by `dmsetup status` and on the
  console, and replacing it is manual.
- Tested on one amd64 virtual machine, mostly on file-backed `vnd` disks; one
  migration under load ran on its two SCSI disks.
- After an unclean shutdown only the regions marked in the log are copied.
  With `--mirrorlog core` the whole volume is copied on every activation.
- A write error on the first disk is returned to the caller, as on a plain
  volume, during the first copy (`pvmove` included) and always with
  `--mirrorlog core`: that disk is the source of the next copy.  So a core log
  mirror does not take writes once its first disk is dead; use the disk log.

## Parts

| Path | Change |
| --- | --- |
| `sys/dev/dm` | suspend/resume, stacked devices, mirror target |
| `sys/modules/dm`, `sys/rump/dev/lib/libdm` | build the mirror target |
| `external/gpl2/lvm2` | dependency numbers and mirror log header |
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

## Tests

`sh tests/dm-mirror/run.sh` runs all of them and gives one verdict.  They load
the module, use `vnd0` to `vnd3`, and create and destroy the volume group
`dmtest`, so run them only on a test machine.  What a `PASS` means, and why it can
be trusted, is in [their README](tests/dm-mirror/README.md).

They were rewritten after the last change of the driver and of `lvm`, and have
not been run with either of them yet.
