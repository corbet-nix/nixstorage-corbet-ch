# SPDX-License-Identifier: MIT OR Apache-2.0
{
  layoutBuildFails,
  check,
  validImages,
  ...
}:
(check "verify/no-device-no-fromDisk-fails-the-build-without-nixstorage"
  (layoutBuildFails {
    nixstorage.layout.images = validImages;
    nixstorage.layout.verify.targets.fixture = {
      image = "fixture";
    };
  })
  "expected a verify target with neither device nor fromDisk set to fail the build, but it succeeded"
)
