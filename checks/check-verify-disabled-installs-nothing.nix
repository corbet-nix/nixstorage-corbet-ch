# SPDX-License-Identifier: MIT OR Apache-2.0
{
  lib,
  check,
  cfg-valid,
  ...
}:
(check "verify/disabled-installs-nothing" (
  !(lib.any (
    p: lib.hasInfix "nixstorage-layout-verify" (p.name or "")
  ) cfg-valid.environment.systemPackages)
) "nixstorage-layout-verify was installed even though verify.enable defaults to false")
