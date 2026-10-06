# SPDX-License-Identifier: MIT OR Apache-2.0
{
  layoutBuildFails,
  check,
  validImages,
  ...
}:
(check "verify/by-id-device-builds-fine" (
  !(layoutBuildFails {
    nixstorage.layout.images = validImages;
    nixstorage.layout.verify.targets.fixture = {
      device = "/dev/disk/by-id/example-fixture";
      image = "fixture";
    };
  })
) "a /dev/disk/by-id/* device path should never fail the build on its own")

# --- verify.targets: image must reference a declared image --------------
