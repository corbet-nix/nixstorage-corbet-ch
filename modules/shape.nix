# SPDX-License-Identifier: MIT OR Apache-2.0
# modules/shape.nix
#
# The SHAPE half of nixstorage: `options.nixstorage.shape` declares, for a
# handful of dataset CLASSES, what ZFS properties every dataset of that
# class should converge to, and then assigns real datasets to those
# classes. THIS FILE is schema and validation only -- there is no service
# here, no systemd unit, nothing "enabled" in modules/shape.nix itself.
#
# That claim is deliberately scoped to this one file, and the scope is
# worth stating in so many words rather than leaving it to be inferred:
# nixstorage AS A REPO is not entirely inert. modules/reconciler.nix ships
# a real systemd oneshot (+ optional timer) that runs actual `chown`/
# `chmod` against live paths, and modules/layout.nix ships a real, if
# strictly read-only, verify pass that reads a live block device. Neither
# fact contradicts what this file says about ITSELF -- both live in their
# OWN file, behind their OWN `enable`, and neither one folds "is this in
# the model" (schema -- what THIS file is) together with "does something
# act on it" (a service -- what a DIFFERENT file is) inside one option
# surface. See the repo root README's "The modules" section for the full
# split.
#
# A reconciler consuming THIS module's own data (recordsize/compression) --
# running the actual `zfs set` calls -- would be a separate module again,
# following the identical pattern, and it does not exist yet: see the
# README's own Status section for the honest gap. modules/reconciler.nix's
# shipped reconciler converges ownership and top-directory mode only, never
# `zfs set`. This file exists so that a future shape-reconciler, whenever
# it lands, and every human reading the config in the meantime, has exactly
# one place to look up what a dataset is supposed to look like.
#
# INVARIANT, load-bearing for anything that consumes `nixstorage.shape.*`,
# and already upheld by every acting module this repo ships today -- not
# merely promised here for one that doesn't exist yet: convergence may set
# properties on an EXISTING dataset. It must NEVER destroy or (re)create
# one. A dataset that should exist but doesn't is a provisioning problem
# for a human or a different tool to solve; treating an absent dataset as
# "just create it" from inside a property-convergence pass is how a typo in
# this file turns into data loss instead of a loud, obvious eval-time or
# run-time error. modules/reconciler.nix's own reconcile.sh already honours
# this today, in code, not just in theory -- it refuses to act on a
# declared root or leaf that is absent on disk (`[ ! -d "$path" ]` -> skip,
# logged, never created) rather than provisioning one on the spot.
#
# If your reconciler needs to create datasets -- or, one layer further
# down, needs to partition and format the media a dataset will eventually
# live on at all -- that is a SECOND, explicitly separate, explicitly gated
# operation, never a side effect of running the same pass that also sets
# recordsize/compression. `modules/layout.nix` (how media are CARVED --
# partition tables, sizes, roles) is exactly that second operation for the
# provisioning half of this story, and it keeps its own, sharper safety
# model on top of the same principle: see that file's own header for why
# it never touches a block device at all, only ever a plain file.
#
# Why classes exist at all, and why getting one wrong is expensive:
# `recordsize` is the single biggest ZFS tuning knob for anything that
# isn't the 128K default, and it has a property most people don't expect
# on first contact: IT APPLIES TO NEWLY WRITTEN BLOCKS ONLY. Changing
# `recordsize` on a dataset that already holds data does not resize
# anything already on disk -- every existing file keeps whatever block
# size it was written with, forever, until that file is rewritten (a
# fresh write, or a full copy / `zfs send | zfs recv` into a new dataset).
# There is no in-place "reformat" for this. So the class map isn't a nice-
# to-have default -- it's the only lever that's cheap to pull BEFORE data
# lands, and one of the most expensive things to fix AFTER: a 2 TiB media
# tree written at the wrong recordsize is only fixable by rewriting 2 TiB.
#
# Matching recordsize to the workload, not to a single house default:
#   - Large, mostly-whole-file media (video, disk images, VM/container
#     layer blobs, ML model weights): a LARGE recordsize (1M-16M). These
#     files are read back sequentially and close to in full; a large
#     record means one big contiguous read request and one entry in the
#     block-pointer tree per many megabytes of data, instead of thousands
#     of small ones. Getting this wrong the "safe-sounding" way (leaving
#     the small default) doesn't corrupt anything -- it just quietly
#     multiplies metadata overhead and seek count on every read, forever.
#   - Database engines (an embedded KV store, a relational engine's own
#     data files): a SMALL recordsize matching the engine's own page size
#     (commonly 8K-32K; check your engine's docs, don't guess). A
#     database issues small, randomly-located reads and writes at its own
#     page granularity. A recordsize larger than that page forces ZFS's
#     copy-on-write to read-modify-write the WHOLE oversized record for
#     every small write the database makes -- write amplification that
#     scales with how wrong the mismatch is, not a rounding error.
#   - A general-purpose / mixed-content source tree (source code,
#     configuration, a home directory, anything without one dominant
#     access pattern): ZFS's own 128K default. Not a placeholder for "we
#     didn't think about this one" -- 128K is a genuinely reasonable,
#     measured default for mixed workloads, and a class that just restates
#     it exists so that "yes, this was a deliberate choice" is visible
#     next to the classes that deviate from it for a documented reason.
#
# `compression` is comparatively low-stakes by comparison (algorithm
# choice does not have recordsize's write-once-forever property -- ZFS
# quietly compresses new writes with whatever the CURRENT property says
# and nothing more dramatic than "old blocks compressed with the old
# algorithm/level" happens if you change it), but it lives in the same
# class map because it's the other property every dataset needs an
# opinion on, and the two are usually decided together per workload (e.g.
# already-compressed media wants a cheap algorithm since further gains
# are unlikely and CPU is the only thing spent chasing them; WAN-bound
# writes can afford an expensive algorithm because the CPU cost is free
# next to the network cost it avoids).

