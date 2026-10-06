# SPDX-License-Identifier: MIT OR Apache-2.0
{
  lib,
  check,
  cfg-verify-enabled,
  ...
}:
(check "verify/enable-installs-the-package" (lib.any
  (p: lib.hasInfix "nixstorage-layout-verify" (p.name or ""))
  cfg-verify-enabled.environment.systemPackages
) "nixstorage-layout-verify was not found in environment.systemPackages with verify.enable = true")
