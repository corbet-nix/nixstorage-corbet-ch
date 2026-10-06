# SPDX-License-Identifier: MIT OR Apache-2.0
{
  lib,
  check,
  cfg-verify-enabled,
  ...
}:
(check "verify/service-never-wanted-by-multi-user-target" (
  !(lib.elem "multi-user.target" (
    cfg-verify-enabled.systemd.services.nixstorage-layout-verify.wantedBy or [ ]
  ))
) "nixstorage-layout-verify.service must never run as a side effect of activation/boot")

# --- verify.targets.<name>.fromDisk: resolves device by name ------------
# The whole point of this option (see modules/layout.nix's own header): a verify target
# can name a nixstorage.disks entry instead of retyping its by-id path a second time, for
# the SAME physical disk -- closing the transcription risk of two independently-typed
# copies of one by-id path drifting apart.
