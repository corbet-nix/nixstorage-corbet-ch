# SPDX-License-Identifier: MIT OR Apache-2.0
{
  pkgs,
  lib,
  nixpkgs,
  system,
  layoutModule,
  disksModule,
  bareStubs,
}:

let
  roleCatalogue = import ../lib/partition-roles.nix { };
  buildImage = import ../lib/image.nix { inherit pkgs; };

  # ── NixOS eval fixtures ──────────────────────────────────────────────────
  # `evalLayoutOnly`: nixstorage.layout, alone -- every fixture below that does NOT
  # specifically exercise `fromDisk` uses this one, proving `nixstorage.layout`
  # works with no `nixstorage.disks` table anywhere in the composed system
  # at all (the exact claim modules/layout.nix's own header makes about
  # a host that imports `nixosModules.layout` standalone, without `disks`).
  evalLayoutOnly =
    extraConfig:
    (import (nixpkgs + "/nixos/lib/eval-config.nix") {
      inherit system;
      modules = [
        layoutModule
        extraConfig
        bareStubs
      ];
    }).config;

  # NixOS enforces assertions when `system.build.toplevel` is forced, not on
  # a bare read of `config.assertions` (a passive list) -- same reasoning as
  # every sibling project's own `nixosBuildFails` in this family. `seq`
  # reaches the wrapping throw without deep-forcing the whole system
  # closure (in particular, never forces any `images.*.result` derivation).
  layoutBuildFails =
    extraConfig:
    !(builtins.tryEval (builtins.seq (evalLayoutOnly extraConfig).system.build.toplevel true)).success;

  # `evalLayoutWithDisks`: layout PLUS the real `nixstorage.disks` table (modules/disks.nix,
  # this same repo) -- used only by the fixtures below that specifically exercise
  # `nixstorage.layout.verify.targets.<n>.fromDisk` resolving against a sibling disks table.
  # `disksModule` is not a foreign table to imitate -- it is the exact same module the
  # `disks/*` checks above already compose for their own fixtures, so this one just imports
  # it directly, same as they do.
  evalLayoutWithDisks =
    extraConfig:
    (import (nixpkgs + "/nixos/lib/eval-config.nix") {
      inherit system;
      modules = [
        layoutModule
        disksModule
        extraConfig
        bareStubs
      ];
    }).config;

  layoutWithDisksBuildFails =
    extraConfig:
    !(builtins.tryEval (builtins.seq (evalLayoutWithDisks extraConfig).system.build.toplevel true))
    .success;

  check = name: ok: detail: { inherit name ok detail; };

  # A small, complete, VALID layout -- the base every "and one thing about
  # it is wrong" fixture below starts from and mutates exactly one field of.
  validImages = {
    fixture = {
      sizeMiB = 8;
      partitions = [
        {
          name = "ESP";
          role = "esp";
          sizeMiB = 2;
          espLabel = "FIXESP";
        }
        {
          name = "raw-a";
          role = "raw";
          sizeMiB = null;
        }
      ];
    };
  };

  cfg-valid = evalLayoutOnly { nixstorage.layout.images = validImages; };

  cfg-verify-enabled = evalLayoutOnly {
    nixstorage.layout.images = validImages;
    nixstorage.layout.verify.enable = true;
    nixstorage.layout.verify.targets.fixture = {
      device = "/dev/disk/by-id/example-fixture";
      image = "fixture";
    };
  };

in
{
  inherit
    pkgs
    lib
    nixpkgs
    system
    layoutModule
    disksModule
    bareStubs
    roleCatalogue
    buildImage
    evalLayoutOnly
    layoutBuildFails
    evalLayoutWithDisks
    layoutWithDisksBuildFails
    check
    validImages
    cfg-valid
    cfg-verify-enabled
    ;
}
