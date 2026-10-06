# SPDX-License-Identifier: MIT OR Apache-2.0
# lib/reconcile-resolve.nix -- identity/group resolution for the reconciler.
# Extracted verbatim from modules/reconciler.nix; nixiam tables arrive as explicit
# arguments (no outer-let capture).
{
  lib,
  identities,
  groups,
  posixDeclared,
}:

with lib;

let
  # Mirrors nixiam.posix's own private `resolvedGid` (modules/posix.nix):
  # an unset `gid` is a User Private Group, numerically equal to `uid`.
  # Duplicated here rather than imported because it's three lines of pure
  # arithmetic on a value this module already has in hand -- not worth a
  # cross-repo function-sharing mechanism neither repo otherwise needs.
  identGid = ident: if ident.gid == null then ident.uid else ident.gid;

  isNumericStr = s: builtins.match "[0-9]+" s != null;

  availableIdentities =
    if identities == { } then "(none declared)" else concatStringsSep ", " (attrNames identities);

  notImportedHint = ''

    nixiam.posix.identities is not available in this configuration --
    either nixiam's posix module was never imported here at all, or it was
    but `identities` did not resolve (see any "did not resolve" warning
    this build produced, above, for which -- that is the one that means the
    option moved or was renamed, not simply "never imported"). Either
    import/fix it, or use a literal numeric uid/gid string here instead of
    a name.'';

  resolveOwnerUid =
    path: spec:
    if isNumericStr spec.owner then
      lib.toInt spec.owner
    else if identities ? ${spec.owner} then
      identities.${spec.owner}.uid
    else
      throw ''
        nixstorage.reconciler.ownership."${path}".owner = "${spec.owner}" is
        neither a literal numeric uid nor a name in nixiam.posix.identities.
        Declared identities: ${availableIdentities}.${optionalString (!posixDeclared) notImportedHint}
      '';

  # ⚠ A group NAME is resolved against two independent tables -- the cross-host
  # group registry first, then an identity's own UPG gid. If the same name
  # exists in BOTH with different numbers, silently preferring one is how a
  # tree ends up chowned to a gid nobody declared and nobody can find. NFS
  # AUTH_SYS passes gids numerically, so the wrong number does not fail
  # loudly at the mount -- it just grants or denies the wrong access on
  # another machine. Refuse the ambiguity instead of resolving it.
  ambiguousGroup =
    name: groups ? ${name} && identities ? ${name} && groups.${name} != identGid identities.${name};

  resolveOwnerGid =
    path: spec:
    if isNumericStr spec.group then
      lib.toInt spec.group
    else if ambiguousGroup spec.group then
      throw ''
        nixstorage.reconciler.ownership."${path}".group = "${spec.group}" is
        ambiguous: it names BOTH nixiam.posix.groups."${spec.group}"
        (gid ${toString (groups.${spec.group} or 0)}) AND
        nixiam.posix.identities."${spec.group}"
        (resolved gid ${
          toString (
            identGid (
              identities.${spec.group} or {
                uid = 0;
                gid = null;
              }
            )
          )
        }),
        and the two disagree.

        Resolving this silently would chown the tree to a gid that appears in
        neither table by intent. Either rename one of them, make the two
        numbers agree, or write the literal numeric gid here.
      ''
    else if groups ? ${spec.group} then
      groups.${spec.group}
    else if identities ? ${spec.group} then
      identGid identities.${spec.group}
    else
      throw ''
        nixstorage.reconciler.ownership."${path}".group = "${spec.group}" is
        neither a literal numeric gid, a name in nixiam.posix.groups, nor a
        name in nixiam.posix.identities (an identity's own resolved gid).
        Declared identities: ${availableIdentities}.${optionalString (!posixDeclared) notImportedHint}
      '';

  resolveLeafUid =
    path: spec:
    if identities ? ${spec.identity} then
      identities.${spec.identity}.uid
    else
      throw ''
        nixstorage.reconciler.leaves."${path}".identity = "${spec.identity}"
        was not found in nixiam.posix.identities. A leaf's uid/gid are ALWAYS
        looked up from the identity registry, never restated here -- that is
        what makes the on-disk-uid vs k8s-runAsUser/PUID invariant checkable
        at all (see this module's own per-leaf assertions).
        Declared identities: ${availableIdentities}.${optionalString (!posixDeclared) notImportedHint}
      '';

  resolveLeafGid =
    path: spec:
    if identities ? ${spec.identity} then
      identGid identities.${spec.identity}
    else
      throw "nixstorage.reconciler.leaves.\"${path}\".identity = \"${spec.identity}\" not found in nixiam.posix.identities (see the uid resolution error above for the full message).";

  # `reconcile=false` is ONE honest concept covering every carve-out case (a database owning its
  # own data directory's lifecycle, a path genuinely owned by a different system entirely):
  # "declared, visible, asserted against -- but this pass must never chown/chmod it." For a root,
  # that flag lives
  # locally (`ownership.<path>.reconcile`) because a root's owner can be a
  # bare literal uid with no identity behind it at all. For a LEAF, the
  # flag is never restated here: it is read straight from
  # `nixiam.posix.identities.<name>.reconcile` -- the identity's OWN
  # opinion on whether anything is allowed to touch its data's ownership,
  # which is the one and only place that opinion should live (see that
  # option's own description in nixiam for the two real shapes this
  # covers). A root whose `owner` happens to BE an identity name is
  # additionally gated by that identity's own flag too, on top of its
  # local one -- the more restrictive of the two always wins.
  rootReconcile =
    path: spec:
    spec.reconcile && (isNumericStr spec.owner || (identities.${spec.owner}.reconcile or true));

  leafReconcile = path: spec: identities.${spec.identity}.reconcile;

  # ── shape.nix cross-reference ────────────────────────────────────────
  # nixstorage.shape.datasets is keyed by the dataset's full ZFS path
  # exactly as `zfs list` shows it (e.g. "tank/media", no leading "/") --
  # see shape.nix's own `datasets` option description. This module's own
  # ownership/leaves keys are real filesystem paths (chown/chmod/find need
  # paths, not dataset names; a leaf in particular is very often just a
  # directory inside a LARGER dataset's tree, not a dataset of its own, so
  # dataset-name keying would not even be expressible for every leaf).
  # The translation between the two key spaces assumes plain ZFS
  # mountpoint inheritance -- dataset "tank/media" mounts at "/tank/media"
  # -- which is ZFS's own default behavior whenever nobody has set a
  # custom `mountpoint=` override anywhere in that dataset's ancestry.
  # ⚠ If a consumer's pool uses custom mountpoints that break this
  # assumption, this cross-reference silently finds no matching shape.nix
  # entry and `subtreeMountable`/dataset-level `prune` are simply never
  # picked up here -- there is no way for this module to detect that
  # mismatch on its own, the same honest limit shape.nix's own
  # ancestor-chain assertion documents for itself.
in
{
  inherit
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
}
