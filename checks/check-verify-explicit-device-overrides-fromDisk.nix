# SPDX-License-Identifier: MIT OR Apache-2.0
{
  evalLayoutWithDisks,
  check,
  validImages,
  ...
}:
(check "verify/explicit-device-overrides-fromDisk" (
  let
    cfg = evalLayoutWithDisks {
      nixstorage.layout.images = validImages;
      nixstorage.disks.pool0.device = "/dev/disk/by-id/example-pool0";
      nixstorage.layout.verify.targets.fixture = {
        fromDisk = "pool0";
        device = "/dev/disk/by-id/example-explicit-override";
        image = "fixture";
      };
    };
  in
  cfg.nixstorage.layout.verify.targets.fixture.device == "/dev/disk/by-id/example-explicit-override"
) "an explicit verify.targets.fixture.device did not override fromDisk's resolved default")

# --- fromDisk naming a non-existent nixstorage.disks entry fails --------
