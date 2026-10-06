# SPDX-License-Identifier: MIT OR Apache-2.0
{ layoutBuildFails, check, ... }:
(check "partitions/truncated-partUuid-fails-the-build" (layoutBuildFails {
  nixstorage.layout.images.fixture = {
    sizeMiB = 8;
    partitions = [
      {
        name = "a";
        role = "raw";
        sizeMiB = null;
        partUuid = "6f7c1e5a-9b3d-4a20-8f11-2c4d5e6f7a8";
      }
    ];
  };
}) "expected a partUuid one hex digit short to fail the build, but it succeeded")
