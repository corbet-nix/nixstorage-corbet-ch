# SPDX-License-Identifier: MIT OR Apache-2.0
{ layoutBuildFails, check, ... }:
(check "partitions/non-last-null-sizeMiB-fails-the-build" (layoutBuildFails {
  nixstorage.layout.images.fixture = {
    sizeMiB = 8;
    partitions = [
      {
        name = "a";
        role = "raw";
        sizeMiB = null;
      }
      {
        name = "b";
        role = "raw";
        sizeMiB = 2;
      }
    ];
  };
}) "expected a non-final null sizeMiB to fail the build, but it succeeded")
