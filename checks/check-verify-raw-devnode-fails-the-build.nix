# SPDX-License-Identifier: MIT OR Apache-2.0
{
  layoutBuildFails,
  check,
  validImages,
  ...
}:
(check "verify/raw-devnode-fails-the-build" (layoutBuildFails {
  nixstorage.layout.images = validImages;
  nixstorage.layout.verify.targets.fixture = {
    device = "/dev/sda1";
    image = "fixture";
  };
}) "expected a raw /dev/sda1 device path to fail the build, but it succeeded")
