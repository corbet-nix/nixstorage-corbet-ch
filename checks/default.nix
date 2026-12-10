# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/default.nix
#
# Two kinds of test, the same split nixboot's own checks/default.nix draws:
#
#   EVAL-TIME tests (`eval-tests`, `modules-evaluate`): each evaluates a real
#   configuration through NixOS's own eval-config.nix and inspects what the
#   module RENDERS, or whether forcing `system.build.toplevel` fails. Nothing
#   here boots anything -- these are entirely about selection and
#   validation, which are eval-time properties.
#
# A third kind, BUILD-level proofs against a real produced artifact
# (`layout-image-build-proof`, `layout-partuuid-proof`, `layout-verify-detects-drift`, in
# `./layout.nix`) --
# `nixstorage.layout` is the one module in this repo that produces a real disk image and
# reads real (if fake, for testing) media back. It lives here rather than in its own pre-pool
# repo because "pre-pool vs post-pool" is a ZFS-SHAPED boundary, and under LVM -- or any of the
# many other storage architectures a public module family cannot enumerate in advance --
# there is no equivalent line in the same place. See modules/layout.nix's own header for the
# full argument. `shape`/`delivery` remain pure schema, `reconciler` acts on ownership/mode
# via a real script (proving THAT script's own idempotence needs a real filesystem tree, not
# a build sandbox -- see `modules/reconcile.sh`'s own header), and `disks` is a pure table
# with no acting surface at all -- so every check in THIS file outside of `./layout.nix`'s own
# two build proofs remains eval-only.
#
# `disks-purity` (below, via `nixtest.lib.mkPurityChecks` inline) is a fourth kind, specific to `modules/disks.nix`
# only -- a generalisation of nixiam/modules/posix.nix's own `posix-purity` check group,
# mechanically proving the "pure table, no acting surface" claim two paragraphs up rather than
# leaving it as prose. Deliberately NOT applied to `shape`/`delivery` (in scope, but not asked
# for in this pass) or `reconciler` (a real systemd oneshot -- this check would be WRONG there).
{
  pkgs,
  lib,
  nixpkgs,
  self,
  system,
  nixiam,
  nixtest,
  shapeModule,
  deliveryModule,
  reconcilerModule,
  disksModule,
  layoutModule,
  scrubModule,
  csrmModule,
}:

