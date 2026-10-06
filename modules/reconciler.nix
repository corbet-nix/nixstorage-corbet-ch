# SPDX-License-Identifier: MIT OR Apache-2.0
# modules/reconciler.nix
#
# THE RECONCILER: the one idempotent pass that converges real on-disk
# ownership (uid/gid) and the TOP-DIRECTORY mode of every declared storage
# tree to the model, forever. This is the third leg of nixstorage's own
# thesis (see repo README): shape.nix converges what a dataset IS
# (recordsize/compression), delivery.nix converges where it SURFACES
# (source -> $HOME -> XDG -> scope), this file converges WHO owns it and
# HOW FAR it can be walked into.
#
# The actual chown/chmod rules -- recursive chown vs top-dir-only chmod, mis-owned-only, never
# dereferencing a symlink, roots before leaves, shallow leaves before deep ones, prune honoured on
# every walk -- live in reconcile.sh, one rule per function, each with its own "why" comment: every
# one reads as counter-intuitive on first sight, and every one exists because the obvious
# alternative broke something real on a live, multi-pool, multi-hundred-terabyte deployment. This
# file is the Nix half: the schema, the cross-module wiring, and the assertions that make a bad
# declaration fail loudly instead of quietly reconciling the wrong thing.
#
# ── Cross-repo contract: nixstorage CONSUMES nixiam, never the reverse ────
# `ownership.<path>.owner`/`.group` and `leaves.<path>.identity` are NAMES
# resolved against `config.nixiam.posix.identities.<name> = { uid; gid; ...
# }` and, for `group` only, optionally also `config.nixiam.posix.groups.
# <name> -> gid` (a plain shared-group table, independent of any one app
# identity). `config.nixiam.posix.podSecurity.<name>` is nixiam's own
# Kubernetes-securityContext-shaped twin of the SAME identity -- see the
# per-leaf assertions below for what cross-checking it actually buys you.
# All three option paths are read defensively (`config.nixiam.posix.… or
# {}`), so importing this module WITHOUT nixiam's posix module works fine
# as long as `ownership.*.owner`/`.group` are given as literal numeric
# uid/gid strings and no `leaves` are declared at all -- the moment a
# `leaves` entry is declared, its `identity` MUST resolve, and that
# failure is reported as a real assertion, not a cryptic missing-attribute
# trace. Dependency direction is enforced by convention, not by any
# mechanism in this file: nixiam must never gain any notion of a dataset, a
# path, or a pool. If that boundary is ever crossed in either direction,
# the entire reason these are two separate repos is gone.
#
# ── Why a standalone reconcile.sh, wrapped, not pkgs.writeShellApplication ──
# reconcile.sh is deliberately readable as one plain script -- open it, diff it, `bash -n` it, in
# one sitting: this is the one file in nixstorage where "can a human read every chown/chmod call
# this thing can possibly make" matters more than everything else being Nix-native.
#
# It is wrapped with `pkgs.writeShellScriptBin`, deliberately NOT
# `pkgs.writeShellApplication`: that helper hard-codes `set -euo pipefail`
# onto whatever text it's given, and `errexit` is actively wrong for this
# script's job. A `find` walk over a live, multi-terabyte, concurrently
# mutated tree WILL occasionally meet one file that vanished mid-walk or
# briefly denies a stat -- that has to cost this run one logged line, not
# abort convergence for every OTHER declared root/leaf still queued behind
# it in the same invocation. See reconcile.sh's own header for the same
# note from the script's side of this boundary.
{ probeFact, collectProbes }:
{
  lib,
  config,
  pkgs,
  options,
  ...
}:

with lib;

