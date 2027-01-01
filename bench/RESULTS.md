# Raw disk profile of the test machine

fio 3.19 (patched, see `fio-netbsd-chardev.patch`), `disk-profile.sh`, 20 s per
test, 20 GiB span filled with random data, 2026-12-31.  The disk is a 100 GB
virtio-scsi disk of a VM on shared storage.  One run of each test.

`T` is the number of threads, each with one request outstanding.

## Throughput, MB/s (IOPS)

| Block | T | Seq. read | Seq. write | Random read | Random write |
| --- | --- | --- | --- | --- | --- |
| 4K | 1 | 6.7 (1719) | 8.9 (2285) | 3.9 (1010) | 6.1 (1552) |
| 4K | 8 | 9.2 (2363) | 41.1 (10518) | 6.6 (1682) | 10.5 (2680) |
| 4K | 32 | 17.3 (4434) | 27.6 (7074) | 7.2 (1832) | 10.9 (2796) |
| 64K | 1 | 63 (1014) | 59 (951) | 38 (609) | 29 (468) |
| 64K | 8 | 111 (1774) | 42 (670) | 102 (1639) | 19 (297) |
| 64K | 32 | 111 (1777) | 26 (411) | 113 (1800) | 24 (376) |
| 1M | 1 | 63 | 46 | 66 | 60 |
| 1M | 8 | 111 | 42 | 89 | 59 |
| 1M | 32 | 111 | 25 | 112 | 20 |

## Latency

| Test | T | Mean | 99th percentile |
| --- | --- | --- | --- |
| Random read 4K | 1 | 0.9 ms | 3.7 ms |
| Random read 4K | 32 | 17 ms | 36 ms |
| Random write 4K | 1 | 0.6 ms | 0.5 ms |
| Random write 4K, `--fsync=1` | 1 | 0.6 ms | 0.5 ms |
| Random write 1M | 32 | 1.6 s | 4.5 s |
| Seq. write 1M | 32 | 1.2 s | 8.3 s |

Mixed 8K random, 70% reads, 8 threads: 1418 read and 621 write IOPS.
Synchronous 4K writes: 1223 IOPS with 1 thread, 2393 with 8.

## Reading the numbers

- Large reads stop at about 111 MB/s whatever the pattern.  The disk is not
  reached over a network: the hypervisor keeps it on a consumer SATA SSD
  shared with the other virtual machines, whose link came up at 1.5 Gbit/s
  (both SSDs do 6 Gbit/s; they hang from the onboard AHCI ports).
- Writes do not gain from more threads with 64K or 1M blocks; past 8 threads
  they lose throughput and latency reaches seconds.
- Random 4K reads stop at about 1800 per second.
- Reads may be served from a cache below the VM, the 20 GiB span being
  small.  Whether `--fsync` reaches the disk on a raw device was not checked.

## Cause of the slow random reads

4 KB random reads on the hypervisor, without the virtual machine involved:

| Where | 1 thread | 32 threads |
| --- | --- | --- |
| Start of the SSD (22% zero blocks) | 3049 | 18954 |
| The volume behind sd1, real data | 868 | 1236 |
| Inside the VM, sd1 | 1010 | 1832 |

With the VM load running, `iostat` on the hypervisor showed a queue of 30
requests at the SSD and 17 ms per read.  The SSD itself is slow at reading
data spread over it; virtualization and NetBSD are not the limit.  The drive
has no DRAM, the likely reason.  Rewriting the 20 GiB sequentially changed
little: 843 to 1039 reads per second with 1 thread, 1775 to 1974 with 32.  Why
the start of the SSD, which also holds data (16% zero blocks on the volume),
reads 15 times faster is not explained.

The SSD is healthy (1% of its endurance used, no media or link CRC errors).
It reports 90 unexpected power losses.
