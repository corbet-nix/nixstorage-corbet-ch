# SPDX-License-Identifier: MIT OR Apache-2.0
# modules/reconciler/service.nix -- rendered reconcile model + systemd service.
# Extracted verbatim from modules/reconciler.nix; every cross-binding arrives as an
# explicit argument. `./reconcile.sh` re-pointed to `../reconcile.sh` (new depth).
{
  lib,
  pkgs,
  cfg,
  allPrune,
  resolveOwnerUid,
  resolveOwnerGid,
  resolveLeafUid,
  resolveLeafGid,
  rootReconcile,
  leafReconcile,
  effectiveModes,
}:

with lib;

let
  # ── render the one JSON interface between Nix and reconcile.sh ────────
  # Same pattern this whole nix* family uses throughout (nixnet's
  # config.json, nixshare's watchdog.json): Nix computes and validates
  # everything at eval time, the script consumes one flat, already-
  # resolved JSON document at run time and contains no Nix-shaped logic of
  # its own at all.
  renderedModel = {
    roots = mapAttrs (path: spec: {
      uid = resolveOwnerUid path spec;
      gid = resolveOwnerGid path spec;
      mode = effectiveModes.${path};
      recurse = spec.recurse;
      reconcile = rootReconcile path spec;
    }) cfg.ownership;
    leaves = mapAttrs (path: spec: {
      uid = resolveLeafUid path spec;
      gid = resolveLeafGid path spec;
      mode = spec.mode;
      reconcile = leafReconcile path spec;
    }) cfg.leaves;
    prune = allPrune;
  };

  configFile = pkgs.writeText "nixstorage-reconcile.json" (builtins.toJSON renderedModel);

  reconcilePackage = pkgs.writeShellScriptBin "nixstorage-reconcile" (
    builtins.readFile ../reconcile.sh
  );

in
{
  config = mkIf cfg.enable {
    environment.etc."nixstorage/reconcile.json".source = configFile;

    # The manual-invocation entry point: `nixstorage-reconcile` (optionally
    # `--dry-run`) from any interactive shell, independent of the timer.
    environment.systemPackages = [ cfg.package ];

    systemd.services.nixstorage-reconcile = {
      description = "Converge on-disk ownership/mode to nixstorage's declared model";
      # No sandboxing directives (ProtectSystem, ProtectHome, DynamicUser,
      # ...) -- deliberately, same reasoning nixshare's own watchdog.service
      # documents for itself: this unit's entire job is `chown`/`chmod`
      # against real, arbitrary filesystem trees the operator declared,
      # which is exactly the access any hardening profile here would exist
      # to take away. Runs as root (systemd's default with no `User=` set).
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${cfg.package}/bin/nixstorage-reconcile" + optionalString cfg.dryRun " --dry-run";
      };
      # jq is the one binary this script needs that a bare NixOS host does
      # not already guarantee in a systemd unit's PATH (unlike chown/chmod/
      # find/xargs/stat, which come from coreutils/findutils and are part
      # of `environment.systemPackages`'s own closure on essentially every
      # real system already) -- `path` is the idiomatic NixOS way to widen
      # a single unit's PATH without touching the host's own.
      path = [
        pkgs.jq
        pkgs.coreutils
        pkgs.findutils
      ];
    };

    systemd.timers.nixstorage-reconcile = mkIf (cfg.onCalendar != null) {
      description = "Periodic trigger for nixstorage-reconcile.service";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.onCalendar;
        Persistent = true;
        # Spreads out an identical OnCalendar value shared across many
        # hosts -- avoids every host's chown/chmod pass
        # landing on the same wall-clock tick against a shared backing pool.
        RandomizedDelaySec = "5m";
      };
    };
  };

  inherit reconcilePackage;
}
