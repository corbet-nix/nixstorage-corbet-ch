# SPDX-License-Identifier: MIT OR Apache-2.0
{ layoutBuildFails, check, ... }:
(check "partitions/uppercase-partUuid-builds-fine"
  (
    !(layoutBuildFails {
      nixstorage.layout.images.fixture = {
        sizeMiB = 8;
        partitions = [
          {
            name = "a";
            role = "raw";
            sizeMiB = null;
            partUuid = "6F7C1E5A-9B3D-4A20-8F11-2C4D5E6F7A8B";
          }
        ];
      };
    })
  )
  "an uppercase 8-4-4-4-12 partUuid (what sgdisk -i prints) must be accepted -- GPT stores bytes, case is a display artifact"
)

# Deliberately upper vs lower: two spellings of ONE identity, which is
# exactly the duplicate a case-sensitive check would let through.
