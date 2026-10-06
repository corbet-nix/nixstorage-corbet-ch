# SPDX-License-Identifier: MIT OR Apache-2.0
{
  layoutBuildFails,
  check,
  validImages,
  ...
}:
(check "partitions/last-null-sizeMiB-builds-fine" (
  !(layoutBuildFails { nixstorage.layout.images = validImages; })
) "the base fixture's own trailing null sizeMiB (raw-a) must be legal")

# --- espLabel is meaningless (and rejected) off the esp role -----------
