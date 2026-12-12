# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/scrub-idle-gate.nix -- the heartbeat's idle gate, run for real against fixture kernel files.
#
# The eval-time tests in ./default.nix prove what the module RENDERS; this builds the rendered heartbeat script and RUNS it
# with NIXSTORAGE_SCRUB_PROC pointing at fake /proc files (loadavg, meminfo, pressure/memory), so each gate is proved to
# refuse (and to name why) and to let a quiet machine through. The module is configured with no job: a passing gate falls
# through the empty job list and says "nothing due this tick", a refusing one prints "not idle -- <reason>" and exits 0.
#   - memory-pressure gate (a policy for a busy storage host: loadThreshold = null, memoryPressureFullMax = 5): a load of 80 does NOT block,
#     pressure full avg10 6.5 blocks, an unreadable pressure file fails closed
#   - load gate (default): a load above threshold * effectiveCores blocks
#   - minAvailablePercent still applies in both
{
  pkgs,
  lib,
  nixpkgs,
  system,
  scrubModule,
  bareStubs,
}:
let
  heartbeatFor =
    idle:
    let
      cfg =
        (import (nixpkgs + "/nixos/lib/eval-config.nix") {
          inherit system;
          modules = [
            scrubModule
            {
              nixstorage.scrub = {
                enable = true;
                idle = {
                  allowedWeekdays = [
                    1
                    2
                    3
                    4
                    5
                    6
                    7
                  ];
                  effectiveCores = 32.0;
                }
                // idle;
              };
            }
            bareStubs
          ];
        }).config;
    in
    cfg.systemd.services.nixstorage-scrub-heartbeat.serviceConfig.ExecStart;

  pressureGate = heartbeatFor {
    loadThreshold = null;
    memoryPressureFullMax = 5.0;
  };
  loadGate = heartbeatFor { };

  # One fixture directory: load, MemAvailable (kB; MemTotal is fixed at 128 GiB), pressure line ("" = no file).
  fixture =
    {
      name,
      load,
      availKb ? 100000000,
      pressure ? "full avg10=0.00 avg60=0.00 avg300=0.00 total=0",
    }:
    pkgs.runCommand "scrub-fixture-${name}" { } ''
      mkdir -p $out/pressure
      echo "${load} 1.00 1.00 1/100 1" > $out/loadavg
      printf 'MemTotal:       134217728 kB\nMemAvailable:   ${toString availKb} kB\n' > $out/meminfo
      ${lib.optionalString (pressure != "") ''
        printf 'some avg10=0.00 avg60=0.00 avg300=0.00 total=0\n${pressure}\n' > $out/pressure/memory
      ''}
    '';
in
pkgs.runCommand "scrub-idle-gate" { } ''
  run() { # script fixture -> its stderr+stdout
    NIXSTORAGE_SCRUB_PROC="$2" "$1" 2>&1 || true
  }
  expect_quiet() { # label output: a passing gate reaches the (empty) job list and says "nothing due"
    case "$2" in
      *"not idle"*|*"failing closed"*) echo "FAIL ($1): expected the gate to let the heartbeat through, got: $2" >&2; exit 1 ;;
      *"nothing due this tick"*) ;;
      *) echo "FAIL ($1): the heartbeat did not reach the job list, got: [$2]" >&2; exit 1 ;;
    esac
  }
  expect_refusal() { # label output needle
    case "$2" in
      *"$3"*) ;;
      *) echo "FAIL ($1): expected a refusal containing [$3], got: [$2]" >&2; exit 1 ;;
    esac
  }

  # memory-pressure gate: a busy machine (load 80) with calm memory runs
  expect_quiet "pressure gate, load 80, pressure 0" \
    "$(run ${pressureGate} ${fixture { name = "busy-calm"; load = "80.00"; }})"
  # ... pressure at the limit or above refuses and says so
  expect_refusal "pressure gate, full avg10 6.50" \
    "$(run ${pressureGate} ${
      fixture {
        name = "pressured";
        load = "1.00";
        pressure = "full avg10=6.50 avg60=1.00 avg300=0.10 total=1";
      }
    })" "memory pressure full avg10 6.50 >= 5"
  # ... just below the limit still runs
  expect_quiet "pressure gate, full avg10 4.99" \
    "$(run ${pressureGate} ${
      fixture {
        name = "almost";
        load = "1.00";
        pressure = "full avg10=4.99 avg60=1.00 avg300=0.10 total=1";
      }
    })"
  # ... an unreadable pressure file (no PSI) fails closed
  expect_refusal "pressure gate, no pressure file" \
    "$(run ${pressureGate} ${fixture { name = "nopsi"; load = "1.00"; pressure = ""; }})" "failing closed"
  # ... and the RAM floor (15 % of 128 GiB = 19.2 GiB) still holds
  expect_refusal "pressure gate, MemAvailable 10 GiB" \
    "$(run ${pressureGate} ${fixture { name = "lowram"; load = "1.00"; availKb = 10485760; }})" "available"

  # load gate (the default): 0.5 * 32 cores = 16
  expect_refusal "load gate, load 20" \
    "$(run ${loadGate} ${fixture { name = "load20"; load = "20.00"; }})" "not idle -- load 20.00 >= threshold 16.00"
  expect_quiet "load gate, load 5" \
    "$(run ${loadGate} ${fixture { name = "load5"; load = "5.00"; }})"
  # the load gate does not look at pressure (default memoryPressureFullMax = null)
  expect_quiet "load gate ignores pressure" \
    "$(run ${loadGate} ${
      fixture {
        name = "load5-pressured";
        load = "5.00";
        pressure = "full avg10=50.00 avg60=1.00 avg300=0.10 total=1";
      }
    })"

  echo "scrub idle gate: all cases behaved"
  touch $out
''
