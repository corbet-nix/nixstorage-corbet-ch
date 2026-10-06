# SPDX-License-Identifier: MIT OR Apache-2.0
# modules/scrub.nix
#
# THE INTEGRITY-VERIFICATION LEG of nixstorage's own thesis (see repo
# README): shape.nix converges what a dataset IS, delivery.nix converges
# where it SURFACES, reconciler.nix converges WHO owns it, and this file
# converges WHETHER its bits are still what they were written as --
# idle-, RAM-, and temperature-gated scrub scheduling for btrfs/xfs/zfs
# volumes, so a scrub actually gets a turn on a real host with real
# contention instead of either hogging it or never running at all.
#
# Constraints this scheduling has to satisfy: ordering cannot rely on declaration order (Nix
# attrsets have no preserved key order -- `attrNames` sorts lexicographically, so "run the SMR
# drives before the big pool" cannot be encoded by write-order alone -- priority is explicit, see
# `jobNames` below); xfs_scrub, unlike btrfs/zfs, has no way to checkpoint mid-run, so an xfs job
# runs to completion within one heartbeat invocation rather than nibbling like the other two; and
# any job with `tempDevices` set gets continuous thermal monitoring so this module cannot collide
# with an operator's own separately-paced scrub tooling on a shared, thermally-sensitive drive.
#
# A single frequent heartbeat (default every 10 min) checks weekday,
# system load, available RAM, and — for any job with `tempDevices` set —
# drive temperature via `smartctl`. If all are comfortable, it walks the
# due jobs in priority order and advances the first one it can. For
# btrfs/zfs (which CAN checkpoint) that is one small nibble (default 10
# min, re-checked periodically during the nibble). If that nibble runs to
# its full budget, the tick ends there — one job, one turn, as before. But
# if conditions degrade MID-nibble (load/RAM/weekday/temperature) and the
# job has to pause early, it YIELDS the rest of this tick to the next due
# job instead of ending the tick — a job that keeps getting cut short
# right after starting can no longer sit at the front of the priority
# order and starve everything behind it forever (see "yield on interrupt"
# below). For xfs (which CANNOT checkpoint across separate heartbeat
# invocations) the job instead runs to completion within this one
# invocation — potentially hours on a multi-TB drive — but is
# continuously monitored and paced with SIGSTOP/SIGCONT if weekday/load/
# RAM/temperature degrade mid-run, so it is never long-UNWATCHED, just
# long. xfs jobs do NOT yield while the process is still alive (running or
# paused) — see the xfs branch below for why that would cost, not save,
# progress — but DO yield once it has actually exited without a clean
# pass (rc != 0), for the same reason an interrupted btrfs/zfs nibble
# yields: staying "due" forever and re-winning priority every tick is
# exactly the failure this mechanism exists to prevent, and by the time
# the process has exited there is no progress left to protect.
#
# SCOPE: this module is NixOS-only (no system-manager backend). It reads
# `/proc/loadavg`/`/proc/meminfo`, drives `btrfs`/`zpool`/`xfs_scrub`
# directly via a generated systemd oneshot + timer, and has no equivalent
# on a non-NixOS host managing its own scrub scheduling some other way.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.nixstorage.scrub;

  enabledJobs = lib.filterAttrs (_: j: j.enable) cfg.jobs;

  # Explicit priority, NOT declaration order -- Nix attrsets have no
  # preserved insertion order (attrNames sorts lexicographically), so a
  # relay like "SMR drives, then a big HDD pool, then an SSD mirror"
  # cannot be encoded by write-order alone. Ties broken by name for
  # determinism.
  jobNames = map (p: p.name) (
    lib.sort (a: b: a.priority < b.priority || (a.priority == b.priority && a.name < b.name)) (
      lib.mapAttrsToList (n: j: {
        name = n;
        priority = j.priority;
      }) enabledJobs
    )
  );

  usedFsTypes = lib.unique (lib.mapAttrsToList (_: j: j.fsType) enabledJobs);
  anyThermal = lib.any (j: j.tempDevices != [ ]) (lib.attrValues enabledJobs);

  # Delimiter note: names/paths/pool names are not EXPECTED to contain a
  # literal ":" in any real deployment, but nothing ENFORCES that -- guarded
  # instead by the assertion below, which rejects any field containing the
  # delimiter at eval time rather than silently corrupting the parsed
  # fields at runtime.
  jobLine =
    name:
    let
      j = cfg.jobs.${name};
    in
    "${name}:${j.fsType}:${j.target}:${
      if j.group == null then "" else j.group
    }:${toString j.nibbleMinutes}:${toString j.minCycleDays}:${
      if j.xfsAutoRepair then "1" else "0"
    }:${lib.concatStringsSep "," j.tempDevices}:${toString j.tempPaceC}:${toString j.tempResumeC}";

  heartbeat = import ./scrub/heartbeat.nix {
    inherit
      lib
      pkgs
      cfg
      enabledJobs
      jobNames
      usedFsTypes
      anyThermal
      jobLine
      ;
  };
in
{
  imports = [ ./scrub/options.nix ];

  config = lib.mkIf cfg.enable {
    assertions =
      (lib.mapAttrsToList (n: j: {
        assertion = j.group == null || lib.hasAttr j.group cfg.groups;
        message = "nixstorage.scrub.jobs.${n}.group = \"${toString j.group}\" is not declared in nixstorage.scrub.groups.";
      }) cfg.jobs)
      ++ (
        let
          hasDelimiter = s: lib.hasInfix ":" s || lib.hasInfix "," s;
        in
        lib.mapAttrsToList (n: j: {
          assertion =
            !(hasDelimiter n)
            && !(hasDelimiter j.target)
            && (j.group == null || !(hasDelimiter j.group))
            && !(lib.any hasDelimiter j.tempDevices);
          message = "nixstorage.scrub.jobs.${n}: name/target/group/tempDevices must not contain ':' or ',' -- these delimit the internal job encoding.";
        }) cfg.jobs
      );

    systemd.services.nixstorage-scrub-heartbeat = {
      description = "nixstorage scrub heartbeat -- nibble one due job if idle, RAM, and temperature allow";
      serviceConfig = {
        Type = "oneshot";
        Nice = 19;
        IOSchedulingClass = "idle";
        ExecStart = "${heartbeat}";
        # Default systemd start-timeout (90s) would SIGKILL this well before
        # any real nibble (5-10+ min) reaches its own cancel/pause/stamp
        # code -- and an xfs job (no checkpoint, runs to completion in one
        # invocation, media-scans every data sector) can legitimately take
        # many hours on a multi-TB drive. Bounded generously, not left at
        # "infinity", so a genuinely wedged scrub command still gets reaped
        # eventually.
        TimeoutStartSec = "48h";
        # Default KillMode (control-group) would kill the backgrounded
        # xfs_scrub child too whenever this unit is stopped/restarted (e.g.
        # a deploy). xfs_scrub has NO checkpoint at all, so that kill
        # hitting an xfs job would silently discard however many hours of
        # media-scan progress it had made. KillMode=process only signals
        # THIS script's own PID; an in-flight xfs_scrub is left running as
        # an orphan (reparented to PID 1) to finish on its own -- see the
        # pidfile-based orphan check in the xfs pre-check/branch above,
        # which stops a later tick from double-launching a second one.
        KillMode = "process";
      };
      after = [ "local-fs.target" ];
      requires = [ "local-fs.target" ];
    };

    systemd.timers.nixstorage-scrub-heartbeat = {
      description = "nixstorage scrub heartbeat timer";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.idle.heartbeatCalendar;
        Persistent = false;
        AccuracySec = "1min";
      };
    };
  };
}