let
  # Shared by every NixOS-eval fixture in this file, including the purity check's own bare/alone
  # comparison -- one definition, so the purity check's "bare" baseline is never allowed to
  # silently drift from the baseline every other eval-test in this file already uses.
  bareStubs = {
    boot.loader.grub.enable = false;
    fileSystems."/" = {
      device = "none";
      fsType = "tmpfs";
    };
    system.stateVersion = "25.05";
  };

  # ── NixOS eval fixtures ──────────────────────────────────────────────────
  # `evalShapeDeliveryReconciler`: shape+delivery+reconciler, WITHOUT nixiam --
  # every fixture below leaves nixstorage.reconciler untouched (default
  # disabled, no ownership/leaves declared), which reconciler.nix's own
  # header states is the one case that needs no nixiam import at all.
  evalShapeDeliveryReconciler =
    extraConfig:
    (import (nixpkgs + "/nixos/lib/eval-config.nix") {
      inherit system;
      modules = [
        shapeModule
        deliveryModule
        reconcilerModule
        extraConfig
        bareStubs
      ];
    }).config;

  # NixOS enforces assertions when `system.build.toplevel` is forced, not on
  # a bare read of `config.assertions` (a passive list) -- same reasoning as
  # every sibling project's own `nixosBuildFails` in this family. `seq`
  # reaches the wrapping throw without deep-forcing the whole system
  # closure.
  buildFails =
    extraConfig:
    !(builtins.tryEval (
      builtins.seq (evalShapeDeliveryReconciler extraConfig).system.build.toplevel true
    )).success;

  # `evalDisksOnly`: `nixstorage.disks` on its own -- this table has no
  # dependency on shape/delivery/reconciler (see modules/disks.nix's own
  # header: "nothing here partitions, formats, mounts, opens, or touches a
  # device in any way"), so its own assertions are exercised against the
  # smallest fixture that can force them, not the full composition.
  evalDisksOnly =
    extraConfig:
    (import (nixpkgs + "/nixos/lib/eval-config.nix") {
      inherit system;
      modules = [
        disksModule
        extraConfig
        bareStubs
      ];
    }).config;

  disksBuildFails =
    extraConfig:
    !(builtins.tryEval (builtins.seq (evalDisksOnly extraConfig).system.build.toplevel true)).success;

  # `evalScrubOnly`: `nixstorage.scrub` on its own -- no dependency on
  # shape/delivery/reconciler/disks, same reasoning as `evalDisksOnly`
  # above.
  evalScrubOnly =
    extraConfig:
    (import (nixpkgs + "/nixos/lib/eval-config.nix") {
      inherit system;
      modules = [
        scrubModule
        extraConfig
        bareStubs
      ];
    }).config;

  scrubBuildFails =
    extraConfig:
    !(builtins.tryEval (builtins.seq (evalScrubOnly extraConfig).system.build.toplevel true)).success;

  check = name: ok: detail: { inherit name ok detail; };

  # ── Mechanical purity: modules/disks.nix stays pure data, provably ────────────────────────────
  # See this file's own header for what this proves and why it is
  # scoped to `disks.nix` alone. `populatedConfig` is a realistic, non-default use of the table
  # (one real-shaped disk) -- not the composed-host example, which never declares
  # `nixstorage.disks` at all (see examples/host/configuration.nix).
  purityResults = nixtest.lib.mkPurityChecks {
    inherit
      lib
      nixpkgs
      system
      bareStubs
      ;
    label = "disks";
    modulePath = disksModule;
    populatedConfig = {
      nixstorage.disks.pool0 = {
        device = "/dev/disk/by-id/example-pool0";
        role = "pool-member";
      };
    };
    # Without `factPaths`, a derivation sitting in nixstorage.disks -- a package accidentally
    # assigned to `role`, say -- would pass silently. `nixstorage.disks` is precisely the fact
    # consumers read BY NAME, so it must be provably plain data or the by-name discipline rests on
    # nothing.
    factPaths = [ "nixstorage.disks" ];
  };

  # ── nixstorage.layout: eval-time checks + the two build-level proofs ────────────────────
  # Its eval-time checks feed the SAME combined `results`/`eval-tests` every other module in
  # this file already contributes to, rather than a standalone derivation of their own.
  layoutChecks = import ./layout.nix {
    inherit
      pkgs
      lib
      nixpkgs
      system
      disksModule
      bareStubs
      layoutModule
      ;
  };

  results =
    purityResults
    ++ layoutChecks.results
    ++ [
      # --- nixstorage.disks: /dev/sdX is refused, /dev/disk/by-* is fine ------
      (check "disks/raw-devnode-fails-the-build" (disksBuildFails {
        nixstorage.disks.pool0.device = "/dev/sdb";
      }) "expected a raw /dev/sdb device path in nixstorage.disks to fail the build, but it succeeded")

      (check "disks/by-id-device-builds-fine" (
        !(disksBuildFails { nixstorage.disks.pool0.device = "/dev/disk/by-id/example-pool0"; })
      ) "a /dev/disk/by-id/* nixstorage.disks entry should never fail the build on its own")

      # --- nixstorage.disks: one device, two names is refused -----------------
      # The exact anti-pattern this table exists to remove (see
      # modules/disks.nix's own header) -- two names resolving to the same
      # physical disk means two consumers can each believe they own it.
      (check "disks/duplicate-device-fails-the-build" (disksBuildFails
        {
          nixstorage.disks.pool0.device = "/dev/disk/by-id/example-same-disk";
          nixstorage.disks.pool1.device = "/dev/disk/by-id/example-same-disk";
        }
      ) "expected two nixstorage.disks names sharing one device path to fail the build, but it succeeded")

      (check "disks/distinct-devices-build-fine" (
        !(disksBuildFails {
          nixstorage.disks.pool0.device = "/dev/disk/by-id/example-pool0";
          nixstorage.disks.pool1.device = "/dev/disk/by-id/example-pool1";
        })
      ) "two nixstorage.disks entries naming two different devices should never fail the build")

      # --- nixstorage.scrub: a job's `group` must be declared in `groups` -----
      (check "scrub/undeclared-group-fails-the-build"
        (scrubBuildFails {
          nixstorage.scrub.enable = true;
          nixstorage.scrub.jobs.root = {
            fsType = "btrfs";
            target = "/";
            minCycleDays = 7;
            group = "missing";
          };
        })
        "expected a job referencing an undeclared nixstorage.scrub.groups name to fail the build, but it succeeded"
      )

      (check "scrub/declared-group-builds-fine" (
        !(scrubBuildFails {
          nixstorage.scrub.enable = true;
          nixstorage.scrub.groups.shared = { };
          nixstorage.scrub.jobs.root = {
            fsType = "btrfs";
            target = "/";
            minCycleDays = 7;
            group = "shared";
          };
        })
      ) "a job whose group IS declared in nixstorage.scrub.groups should never fail the build on its own")

      # --- nixstorage.scrub: no field may carry the internal ':'/',' job-line delimiter ---
      (check "scrub/delimiter-in-target-fails-the-build"
        (scrubBuildFails {
          nixstorage.scrub.enable = true;
          nixstorage.scrub.jobs.root = {
            fsType = "btrfs";
            target = "/tank:evil";
            minCycleDays = 7;
          };
        })
        "expected a nixstorage.scrub target containing ':' to fail the build (it would corrupt the internal job-line encoding), but it succeeded"
      )

      (check "scrub/plain-target-builds-fine"
        (
          !(scrubBuildFails {
            nixstorage.scrub.enable = true;
            nixstorage.scrub.jobs.root = {
              fsType = "btrfs";
              target = "/tank/archive";
              minCycleDays = 7;
            };
          })
        )
        "a plain nixstorage.scrub target with no delimiter characters should never fail the build on its own"
      )

      # --- nixstorage.scrub: the group-lock's own bash ${...} survives Nix's antiquotation ---
      # Regression pin for a real incident (2026-08-01): the lockfile line's
      # `${group:-__solo-$name}` was written WITHOUT the `''$` escape this module's
      # heartbeat string needs for a literal bash `${...}` (see the sibling
      # `''${nibble_min}min''${temp_devices:+...}` a few lines below it, which already
      # gets this right). Nix silently treats the un-escaped form as string interpolation of
      # something it can't actually parse as an expression, and rather than erroring, it strips
      # the braces and leaves the raw text behind -- so the rendered script read
      # `groups/group:-__solo-$name.lock`, not a real expansion. Bash still happily expanded the
      # bare `$name` in that leftover text (valid on its own), so every job silently got its own
      # unique, never-shared lockfile regardless of its declared `group` -- no eval error, no build
      # failure, fully invisible until the actual runtime lock files were inspected on a live host.
      # This is exactly the cross-job double-load protection the group mechanism exists for (see
      # the module header's ASM1166-port-multiplier rationale), so a silent regression here is not
      # cosmetic.
      (
        let
          grouped = evalScrubOnly {
            nixstorage.scrub = {
              enable = true;
              groups.relay = { };
              jobs.a = {
                fsType = "zfs";
                target = "poolA";
                group = "relay";
                minCycleDays = 7;
              };
            };
          };
          scriptText = builtins.readFile grouped.systemd.services.nixstorage-scrub-heartbeat.serviceConfig.ExecStart;
          expected = "groups/\${group:-__solo-$name}.lock";
        in
        check "scrub/group-lockfile-expansion-survives-antiquotation"
          (lib.strings.hasInfix expected scriptText)
          "expected the heartbeat script to contain the literal bash expansion 'groups/\${group:-__solo-\$name}.lock' -- if this fails, an un-escaped \${...} is being silently stripped again, and every job (grouped or not) is getting its own private, never-contended lockfile"
      )
    ];

  failed = builtins.filter (r: !r.ok) results;
  report = lib.concatMapStringsSep "\n" (r: "  - ${r.name}: ${r.detail}") failed;

  eval-tests =
    if failed != [ ] then
      throw ''
        nixstorage eval-tests FAILED (${toString (builtins.length failed)}/${toString (builtins.length results)}):
        ${report}
      ''
    else
      # Depending on `passedCount` forces `results`, so the tests genuinely
      # run under `nix flake check` rather than merely being defined.
      pkgs.runCommand "nixstorage-eval-tests" { passedCount = toString (builtins.length results); } ''
        echo "all $passedCount nixstorage eval tests passed"
        touch $out
      '';

  # ── the composed-host check: every real, implemented option, once ───────
  # A `lib.nixosSystem` composing all five modules plus nixiam's posix module against
  # examples/host/configuration.nix, discarding the drvPath's string context so this evaluates a
  # system rather than building one. nixiam.nixosModules.posix is a real, shipped module (see
  # README's Status) -- if that ever regresses, this is the one check that will say so by
  # refusing to evaluate.
  composedHost = lib.nixosSystem {
    inherit system;
    modules = [
      shapeModule
      deliveryModule
      reconcilerModule
      layoutModule
      scrubModule
      nixiam.nixosModules.posix
      ../examples/host/configuration.nix
    ];
  };

  modules-evaluate = pkgs.writeText "nixstorage-host-drvpath" (
    builtins.unsafeDiscardStringContext composedHost.config.system.build.toplevel.drvPath
  );