{ lib, config, ... }:

with lib;

let
  cfg = config.nixstorage.shape;

  classNames = attrNames cfg.classes;
  datasetNames = attrNames cfg.datasets;

  # A dataset's declared ancestors: every OTHER dataset name in THIS SAME
  # map that is a path-prefix of it. Deliberately does not (and cannot)
  # reason about a pool root or any intermediate directory this module
  # was never told about -- shape.nix only knows what is declared here,
  # and asserting about a level it has no visibility into would be a
  # check that LOOKS load-bearing but silently isn't (see
  # `subtreeMountable`'s own description for why an undeclared ancestor
  # is a real, separate risk this cannot close).
  ancestorsOf = name: filter (a: a != name && hasPrefix "${a}/" name) datasetNames;

  classAssertions = concatMap (
    name:
    let
      d = cfg.datasets.${name};
    in
    optional (d.class != null && !(elem d.class classNames)) {
      assertion = false;
      message = ''
        nixstorage.shape.datasets."${name}".class is set to "${d.class}",
        but nixstorage.shape.classes has no such class declared.
        Declared classes: ${if classNames == [ ] then "(none)" else concatStringsSep ", " classNames}.
        Either add a `classes."${d.class}"` entry, or fix the typo -- an
        unrecognized class name here is a silent no-op for whatever
        reconciler reads this data unless something checks it, which is
        exactly what this assertion is for.
      '';
    }
  ) datasetNames;

  # See `subtreeMountable` below for the full traversability story this
  # closes. Only fires for a dataset THIS MODULE can see is missing
  # coverage -- an ancestor outside the declared map (a bare pool
  # mountpoint above every dataset this file knows about, for instance)
  # is out of scope by construction and stays a documented caveat, not a
  # false sense of completeness.
  subtreeAssertions = concatMap (
    name:
    let
      d = cfg.datasets.${name};
    in
    optionals d.subtreeMountable (
      map (a: {
        assertion = cfg.datasets.${a}.subtreeMountable;
        message = ''
          nixstorage.shape.datasets."${name}".subtreeMountable = true,
          but its declared ancestor "${a}" does not also set
          subtreeMountable = true. A non-traversable ancestor makes the
          child's own o+x bit meaningless -- an NFS client (or anything
          else walking the path component by component) never reaches
          "${name}" at all, because it dies at "${a}" first. Set
          subtreeMountable = true on every declared ancestor in this
          chain, or set it to false here and accept that "${name}"
          cannot be mounted/traversed independently of its parent.
        '';
      }) (ancestorsOf name)
    )
  ) datasetNames;

  submodules = import ./shape/submodules.nix { inherit lib; };

  inherit (submodules) classModule datasetModule;

in
{
  options.nixstorage.shape = {
    classes = mkOption {
      type = types.attrsOf (types.submodule classModule);
      default = { };
      description = ''
        Named dataset classes: the recordsize/compression/extra-property
        bundle a dataset converges to by naming this class from
        `datasets.<name>.class`. See this module's header comment for the
        full reasoning behind why recordsize in particular is worth a
        deliberate class rather than a per-dataset ad hoc value.
      '';
    };

    datasets = mkOption {
      type = types.attrsOf (types.submodule datasetModule);
      default = { };
      description = ''
        Real ZFS datasets, keyed by their full dataset path (e.g.
        `"tank/media"`, `"tank/apps/data"`) exactly as `zfs list` would
        show it -- this is also how ancestor relationships are computed
        for `subtreeMountable`'s assertion (`"tank/apps"` is an ancestor
        of `"tank/apps/data"` because the latter's path is prefixed by the
        former's, nothing fancier). Each entry says which class it
        belongs to and how convergence should treat it; see `class`,
        `children`, `prune`, and `subtreeMountable` above.
      '';
    };
  };

  config = {
    assertions = classAssertions ++ subtreeAssertions;
  };
}
