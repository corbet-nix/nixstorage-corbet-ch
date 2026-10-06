# SPDX-License-Identifier: MIT OR Apache-2.0
{ layoutBuildFails, check, ... }:
(check "partitions/exactly-fitting-partitions-build-fine" (
  !(layoutBuildFails {
    nixstorage.layout.images.fixture = {
      sizeMiB = 8;
      partitions = [
        {
          name = "a";
          role = "raw";
          sizeMiB = 6;
        }
      ];
    };
  })
) "6 MiB of partitions plus the 2 MiB reserved overhead should just fit an 8 MiB image")

# --- images.*.result is a real, lazily-built derivation, never forced --
