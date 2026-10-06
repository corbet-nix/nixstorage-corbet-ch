# SPDX-License-Identifier: MIT OR Apache-2.0
{
  pkgs,
  lib,
  roleCatalogue,
  buildImage,
  evalLayoutOnly,
  check,
  ...
}:
let

  # ── BUILD-level proof #1: the image builder actually builds a correct,
  #    real disk image -- a plain file, never a device. ───────────────────
  # Deliberately built straight from lib/image.nix, not through a NixOS
  # eval -- this is the one place this repo actually needs a real `sgdisk`/
  # `mkfs.vfat` run to happen, and going through a full NixOS toplevel to
  # get there would cost minutes for no extra coverage.
  testImage = buildImage {
    name = "check-fixture";
    sizeMiB = 8;
    partitions = [
      {
        name = "ESP";
        sizeMiB = 2;
        typeGuid = roleCatalogue.esp.typeGuid;
        formatted = "vfat";
        espLabel = "FIXESP";
      }
      {
        name = "raw-a";
        sizeMiB = null;
        typeGuid = roleCatalogue.raw.typeGuid;
        formatted = null;
        espLabel = null;
      }
    ];
  };

  layoutImageBuildProof =
    pkgs.runCommand "nixstorage-layout-image-build-proof"
      {
        nativeBuildInputs = [
          pkgs.util-linux
          pkgs.dosfstools
          pkgs.jq
          pkgs.coreutils
        ];
      }
      ''
        set -euo pipefail
        img=${testImage}

        actual_bytes=$(stat -c %s "$img")
        expected_bytes=$((8 * 1024 * 1024))
        [ "$actual_bytes" -eq "$expected_bytes" ] || { echo "FAIL: image is $actual_bytes bytes, expected $expected_bytes"; exit 1; }

        table="$(sfdisk --json "$img")"
        count=$(echo "$table" | jq '.partitiontable.partitions | length')
        [ "$count" -eq 2 ] || { echo "FAIL: expected 2 partitions, sfdisk reports $count"; exit 1; }

        esp_name=$(echo "$table" | jq -r '.partitiontable.partitions[0].name')
        esp_type=$(echo "$table" | jq -r '.partitiontable.partitions[0].type')
        [ "$esp_name" = "ESP" ] || { echo "FAIL: partition 0 name is '$esp_name', expected ESP"; exit 1; }
        [ "$(printf '%s' "$esp_type" | tr 'A-Z' 'a-z')" = "$(printf '%s' "${roleCatalogue.esp.typeGuid}" | tr 'A-Z' 'a-z')" ] \
          || { echo "FAIL: partition 0 type-GUID is $esp_type, expected ${roleCatalogue.esp.typeGuid}"; exit 1; }

        esp_start=$(echo "$table" | jq -r '.partitiontable.partitions[0].start')
        esp_size=$(echo "$table" | jq -r '.partitiontable.partitions[0].size')
        dd if="$img" of=esp.img bs=512 skip="$esp_start" count="$esp_size" status=none
        fsck.vfat -n esp.img >/dev/null || { echo "FAIL: the built ESP partition is not a valid FAT filesystem"; exit 1; }

        raw_name=$(echo "$table" | jq -r '.partitiontable.partitions[1].name')
        raw_start=$(echo "$table" | jq -r '.partitiontable.partitions[1].start')
        raw_size=$(echo "$table" | jq -r '.partitiontable.partitions[1].size')
        [ "$raw_name" = "raw-a" ] || { echo "FAIL: partition 1 name is '$raw_name', expected raw-a"; exit 1; }

        # The "raw" role must be left completely untouched -- every byte in
        # its data region still zero, proving lib/image.nix never writes into
        # a slot it has no business formatting.
        nonzero=$(dd if="$img" bs=512 skip="$raw_start" count="$raw_size" status=none | tr -d '\000' | wc -c)
        [ "$nonzero" -eq 0 ] || { echo "FAIL: raw-a is not all-zero ($nonzero non-zero byte(s))"; exit 1; }

        echo "nixstorage-layout: image-build proof PASSED (size, partition count, names, type-GUIDs, ESP filesystem validity, raw-slot emptiness)"
        touch $out
      '';

  # ── BUILD-level proof #2: a declared partUuid actually reaches the BUILT
  #    IMAGE's GPT, and SURVIVES A REBUILD -- on both sector-size paths. ──
  # The eval checks above prove the field is validated; only reading the
  # identity back out of a real, freshly built GPT proves it was honoured.
  # Built TWICE from the same declaration (two derivations differing only in
  # name) because "the value reaches the image" is not the property that
  # matters -- "a medium rewritten from an unchanged declaration is still the
  # same medium" is, and one build cannot show that. The two sector sizes are
  # two entirely different code paths in lib/image.nix (`sgdisk -u` at 512, an
  # `sfdisk` script `uuid=` field at 4096, which is the DEFAULT), so proving
  # one is no evidence whatsoever about the other.
  pinnedPartUuid = "6f7c1e5a-9b3d-4a20-8f11-2c4d5e6f7a8b";

  # One pinned partition and one that never mentions partUuid at all: the
  # latter proves the field stayed strictly opt-in at the BUILD level too,
  # and that lib/image.nix's `p.partUuid or null` keeps the standalone
  # `lib.buildLayoutImage` partition record backwards compatible for callers
  # who have never heard of this field.
  partUuidImage =
    sectorSize: build:
    buildImage {
      name = "check-partuuid-${toString sectorSize}-${build}";
      inherit sectorSize;
      sizeMiB = 8;
      partitions = [
        {
          name = "pinned";
          sizeMiB = 2;
          typeGuid = roleCatalogue.raw.typeGuid;
          formatted = null;
          espLabel = null;
          partUuid = pinnedPartUuid;
        }
        {
          name = "unpinned";
          sizeMiB = null;
          typeGuid = roleCatalogue.raw.typeGuid;
          formatted = null;
          espLabel = null;
        }
      ];
    };

  layoutPartUuidProof =
    pkgs.runCommand "nixstorage-layout-partuuid-proof"
      {
        nativeBuildInputs = [
          pkgs.util-linux
          pkgs.jq
          pkgs.coreutils
          pkgs.gnugrep
        ];
      }
      ''
        set -euo pipefail
        want=${pinnedPartUuid}
        fail=0

        # Compared lower-cased throughout: GPT stores 16 raw bytes, so which
        # case a given tool prints is a display artifact, never a difference in
        # identity -- the same reason modules/layout.nix accepts either.
        check_image() {
          img="$1"; sector="$2"; label="$3"
          table="$(sfdisk --sector-size "$sector" --json "$img")"
          pinned="$(echo "$table" | jq -r '.partitiontable.partitions[0].uuid' | tr 'A-Z' 'a-z')"
          unpinned="$(echo "$table" | jq -r '.partitiontable.partitions[1].uuid' | tr 'A-Z' 'a-z')"

          [ "$pinned" = "$want" ] \
            || { echo "FAIL: $label -- pinned partition's PARTUUID is '$pinned', expected '$want'"; fail=1; }
          echo "$unpinned" | grep -Eq '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' \
            || { echo "FAIL: $label -- the unpinned partition has no well-formed generated PARTUUID ('$unpinned')"; fail=1; }
          [ "$unpinned" != "$want" ] \
            || { echo "FAIL: $label -- the unpinned partition somehow carries the pinned GUID"; fail=1; }

          echo "$label: pinned=$pinned unpinned=$unpinned"
        }

        check_image ${partUuidImage 512 "a"} 512 "512 (sgdisk -u), build A"
        check_image ${partUuidImage 512 "b"} 512 "512 (sgdisk -u), build B"
        check_image ${partUuidImage 4096 "a"} 4096 "4096 (sfdisk uuid=), build A"
        check_image ${partUuidImage 4096 "b"} 4096 "4096 (sfdisk uuid=), build B"

        [ "$fail" -eq 0 ] || exit 1

        # The unpinned partition's own GUID is deliberately NOT asserted to
        # differ between builds: that it churns is sgdisk's/sfdisk's default
        # behaviour, not a property this repo requires of them. What is
        # asserted is the half that is this repo's business -- a pinned
        # identity is identical in every build, on every sector-size path.
        echo "nixstorage-layout: partUuid proof PASSED (a declared partUuid reaches the built GPT unchanged and survives a rebuild, on both the 512/sgdisk and 4096/sfdisk paths; an undeclared one still gets a generated GUID)"
        touch $out
      '';

  # ── BUILD-level proof #3: nixstorage-layout-verify actually detects a match AND
  #    a mismatch -- entirely inside the sandbox, no real device.
  # `readlink` is the one syscall-adjacent boundary that would otherwise
  # need a real /dev/disk/by-* entry (which a build sandbox cannot create);
  # faking exactly that one tool, and nothing else (sfdisk/jq run for
  # real, against the real testImage file), is the identical technique
  # nixboot's own checks/default.nix uses for its fake efibootmgr.
  testDevice = "/dev/disk/by-id/nixstorage-layout-test-fixture";

  fakeReadlink = pkgs.runCommand "nixstorage-layout-test-fake-readlink" { } ''
    mkdir -p $out/bin
    cat > $out/bin/readlink <<'SCRIPT'
    #!/bin/sh
    # Only ever called as: readlink -f <device>
    if [ "$2" = "@device@" ]; then
      echo "@image@"
    else
      exec @realReadlink@ "$@"
    fi
    SCRIPT
    substituteInPlace $out/bin/readlink \
      --replace '@device@' '${testDevice}' \
      --replace '@image@' '${testImage}' \
      --replace '@realReadlink@' '${pkgs.coreutils}/bin/readlink'
    chmod +x $out/bin/readlink
  '';

  # The real script, wrapped exactly the way modules/layout.nix wraps it -- obtained via a
  # real eval fixture (verify.enable = true), not rebuilt ad hoc here, so this proves the
  # MODULE's own default actually works, not just that layout-verify.sh in isolation can be
  # made to.
  verifyPkg =
    (evalLayoutOnly {
      nixstorage.layout.images.fixture = {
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
      nixstorage.layout.verify.enable = true;
      nixstorage.layout.verify.targets.fixture = {
        device = testDevice;
        image = "fixture";
      };
    }).nixstorage.layout.verify.package;

  matchingConfig = pkgs.writeText "nixstorage-layout-verify-match.json" (
    builtins.toJSON {
      targets.fixture = {
        device = testDevice;
        partitions = [
          {
            name = "ESP";
            typeGuid = roleCatalogue.esp.typeGuid;
            sizeMiB = 2;
          }
          {
            name = "raw-a";
            typeGuid = roleCatalogue.raw.typeGuid;
            sizeMiB = null;
          }
        ];
      };
    }
  );

  driftingConfig = pkgs.writeText "nixstorage-layout-verify-drift.json" (
    builtins.toJSON {
      targets.fixture = {
        device = testDevice;
        partitions = [
          # Wrong declared size (64 MiB instead of the real image's 2 MiB) --
          # everything else matches, isolating exactly one drifted field.
          {
            name = "ESP";
            typeGuid = roleCatalogue.esp.typeGuid;
            sizeMiB = 64;
          }
          {
            name = "raw-a";
            typeGuid = roleCatalogue.raw.typeGuid;
            sizeMiB = null;
          }
        ];
      };
    }
  );

  layoutVerifyDriftProof =
    pkgs.runCommand "nixstorage-layout-verify-detects-drift"
      {
        nativeBuildInputs = [
          pkgs.util-linux
          pkgs.jq
          pkgs.coreutils
        ];
      }
      ''
        set -uo pipefail

        export PATH="${fakeReadlink}/bin:$PATH"

        # `stdenv`'s own builder already runs with `-e` active around this
        # whole buildCommand -- the drift scenario is SUPPOSED to exit
        # non-zero, so its invocation is deliberately written as the
        # left-hand side of `||`, the one shell context `-e` exempts, or a
        # genuine drift detection would abort this very check instead of
        # being captured and asserted on.
        match_exit=0
        NIXSTORAGE_LAYOUT_VERIFY_CONFIG=${matchingConfig} ${verifyPkg}/bin/nixstorage-layout-verify > match.log 2>&1 || match_exit=$?
        cat match.log

        drift_exit=0
        NIXSTORAGE_LAYOUT_VERIFY_CONFIG=${driftingConfig} ${verifyPkg}/bin/nixstorage-layout-verify > drift.log 2>&1 || drift_exit=$?
        cat drift.log

        fail=0

        [ "$match_exit" -eq 0 ] || { echo "FAIL: matching config should exit 0, got $match_exit"; fail=1; }
        grep -q '^FAIL' match.log && { echo "FAIL: matching config produced a FAIL line"; fail=1; }

        [ "$drift_exit" -ne 0 ] || { echo "FAIL: drifting config should exit non-zero, got 0"; fail=1; }
        grep -q '^FAIL' drift.log || { echo "FAIL: drifting config produced no FAIL line at all"; fail=1; }

        [ "$fail" -eq 0 ] || exit 1

        echo "nixstorage-layout-verify: drift-detection proof PASSED (clean match exits 0 with no FAIL lines; a drifted size exits non-zero with a FAIL line)"
        touch $out
      '';
in
{
  inherit layoutImageBuildProof layoutPartUuidProof layoutVerifyDriftProof;
}
