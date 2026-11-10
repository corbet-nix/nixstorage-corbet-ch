# SPDX-License-Identifier: MIT OR Apache-2.0
# modules/scrub/options.nix -- option schema for nixstorage.scrub.
# Extracted verbatim from modules/scrub.nix (same file, same commit lineage);
# references only lib + inner submodule configs, no outer-let bindings.
{ lib, ... }:

with lib;

{
  options.nixstorage.scrub = {
    enable = lib.mkEnableOption ''
      Idle-, RAM-, and temperature-gated scrub scheduling for btrfs/xfs/zfs
      volumes.

      A single frequent heartbeat (default every 10 min) checks weekday,
      system load, available RAM, and -- for any job with `tempDevices` set --
      drive temperature. If all are comfortable, it walks the due jobs in
      PRIORITY order (`priority`, lower first -- NOT declaration order; Nix
      attrsets don't preserve one) and advances the first one it can. For
      btrfs/zfs (which CAN checkpoint) that's one small nibble (default 10
      min, re-checked periodically during the nibble); if the nibble runs
      to its full budget, the tick ends there -- one job, one turn. If
      conditions instead degrade MID-nibble (load/RAM/weekday/temperature),
      the job pauses cleanly (checkpointed, no progress lost) and YIELDS
      the rest of the tick to the next due job, rather than ending the tick
      on a job that barely got started -- so a job that's chronically
      thermally marginal can't camp at the front of the priority order and
      starve every job behind it, tick after tick, forever. For xfs (which
      CANNOT checkpoint across separate heartbeat invocations) the job
      instead runs to completion within this one invocation -- potentially
      hours on a multi-TB drive -- but is continuously monitored and paced
      with SIGSTOP/SIGCONT if weekday/load/RAM/temperature degrade mid-run,
      so it's never long-UNWATCHED, just long; an xfs job does NOT yield
      while its process is still alive, running or paused (no checkpoint to
      hand off -- see the xfs branch's own comment for why that's the safe
      choice, not an oversight), but DOES yield once it has actually exited
      without a clean pass (rc != 0) -- otherwise a job that finishes
      quickly but never comes back clean (e.g. a filesystem warning that
      won't clear itself) would camp at the front of the priority order
      exactly like a chronically-interrupted one, just via a different
      mechanism. If conditions are unfavorable at tick start, the tick is a
      no-op (or, if
      only one specific job is too hot, a DIFFERENT cooler job may still
      get a turn). Each job has its own cooldown (`minCycleDays`) since its
      last fully-completed cycle.

      THERMAL: any job with `tempDevices` set gets an external temperature
      gate: read via smartctl, FAIL CLOSED on an unreadable temperature --
      never proceed blind. Applies uniformly to HDD, SATA SSD, and NVMe --
      `mediaType` only picks the DEFAULT pace/resume °C for the job (hdd
      50/45, sata-ssd 60/55, nvme 80/75; override tempPaceC/tempResumeC
      directly for a specific drive model). `tempDevices = []` (default) =
      no gate at all, e.g. for targets where temperature monitoring isn't
      wired up, or (a cloud VPS root disk) the virtual block device doesn't
      expose SMART to read. Reaching the temperature triggers the SAME
      pause mechanism already used for load/RAM/weekday degradation for
      that filesystem type: btrfs cancel / zfs pause (checkpointed, no
      progress lost either way) or, for xfs specifically, SIGSTOP (freezes
      the live process in place -- also no progress lost, just a different
      mechanism because xfs has no filesystem-level checkpoint to cancel
      into). One `is_safe` check, used everywhere progress happens,
      regardless of which pause primitive the filesystem type ends up
      using.

      LIMITATION (current, by design): at most one job is ever ACTIVE at a
      time, across the whole host -- `groups` label which jobs share a
      physical resource and are asserted to exist, but don't (yet) enable
      two DIFFERENT groups to progress concurrently. Yield-on-interrupt
      (above) fixes the STARVATION failure mode this used to allow -- a
      chronically-interrupted job no longer blocks lower-priority jobs
      indefinitely -- but it is still serial hand-off, never true
      concurrency: two groups genuinely capable of running at once (e.g. an
      SSD mirror sharing nothing physical with an HDD pool) still take
      turns, not parallel progress.

      SCOPE: this module is NixOS-only. A system-manager host manages its
      own scrub scheduling some other way; there is no backend for it here.
    '';

    idle = {
      allowedWeekdays = lib.mkOption {
        type = lib.types.listOf (lib.types.ints.between 1 7);
        default = [
          6
          7
        ]; # Sat, Sun (ISO: 1=Mon..7=Sun)
        description = ''
          Scrubbing is only ever attempted on these ISO weekdays (1=Mon..7=Sun).
          Default: weekends only -- the work week is off limits by policy,
          independent of how idle a box happens to be.
        '';
      };

      loadThreshold = lib.mkOption {
        type = lib.types.nullOr lib.types.float;
        default = 0.5;
        description = ''
          Idle gate: proceed only if 1-min load average < this * effectiveCores.
          `null` switches the load gate off (a host whose load average is
          never low, such as a build/CI machine, gates on memoryPressureFullMax
          instead: its load says nothing about whether a scrub would hurt).
        '';
      };

      memoryPressureFullMax = lib.mkOption {
        type = lib.types.nullOr lib.types.float;
        default = null;
        example = 5.0;
        description = ''
          Idle gate: proceed only if the "full" line of /proc/pressure/memory
          (PSI: share of the last 10 s in which ALL tasks stalled on memory)
          reads avg10 below this many percent. `null` (default) = no pressure
          gate. Fails closed: an unreadable pressure file (kernel without PSI)
          counts as not idle. Together with minAvailablePercent this is the
          "memory only" guard: it asks whether the machine is short of RAM,
          not whether its CPUs are busy.
        '';
      };

      effectiveCores = lib.mkOption {
        type = lib.types.nullOr lib.types.float;
        default = null;
        description = ''
          Cores to use for the load-average threshold instead of the real
          runtime `nproc`. Default `null` = use actual `nproc` (correct for
          normal, non-burstable hosts). Override this on burstable/shared-
          vCPU cloud boxes where `nproc` reports the nominal vCPU count but
          sustained real capacity is much lower (e.g. a small free-tier VPS:
          set to 0.25) -- otherwise the threshold is calibrated against
          capacity the box doesn't actually have. CAVEAT: guest-observed
          load average may not reflect hypervisor-level CPU steal/
          throttling on burstable VMs -- this is a best-effort proxy, not a
          guarantee, on that class of host.
        '';
      };

      minAvailablePercent = lib.mkOption {
        type = lib.types.float;
        default = 0.15;
        description = ''
          Idle gate: proceed only if /proc/meminfo MemAvailable is at least
          this fraction of MemTotal. A percentage, not an absolute MB floor,
          because one fixed MB number can't work across hosts this different
          in size (e.g. a 512MB floor is simply unreachable on a ~450MB-total
          free-tier VPS). Trade-off: the same percentage gives a much
          smaller ABSOLUTE cushion on the smallest hosts -- raise this
          per-host if a tiny/critical box needs a fatter margin.
        '';
      };

      recheckIntervalSec = lib.mkOption {
        type = lib.types.ints.positive;
        default = 30;
        description = ''
          While a nibble is in progress, re-check idle (and, for jobs with
          `tempDevices` set, temperature) every this many seconds and pause
          early (btrfs cancel / zfs pause) if conditions degrade.
        '';
      };

      heartbeatCalendar = lib.mkOption {
        type = lib.types.str;
        default = "*:0/10";
        description = "systemd OnCalendar= for the heartbeat check (default: every 10 minutes).";
      };
    };

    groups = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule { });
      default = { };
      description = ''
        Named per-host labels for jobs that share a physical resource (e.g.
        several drives on one shared controller). Validated (a job's
        `group` must be declared here) but see the top-level LIMITATION
        note: today this does not enable concurrent progress across
        different groups, only cross-checks a name was declared.
      '';
    };

    jobs = lib.mkOption {
      default = { };
      type = lib.types.attrsOf (
        lib.types.submodule (
          { config, ... }:
          {
            options = {
              enable = lib.mkOption {
                type = lib.types.bool;
                default = true;
                description = ''
                  Set false to stage a job definition without it actually
                  running yet -- e.g. a target that isn't mounted/ready yet.
                  Kept out of the generated jobs list entirely.
                '';
              };

              priority = lib.mkOption {
                type = lib.types.int;
                default = 100;
                description = ''
                  Lower runs first. This is the ONLY way to express "job A
                  before job B" -- Nix attribute sets have no preserved
                  declaration order. Ties broken by name.
                '';
              };

              fsType = lib.mkOption {
                type = lib.types.enum [
                  "zfs"
                  "btrfs"
                  "xfs"
                ];
                description = "Which scrub mechanism this job uses.";
              };

              target = lib.mkOption {
                type = lib.types.str;
                description = "Mountpoint (btrfs/xfs) or pool name (zfs).";
              };

              group = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = null;
                description = "Key into nixstorage.scrub.groups. null = never contends with anything.";
              };

              nibbleMinutes = lib.mkOption {
                type = lib.types.ints.positive;
                default = 10;
                description = ''
                  btrfs/zfs only: how long a single nibble runs (start-or-
                  resume, then paced sleep, then pause/cancel) before
                  stopping to let other jobs/ticks have a turn. NOT used for
                  xfs -- xfs_scrub has no checkpoint to resume from across
                  separate heartbeat invocations, so an xfs job instead runs
                  to completion within one invocation, paced live via
                  SIGSTOP/SIGCONT if conditions degrade (see the module's xfs
                  branch). "Small chunks" doesn't apply to xfs; "never cook
                  the disk" still does.
                '';
              };

              minCycleDays = lib.mkOption {
                type = lib.types.ints.positive;
                description = ''
                  Minimum days between finishing one full scrub and being
                  eligible to start the next -- required, no universal default.
                '';
              };

              xfsAutoRepair = lib.mkOption {
                type = lib.types.bool;
                default = false;
                description = "xfs only: allow xfs_scrub to write repairs. Default false -- report-only, safe for write-once media.";
              };

              mediaType = lib.mkOption {
                type = lib.types.enum [
                  "hdd"
                  "sata-ssd"
                  "nvme"
                ];
                default = "hdd";
                description = ''
                  Physical media type backing `target`. Purely picks sensible
                  DEFAULT temperature thresholds below (tempPaceC/tempResumeC)
                  -- override those two directly if a specific drive model
                  needs a different value. Generic defaults:
                    hdd:      pace 50C / resume 45C
                    sata-ssd: pace 60C / resume 55C -- SATA SSDs commonly idle
                              hotter than HDDs but still benefit from an
                              external cap during a scrub
                    nvme:     pace 80C / resume 75C -- NVMe runs hottest of
                              the three
                  Deliberately NOT auto-detected (e.g. via
                  /sys/block/*/queue/rotational): zvols and some device-mapper
                  stacks are known to report misleading rotational flags --
                  state it explicitly instead.
                '';
              };

              tempDevices = lib.mkOption {
                type = lib.types.listOf lib.types.path;
                default = [ ];
                description = ''
                  `/dev/disk/by-id/...` paths to smartctl-query for
                  temperature. A pool/RAID job should list ALL its member
                  devices -- the gate treats the job as hot if ANY listed
                  device is. Empty list (default) = no thermal gate applied
                  at all, regardless of `mediaType` -- e.g. temperature-
                  monitoring isn't wired up yet for that target, or (a cloud
                  VPS root disk) the underlying virtual block device simply
                  doesn't expose SMART data to read.
                '';
              };

              tempPaceC = lib.mkOption {
                type = lib.types.ints.positive;
                default =
                  {
                    hdd = 50;
                    "sata-ssd" = 60;
                    nvme = 80;
                  }
                  .${config.mediaType};
                description = ''
                  Pause (not resume) if any `tempDevices` reads at or above
                  this many °C. Defaults from `mediaType` (see its
                  description) -- override directly for a specific drive
                  model/environment that needs a different value.
                '';
              };

              tempResumeC = lib.mkOption {
                type = lib.types.ints.positive;
                default =
                  {
                    hdd = 45;
                    "sata-ssd" = 55;
                    nvme = 75;
                  }
                  .${config.mediaType};
                description = ''
                  Informational hysteresis margin below tempPaceC (this
                  module re-checks on the next tick/recheck interval rather
                  than blocking inline until this exact temperature is
                  reached). Defaults from `mediaType`, same as tempPaceC.
                '';
              };
            };
          }
        )
      );
    };
  };
}
