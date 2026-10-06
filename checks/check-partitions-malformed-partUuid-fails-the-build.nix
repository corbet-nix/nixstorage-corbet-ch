# SPDX-License-Identifier: MIT OR Apache-2.0
{ layoutBuildFails, check, ... }:
(check "partitions/malformed-partUuid-fails-the-build" (layoutBuildFails {
  nixstorage.layout.images.fixture = {
    sizeMiB = 8;
    partitions = [
      {
        name = "a";
        role = "raw";
        sizeMiB = null;
        partUuid = "not-a-guid";
      }
    ];
  };
}) "expected a malformed partUuid to fail the build, but it succeeded")

# The realistic typo, and the one a loose check would wave through: a
# correctly-shaped GUID with one digit lost in transcription.
