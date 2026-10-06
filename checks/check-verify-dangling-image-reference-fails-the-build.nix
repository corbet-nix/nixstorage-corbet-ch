# SPDX-License-Identifier: MIT OR Apache-2.0
{
  layoutBuildFails,
  check,
  validImages,
  ...
}:
(check "verify/dangling-image-reference-fails-the-build" (layoutBuildFails {
  nixstorage.layout.images = validImages;
  nixstorage.layout.verify.targets.fixture = {
    device = "/dev/disk/by-id/example-fixture";
    image = "does-not-exist";
  };
}) "expected a verify target naming an undeclared image to fail the build, but it succeeded")

# --- verify.enable wiring: package installed, timer only when asked -----
