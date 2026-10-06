# SPDX-License-Identifier: MIT OR Apache-2.0
{ check, cfg-valid, ... }:
(check "images/result-is-a-derivation-without-forcing-a-build" (
  cfg-valid.nixstorage.layout.images.fixture.result.type or null == "derivation"
) "images.fixture.result did not evaluate to a derivation")

# --- verify.targets: device identity must be a stable symlink -----------
