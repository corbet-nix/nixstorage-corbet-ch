# SPDX-License-Identifier: MIT OR Apache-2.0
# lib/reconcile-modes.nix -- shape/mode helpers for the reconciler.
# Extracted verbatim from modules/reconciler.nix; cross-module tables arrive as
# explicit arguments (no `config`/`cfg` capture).
{
  lib,
  shapeDatasets,
  ownership,
  leaves,
  prune,
  rootReconcile,
  leafReconcile,
}:

with lib;

let
  datasetKeyFor = path: lib.removePrefix "/" path;
  shapeEntryFor =
    path:
    shapeDatasets.${datasetKeyFor path} or {
      prune = false;
      subtreeMountable = false;
    };

  # ── subtreeMountable: force o+x into the EFFECTIVE mode, never stored ──
  # See nixstorage.shape.datasets.*.subtreeMountable's own description for
  # the measured NFS root_squash traversal chain this whole mechanism
  # fixes (mode 2750 → 2751 is the fix; o+x grants traverse, never list).
  # Applied here, not in shape.nix, because shape.nix is explicit that
  # mode computation is entirely out of its own scope -- ownership is
  # this module's job end to end.
  hasOtherExec =
    mode:
    elem (lib.substring (lib.stringLength mode - 1) 1 mode) [
      "1"
      "3"
      "5"
      "7"
    ];

  forceOtherExecDigit =
    d:
    {
      "0" = "1";
      "1" = "1";
      "2" = "3";
      "3" = "3";
      "4" = "5";
      "5" = "5";
      "6" = "7";
      "7" = "7";
    }
    .${d};

  forceOtherExec =
    mode:
    let
      len = lib.stringLength mode;
      lastDigit = lib.substring (len - 1) 1 mode;
      rest = lib.substring 0 (len - 1) mode;
    in
    rest + forceOtherExecDigit lastDigit;

  effectiveModeOf =
    path: spec: if (shapeEntryFor path).subtreeMountable then forceOtherExec spec.mode else spec.mode;

  effectiveModes = mapAttrs effectiveModeOf ownership;

  isProperAncestor = a: b: a != b && lib.hasPrefix (a + "/") (b + "/");

  subtreeMountablePaths = filter (p: (shapeEntryFor p).subtreeMountable) (attrNames ownership);

  # ── the aggregate prune list, fed to every `find` in reconcile.sh ─────
  # (comment carried with the code: three sources folded into ONE list --
  # explicit `prune` extras, every `prune = true` shape dataset, and every
  # declared root/leaf whose EFFECTIVE reconcile is false. A carve-out
  # nested under a recursing root must be excluded from that root's own
  # recursive walk, or the sweep would "fix" its ownership back out from
  # under whatever legitimately owns it -- `reconcile = false` and `prune`
  # would otherwise fight each other forever instead of composing.)
  shapePrunePaths = mapAttrsToList (dsName: _: "/" + dsName) (
    filterAttrs (_: d: d.prune) shapeDatasets
  );
  carveOutRootPaths = attrNames (filterAttrs (p: s: !(rootReconcile p s)) ownership);
  carveOutLeafPaths = attrNames (filterAttrs (p: s: !(leafReconcile p s)) leaves);
  allPrune = unique (prune ++ shapePrunePaths ++ carveOutRootPaths ++ carveOutLeafPaths);

  # ⚠ Only sees ancestors that are THEMSELVES declared in
  # nixstorage.reconciler.ownership -- an undeclared directory above a
  # declared tree (a bare pool mountpoint, say) is outside what this
  # module can verify, the same honest limit shape.nix's own equivalent
  # assertion documents. Complements, rather than duplicates, shape.nix's
  # own ancestor check: shape.nix verifies the `subtreeMountable` BOOLEAN
  # stays consistent across ITS declared dataset chain; this verifies the
  # actual MODE VALUE this module is about to write carries the bit that
  # boolean promises, across the (possibly larger, possibly differently
in
{
  inherit
    datasetKeyFor
    shapeEntryFor
    hasOtherExec
    forceOtherExecDigit
    forceOtherExec
    effectiveModeOf
    effectiveModes
    isProperAncestor
    subtreeMountablePaths
    shapePrunePaths
    carveOutRootPaths
    carveOutLeafPaths
    allPrune
    ;
}
