# SPDX-License-Identifier: MIT OR Apache-2.0
{ layoutBuildFails, check, ... }:
(check "partitions/oversized-partitions-fail-the-build"
  (layoutBuildFails {
    nixstorage.layout.images.fixture = {
      sizeMiB = 4;
      partitions = [
        {
          name = "a";
          role = "raw";
          sizeMiB = 3;
        }
        {
          name = "b";
          role = "raw";
          sizeMiB = 3;
        }
      ];
    };
  })
  "expected partitions summing to more than sizeMiB (plus GPT overhead) to fail the build, but it succeeded"
)
