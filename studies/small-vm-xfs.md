# XFS on LUKS2 for small cloud VMs: block size, ext4, one partition or two

## The question

Two small cloud machines get a fresh, encrypted disk layout:

| Machine | Shape | Disk | Main writer |
|---|---|---|---|
| A: GCP shared-core VM (0.25 vCPU) | 0.25 vCPU, 1 GB RAM, zram | 20 GiB pd-standard: 15 read / 30 write IOPS, 2.4 MiB/s each way (HDD-backed) | VictoriaMetrics filling the disk with history |
| B: Vultr vc2-1c-0.5gb (free) | 1 vCPU, 512 MB RAM | 10 GB SSD | SQLite (WAL) plus the OS's Nix store updates |

Every disk is LUKS2. The questions: which filesystem and which parameters, whether 64 KiB XFS blocks
(the recipe used for large-file SMR archive drives) carry over, whether ext4 is better anywhere, and, on
B, whether the OS workload and the database workload point to different parameters (two partitions) or
align (one).

## Method

**A** was measured in QEMU VMs on a lab host, one VM per candidate, run in parallel: 1 GB RAM, 25 % CPU
quota, the data disk throttled through QMP to the pd-standard limits (15/30 IOPS, 2.4 MiB/s). Guest kernel
7.3.1-cachyos, VictoriaMetrics 1.153.0, a generator of ~14k series at ~570 samples/s. Phases: 48 h of
history prefilled without caps (setup only), 10 minutes steady with the caps on, then a merge-heavy phase
(live ingest plus a backfill under the caps, then a forced merge until idle). The 4 KiB vs 8 KiB question
was settled with three replicates each.

**B** was measured on the real machine with fio: three 700 MB slices (loop over a no-CoW file, each LUKS2,
formatted per candidate, verified mounted before fio ran). The OS workload: 4,000 small files of
4-128 KiB, fsync on close, then unlinked. The DB workload: 4 KiB random 70/30 read/write at queue depth 1
with an fdatasync after every write. Kernel 6.12. The raw device: 8.8k random 4 KiB writes/s at qd1
(p99 0.26 ms), fdatasync about 0.6 ms.

Every candidate on both machines: LUKS2 aes-xts-plain64, 512-bit key, 4096-byte sectors, opened with
`--perf-no_read_workqueue --perf-no_write_workqueue`. No barrier or data-safety tricks.

## Results

**A, steady state (10 min, caps on)**

| Candidate | Write IOPS | Write KiB/s | Bytes/sample on device | I/O wait | Insert p99 |
|---|---|---|---|---|---|
| XFS 4 KiB | 1.29 | 26.3 | 47 | 0.96 % | 0.24 s |
| XFS 8 KiB | 1.27 | 27.7 | 50 | 0.89 % | 0.17 s |
| XFS 16 KiB | 1.22 | 32.3 | 58 | 0.82 % | 0.21 s |
| XFS 64 KiB | 1.26 | 71.6 | 129 | 0.87 % | 0.25 s |
| ext4 4 KiB | 1.26 | 26.7 | 48 | 2.04 % | 1.48 s |

**A, 4 KiB vs 8 KiB in the merge-heavy phase, three replicates each**

| | Insert p99 mean (range) | Forced merge mean (range) | Write IOPS | KiB/s |
|---|---|---|---|---|
| XFS 4 KiB | 0.91 s (0.53-1.37) | 151 s (149-154) | 6.98 | 724 |
| XFS 8 KiB | 1.33 s (0.74-2.04) | 121 s (80-145) | 6.57 | 712 |

The 8 KiB merge mean rests on one run cut short by a harness fault; one 8 KiB run showed memory reclaim.
No candidate in any phase showed allocation stalls, compaction stalls or OOM kills, including 64 KiB
(order-4 page-cache folios were a concern on 1 GB; they did not materialise here).

**B, on the real SSD**

| Candidate | OS workload | DB workload |
|---|---|---|
| XFS 4 KiB, logbsize=256k | 19.4 MiB/s, 12.9 s | 1,739 reads + 746 writes/s, fdatasync p50 0.73 ms, p99 1.68 ms |
| XFS 4 KiB, 64 MiB log, logbufs=8 | 20.0 MiB/s, 12.5 s | 1,522 + 649/s, p50 0.81 ms, p99 2.28 ms |
| ext4 4 KiB, fast_commit, commit=30 | 16.8 MiB/s, 14.9 s | 1,621 + 692/s, p50 0.74 ms, p99 2.02 ms |

## Conclusions

- **XFS with 4 KiB blocks, on both machines.** ext4 is better at nothing that matters: on A it has twice the
  I/O wait and a 6x worse steady insert p99, and reserves 5 % of the disk unless formatted with `-m 0`; on B
  it is about 15 % slower on small files and no better for the database.
- **64 KiB blocks do not carry over** from large-file archives to a metrics store: the same IOPS, but 2.7x the
  bytes written in steady state (small part files occupy whole blocks) and about 0.4 GB more filesystem
  overhead on 20 GiB.
- **8 and 16 KiB are within noise of 4 KiB**, and both make a large-block-size filesystem on 4 KiB pages
  (kernel >= 6.12; older rescue kernels cannot mount it), so they lose.
- **A bigger log brings nothing** on B; the defaults suffice.
- **On B, the OS and DB workloads align**: the same candidate wins both, so one partition.
- Not isolated: the no-workqueue dm-crypt setting on its own (every candidate had it).

## The resulting settings

```
cryptsetup luksFormat --type luks2 --cipher aes-xts-plain64 --key-size 512 --sector-size 4096 <dev>
cryptsetup open --perf-no_read_workqueue --perf-no_write_workqueue <dev> <name>
mkfs.xfs -f -s size=4096 -b size=4096 -n size=65536 -i size=1024,exchange=1 -m rmapbt=1 -n parent=1 <mapper>
mount -o noatime,inode64,logbsize=256k,logbufs=8 <mapper> <mountpoint>
```

`-m rmapbt=1 -i exchange=1 -n parent=1` enable XFS online repair (`xfs_scrub`) and directory-tree rebuild
from parent pointers; they cost a little at mkfs and nothing measurable here.
