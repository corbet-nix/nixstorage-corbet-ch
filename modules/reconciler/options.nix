# SPDX-License-Identifier: MIT OR Apache-2.0
# modules/reconciler/options.nix -- option schema for nixstorage.reconciler.
# Extracted verbatim from modules/reconciler.nix; references only lib plus inner
# submodule configs and the explicitly passed `reconcilePackage` (the `package`
# option default), no outer-let bindings.
{ lib, reconcilePackage, ... }:

with lib;

{
  options.nixstorage.reconciler = {
    enable = mkEnableOption ''
      the nixstorage ownership/mode reconciler: a systemd oneshot (+
      optional timer) that converges real on-disk uid/gid and top-
      directory mode to this module's declared model
    '';

    package = mkOption {
      type = types.package;
      default = reconcilePackage;
      description = ''
        The `nixstorage-reconcile` package (wraps reconcile.sh). Override
        only to pin/patch a build -- the wrapper deliberately carries no
        `set -e`/`pipefail` (see this module's own header), so replacing
        it with something built via `pkgs.writeShellApplication` would
        silently reintroduce the exact abort-on-first-EACCES failure mode
        this module exists to avoid.
      '';
    };

    dryRun = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Pass `--dry-run` to every scheduled run of `nixstorage-reconcile`:
        print the full chown/chmod plan (including a count of mis-owned
        paths under every recursively-swept root/leaf) and change nothing
        on disk. Independent of the timer/manual-invocation split below --
        a manual `nixstorage-reconcile --dry-run` always works regardless
        of this setting, which only controls the SCHEDULED run's default.

        Recommended: after any change to `ownership`/`leaves`/`prune`, or
        after touching `nixstorage.shape.datasets.*.subtreeMountable`, run
        `nixstorage-reconcile --dry-run` by hand once and read the plan
        before trusting the next scheduled run to apply it for real. A
        `chown` is only reversible from a snapshot taken before it ran --
        there is no built-in undo.
      '';
    };

    ownership = mkOption {
      default = { };
      description = ''
        Tree ROOTS, keyed by absolute filesystem path (asserted). Each
        root is swept to ONE owner, and swept BEFORE every declared leaf
        (see `leaves` below for why the order is load-bearing, not
        arbitrary). `owner`/`group` may each independently be a literal
        numeric uid/gid string, OR a name resolved against
        `nixiam.posix.identities`/`nixiam.posix.groups` -- see those two
        options' own descriptions for exactly how each is looked up
        (checked by assertion, not left to fail as a raw missing-attribute
        trace).
      '';
      type = types.attrsOf (
        types.submodule {
          options = {
            owner = mkOption {
              type = types.str;
              example = "3000";
              description = ''
                A literal numeric uid (as a string, e.g. `"3000"`), or a name
                found in `nixiam.posix.identities.<name>.uid`. No default --
                every declared root needs an explicit, deliberate owner;
                silently defaulting one is exactly how a fresh tree ends up
                owned by whatever happened to be running when it was first
                created.
              '';
            };

            group = mkOption {
              type = types.str;
              example = "3000";
              description = ''
                A literal numeric gid (as a string), a name found in
                `nixiam.posix.groups.<name>` (a shared group, independent of
                any one identity), or a name found in
                `nixiam.posix.identities.<name>` (that identity's own resolved
                gid -- a User Private Group unless it overrides `gid`). No
                default, same reasoning as `owner`.
              '';
            };

            mode = mkOption {
              type = types.strMatching "^[0-7]{4}$";
              example = "2750";
              description = ''
                The tree root's mode, always as the full 4-digit octal form
                (setuid/setgid/sticky digit included even when it's `0`, e.g.
                `"0755"`) -- written out explicitly rather than a 3-digit
                form so every declared root visibly states whether it carries
                a special bit, instead of a reader having to know that a
                missing 4th digit means zero. Applied to the TOP DIRECTORY
                ONLY, never recursively -- see reconcile.sh's own
                `do_chmod_topdir` for why a recursive chmod would be actively
                wrong here (it would make every plain file underneath setgid
                and group-executable too), not just expensive.

                If `nixstorage.shape.datasets."<dataset-name-for-this-path>"`
                (see that module for the exact key translation) sets
                `subtreeMountable = true`, the o+x ("others" traverse) bit is
                forced into the EFFECTIVE mode actually written, regardless
                of what is typed here -- this field always reflects your
                intent, the reconciler is the one that adds the one bit a
                traversable subtree structurally requires.
              '';
            };

            recurse = mkOption {
              type = types.bool;
              example = true;
              description = ''
                `true`: this is a genuine content tree (a human's home
                directory, a media library) -- the owner's uid/gid must reach
                every file underneath it, because the uid that actually needs
                fixing lives in the CONTENT, not just the top directory.
                `false`: this is a container/parent directory whose own
                children are entirely owned by `leaves` below (e.g. an
                `/appdata` parent holding many independently-owned app
                directories) -- only the top directory itself is chowned/
                chmodded, never descended into. No default: every root needs
                an explicit, considered answer, because getting this backwards
                either recursively chowns thousands of files that belong to
                other identities (true when it should be false) or leaves an
                entire content tree's real files mis-owned forever (false
                when it should be true).
              '';
            };

            reconcile = mkOption {
              type = types.bool;
              default = true;
              description = ''
                `false`: this root is declared -- visible to the model, still
                checked by every structural assertion above -- but this pass
                must never chown or chmod it, because something else already
                owns its data's ownership lifecycle (a different, already-
                running system sharing this registry's numbering scheme; a
                human-managed exception). Automatically added to the
                aggregate prune set (see `prune` below) so that an ANCESTOR
                root's own recursive sweep does not silently "fix" this
                carve-out's ownership right back out from under whatever
                legitimately owns it.

                If `owner` names an identity, that identity's own
                `nixiam.posix.identities.<name>.reconcile` flag is ALSO
                consulted, and the more restrictive of the two always wins --
                you cannot force-enable reconciliation here against an
                identity that has declared itself off limits.
              '';
            };
          };
        }
      );
    };

    leaves = mkOption {
      default = { };
      description = ''
        App leaves, keyed by absolute filesystem path (asserted). Each
        leaf is swept to ONE identity, AFTER every declared root (so a
        leaf nested inside a recursing root's tree is re-won back to its
        own owner instead of being left at the tree owner from the roots
        pass), and, among leaves, SHALLOW paths before DEEP ones -- so a
        leaf nested inside ANOTHER declared leaf ends up owned by the
        more specific, innermost declaration, not the outer one.

        Deliberately no `owner`/`group`/`uid`/`gid` fields at all: a
        leaf's numbers are ALWAYS looked up from `identity`, never
        restated here. That is what makes the on-disk-uid vs
        k8s-runAsUser/PUID invariant this module asserts for every leaf
        checkable in the first place -- a leaf that could restate its own
        uid independent of the identity registry could restate a WRONG
        one, silently, with nothing left to check it against.
      '';
      type = types.attrsOf (
        types.submodule {
          options = {
            identity = mkOption {
              type = types.str;
              example = "myapp";
              description = ''
                Name in `nixiam.posix.identities`. This leaf's on-disk uid/gid
                ARE that identity's `uid`/resolved `gid`, full stop -- see
                this option group's own header for why there is no
                literal-number escape hatch here (there is one on
                `ownership.<path>.owner`/`.group`, deliberately, because a
                tree root's owner is often a human account with no
                Kubernetes workload behind it at all; an app leaf, by
                definition, always has exactly the identity that owns it).

                Whether this pass is actually allowed to touch this leaf's
                ownership is controlled entirely by
                `nixiam.posix.identities.<name>.reconcile` -- there is no
                separate per-leaf override; see that option's own
                description in nixiam for the two real shapes it covers.
              '';
            };

            mode = mkOption {
              type = types.strMatching "^[0-7]{4}$";
              example = "2770";
              description = ''
                Same 4-digit, top-directory-only mode as
                `ownership.<path>.mode` above -- see that option's own
                description for the full reasoning, all of which applies
                identically here.
              '';
            };
          };
        }
      );
    };

    prune = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = [ "/tank/media/archive-drive-a" ];
      description = ''
        Extra absolute paths (asserted) that no recursive pass -- neither
        `ownership`'s root sweep nor `leaves`' own sweep -- may ever
        descend beneath, merged with two other sources this module
        computes automatically: every
        `nixstorage.shape.datasets.<name>.prune = true` dataset (see that
        option's own description for the write-once/drive-managed-media
        safety story it exists for), and every declared root/leaf whose
        EFFECTIVE `reconcile` resolves to false (see `ownership.<path>.
        reconcile` and `leaves.<path>.identity`'s own descriptions for
        why that composition is load-bearing, not optional). Set this
        directly only for a path that needs pruning for a reason neither
        of those two sources already covers.
      '';
    };

    onCalendar = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "hourly";
      description = ''
        systemd `OnCalendar=` for a recurring `nixstorage-reconcile.timer`.
        `null` (default): no timer at all -- reconciliation only ever runs
        when invoked by hand (`nixstorage-reconcile`, installed into
        `environment.systemPackages` whenever `enable` is true) or via
        `systemctl start nixstorage-reconcile.service`. Deliberately no
        guessed default cadence: how often real `chown`/`chmod` calls are
        allowed to run unattended against real data is an operational
        decision for whoever owns that data, not a value this module
        should silently pick for you.
      '';
    };
  };
}
