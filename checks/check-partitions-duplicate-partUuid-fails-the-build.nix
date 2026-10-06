# SPDX-License-Identifier: MIT OR Apache-2.0
{ layoutBuildFails, check, ... }:
(check "partitions/duplicate-partUuid-fails-the-build"
  (layoutBuildFails {
    nixstorage.layout.images.fixture = {
      sizeMiB = 8;
      partitions = [
        {
          name = "a";
          role = "raw";
          sizeMiB = 2;
          partUuid = "6f7c1e5a-9b3d-4a20-8f11-2c4d5e6f7a8b";
        }
        {
          name = "b";
          role = "raw";
          sizeMiB = null;
          partUuid = "6F7C1E5A-9B3D-4A20-8F11-2C4D5E6F7A8B";
        }
      ];
    };
  })
  "expected two partitions sharing one partUuid (differing only in case) to fail the build, but it succeeded"
)

# The field must stay strictly opt-in: an untouched declaration is
# unchanged by its existence, and reads back as null.
