# SPDX-License-Identifier: MIT OR Apache-2.0
# modules/layout/submodules.nix -- image/partition/verify-target option schemas.
# Extracted verbatim from modules/layout.nix; outer-let bindings arrive as explicit
# arguments (same-file lexical closure replaced by an explicit interface).
{
  lib,
  resolvePartition,
  buildImage,
  nsDisks,
  roleNames,
}:

with lib;

let
  partitionModule = { ... }: {
    options = {
      name = mkOption {
        type = types.strMatching "^[A-Za-z0-9_.-]{1,36}$";
        example = "ESP";
        description = ''
          This partition's GPT partition name (`sgdisk -c`), and the value
          `nixstorage.layout.verify` compares a live device's own partition
          name against. Must be unique within its image (asserted). 36
          characters is GPT's own limit for a partition name.
        '';
      };

      role = mkOption {
        type = types.enum roleNames;
        example = "esp";
        description = ''
          Which entry in the fixed role catalogue (lib/partition-roles.nix)
          this slot is for -- answers "what is this for", never "what
          GPT type-GUID do I type"; the type-GUID is resolved from this
          name, never restated here. Available roles: ${concatStringsSep ", " roleNames}.
          See lib/partition-roles.nix for what each one actually means and,
          for "esp" specifically, exactly what does and does not get
          written into it.
        '';
      };

      sizeMiB = mkOption {
        type = types.nullOr types.ints.positive;
        default = null;
        example = 256;
        description = ''
          This partition's size, in MiB. `null` (the default) means
          "consume every remaining usable sector of the image" -- legitimate
          ONLY for the LAST partition in the list (asserted); every earlier
          partition needs an explicit size, or "the remainder" would be
          ambiguous about which one it belongs to.
        '';
      };

      partUuid = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "6f7c1e5a-9b3d-4a20-8f11-2c4d5e6f7a8b";
        description = ''
          This partition's UNIQUE GUID -- its IDENTITY: the value udev
          exposes as `/dev/disk/by-partuuid/<this>` and `blkid` prints as
          `PARTUUID=`.

          NOT the GPT TYPE GUID, which is a different field answering a
          different question ("what KIND of slot is this" -- an ESP, a
          Linux filesystem, a LUKS region) and is never typed on this
          option surface at all: it is resolved from `role` through the
          fixed catalogue in lib/partition-roles.nix. Every ESP on every
          disk in the world shares one type GUID; no two partitions
          anywhere may share a unique GUID. Conflating the two is the
          obvious mistake this pair of fields invites, so: `role` says
          what it IS, `partUuid` says WHICH ONE it is.

          Left `null` (the default), `sgdisk`/`sfdisk` mint a fresh random
          one at build time, and an image rebuilt from an UNCHANGED
          declaration comes back identical in size, position, type and
          name -- and different in identity. That is the failure this
          field exists to prevent, and its whole danger is that it is
          silent. A host boots from a removable medium whose ESP is
          partition 1; firmware records that ESP's PARTUUID. The medium is
          later rewritten from the same declaration. The ESP returns
          byte-identical in every visible respect under a new identity, so
          the recorded PARTUUID now resolves to nothing -- no `blkid` row,
          no `/dev/disk/by-partuuid` symlink -- while the medium is still
          physically plugged in. Boot tooling then refuses to touch a boot
          tree it can no longer reconcile, which is enough to block a
          system rebuild on that host outright. Pinning this is what makes
          a rebuilt medium the SAME medium.

          8-4-4-4-12 hexadecimal digits, EITHER CASE (asserted, and
          asserted unique within its image): GPT stores 16 raw bytes, not
          text, so case is purely a display artifact of whoever printed it
          -- `sgdisk -i` prints upper, `blkid` and udev print lower, and
          both transcribe to the same identity. Rejecting one of those two
          transcriptions would only punish an operator for which tool they
          copied from.

          Validated here at EVAL time rather than left to the image build,
          because the two builders disagree about malformed input and one
          of them disagrees silently: `sgdisk` ACCEPTS a malformed `-u`
          value, exits 0, and writes whatever hex digits it managed to
          scrape out of the string as the identity (measured: `not-a-guid`
          becomes `00000A0A-0000-0000-0000-000000000000`), while the 4Kn
          `sfdisk` path refuses the partition outright. A typo must not be
          allowed to decide identity on one path and fail the build on the
          other.
        '';
      };

      espLabel = mkOption {
        type = types.nullOr (types.strMatching "^[A-Z0-9_-]{1,11}$");
        default = null;
        example = "ESP";
        description = ''
          The FAT volume label this partition is formatted with. Only
          meaningful when `role = "esp"` (asserted) -- every other role is
          never formatted with any filesystem at all, so there is nothing
          here to label. 11 characters is FAT's own volume-label limit;
          left `null`, `mkfs.vfat` picks no label at all.
        '';
      };
    };
  };

  # `{ config, name, ... }`, not `{ ... }`: `result` is computed from THIS
  # submodule instance's own `sizeMiB`/`partitions` only, via its own
  # `config`, and `name` is the attribute key `attrsOf` supplies for free.
  # Deliberately NOT computed in the outer `let` from `cfg.images` (which
  # was tried first): reading `cfg.images` to decide what `nixstorage.
  # layout.images` itself should contain is a genuine cycle in the module
  # system's KEY resolution, not just a value-level one -- `attrsOf` must
  # know every config source's contributed keys before any one key's
  # submodule can be finalized, so a contribution whose own key set comes
  # from reading that same merged attrset can never resolve. Computing
  # `result` from this submodule's OWN fields sidesteps that entirely: it
  # depends only on `sizeMiB`/`partitions`, never on `result` or on the
  # sibling images this instance knows nothing about.
  imageModule = { config, name, ... }: {
    options = {
      sizeMiB = mkOption {
        type = types.nullOr types.ints.positive;
        default = null;
        example = 1024;
        description = ''
          The total size of this image, in MiB. No default (asserted
          below, not left to a bare "used but not defined" trace): how big
          a piece of media this image is meant to land on is exactly as
          host/device-specific a fact as nixboot's `loader.efiVariables` or
          nixvault's `device` -- guessing it here is how an image quietly
          stops fitting the media it was meant for.
        '';
      };

      sectorSize = mkOption {
        type = types.enum [
          512
          4096
        ];
        default = 4096;
        example = 512;
        description = ''
          The LOGICAL sector size of the medium this image is written to.

          THE POLICY: 4Kn is the default and the preferred shape. Use 512 only
          where the drive is natively 512e/512n, or where something downstream
          mandates it. Check the target before declaring:
          `cat /sys/block/<dev>/queue/logical_block_size`.

          THIS IS NOT COSMETIC. A GPT stores every partition boundary as a
          SECTOR NUMBER, so an identical table describes a byte layout eight
          times larger at 4096 than at 512. An image built for the wrong sector
          size does not degrade gracefully -- the header LBAs, the partition
          entries and the backup-header location all land at the wrong offsets,
          and the medium is not readable as partitioned at all.

          Real example from these hosts: the nixnas rescue stick is 512/512, and
          a laptop's NVMe is 4096/4096. The SAME declared layout therefore
          cannot produce one image serving both -- it needs two, differing only
          in this value.

          Mechanically, 4096 also changes which tool builds the table: `sgdisk`
          has no sector-size override when operating on a plain file (it assumes
          512, because normally it asks the kernel and a file has nobody to ask),
          so the 4Kn path uses `sfdisk --sector-size 4096` instead. See
          ../lib/image.nix for why the 512 path deliberately stays on sgdisk.
        '';
      };

      partitions = mkOption {
        type = types.listOf (types.submodule partitionModule);
        default = [ ];
        description = ''
          This image's partition table, in on-disk order. Empty is a
          legitimate, if unusual, answer -- a declared-but-not-yet-designed
          image, the same "documented, not decided" placeholder shape
          `nixstorage.shape.datasets.<name>.class = null` uses on the
          SHAPE side of this repo.
        '';
      };

      result = mkOption {
        type = types.package;
        readOnly = true;
        description = ''
          The built image: a single, plain, ordinary FILE (never a block
          device, never mounted, never touched by anything in this repo
          beyond the build that produced it) -- a pure derivation from
          `lib/image.nix`. Writing it to real media is a human act outside
          this module; see this file's own header for exactly why that
          write will never live here. This is a lazy attribute: nothing in
          this module ever forces it, so declaring `nixstorage.layout.images.*`
          costs nothing at eval time beyond the assertions above -- the
          image is only actually built the moment something (a human's own
          `nix build`, or a consumer's own `packages.<system>` output)
          asks for it by name.
        '';
      };
    };

    # Local to THIS submodule instance only -- see this module's own
    # comment above for why that locality is exactly what keeps it
    # non-circular. `resolvePartition` and `buildImage` arrive as explicit
    # arguments to this file (same values the outer `let` of
    # modules/layout.nix used to close over lexically).
    config.result = buildImage {
      inherit name;
      inherit (config) sectorSize;
      sizeMiB = if config.sizeMiB == null then 1 else config.sizeMiB;
      partitions = map resolvePartition config.partitions;
    };
  };

  verifyTargetModule = { config, ... }: {
    options = {
      fromDisk = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "pool0";
        description = ''
          Which `nixstorage.disks.<name>` entry (modules/disks.nix, this
          same repo) names this target's physical device, so `device`
          below can default from it instead of being retyped a fourth
          time -- see this file's own header for why a verify target is
          exactly the transcription disks.nix exists to remove.

          Left `null` (the default), `device` must be set directly --
          legitimate whenever this host has no `nixstorage.disks` table at
          all (e.g. `nixosModules.layout` imported standalone), or this
          target's medium genuinely isn't one of the physical disks named
          there (a loopback image under test, say).
        '';
      };

      device = mkOption {
        type = types.nullOr types.str;
        default =
          if config.fromDisk != null && nsDisks ? "${config.fromDisk}" then
            nsDisks."${config.fromDisk}".device
          else
            null;
        defaultText = lib.literalExpression ''
          the `device` of `nixstorage.disks.<fromDisk>`, when `fromDisk` is
          set and names a declared entry; otherwise `null` -- a `null`
          reaching activation is a hard eval failure (see
          deviceUnresolvedAssertions above), never a silently-accepted
          missing device
        '';
        example = "/dev/disk/by-id/example-target-uuid";
        description = ''
          The live device this target's declared image is expected to
          already have been written to. ALWAYS a stable `/dev/disk/by-*`
          symlink (by-id, by-uuid, by-partuuid, by-partlabel) -- never a
          raw `/dev/sdX`/`/dev/nvmeXnY`, which can silently point at a
          different physical disk after a reboot or a drive swap (asserted
          below, and checked again at runtime by
          modules/layout-verify.sh itself). `nixstorage-layout-verify`
          only ever READS this device -- see this file's own header for the
          full safety model.

          Set this directly to override `fromDisk`'s resolution, or to
          declare a target with no corresponding `nixstorage.disks` entry
          at all -- an explicit value here always wins over `fromDisk`,
          never the reverse.
        '';
      };

      image = mkOption {
        type = types.str;
        example = "example-host-esp";
        description = ''
          Which `nixstorage.layout.images.<name>` this device is expected
          to match. Must name an already-declared image (asserted) -- this
          is what lets `nixstorage-layout-verify` know what "correct" means
          for this device without restating the whole partition table a
          second time here.
        '';
      };
    };
  };
in
{
  inherit partitionModule imageModule verifyTargetModule;
}
