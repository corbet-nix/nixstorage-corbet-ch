# SPDX-License-Identifier: MIT OR Apache-2.0
{
  layoutBuildFails,
  check,
  validImages,
  ...
}:
(check "images/valid-fixture-builds-fine" (
  !(layoutBuildFails { nixstorage.layout.images = validImages; })
) "the base valid fixture should never fail the build on its own")

# --- partitions: duplicate names ----------------------------------------