in
{
  inherit eval-tests modules-evaluate;

  # The shared private-pattern scan over this repo's own source, from the same nixtest fixture
  # `disks-purity` above comes from -- a fast-failing backstop against publishing the family's
  # already-known private values. It reads `self`, so it scans exactly what `nix flake check`
  # would publish.
  leak-check = nixtest.lib.mkLeakCheck {
    inherit pkgs;
    src = self;
  };
  # the heartbeat's idle gate, run for real against fixture /proc files (see ./scrub-idle-gate.nix)
  scrub-idle-gate = import ./scrub-idle-gate.nix {
    inherit
      pkgs
      lib
      nixpkgs
      system
      scrubModule
      bareStubs
      ;
  };
  # csrm renders its two oneshots and two timers, never a destructive subcommand, with the hardening that keeps it a reader (eval-time proof)
  csrm-renders =
    let
      cfg =
        (import (nixpkgs + "/nixos/lib/eval-config.nix") {
          inherit system;
          modules = [
            csrmModule
            {
              nixstorage.csrm = {
                enable = true;
                package = pkgs.hello;
                catalogue = pkgs.writeText "csrm-catalogue.toml" "";
                s3 = true;
              };
            }
            bareStubs
          ];
        }).config;
      exec = cfg.systemd.services.csrm.serviceConfig.ExecStart;
      deepExec = cfg.systemd.services.csrm-deep.serviceConfig.ExecStart;
      ok =
        lib.hasInfix "csrm run --s3 " exec
        && lib.hasInfix "--textfile /var/lib/node-exporter-textfile/csrm.prom" exec
        && lib.hasInfix "--deep" deepExec
        && !(lib.hasInfix "evict" exec)
        && !(lib.hasInfix "evict" deepExec)
        && cfg.systemd.services.csrm.serviceConfig.NoNewPrivileges
        && cfg.systemd.services.csrm.serviceConfig.ProtectSystem == "strict"
        && cfg.systemd.timers.csrm.timerConfig.OnUnitActiveSec == "10min"
        && cfg.systemd.timers.csrm-deep.timerConfig.OnCalendar == "*-*-* 03:40:00";
    in
    assert lib.assertMsg ok "nixstorage.csrm did not render the expected dry-run units and timers";
    pkgs.writeText "csrm-renders" "ok";
  # the DRBD overlay evaluates and carries both fixes: drbd has the host keyutils, coccinelle no broken pcre input (eval-time proof; nothing is built)
  drbd-overlay =
    let
      overlaid = pkgs.extend self.overlays.drbd;
      hasKeyutils = lib.any (d: (d.pname or "") == "keyutils") overlaid.drbd.buildInputs;
      noBrokenPcre = lib.all (
        d: (d.pname or "") != "pcre" || !(d.meta.broken or false)
      ) overlaid.coccinelle.buildInputs;
    in
    assert lib.assertMsg hasKeyutils "overlays.drbd: drbd does not take the host keyutils library";
    assert lib.assertMsg noBrokenPcre "overlays.drbd: coccinelle still has a broken pcre input";
    pkgs.writeText "drbd-overlay-drvpaths" (
      builtins.unsafeDiscardStringContext (
        lib.concatMapStringsSep "\n" (p: p.drvPath) [
          overlaid.drbd
          overlaid.drbd-reactor
          overlaid.coccinelle
        ]
      )
    );
  layout-image-build-proof = layoutChecks.layoutImageBuildProof;
  layout-partuuid-proof = layoutChecks.layoutPartUuidProof;
  layout-verify-detects-drift = layoutChecks.layoutVerifyDriftProof;
}
