# SPDX-License-Identifier: MIT OR Apache-2.0
{ layoutBuildFails, check, ... }:
(check "partitions/espLabel-on-non-esp-role-fails-the-build" (layoutBuildFails {
  nixstorage.layout.images.fixture = {
    sizeMiB = 8;
    partitions = [
      {
        name = "a";
        role = "raw";
        sizeMiB = null;
        espLabel = "NOPE";
      }
    ];
  };
}) "expected espLabel on a non-esp-role partition to fail the build, but it succeeded")

# --- partUuid: pins partition IDENTITY (never its type), validated here -
# `sgdisk` accepts a malformed -u value, exits 0, and writes whatever hex
# digits it scraped out of the string as the identity -- so eval time is
# the ONLY place a typo here can still be caught loudly. See
# modules/layout.nix's own `partUuid` description for the measurement.
