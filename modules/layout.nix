# SPDX-License-Identifier: MIT OR Apache-2.0
# modules/layout.nix
#
# The LAYOUT half of nixstorage: `options.nixstorage.layout` declares how
# a piece of media is CARVED -- a partition table, sizes, roles (an ESP, a
# raw slot, an encrypted region) -- the third leg alongside shape.nix
# (what a dataset IS) and delivery.nix (where it SURFACES). This is the
# provisioning question those two files each explicitly refuse to answer:
# shape.nix's own header states its invariant applies to an EXISTING
# dataset and that creating one is "a second, explicitly separate,
# explicitly gated operation"; this file is that operation, one layer
# further down, at the media level rather than the ZFS-pool level.
#
# `layout` lives in this same repo, not a standalone one, because PRE-POOL vs POST-POOL is a
# ZFS-SHAPED boundary, not an implementation-neutral one -- a real line, drawn in a place only
# ZFS has. Under LVM there is no pool for a partition table to precede: a PV is carved, grouped
# into a VG, and carved again into LVs, and "before the pool exists" names no single point in
# that lifecycle. The same holds for every other storage architecture a PUBLIC module family
# cannot enumerate in advance -- a hardware RAID controller presenting one opaque LUN, plain
# partitions with plain filesystems, btrfs's own multi-device volumes, bcachefs, an iSCSI target
# somebody else already carved before this host ever saw it. A repo boundary drawn from ONE
# implementation's lifecycle stages would bake that implementation into the option namespace,
# which is exactly what a namespace this generic must not do.
#
# What IS true independent of implementation is the LAYER, and the layer is what this repo is:
# storage sits between hosts and the consumers of data, and "which physical device is this"
# (disks.nix), "how is it carved" (this file), "what shape is the dataset that lands on it"
# (shape.nix), "who owns it" (reconciler.nix) and "where does it surface" (delivery.nix) are all
# facts about that ONE layer, however the layer happens to be built underneath.
#
# ⚠ `nixstorage.layout.*` MUST NEVER MOVE AGAIN WITHOUT SWEEPING EVERY CONSUMER IN THE SAME
# CHANGE. Consumers in this family read layout by NAME, defensively, the way every cross-module
# read here works: `config.nixstorage.layout.images or { }`. `nixboot`'s own `esp.fromLayout` and
# `nixvault`'s own `deviceFromLayout` both do exactly that -- and a defensive read across a
# renamed option path cannot fail loudly, by construction: `or { }` cannot tell "option absent"
# from "declared, empty", so a rename here would silently kill every consumer, on every host,
# with no error and no warning. Any future move of this option root has to update every reader
# in the same change, or repeat that exact failure.
#
# THE SAFETY MODEL, stated once here because every option and every script
# below exists to uphold it: **nixstorage never touches a block device.**
#
#   `nixstorage.layout.images.<name>` renders a declaration and EMITS AN
#   IMAGE -- a plain, ordinary FILE, built by `lib/image.nix` as a pure
#   Nix derivation. `sgdisk`/`sfdisk` and `mkfs.vfat -C` all operate on
#   that file directly; none of them are ever pointed at a device node
#   anywhere in this repo, and none of them need to be -- GPT tools do
#   their own file I/O at whatever byte offset the table says, and
#   `mkfs.vfat -C` CREATES a correctly-sized file from nothing. A bug in
#   this file, or in lib/image.nix, produces a bad FILE. It cannot produce
#   a lost pool, because there is no pool, and no device, anywhere in its
#   reach. See lib/image.nix's own header for exactly how (measured on a
#   real build, not assumed -- see studies/) and studies/ for the
#   write-up of the one non-obvious step (querying sgdisk's own alignment
#   decision back, rather than recomputing it by hand).
#
#   Writing that finished image to real media -- `dd`, `sgdisk --load-backup`
#   against a real disk, whatever a human's own tooling looks like -- is a
#   human act OUTSIDE this module, on purpose, the same boundary
#   nixvault's own SCOPE note draws around its own `nixvault.device`
#   ("provisioning that device is a disk-layout tool's job") and nixboot's
#   own ESP section draws around itself ("declared, never created --
#   nixboot does not partition"). This repo is that disk-layout tool, and
#   the one thing it will never do, in either direction, is perform that
#   write itself. There is no `nixstorage-layout-write` tool in this file.
#   Go looking for one; it does not exist, and that absence is the point.
#
#   `nixstorage.layout.verify` is the one acting surface this file DOES
#   ship, and it stays inside the safety model by construction: it only
#   ever READS a live device (`sfdisk --json`, a listing command) and
#   reports drift against the declaration -- PASS/FAIL/SKIP, the same
#   convention nixboot-verify and nixstorage's own reconciler.nix use, and
#   the same "declared, checked, never side-effected" split shape.nix's
#   own header draws for property convergence. It never writes, and it is
#   never wired to run as a side effect of `nixos-rebuild switch` or any
#   other activation path -- see `verify.enable`/`verify.onCalendar` below
#   for exactly how it is (and is not) reachable, mirroring
#   `nixstorage.reconciler`'s own enable/onCalendar shape in this same
#   repo. Device identity is asserted to be a `/dev/disk/by-*` path, never
#   a raw `/dev/sdX`/`/dev/nvmeXnY` -- checked twice, once by an
#   `assertions` entry here at eval time and again, defensively, by
#   modules/layout-verify.sh itself at run time (see that file's own
#   comment for why: never trust a rendered config file to still say what
#   the Nix eval that produced it said).
#
#   `verify.targets.<name>.device` MAY ALSO be left unset and resolved
#   instead via `fromDisk`, a name into `nixstorage.disks` (modules/
#   disks.nix, this same repo). That table exists precisely because three
#   repos once each retyped the same by-id string for the same physical
#   disk with nothing asserting they agreed -- see disks.nix's own header
#   for the incident. Before `fromDisk`, this file's `device` was a FOURTH
#   independent transcription of that same fact, inside the one repo whose
#   declared images are what eventually get written to real media -- so a
#   verify target checking the wrong disk because its own copy of the
#   by-id string had quietly drifted from `nixstorage.disks`' copy was
#   exactly as possible here as the cross-repo version disks.nix was built
#   to close. Read as `config.nixstorage.disks or { }`, never imported:
#   `nixosModules.layout` is exported STANDALONE (see flake.nix) precisely
#   so a consumer can use verify without ever hearing about `disks.nix`,
#   and that must keep working -- `fromDisk` left `null` (its default)
#   simply has nothing to resolve against, and `device` falls back to
#   being the same required, hand-typed field it always was.
#
# ROLES ARE A FIXED, REVIEWABLE CATALOGUE, NOT A FREE-FORM GUID FIELD --
# see lib/partition-roles.nix. A role answers "what is this slot for"
# (`esp`, `raw`, `luks`), never "what GPT type-GUID do I type" -- the same
# "options describe the question they answer" principle this repo's whole
# design system holds to elsewhere. Only `esp` ever gets real filesystem
# content (vfat, empty); `raw` and `luks` are carved and left completely
# untouched -- see lib/partition-roles.nix's own header for exactly why
# `luks` in particular is never `cryptsetup luksFormat`-ed here: that needs
# a key, and the only place a key may ever be generated is on the real,
# already-written-to-media host, by a human, at the console (nixvault's
# own `nixvault-create` lifecycle). Baking one into a world-readable Nix
# store path is not a shortcut this repo will ever take.
{
  lib,
  config,
  pkgs,
  ...
}:

