# SPDX-License-Identifier: MIT OR Apache-2.0
{
  evalLayoutOnly,
  check,
  validImages,
  ...
}:
(check "verify/onCalendar-renders-a-timer" (
  let
    cfg = evalLayoutOnly {
      nixstorage.layout.images = validImages;
      nixstorage.layout.verify.enable = true;
      nixstorage.layout.verify.onCalendar = "daily";
      nixstorage.layout.verify.targets.fixture = {
        device = "/dev/disk/by-id/example-fixture";
        image = "fixture";
      };
    };
  in
  cfg.systemd.timers ? "nixstorage-layout-verify"
  && cfg.systemd.timers.nixstorage-layout-verify.timerConfig.OnCalendar == "daily"
) "verify.onCalendar = \"daily\" did not render a matching systemd timer")

# --- verify service is never wanted by activation/boot targets ----------
