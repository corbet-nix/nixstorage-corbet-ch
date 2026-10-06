# SPDX-License-Identifier: MIT OR Apache-2.0
{
  lib,
  check,
  cfg-valid,
  ...
}:
(check "partitions/partUuid-defaults-to-null"
  ((lib.elemAt cfg-valid.nixstorage.layout.images.fixture.partitions 0).partUuid == null)
  "partUuid must default to null (sgdisk/sfdisk keep generating one) -- anything else changes existing declarations"
)

# --- declared partitions must actually fit the declared image ----------
