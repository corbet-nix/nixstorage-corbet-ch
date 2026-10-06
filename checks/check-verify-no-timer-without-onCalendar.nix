# SPDX-License-Identifier: MIT OR Apache-2.0
{ check, cfg-verify-enabled, ... }:
(check "verify/no-timer-without-onCalendar" (
  !(cfg-verify-enabled.systemd.timers ? "nixstorage-layout-verify")
) "a timer was rendered even though verify.onCalendar was left at its null default")