let
  cfg = config.nixstorage.reconciler;

  probes = import ../lib/reconcile-probes.nix { inherit probeFact config; };

  inherit (probes)
    identitiesProbe
    groupsProbe
    podSecurityProbe
    posixDeclared
    identities
    groups
    podSecurity
    ;

  resolve = import ../lib/reconcile-resolve.nix {
    inherit
      lib
      identities
      groups
      posixDeclared
      ;
  };

  inherit (resolve)
    identGid
    isNumericStr
    availableIdentities
    notImportedHint
    resolveOwnerUid
    ambiguousGroup
    resolveOwnerGid
    resolveLeafUid
    resolveLeafGid
    rootReconcile
    leafReconcile
    ;

  modes = import ../lib/reconcile-modes.nix {
    inherit lib;
    shapeDatasets = config.nixstorage.shape.datasets or { };
    ownership = cfg.ownership;
    leaves = cfg.leaves;
    prune = cfg.prune;
    inherit rootReconcile leafReconcile;
  };

  inherit (modes)
    datasetKeyFor
    shapeEntryFor
    hasOtherExec
    forceOtherExecDigit
    forceOtherExec
    effectiveModeOf
    effectiveModes
    isProperAncestor
    subtreeMountablePaths
    allPrune
    ;

  service = import ./reconciler/service.nix {
    inherit
      lib
      pkgs
      cfg
      allPrune
      resolveOwnerUid
      resolveOwnerGid
      resolveLeafUid
      resolveLeafGid
      rootReconcile
      leafReconcile
      effectiveModes
      ;
  };

  inherit (service) reconcilePackage;

  # ⚠ Only sees ancestors that are THEMSELVES declared in
  # nixstorage.reconciler.ownership -- an undeclared directory above a
  # declared tree (a bare pool mountpoint, say) is outside what this
  # module can verify, the same honest limit shape.nix's own equivalent
  # assertion documents. Complements, rather than duplicates, shape.nix's
  # own ancestor check: shape.nix verifies the `subtreeMountable` BOOLEAN
  # stays consistent across ITS declared dataset chain; this verifies the
  # actual MODE VALUE this module is about to write carries the bit that
  # boolean promises, across the (possibly larger, possibly differently
  # shaped) ownership-root ancestor chain.
  ancestorTraversalAssertions = flatten (
    map (
      p:
      map (a: {
        assertion = hasOtherExec effectiveModes.${a};
        message = ''
          nixstorage.reconciler.ownership."${p}" is subtreeMountable (per
          nixstorage.shape.datasets."${datasetKeyFor p}"), which forces o+x
          into its own effective mode (now "${effectiveModes.${p}}") -- but
          its declared ancestor "${a}" (effective mode
          "${effectiveModes.${a}}", from ownership."${a}".mode) does NOT
          grant "others" traverse. An NFS root_squash client (or anything
          else walking this path component by component, as `nobody`) dies
          at "${a}" and never reaches "${p}" at all, regardless of what
          "${p}"'s own mode says. Set subtreeMountable = true on the
          shape.nix dataset for "${a}" too -- shape.nix's own assertion
          already requires this among its OWN declared datasets; this
          checks the identical requirement against every reconciler
          ownership root shape.nix has no visibility into on its own.
        '';
      }) (filter (a: isProperAncestor a p) (attrNames cfg.ownership))
    ) subtreeMountablePaths
  );

  # ── structural sanity: machine-detectable mistakes, not documentation ──
  absolutePathAssertions =
    (map (path: {
      assertion = hasPrefix "/" path;
      message = ''nixstorage.reconciler.ownership."${path}" is not an absolute path -- every declared tree root must start with "/".'';
    }) (attrNames cfg.ownership))
    ++ (map (path: {
      assertion = hasPrefix "/" path;
      message = ''nixstorage.reconciler.leaves."${path}" is not an absolute path -- every declared app leaf must start with "/".'';
    }) (attrNames cfg.leaves))
    ++ (imap0 (i: p: {
      assertion = hasPrefix "/" p;
      message = "nixstorage.reconciler.prune[${toString i}] (\"${p}\") is not an absolute path.";
    }) cfg.prune);

  identityExistenceAssertions =
    (concatMap (
      path:
      let
        spec = cfg.ownership.${path};
      in
      optional (!(isNumericStr spec.owner) && !(identities ? ${spec.owner})) {
        assertion = false;
        message = ''
          nixstorage.reconciler.ownership."${path}".owner = "${spec.owner}"
          is neither a literal numeric uid nor a name in
          nixiam.posix.identities. Declared identities: ${availableIdentities}.${
            optionalString (!posixDeclared) notImportedHint
          }
        '';
      }
    ) (attrNames cfg.ownership))
    ++ (concatMap (
      path:
      let
        spec = cfg.ownership.${path};
      in
      optional (!(isNumericStr spec.group) && !(groups ? ${spec.group}) && !(identities ? ${spec.group}))
        {
          assertion = false;
          message = ''
            nixstorage.reconciler.ownership."${path}".group = "${spec.group}"
            is neither a literal numeric gid, a name in nixiam.posix.groups,
            nor a name in nixiam.posix.identities. Declared identities:
            ${availableIdentities}.${optionalString (!posixDeclared) notImportedHint}
          '';
        }
    ) (attrNames cfg.ownership))
    ++ (concatMap (
      path:
      let
        spec = cfg.leaves.${path};
      in
      optional (!(identities ? ${spec.identity})) {
        assertion = false;
        message = ''
          nixstorage.reconciler.leaves."${path}".identity = "${spec.identity}"
          was not found in nixiam.posix.identities. Declared identities:
          ${availableIdentities}.${optionalString (!posixDeclared) notImportedHint}
        '';
      }
    ) (attrNames cfg.leaves));

  # THE invariant this module exists to make machine-checkable rather than
  # a comment: a leaf's on-disk uid/gid (what this reconciler actually
  # chowns it to) must equal the runAsUser/runAsGroup (native identities)
  # or PUID/PGID (puid identities) that nixiam generated for the SAME
  # identity's Kubernetes securityContext. Get this wrong and a pod starts
  # as a uid that cannot open its own already-chowned data -- EACCES on
  # every read/write, discovered only once the container actually runs,
  # nowhere near build/deploy time. Both values are, today, pure functions
  # of the exact same `nixiam.posix.identities.<name>` entry
  # (`nixiam.posix.podSecurity` is `readOnly = true` and entirely derived --
  # see that option's own description), so this assertion is structurally
  # guaranteed to hold as long as this module and nixiam's posix module
  # both resolve a leaf through `identity` the way they're documented to.
  # It stays here anyway, as a real assertion rather than a comment
  # claiming the guarantee, because a guarantee that is never actually
  # checked is indistinguishable from one that silently stopped holding --
  # this is the trip-wire for the day nixiam's own derivation, or this
  # module's own resolution path, changes underneath that guarantee.
  leafInvariantAssertions = flatten (
    map (
      path:
      let
        spec = cfg.leaves.${path};
        n = spec.identity;
      in
      optionals (identities ? ${n}) (
        let
          ident = identities.${n};
          gid = identGid ident;
          ps = podSecurity.${n};
        in
        if ident.variant == "native" then
          [
            {
              assertion = ps.pod.runAsUser == ident.uid;
              message = ''
                nixstorage.reconciler.leaves."${path}" uses identity "${n}"
                (variant "native"): its on-disk uid
                (nixiam.posix.identities.${n}.uid = ${toString ident.uid}, what
                this leaf is actually chowned to) does not match
                nixiam.posix.podSecurity.${n}.pod.runAsUser
                (${toString ps.pod.runAsUser}). This should be structurally
                impossible -- both are derived from the same identity entry --
                so if this fires, whatever broke that derivation is the real
                bug, not this leaf's declaration.
              '';
            }
            {
              assertion = ps.pod.runAsGroup == gid;
              message = ''
                nixstorage.reconciler.leaves."${path}" uses identity "${n}":
                its on-disk gid (${toString gid}) does not match
                nixiam.posix.podSecurity.${n}.pod.runAsGroup
                (${toString ps.pod.runAsGroup}). Same failure class as the
                runAsUser check above, one field over.
              '';
            }
          ]
        else
          [
            {
              assertion = ps.env.PUID == toString ident.uid;
              message = ''
                nixstorage.reconciler.leaves."${path}" uses identity "${n}"
                (variant "puid" -- an s6-overlay/linuxserver.io-style image:
                starts as root, drops privilege itself via PUID/PGID). Its
                on-disk uid (${toString ident.uid}) does not match
                nixiam.posix.podSecurity.${n}.env.PUID (${ps.env.PUID}). If
                this ever drifts, the container's own entrypoint chowns its
                data to a DIFFERENT uid than this reconciler applies, and the
                two fight each other's ownership forever, once per restart
                and once per timer tick.
              '';
            }
            {
              assertion = ps.env.PGID == toString gid;
              message = ''
                nixstorage.reconciler.leaves."${path}" uses identity "${n}":
                its on-disk gid (${toString gid}) does not match
                nixiam.posix.podSecurity.${n}.env.PGID (${ps.env.PGID}).
              '';
            }
          ]
      )
    ) (attrNames cfg.leaves)
  );

  duplicatePathAssertions =
    let
      shared = filter (p: elem p (attrNames cfg.leaves)) (attrNames cfg.ownership);
    in
    map (p: {
      assertion = false;
      message = ''
        "${p}" is declared as BOTH nixstorage.reconciler.ownership and
        .leaves. A tree root (swept to one tree-wide owner) and an app
        leaf (swept to one identity, re-won AFTER every root pass) are
        mutually exclusive roles for the same path -- pick one.
      '';
    }) shared;

  # A self-pruned active path is a silent no-op, not a loud one: its own
  # `find "$path" -path "$path" -prune` stops at the top directory and
  # descends nowhere, which looks IDENTICAL in the log to "everything
  # already matched" -- this assertion is the only thing standing between
  # that and a tree that quietly never converges again.
  pruneOverlapAssertions =
    let
      activeRoots = attrNames (filterAttrs (p: s: rootReconcile p s) cfg.ownership);
      activeLeaves = attrNames (filterAttrs (p: s: leafReconcile p s) cfg.leaves);
      # `unique`: a path declared as BOTH a root and a leaf (already its own
      # separate assertion above) would otherwise appear in both lists and
      # report this exact same overlap twice.
      overlapping = unique (filter (p: elem p allPrune) (activeRoots ++ activeLeaves));
    in
    map (p: {
      assertion = false;
      message = ''
        "${p}" is declared as an ACTIVELY reconciled root/leaf, but also
        appears in the effective prune set (nixstorage.reconciler.prune,
        or a nixstorage.shape.datasets."${datasetKeyFor p}".prune = true
        dataset at the same path). Either drop it from prune, or mark it
        reconcile = false here instead of pruning it.
      '';
    }) overlapping;

in
{
  imports = [
    (import ./reconciler/options.nix {
      inherit lib reconcilePackage;
    })
  ];

  # Service wiring merges here; the mkMerge-vs-`//` rule still applies.
  config = mkMerge [
    {
      # Unconditional -- NOT gated behind `cfg.enable`, matching shape.nix's
      # and delivery.nix's own always-on assertions. A bad declaration (a
      # typo'd identity name, a self-pruned active leaf, two roles claiming
      # the same path) is exactly as real a mistake whether or not the timer
      # that would eventually act on it is currently enabled -- catching it
      # should never depend on that flag.
      assertions =
        absolutePathAssertions
        ++ identityExistenceAssertions
        ++ leafInvariantAssertions
        ++ ancestorTraversalAssertions
        ++ duplicatePathAssertions
        ++ pruneOverlapAssertions;

      # Same unconditional posture as `assertions` above, same reason: nixiam.posix state (c) is
      # exactly as real a defect whether or not the reconcile timer is currently enabled.
      warnings =
        (collectProbes [
          identitiesProbe
          groupsProbe
          podSecurityProbe
        ]).warnings;
    }
    service.config
  ];
}
