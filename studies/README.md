# studies

Written-up findings: results worth keeping, with enough context that
someone other than the author can understand what was tried, what was
measured, and what was concluded. This is where a promising result from
[`../experiments/`](../experiments/README.md) lands once it's been turned
into something durable.

- [`subtree-traversability.md`](subtree-traversability.md) — the
  measurement behind `subtreeMountable`: why a `root_squash` NFS export
  dies at a non-traversable tree root, why that makes independent subtree
  mounts (and therefore per-subtree mount options) impossible, and why the
  fix costs exactly one bit.
- [`sandboxed-image-building.md`](sandboxed-image-building.md) — the
  measurement behind `nixstorage.layout`: why `sgdisk`/`sfdisk`/
  `mkfs.vfat -C` need no loop device and no root to build a real,
  formatted GPT image as a pure Nix derivation, and why a partition's byte
  offset is queried back from `sgdisk` rather than recomputed by hand.
- [`small-vm-xfs.md`](small-vm-xfs.md) — XFS on LUKS2 for small cloud
  VMs (a throttled 1 GB metrics box and a 512 MB SSD box): why 4 KiB blocks
  beat 8/16/64 KiB and ext4, why a large-file archive's 64 KiB recipe does
  not carry over, and why the OS and database workloads align on one
  partition.

This second study briefly lived in a standalone `nixlayout` repo's own
`studies/` when `modules/layout.nix` was extracted out of this one; that
split has been reversed (see the main [README](../README.md)'s "Why
layout is not a separate repo" for the argument), and it is back here with
`modules/layout.nix` itself.

See the main [README](../README.md) for the project itself.
