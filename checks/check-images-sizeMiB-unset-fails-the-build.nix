# SPDX-License-Identifier: MIT OR Apache-2.0
{ layoutBuildFails, check, ... }:
(check "images/sizeMiB-unset-fails-the-build" (layoutBuildFails {
  nixstorage.layout.images.fixture.partitions = [ ];
}) "expected an image with no sizeMiB to fail the build, but it succeeded")
