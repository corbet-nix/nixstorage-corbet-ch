# SPDX-License-Identifier: MIT OR Apache-2.0
{ layoutBuildFails, check, ... }:
(check "partitions/duplicate-names-fail-the-build" (layoutBuildFails {
  nixstorage.layout.images.fixture = {
    sizeMiB = 8;
    partitions = [
      {
        name = "dup";
        role = "raw";
        sizeMiB = 2;
      }
      {
        name = "dup";
        role = "raw";
        sizeMiB = null;
      }
    ];
  };
}) "expected two partitions sharing a name to fail the build, but it succeeded")

# --- partitions: only the LAST entry may leave sizeMiB null -------------
