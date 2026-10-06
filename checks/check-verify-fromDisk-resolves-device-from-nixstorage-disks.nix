# SPDX-License-Identifier: MIT OR Apache-2.0
{
  evalLayoutWithDisks,
  check,
  validImages,
  ...
}:
(check "verify/fromDisk-resolves-device-from-nixstorage-disks" (
  let
    cfg = evalLayoutWithDisks {
      nixstorage.layout.images = validImages;
      nixstorage.disks.pool0.device = "/dev/disk/by-id/example-pool0";
      nixstorage.layout.verify.targets.fixture = {
        fromDisk = "pool0";
        image = "fixture";
      };
    };
  in
  cfg.nixstorage.layout.verify.targets.fixture.device == "/dev/disk/by-id/example-pool0"
) "verify.targets.fixture.fromDisk = \"pool0\" did not resolve device from nixstorage.disks.pool0")

# --- an explicit device always wins over fromDisk's resolution ----------
# Non-negotiable per this design: changing a DEFAULT must never remove
# the ability to state the value directly.
