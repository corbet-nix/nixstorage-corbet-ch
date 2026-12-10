# SPDX-License-Identifier: MIT OR Apache-2.0
# outputs.nix -- flake outputs for nixstorage, imported by the thin flake.nix.
# Moved verbatim (comments included: the why-comments are standard-required).
{
  self,
  nixpkgs,
  nixiam,
  nixtest,
  nixhost,
}:

let
  lib = nixpkgs.lib;
  # x86_64 ONLY, and narrow on purpose rather than by omission.
  #
  # A declared system is a PROMISE that `nix flake check --all-systems` can keep. This flake
  # cannot keep it for aarch64: `checks` builds real derivations (the layout image builder
  # actually building an image, the verify script actually detecting drift), and evaluating
  # them for a foreign system is import-from-derivation -- so the evaluation needs an aarch64
  # builder before it can even produce the check, and neither a CI runner nor any host this
  # module set is written for has one.
  #
  # The previous list said "aarch64-linux" and nothing enforced it, because a bare `nix flake
  # check` silently omits the systems it cannot evaluate and still exits 0. The declaration was
  # therefore never true and never tested -- exactly the vacuous-green shape this family refuses
  # everywhere else. Narrowing the list is what makes `--all-systems` in ci.yml honest: every
  # system named below really is evaluated, and the check is red when it should be.
  #
  # This is not a portability claim about the modules -- shape/delivery/disks are pure schema.
  # It is a claim about what CI can PROVE. The module set drives the ZFS/SMR disk table of one
  # x86_64 host; if an aarch64 consumer ever appears, add it back together with a builder that
  # can evaluate it, not before.
  supportedSystems = [ "x86_64-linux" ];
  forAllSystems = lib.genAttrs supportedSystems;
  pkgsFor = system: import nixpkgs { inherit system; };
