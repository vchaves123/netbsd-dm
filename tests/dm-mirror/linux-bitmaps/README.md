# Bitmaps written by a real Linux

The first 4096 bytes of the on-disk bitmap of a mirror of the old type
(`lvcreate --type mirror -m1 --mirrorlog disk -R 512K -L 101M`, 202 regions),
read from the disk on 2027-01-01. Linux 6.12 (Oracle Linux 9), LVM 2.03.33.

| File | When |
|---|---|
| `1_new` | just created, 3 regions copied |
| `2_half` | during the first copy, 19 regions copied |
| `3_synced` | everything copied |
| `4_after_write` | right after a write to region 201 |
| `5_after_write_10s` | 10 seconds later, same bytes as `3_synced` |

Layout, little endian: bytes 0-3 magic `0x4D695272`, 4-7 version 2, 8-15 number
of regions, 16-1023 free, from byte 1024 one bit per region, lowest bit first,
1 = the copies are equal, 0 = to be copied.
