# SPDX-License-Identifier: MIT OR Apache-2.0
{ layoutBuildFails, check, ... }:
(check "partitions/lowercase-partUuid-builds-fine" (
  !(layoutBuildFails {
    nixstorage.layout.images.fixture = {
      sizeMiB = 8;
      partitions = [
        {
          name = "a";
          role = "raw";
          sizeMiB = null;
          partUuid = "6f7c1e5a-9b3d-4a20-8f11-2c4d5e6f7a8b";
        }
      ];
    };
  })
) "a lowercase 8-4-4-4-12 partUuid (what blkid and udev print) must be accepted")