in
{
  # SIX independently toggleable modules under one `nixstorage.*` namespace -- same shape as
  # nixbackup's three (destinations/autobootstrap/monitor). `shape`, `delivery` and `disks`
  # are pure schema + assertion, no systemd unit, nothing to "enable" -- import any one on its
  # own to get validated, machine-readable declarations with zero runtime footprint.
  # `reconciler`, `layout`, and `scrub` are the three modules that actually act --
  # `reconciler` on ownership and top-directory mode only (see README's Status for the one
  # open gap: nothing yet runs the `zfs set` half `shape.nix`'s own model describes), `layout`
  # on nothing but READING a live device back (see modules/layout.nix's own header for the
  # full safety model -- it never writes to a block device, only ever to a plain file it
  # builds itself), and `scrub` on an idle-/RAM-/temperature-gated btrfs/xfs/zfs scrub
  # heartbeat (see modules/scrub.nix's own header) -- hence `default` for the common case of
  # wanting all six.
  #
  # `layout` lives here rather than in its own pre-pool repo because "pre-pool vs post-pool"
  # is a ZFS-SHAPED boundary: under LVM, hardware RAID presenting one opaque LUN, or plain
  # partitions, there is no equivalent line in the same place. What survives every
  # implementation is the LAYER, which is what this repo is. See modules/layout.nix's own
  # header for the full argument.
  nixosModules.shape = ./modules/shape.nix;
  nixosModules.delivery = ./modules/delivery.nix;
  # `probeFact`/`collectProbes` closed over here, before the module system ever sees the
  # result -- see the nixhost input comment above. The exported value is a plain module
  # function taking the usual `{ lib, config, pkgs, options, ... }`; nothing about consuming
  # it changes.
  nixosModules.reconciler = import ./modules/reconciler.nix {
    inherit (nixhost.lib) probeFact collectProbes;
  };
  nixosModules.disks = ./modules/disks.nix;
  nixosModules.layout = ./modules/layout.nix;
  # nixstorage.scrub -- idle-/RAM-/temperature-gated btrfs/xfs/zfs scrub
  # scheduling (modules/scrub.nix). NixOS-only (see that module's own
  # SCOPE note) -- deliberately absent from systemManagerModules below,
  # unlike its five siblings.
  nixosModules.scrub = ./modules/scrub.nix;
  # nixstorage.csrm -- runs csrm (Storage Resource Management, dry-run only in v1) as two timers; NixOS-only (systemd units), like scrub.
  nixosModules.csrm = ./modules/csrm.nix;
  nixosModules.default = {
    imports = [
      self.nixosModules.shape
      self.nixosModules.delivery
      self.nixosModules.reconciler
      self.nixosModules.disks
      self.nixosModules.layout
      self.nixosModules.scrub
      self.nixosModules.csrm
    ];
  };

  # Same five files, same schema, on system-manager's smaller option
  # surface. None of the five touches a NixOS-only primitive as
  # designed -- shape/delivery/disks are pure option declarations +
  # eval-time assertions, and both reconciler and layout.verify are
  # `systemd` oneshots + optional timers -- the same portability
  # argument nixshare's own client-side core makes for its watchdog.
  # UNCONFIRMED against a real system-manager-applied host (see
  # README's Non-goals); flagged rather than silently assumed, same
  # convention nixshare uses for its own equivalent caveat. `scrub` is
  # deliberately NOT among these five -- it drives systemd.timers plus a
  # generated heartbeat script against `/proc/loadavg`/`/proc/meminfo`
  # directly, with no system-manager equivalent attempted.
  systemManagerModules.shape = ./modules/shape.nix;
  systemManagerModules.delivery = ./modules/delivery.nix;
  # Same closed-over `probeFact`/`collectProbes` as nixosModules.reconciler above -- one
  # `import`, reused on both backends (the module body itself is backend-agnostic).
  systemManagerModules.reconciler = self.nixosModules.reconciler;
  systemManagerModules.disks = ./modules/disks.nix;
  systemManagerModules.layout = ./modules/layout.nix;
  systemManagerModules.default = {
    imports = [
      self.systemManagerModules.shape
      self.systemManagerModules.delivery
      self.systemManagerModules.reconciler
      self.systemManagerModules.disks
      self.systemManagerModules.layout
    ];
  };

  # The DRBD 9 userland of the storage platform: drbd-reactor (not in nixpkgs) and two fixes to
  # nixpkgs' own `drbd` and `coccinelle` (overlays/drbd.nix). A consumer that needs `pkgs.drbd-reactor`
  # or the fixed `pkgs.drbd` applies the overlay: `nixpkgs.overlays = [ nixstorage.overlays.drbd ];`.
  overlays.drbd = import ./overlays/drbd.nix;

  packages = forAllSystems (system: {
    drbd-reactor = (pkgsFor system).callPackage ./pkgs/drbd-reactor.nix { };
  });

  # The partition-role catalogue, exposed so a consumer can inspect or
  # validate it without re-reading the file -- same reason nixfs
  # exposes `lib.catalogue`.
  lib.partitionRoles = import ./lib/partition-roles.nix { };

  # The image builder itself, exposed standalone for anyone who wants a
  # `nixstorage.layout.images.<name>`-shaped derivation without going
  # through the NixOS/system-manager module system at all -- e.g. a
  # plain `packages.<system>.<name>` output built straight from this
  # function. modules/layout.nix is the only consumer that matters
  # inside this repo; this export is for everyone else:
  #
  #   inputs.nixstorage.lib.buildLayoutImage { pkgs = ...; } {
  #     name = "example"; sizeMiB = 256; partitions = [ ... ];
  #   }
  lib.buildLayoutImage = { pkgs }: import ./lib/image.nix { inherit pkgs; };

  # All six of this repo's modules, PLUS nixiam's posix identity
  # module -- the one thing nixstorage can name an owner/identity
  # reference to but must never define itself -- composed into one
  # system from examples/host, PLUS a handful of standalone eval-tests
  # for the parts a single composed-host check cannot exercise (the
  # image builder actually building, the verify script actually
  # detecting drift). See checks/default.nix for all of it, the same
  # split nixfs/nixvault/nixboot already use in this family.
  #
  # ⚠ nixiam's own posix/identity module (`nixiam.posix.identities`/`.groups`/`.podSecurity`
  # -- `modules/reconciler.nix`'s own declared cross-repo contract, see that file's header) is
  # real and shipped. `git+https://git.corbet.ch/corbet-nix/nixiam-corbet-ch.git` above is published and resolves
  # normally -- see flake.lock and README's "Why nixstorage depends on nixiam" section.
  checks = forAllSystems (
    system:
    import ./checks {
      pkgs = pkgsFor system;
      inherit
        lib
        nixpkgs
        self
        system
        nixiam
        nixtest
        ;
      shapeModule = self.nixosModules.shape;
      deliveryModule = self.nixosModules.delivery;
      reconcilerModule = self.nixosModules.reconciler;
      disksModule = self.nixosModules.disks;
      layoutModule = self.nixosModules.layout;
      scrubModule = self.nixosModules.scrub;
      csrmModule = self.nixosModules.csrm;
    }
  );

  formatter = forAllSystems (system: (pkgsFor system).nixfmt-rfc-style);
}