with lib;

let
  cfg = config.nixstorage.layout;

  model = import ../lib/layout-model.nix {
    inherit lib pkgs;
    layoutCfg = cfg;
    disksCfg = config.nixstorage.disks or { };
  };

  inherit (model)
    imageNames
    resolvePartition
    resolvedPartitionsOf
    imageAssertions
    verifyTargetNames
    deviceIdentityAssertions
    deviceUnresolvedAssertions
    imageReferenceAssertions
    safeVerifyTargetNames
    renderedVerifyModel
    verifyConfigFile
    verifyPackage
    roleNames
    buildImage
    ;

  submodules = import ./layout/submodules.nix {
    inherit lib;
    inherit (model) resolvePartition buildImage roleNames;
    nsDisks = config.nixstorage.disks or { };
  };

  inherit (submodules) partitionModule imageModule verifyTargetModule;
in
{
  options.nixstorage.layout = {
    images = mkOption {
      type = types.attrsOf (types.submodule imageModule);
      default = { };
      description = ''
        Named disk images: how a piece of media is CARVED -- a partition
        table, sizes, roles. Pure declaration plus a computed, lazy
        `result` package; see this file's own header for the full safety
        model (a pure derivation emitting a plain file, never a device).
      '';
    };

    verify = {
      enable = mkEnableOption ''
        installing nixstorage-layout-verify: a read-only pass that compares
        a live device's actual GPT partition table against a declared
        nixstorage.layout image and reports PASS/FAIL/SKIP per partition.
        It never writes to the device it checks, and it is never wired to
        run as a side effect of activation -- see this file's own header
      '';

      package = mkOption {
        type = types.package;
        default = verifyPackage;
        description = ''
          The `nixstorage-layout-verify` package (wraps layout-verify.sh).
          Override only to pin/patch a build -- the wrapper deliberately
          carries no `set -e`/`pipefail` (see layout-verify.sh's own
          header), so replacing it with something built via
          `pkgs.writeShellApplication` would silently reintroduce
          abort-on-first-mismatch instead of checking every declared
          target in one run.
        '';
      };

      onCalendar = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "daily";
        description = ''
          systemd `OnCalendar=` for a recurring `nixstorage-layout-verify.timer`.
          `null` (default): no timer at all -- verification only ever runs
          on manual invocation (`nixstorage-layout-verify`, installed to
          `environment.systemPackages` whenever `enable` is true) or via
          `systemctl start nixstorage-layout-verify.service`. No guessed
          default cadence, the same reasoning as
          `nixstorage.reconciler.onCalendar`: even a read-only pass against
          real block devices is an operational decision for the operator,
          not a value this module should silently pick.
        '';
      };

      targets = mkOption {
        type = types.attrsOf (types.submodule verifyTargetModule);
        default = { };
        description = ''
          Which live devices should match which declared image, keyed by a
          short, descriptive name (becomes this device's own label in
          nixstorage-layout-verify's output). See `device` and `image`
          above for the two things each entry says.
        '';
      };
    };
  };

  config = mkMerge [
    {
      # Unconditional -- NOT gated behind `verify.enable`, matching
      # shape.nix's, delivery.nix's, and reconciler.nix's own always-on
      # assertions. A bad declaration (a raw /dev/sdX, a dangling image
      # reference, a size that doesn't fit) is exactly as real a mistake
      # whether or not the tool that would eventually read it is installed.
      assertions =
        imageAssertions
        ++ deviceUnresolvedAssertions
        ++ deviceIdentityAssertions
        ++ imageReferenceAssertions;
    }
    (mkIf cfg.verify.enable {
      environment.etc."nixstorage/layout-verify.json".source = verifyConfigFile;

      # The manual-invocation entry point, independent of the timer --
      # mirrors nixstorage.reconciler's own package/environment.systemPackages
      # wiring exactly.
      environment.systemPackages = [ cfg.verify.package ];

      systemd.services.nixstorage-layout-verify = {
        description = "Compare live media against nixstorage's declared layout (read-only; never writes)";
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${cfg.verify.package}/bin/nixstorage-layout-verify";
        };
        path = [
          pkgs.jq
          pkgs.util-linux
          pkgs.coreutils
        ];
      };

      systemd.timers.nixstorage-layout-verify = mkIf (cfg.verify.onCalendar != null) {
        description = "Periodic trigger for nixstorage-layout-verify.service";
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = cfg.verify.onCalendar;
          Persistent = true;
          RandomizedDelaySec = "5m";
        };
      };
    })
  ];
}
