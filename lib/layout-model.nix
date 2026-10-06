# SPDX-License-Identifier: MIT OR Apache-2.0
# lib/layout-model.nix -- pure layout derivations shared by modules/layout.nix
# and its submodule schemas. Extracted verbatim from modules/layout.nix;
# `cfg` renamed to `layoutCfg`, `config.nixstorage.disks or { }` arrives as `disksCfg`.
# Every other free binding is an explicit argument.
{
  lib,
  pkgs,
  layoutCfg,
  disksCfg,
}:

with lib;

let
  roleCatalogue = import ./partition-roles.nix { };
  roleNames = attrNames roleCatalogue;

  buildImage = import ./image.nix { inherit pkgs; };

  imageNames = attrNames layoutCfg.images;

  # ── per-image partition resolution: role -> {typeGuid, formatted} ──────
  resolvePartition =
    p:
    p
    // {
      typeGuid = roleCatalogue.${p.role}.typeGuid;
      formatted = roleCatalogue.${p.role}.formatted;
    };

  resolvedPartitionsOf = imageName: map resolvePartition layoutCfg.images.${imageName}.partitions;

  # ── assertions: per image ───────────────────────────────────────────────
  # Reserved for the mandatory leading alignment gap before the first
  # partition plus the negligible trailing GPT-footer reservation -- both
  # measured directly against a real `sgdisk` build (see studies/), not
  # guessed. This is a soft, EARLY sanity check: `sgdisk` itself is the
  # ultimate ground truth at BUILD time regardless (a config that still
  # doesn't fit fails the derivation loudly), the same "assertion catches
  # it early, the acting tool catches it again for real" doubling this
  # repo already uses for `subtreeMountable`.
  reservedOverheadMiB = 2;

  imageAssertions = concatMap (
    imageName:
    let
      image = layoutCfg.images.${imageName};
      partitions = image.partitions;
      n = length partitions;

      names = map (p: p.name) partitions;
      nameCounts = foldl' (acc: nm: acc // { ${nm} = (acc.${nm} or 0) + 1; }) { } names;
      duplicateNames = filter (nm: nameCounts.${nm} > 1) (unique names);

      # Every partition strictly BEFORE the last with sizeMiB = null --
      # only the LAST entry may ever leave it unset (meaning "consume
      # the remainder of the image").
      nonLastNullIndices = filter (i: i < n - 1 && (elemAt partitions i).sizeMiB == null) (
        range 0 (n - 1)
      );

      misplacedEspLabels = filter (p: p.espLabel != null && p.role != "esp") partitions;

      # `builtins.match` anchors the WHOLE string by itself (it returns
      # null unless the entire value matches), so no ^/$ is needed here,
      # unlike the `types.strMatching` patterns elsewhere in this file.
      malformedPartUuids = filter (
        p:
        p.partUuid != null
        &&
          builtins.match "[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}" p.partUuid
          == null
      ) partitions;

      # Compared case-INSENSITIVELY, for the same reason the format above
      # accepts either case: a GPT unique GUID is 16 raw bytes, so two
      # declarations differing only in the case of their hex digits are
      # not two identities, they are one identity typed twice -- and one
      # `/dev/disk/by-partuuid` symlink that resolves to whichever of the
      # two partitions udev happened to see last.
      declaredPartUuids = map (p: toLower p.partUuid) (filter (p: p.partUuid != null) partitions);
      partUuidCounts = foldl' (acc: u: acc // { ${u} = (acc.${u} or 0) + 1; }) { } declaredPartUuids;
      duplicatePartUuids = filter (u: partUuidCounts.${u} > 1) (unique declaredPartUuids);

      explicitSizes = map (p: p.sizeMiB) (filter (p: p.sizeMiB != null) partitions);
      explicitSum = foldl' (a: b: a + b) 0 explicitSizes;
      lastIsRemainder = n > 0 && (elemAt partitions (n - 1)).sizeMiB == null;
      # With a remainder partition the fit-check must be a STRICT
      # inequality: a remainder partition consuming exactly zero bytes
      # is not a partition, it's a declaration that describes nothing.
      fits =
        if lastIsRemainder then
          explicitSum + reservedOverheadMiB < image.sizeMiB
        else
          explicitSum + reservedOverheadMiB <= image.sizeMiB;
    in
    (optional (image.sizeMiB == null) {
      assertion = false;
      message = ''
        nixstorage.layout.images."${imageName}".sizeMiB is unset. No
        default: how big a piece of media this image is meant to land on
        is exactly as host/device-specific a fact as nixboot's
        `loader.efiVariables` or nixvault's `device` -- guessing it here
        is how an image quietly stops fitting the media it was meant for.
      '';
    })
    ++ (optional (duplicateNames != [ ]) {
      assertion = false;
      message = ''
        nixstorage.layout.images."${imageName}".partitions has duplicate
        name(s): ${concatStringsSep ", " duplicateNames}. Each
        partition name becomes its GPT partition name -- two partitions
        answering to the same name on the same image is not expressible
        on real media and is almost certainly a copy-paste mistake here.
      '';
    })
    ++ (optional (nonLastNullIndices != [ ]) {
      assertion = false;
      message = ''
        nixstorage.layout.images."${imageName}".partitions has sizeMiB
        left unset (null, meaning "consume the remainder of the image")
        on partition index(es) ${concatStringsSep ", " (map toString nonLastNullIndices)},
        not just the final entry. Only the LAST partition in the list may
        ever leave sizeMiB unset -- every earlier one needs its own
        explicit size, or "the remainder" is ambiguous about which of
        several partitions it belongs to.
      '';
    })
    ++ (optional (misplacedEspLabels != [ ]) {
      assertion = false;
      message = ''
        nixstorage.layout.images."${imageName}" sets espLabel on
        partition(s) ${concatStringsSep ", " (map (p: p.name) misplacedEspLabels)}
        whose role is NOT "esp". espLabel narrows the FAT volume label of
        an esp-role partition specifically -- it has nothing to label on
        a role that is never formatted vfat at all. Drop espLabel, or set
        role = "esp".
      '';
    })
    ++ (optional (malformedPartUuids != [ ]) {
      assertion = false;
      message = ''
        nixstorage.layout.images."${imageName}" sets a malformed partUuid
        on partition(s) ${
          concatMapStringsSep ", " (p: ''"${p.name}" = "${p.partUuid}"'') malformedPartUuids
        }.
        A GPT unique partition GUID is 8-4-4-4-12 hexadecimal digits, in
        either case -- e.g. "6f7c1e5a-9b3d-4a20-8f11-2c4d5e6f7a8b".

        Caught at eval rather than at image-build time because `sgdisk`
        does NOT reject a malformed -u value: it exits 0 and writes
        whatever hex digits it could scrape out of the string as this
        partition's identity, silently (the 4Kn `sfdisk` path, by
        contrast, refuses the partition outright -- a typo must not
        decide identity on one path and fail the build on the other).
        Note that partUuid is the partition's IDENTITY, never its TYPE:
        if what you meant to pin was the type-GUID, that comes from
        `role` and is never typed by hand here.
      '';
    })
    ++ (optional (duplicatePartUuids != [ ]) {
      assertion = false;
      message = ''
        nixstorage.layout.images."${imageName}".partitions declares the
        same partUuid more than once: ${concatStringsSep ", " duplicatePartUuids}
        (compared case-insensitively -- a GPT unique GUID is 16 raw
        bytes, so upper and lower case are the same identity). A unique
        partition GUID is the one field that must differ between any two
        partitions in existence: two sharing it means one
        `/dev/disk/by-partuuid` symlink that resolves to whichever of
        them udev saw last, which is exactly the identity ambiguity
        pinning partUuid at all is meant to remove. Every ESP on every
        disk sharing one GUID is the TYPE guid's job (`role`), not this.
      '';
    })
    ++ (optional (image.sizeMiB != null && n > 0 && !fits) {
      assertion = false;
      message = ''
        nixstorage.layout.images."${imageName}"'s declared partitions
        (explicit sizes summing to ${toString explicitSum} MiB${optionalString lastIsRemainder " plus a final remainder partition that would then get 0 MiB or less"}) do not fit within sizeMiB = ${toString image.sizeMiB}
        once the ${toString reservedOverheadMiB} MiB reserved for GPT's
        own leading-alignment and trailing-footer overhead is accounted
        for. Either raise images."${imageName}".sizeMiB, or shrink one of
        its partitions.
      '';
    })
  ) imageNames;

  # ── assertions: verify targets ──────────────────────────────────────────
  verifyTargetNames = attrNames layoutCfg.verify.targets;

  # `config.nixstorage.disks`, not imported: `nixstorage.disks` (modules/
  # disks.nix) lives in THIS repo, so unlike the nixiam cross-repo contract
  # reconciler.nix reads (see that file's own header), there is no reason
  # to go through a separate module boundary to reach it. Still read as
  # `or { }`, not assumed present, because `nixosModules.layout` is
  # exported STANDALONE and `systemManagerModules.layout` in this repo's
  # own flake.nix is a real, live example of exactly that: layout imported
  # without disks. On such a host `nsDisks` is `{ }`, no `fromDisk` below
  # ever resolves, and every `device` reverts to being required and
  # hand-typed, unchanged from before this option existed.
  nsDisks = disksCfg;

  deviceIdentityAssertions = concatMap (
    name:
    let
      t = layoutCfg.verify.targets.${name};
    in
    optional (t.device != null && !(hasPrefix "/dev/disk/by-" t.device)) {
      assertion = false;
      message = ''
        nixstorage.layout.verify.targets."${name}".device = "${t.device}"
        is not a /dev/disk/by-* path. Device identity here is ALWAYS a
        stable symlink (by-id, by-uuid, by-partuuid, by-partlabel) --
        never a raw /dev/sdX or /dev/nvmeXnY, which can silently point at
        a different physical disk after a reboot or a drive swap. See
        this module's own header for the full safety model.
      '';
    }
  ) verifyTargetNames;

  # `device == null` only ever happens here when BOTH the hand-typed field
  # and `fromDisk`'s resolution came up empty -- see `verifyTargetModule`'s
  # own `device` option below for exactly which of those two this is.
  # Caught here, deliberately, rather than left as a bare "used but not
  # defined" trace on `device` itself -- the same choice `imageModule`'s
  # own `sizeMiB` makes above, for the same reason: which live device a
  # verify target means is exactly as host-specific a fact, and a plain
  # module-system trace can't say WHY it's missing (typo'd `fromDisk`?
  # `nixstorage.disks` never imported? never set at all?) the way this
  # message can.
  deviceUnresolvedAssertions = concatMap (
    name:
    let
      t = layoutCfg.verify.targets.${name};
    in
    optional (t.device == null) {
      assertion = false;
      message = ''
        nixstorage.layout.verify.targets."${name}" has no device: neither
        `device` nor a resolving `fromDisk` is set.${
          optionalString (t.fromDisk != null) ''

            fromDisk = "${t.fromDisk}" was set but does not name an entry
            in nixstorage.disks. Declared disks: ${
              if nsDisks == { } then
                "(none -- is modules/disks.nix imported on this host at all?)"
              else
                concatStringsSep ", " (attrNames nsDisks)
            }.''
        }
        Either set device directly to a /dev/disk/by-* path, or set
        fromDisk to the name of an already-declared nixstorage.disks.<name>
        entry. Which live device nixstorage-layout-verify checks is exactly
        as host-specific a fact as nixstorage.layout.images."<name>".sizeMiB
        above -- guessing it here is how a verify run quietly checks the
        wrong disk, or none at all.
      '';
    }
  ) verifyTargetNames;

  imageReferenceAssertions = concatMap (
    name:
    let
      t = layoutCfg.verify.targets.${name};
    in
    optional (!(elem t.image imageNames)) {
      assertion = false;
      message = ''
        nixstorage.layout.verify.targets."${name}".image = "${t.image}",
        but nixstorage.layout.images has no such image declared. Declared
        images: ${if imageNames == [ ] then "(none)" else concatStringsSep ", " imageNames}.
      '';
    }
  ) verifyTargetNames;

  # Only targets actually reachable from BOTH assertion sets above are safe
  # to render below -- imageReferenceAssertions is what keeps a dangling
  # verify.targets.<name>.image from ever reaching here, and
  # deviceUnresolvedAssertions is the same guarantee for a `device` that
  # came up null (unset, with a `fromDisk` that didn't resolve either).
  # Without this second half, an unresolved target would still fail the
  # eval via the assertion above, but `renderedVerifyModel` below would
  # ALSO have already embedded a literal JSON `null` as that target's
  # device in the process of getting there -- harmless today only because
  # the assertion fires first, but not a rendering this file should ever
  # produce even transiently.
  safeVerifyTargetNames = filter (
    name:
    elem layoutCfg.verify.targets.${name}.image imageNames
    && layoutCfg.verify.targets.${name}.device != null
  ) verifyTargetNames;

  renderedVerifyModel = {
    targets = listToAttrs (
      map (
        name:
        let
          t = layoutCfg.verify.targets.${name};
        in
        nameValuePair name {
          device = t.device;
          partitions = map (p: { inherit (p) name typeGuid sizeMiB; }) (resolvedPartitionsOf t.image);
        }
      ) safeVerifyTargetNames
    );
  };

  verifyConfigFile = pkgs.writeText "nixstorage-layout-verify.json" (
    builtins.toJSON renderedVerifyModel
  );

  verifyPackage = pkgs.writeShellScriptBin "nixstorage-layout-verify" (
    builtins.readFile ../modules/layout-verify.sh
  );

in
{
  inherit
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
}
