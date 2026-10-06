# SPDX-License-Identifier: MIT OR Apache-2.0
# modules/shape/submodules.nix -- dataset class + dataset option schemas.
# Extracted verbatim from modules/shape.nix; references only lib plus inner
# submodule configs, no outer-let bindings.
{ lib, ... }:

with lib;

let
  classModule = { ... }: {
    options = {
      recordsize = mkOption {
        type = types.str;
        example = "128K";
        description = ''
          ZFS `recordsize` for every dataset assigned this class. See this
          module's header for why this is the single highest-stakes
          property here: it applies to newly written blocks only, so
          picking it AFTER a dataset already holds data means living with
          the wrong choice until every existing file is rewritten. Pick it
          from the workload the dataset actually holds, not from habit --
          large for big sequentially-read files, small (matching the
          engine's own page size) for a database, the ZFS default (128K)
          for anything mixed or undecided.
        '';
      };

      compression = mkOption {
        type = types.str;
        example = "zstd";
        description = ''
          ZFS `compression` for every dataset assigned this class. Lower
          stakes than `recordsize` (changing it later only affects blocks
          written from that point on -- nothing needs a rewrite to become
          "correct"), but decided per-class for the same reason:
          already-compressed media gains little from more CPU spent
          trying, while a WAN-bound write path can spend CPU it has for
          free to buy pool space it doesn't.
        '';
      };

      properties = mkOption {
        type = types.attrsOf types.str;
        default = { };
        example = {
          acltype = "posixacl";
          atime = "off";
        };
        description = ''
          Any other ZFS-settable property for this class, applied the same
          way `recordsize`/`compression` are: as a plain `zfs set
          <property>=<value>` per property, per dataset. Free-form on
          purpose -- ZFS's property surface is large (`acltype`, `exec`,
          `sync`, `atime`, `xattr`, ...) and growing a typed option for
          each one here would just be re-deriving `zfs set`'s own argument
          list one field at a time. Values are plain strings regardless of
          the property's own underlying type, because that's what `zfs
          set` itself takes on the command line -- this option performs no
          type coercion or validation beyond that.
        '';
      };
    };
  };

  datasetModule = { ... }: {
    options = {
      class = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = ''
          Which `classes.<name>` this dataset converges to. Must name an
          already-declared class (asserted below) -- a typo here is a
          silent no-op for anything that isn't checking, not a loud
          failure, which is exactly the failure mode the assertion exists
          to close.

          `null` is legitimate, not just "not filled in yet": it marks a
          dataset that this module still needs to know ABOUT (so
          `children`/`prune`/`subtreeMountable` below can apply to it) but
          whose own recordsize/compression convergence is intentionally
          out of scope here -- either because its properties are owned by
          a different, out-of-band process (a specialized tuning pass this
          reconciler must never fight with), or because it exists purely
          as a structural node whose only job is carrying `children`
          semantics down to the real classed datasets beneath it.
        '';
      };

      children = mkOption {
        type = types.enum [
          "reconcile"
          "inherit"
          "ignore"
        ];
        default = "ignore";
        description = ''
          What convergence does below this dataset:

          - `"reconcile"`: descend recursively and re-apply this dataset's
            own class properties to every child dataset underneath, every
            run. Use this for a tree that legitimately holds many child
            datasets that should all agree with the parent's shape.
          - `"inherit"`: set this dataset's own properties once, but do
            not descend -- children are left to ZFS's own native property
            inheritance (a child with no `local` override picks up
            whatever its nearest ancestor sets; a child that DOES have its
            own local override keeps it). Use this when a class boundary
            genuinely doesn't need per-child chasing.
          - `"ignore"`: never descend from this dataset at all, not even
            to check inheritance. Use this for a subtree that is either
            fully unmanaged from this module's point of view, or deep and
            large enough that walking it on every run would be pure cost
            for no benefit.

          ⚠ Nix attribute sets carry no guaranteed key order, and this
          option does not impose one. If a reconciler needs deterministic
          sweep order (for instance, to let a more specific descendant's
          own `"reconcile"` pass intentionally re-win a subtree after a
          broader ancestor's sweep already touched it), that ordering has
          to be computed by the reconciler itself -- typically by sorting
          declared dataset names -- never assumed from how they happen to
          be written in this file.
        '';
      };

      prune = mkOption {
        type = types.bool;
        default = false;
        description = ''
          When true: no recursive pass -- not `children = "reconcile"`'s
          per-child convergence, not any other bulk, tree-walking
          operation a reconciler might run -- may ever descend beneath
          this dataset. Default false.

          This is a SAFETY mechanism, not a performance optimization, and
          the distinction matters for when to reach for it. A plain `zfs
          set` is metadata-only and safe to run against live data on
          ordinary storage. It stops being safe the moment a dataset sits
          on backing media that is damaged by rewrite-in-place or
          random-write patterns in the first place -- some archival media
          (a drive-managed SMR disk pressed into service as a single
          write-once, mostly-append filesystem, rather than genuine
          random-access storage) measurably wears down under exactly the
          access pattern a recursive convergence or bulk-ownership pass
          produces. `prune` exists so that kind of tree can be declared
          here at all (visible to the rest of the model, holding a class
          for documentation purposes) while making it structurally
          impossible for an automated sweep to ever walk into it -- the
          decision of when and how deep to touch it stays a deliberate,
          human one.
        '';
      };

      subtreeMountable = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Forces the "others may traverse" bit (o+x) into the effective
          mode this dataset's ownership/rights declaration ends up with,
          and asserts (below) that every declared ancestor of this dataset
          in `nixstorage.shape.datasets` sets this to true as well.
          Ownership itself -- uid/gid/the rest of the mode bits -- is
          deliberately out of this module's scope (see the repo README
          for the dependency direction: this half of nixstorage never
          computes a mode value on its own); this flag only reaches into
          whatever mode a dataset ends up with and guarantees one specific
          bit survives.

          Why this specific bit, and why it needs its own option instead
          of just "pick a more open mode": measured directly against a
          real NFS export. NFS exports are commonly configured
          `root_squash`, which means an NFS client mount walks the
          server-side path AS `nobody`, not as whatever uid owns the
          share. A tree root with no o+x for others (mode `2750`, i.e.
          `drwxr-s---`) makes that walk fail at the root -- `mount
          server:/tree/child` returns "access denied by server" for EVERY
          child, regardless of that child's own mode, because the walk
          never gets past the parent. This was reproduced directly: the
          same failure occurred with and without an unrelated mount
          option under test, proving the option was never the cause, the
          traversal was; the same mount against a sibling tree at mode
          `2775` (already world-traversable) succeeded immediately, and
          went on to prove the actual goal -- two children of the SAME
          parent mounted independently, at the same time, carrying
          DIFFERENT mount options from each other. That independence is
          only possible because each child gets its own mount at all: a
          `crossmnt`-synthesized child mount inherits its parent
          superblock's options wholesale, so giving a subtree its own
          cache policy, its own timeout tuning, anything -- requires
          mounting it separately, which requires the walk to it surviving
          in the first place.

          The fix costs exactly one bit: `2750` -> `2751`. Setting o+x
          grants TRAVERSE only, not LIST -- others can walk THROUGH a
          directory whose name they already know, they still cannot
          enumerate its contents with a plain directory listing, and
          every child underneath still enforces its own mode independent
          of this one. That is also why the ancestor-chain assertion below
          is not optional decoration: a non-traversable grandparent breaks
          the guarantee exactly as completely as a non-traversable direct
          parent does, just less obviously, since the mistake can sit two
          or three levels above the dataset someone is actually trying to
          mount.

          ⚠ This assertion only sees ancestors that are THEMSELVES declared
          in `nixstorage.shape.datasets`. A pool's own bare mountpoint, or
          any other directory above your declared tree that this module
          was never told about, is outside what this check can verify --
          confirm those stay traversable by hand.
        '';
      };
    };
  };

in
{
  inherit classModule datasetModule;
}
