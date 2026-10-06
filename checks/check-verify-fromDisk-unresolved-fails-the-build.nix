# SPDX-License-Identifier: MIT OR Apache-2.0
{
  evalLayoutOnly,
  evalLayoutWithDisks,
  layoutWithDisksBuildFails,
  check,
  validImages,
  ...
}:
(check "verify/fromDisk-unresolved-fails-the-build"
  (layoutWithDisksBuildFails {
    nixstorage.layout.images = validImages;
    nixstorage.disks.pool0.device = "/dev/disk/by-id/example-pool0";
    nixstorage.layout.verify.targets.fixture = {
      fromDisk = "does-not-exist";
      image = "fixture";
    };
  })
  "expected fromDisk naming an undeclared nixstorage.disks entry to fail the build, but it succeeded"
)

# --- neither device nor fromDisk set still fails, disks module absent --
# Proves nixstorage.layout's own standalone-import claim (modules/layout.nix's own
# header): on a host that imports `nixosModules.layout` without `nixosModules.disks` at
# all (evalLayoutOnly, not evalLayoutWithDisks), device stays exactly as required as it
# was before fromDisk existed.
