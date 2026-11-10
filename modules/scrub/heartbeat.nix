# SPDX-License-Identifier: MIT OR Apache-2.0
# modules/scrub/heartbeat.nix -- the scrub heartbeat script builder.
# Extracted verbatim from modules/scrub.nix; every free binding is an explicit
# argument (Net lesson: no implicit outer-let capture, no new `with` scope).
{
  lib,
  pkgs,
  cfg,
  enabledJobs,
  jobNames,
  usedFsTypes,
  anyThermal,
  jobLine,
}:

pkgs.writeShellScript "nixstorage-scrub-heartbeat" ''
  set -uo pipefail
  export PATH=${
    lib.makeBinPath (
      [
        pkgs.coreutils
        pkgs.gnugrep
        pkgs.gnused
        pkgs.gawk
        pkgs.findutils
        pkgs.util-linux
      ]
      ++ lib.optional (lib.elem "btrfs" usedFsTypes) pkgs.btrfs-progs
      ++ lib.optional (lib.elem "xfs" usedFsTypes) pkgs.xfsprogs
      ++ lib.optional (lib.elem "zfs" usedFsTypes) pkgs.zfs
      ++ lib.optional anyThermal pkgs.smartmontools
    )
  }

  # "" = that gate is off (the option is null)
  idle_load_threshold=${if cfg.idle.loadThreshold == null then "" else toString cfg.idle.loadThreshold}
  memory_pressure_full_max=${
    if cfg.idle.memoryPressureFullMax == null then "" else toString cfg.idle.memoryPressureFullMax
  }
  min_available_percent=${toString cfg.idle.minAvailablePercent}
  # The kernel files the gates read; overridable only so a test can feed fixtures (the service never sets it).
  proc_dir="''${NIXSTORAGE_SCRUB_PROC:-/proc}"
  effective_cores=${
    if cfg.idle.effectiveCores == null then "$(nproc)" else toString cfg.idle.effectiveCores
  }
  allowed_weekdays=" ${toString cfg.idle.allowedWeekdays} "
  recheck_sec=${toString cfg.idle.recheckIntervalSec}

  is_weekday_ok() {
    # Checked continuously, not just once at tick start -- a long xfs run
    # (see below, can span many hours in one go) must still stop cleanly
    # if it crosses into a disallowed day, not just at the moment it began.
    local today; today=$(date +%u) # ISO: 1=Mon .. 7=Sun
    case "$allowed_weekdays" in
      *" $today "*) return 0 ;;
      *)
        echo "nixstorage-scrub-heartbeat: weekday $today not in allowed set ($allowed_weekdays)" >&2
        return 1
        ;;
    esac
  }

  is_idle() {
    local l a
    l=$(cut -d' ' -f1 "$proc_dir/loadavg")
    a=$(awk '/MemAvailable/{print int($2/1024)}' "$proc_dir/meminfo")
    local total; total=$(awk '/MemTotal/{print int($2/1024)}' "$proc_dir/meminfo")
    local min_mb; min_mb=$(awk -v t="$total" -v p="$min_available_percent" 'BEGIN{printf "%d", t*p}')
    if [ -n "$idle_load_threshold" ]; then
      local threshold; threshold=$(awk -v n="$effective_cores" -v t="$idle_load_threshold" 'BEGIN{printf "%.2f", n*t}')
      if ! awk -v l="$l" -v th="$threshold" 'BEGIN{exit !(l < th)}'; then
        echo "nixstorage-scrub-heartbeat: not idle -- load $l >= threshold $threshold" >&2
        return 1
      fi
    fi
    if [ "$a" -lt "$min_mb" ]; then
      echo "nixstorage-scrub-heartbeat: not idle -- available ''${a}MB < ''${min_mb}MB" >&2
      return 1
    fi
    if [ -n "$memory_pressure_full_max" ]; then
      # "full avg10=0.00 avg60=... total=..." -- the share of the last 10 s in which every task stalled on memory
      local p; p=$(awk '$1=="full"{for(i=2;i<=NF;i++) if($i ~ /^avg10=/){sub(/^avg10=/,"",$i); print $i; exit}}' "$proc_dir/pressure/memory" 2>/dev/null)
      if ! [[ "$p" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
        echo "nixstorage-scrub-heartbeat: memory pressure unreadable -- failing closed (treating as not idle)" >&2
        return 1
      fi
      if ! awk -v p="$p" -v m="$memory_pressure_full_max" 'BEGIN{exit !(p < m)}'; then
        echo "nixstorage-scrub-heartbeat: not idle -- memory pressure full avg10 $p >= $memory_pressure_full_max" >&2
        return 1
      fi
    fi
    return 0
  }

  # A scrub should never cook a disk. Applies to ANY job with `tempDevices`
  # set, regardless of media type -- HDD, SATA SSD, and NVMe all get an
  # external cap, just at different default thresholds (see mediaType in
  # the module doc). Empty tempDevices = no gate (e.g. thermal monitoring
  # isn't wired up yet for that target). FAILS CLOSED: an unreadable/
  # timed-out smartctl read is treated as HOT -- never proceed blind on a
  # temperature you can't confirm is safe. Checks EVERY listed device
  # (e.g. all members of a RAID vdev) and is hot if ANY of them is.
  is_too_hot() {
    local devices_csv="$1" cut_c="$2"
    [ -n "$devices_csv" ] || return 1
    local dev t
    local IFS=,
    for dev in $devices_csv; do
      t=$(timeout 10 smartctl -A "$dev" 2>/dev/null | awk '/Temperature_Celsius/{print $10; exit}')
      if ! [[ "$t" =~ ^[0-9]+$ ]]; then
        echo "nixstorage-scrub-heartbeat: temp read FAILED for $dev -- failing closed (treating as hot)" >&2
        return 0
      fi
      if [ "$t" -ge "$cut_c" ]; then
        echo "nixstorage-scrub-heartbeat: $dev at ''${t}C >= ''${cut_c}C -- too hot" >&2
        return 0
      fi
    done
    return 1
  }

  # THE single source of truth for "is it currently OK to keep scrubbing":
  # weekday + idle (load/RAM) + (if applicable) thermal. Used before
  # starting any job, periodically during a btrfs/zfs nibble, AND
  # throughout a long-running xfs job's monitoring loop -- one gate,
  # checked everywhere progress happens.
  is_safe() {
    is_weekday_ok || return 1
    is_idle || return 1
    if is_too_hot "$1" "$2"; then
      return 1
    fi
    return 0
  }

  # Sleep for up to $1 seconds TOTAL, in $recheck_sec increments, bailing
  # early (return 1) the moment the box stops looking idle OR a monitored
  # device gets too hot. $2/$3 = devices/tempPaceC, forwarded to is_safe on
  # each re-check. On thermal bail-out, additionally wait for the RESUME
  # threshold before returning, so the caller's next action (pause/cancel)
  # happens only once, but the CALLER still won't restart until this
  # function's caller checks is_safe again on the next tick -- this
  # function's job is just "stop nibbling now", not "wait out the whole
  # cooldown inline" (that would block the heartbeat far longer than one
  # nibble should ever run).
  nibble_sleep() {
    local total="$1" devices_csv="$2" pace_c="$3"
    local elapsed=0 step
    while [ "$elapsed" -lt "$total" ]; do
      step=$recheck_sec
      [ $((total - elapsed)) -lt "$step" ] && step=$((total - elapsed))
      sleep "$step"
      elapsed=$((elapsed + step))
      if [ "$elapsed" -lt "$total" ] && ! is_safe "$devices_csv" "$pace_c"; then
        echo "nixstorage-scrub-heartbeat: conditions degraded mid-nibble after ''${elapsed}s -- stopping early"
        return 1
      fi
    done
    return 0
  }

  # "Did this pool's scan FINISH since $2 (epoch seconds)?" -- $1 = `zpool status` output.
  # OpenZFS prints a finished scrub as
  #   scan: scrub repaired <size> in <time> with <n> errors on <date>
  # and a finished resilver as `resilvered <size> in <time> with <n> errors on <date>`
  # (zfs 2.4.4 strings: "scrub repaired %s in %s with %llu errors on %s"). The word
  # "scrubbed" appears only in the error-scrub line, which carries no "errors on". An earlier
  # version matched only (scrubbed|resilvered), so a finished scrub was never recognised, no
  # `.completed` stamp was ever written for a zfs job, and every completion was followed by a
  # brand-new full scrub of the same pool at the next tick, over and over, while a pool behind
  # it in the job list only ever got the slots that pool yielded.
  # The finish date must not predate the nibble: a start that failed leaves the PREVIOUS scan's
  # "repaired ... on <old date>" line in the status, which must not be taken as a completion.
  zfs_scan_finished_since() {
    local line when epoch
    line=$(printf '%s\n' "$1" | grep -m1 -E "scan:.*(scrub repaired|resilvered).*errors on") || return 1
    when=$(printf '%s\n' "$line" | sed 's/.*errors on //')
    epoch=$(date -d "$when" +%s 2>/dev/null) || return 1
    [ "$epoch" -ge $(($2 - 2)) ]
  }

  # Top-of-tick gate: weekday + idle. (Thermal is per-job/per-device, so
  # it's only meaningfully checked once we know which job we're about to
  # touch -- see the per-job section below and, for xfs, its monitoring
  # loop.)
  is_weekday_ok || exit 0
  is_idle || exit 0

  mkdir -p /var/lib/nixstorage-scrub

  jobs=(
    ${lib.concatMapStringsSep "\n      " (n: "\"${jobLine n}\"") jobNames}
  )

  now=$(date +%s)

  for job in "''${jobs[@]}"; do
    IFS=: read -r name fs_type target group nibble_min min_cycle_days xfs_repair temp_devices temp_pace_c temp_resume_c <<< "$job"

    stamp="/var/lib/nixstorage-scrub/$name.completed"
    if [ -f "$stamp" ]; then
      last=$(cat "$stamp")
      age_days=$(( (now - last) / 86400 ))
      if [ "$age_days" -lt "$min_cycle_days" ]; then
        continue # still within its cooldown -- not due yet, try the next job
      fi
    fi

    if [ -n "$temp_devices" ] && is_too_hot "$temp_devices" "$temp_pace_c"; then
      continue # too hot right now -- try a different (cooler/unmonitored) job this tick
    fi

    # xfs only: if this unit was killed externally (systemd stop/restart,
    # e.g. a deploy) while an xfs_scrub was running, KillMode=process
    # (below) deliberately left that child alive rather than cgroup-killing
    # it -- xfs_scrub has NO checkpoint, so killing it would silently
    # discard however many hours of media-scan progress it had made.
    # It's now an orphan (reparented to PID 1), still running to
    # completion on its own. Detect it and skip this job entirely this
    # tick rather than launching a SECOND concurrent xfs_scrub on the same
    # drive -- there's no way to `wait` on (or get an exit code from) a
    # process that isn't this shell's child, so it isn't re-adopted/
    # monitored, just left alone; the NEXT tick re-checks and will
    # eventually find it gone and proceed normally.
    if [ "$fs_type" = "xfs" ]; then
      xfs_pidfile="/var/lib/nixstorage-scrub/$name.xfs.pid"
      if [ -f "$xfs_pidfile" ]; then
        orphan_pid=$(cat "$xfs_pidfile" 2>/dev/null || true)
        if [ -n "$orphan_pid" ] && kill -0 "$orphan_pid" 2>/dev/null; then
          echo "nixstorage-scrub-heartbeat: $name (xfs) already running as pid $orphan_pid (survived a prior restart) -- not double-launching, trying a different job this tick"
          continue
        fi
        rm -f "$xfs_pidfile"
      fi
    fi

    # Due. Try to take the group's slot (or, for an ungrouped job, its own
    # private never-contended lock -- see below) WITHOUT blocking -- if
    # busy, skip to the next job this tick rather than waiting.
    # NOTE (current, honest limitation): at most ONE job is ever ACTIVE at
    # once regardless of grouping, so a group today is a human-readable
    # "these share a resource" label plus a typo-guard, not (yet) a real
    # concurrency primitive -- see module doc. That's still true even with
    # yield-on-interrupt below: yielding hands the REST OF THIS TICK to
    # the next due job in sequence, one at a time, never two jobs running
    # together.
    #
    # ALWAYS allocate a real fd here, even for group=null (private
    # lockfile keyed by job name -- nothing else ever contends for it, so
    # the flock always succeeds instantly; this exists ONLY so `fd` is
    # always a valid descriptor below, never empty). That matters because
    # `btrfs scrub start`/`resume` (without `-B`) and a backgrounded
    # `xfs_scrub &` both daemonize/persist beyond this script's own
    # lifetime, and a plain fork+exec hands them a COPY of every open fd
    # unless told otherwise. Confirmed live on a NixOS host: a deploy
    # restarted this unit mid-nibble, KillMode=process (deliberately)
    # left the btrfs child running, and that orphan inherited the group
    # lock fd -- permanently holding it (flock is scoped to the open file
    # description, shared across the fork) and silently starving every
    # OTHER job in the group for as long as that scrub kept running,
    # regardless of the yield-on-interrupt fix above. `{fd}>&-` on each
    # such launch (below) closes this shell's copy in the CHILD only,
    # before it daemonizes, so an orphan can no longer carry the lock
    # away with it.
    lockfile="/run/nixstorage-scrub-groups/''${group:-__solo-$name}.lock"
    mkdir -p /run/nixstorage-scrub-groups
    exec {fd}>"$lockfile"
    if ! flock -n "$fd"; then
      continue
    fi

    echo "nixstorage-scrub-heartbeat: nibbling $name ($fs_type $target), budget ''${nibble_min}min''${temp_devices:+, thermal-paced}"
    nibble_sec=$((nibble_min * 60))
    done_full=0
    # Whether this attempt made real progress toward a clean cycle (1) or
    # didn't (0): btrfs/zfs go to 0 when a nibble is cut short mid-flight
    # by degraded conditions; xfs goes to 0 when the process has actually
    # exited without a clean pass (rc != 0) -- see each branch. A 0 makes
    # the loop below YIELD to the next due job instead of ending the tick
    # here -- this is what stops a chronically-marginal job (thermally
    # riding the edge every single nibble, or repeatedly finding the same
    # benign issue) from parking itself at the front of the priority order and
    # starving every job behind it, tick after tick, indefinitely.
    nibble_ok=1
    # Human-readable reason for a nibble_ok=0 yield, filled in at the
    # point of failure below -- so the log line at the bottom (shared by
    # all three fs types) says what ACTUALLY happened instead of one
    # generic phrase that's only literally true for the nibble case.
    yield_reason=""

    case "$fs_type" in
      btrfs)
        if ! btrfs scrub resume -c idle "$target" {fd}>&- 2>/dev/null; then
          btrfs scrub start -c idle "$target" {fd}>&- 2>/dev/null || true
        fi
        nibble_sleep "$nibble_sec" "$temp_devices" "$temp_pace_c" || { nibble_ok=0; yield_reason="interrupted before using its full nibble budget"; }
        # Explicit cancel either way -- SAVES progress for the next resume
        # (this is what makes an early bail-out from nibble_sleep safe,
        # whether the reason was load/RAM OR heat: we always pause
        # cleanly via btrfs's own checkpoint, never leave it running
        # unwatched and never raw-kill it).
        btrfs scrub cancel "$target" 2>/dev/null || true
        if btrfs scrub status "$target" 2>/dev/null | grep -m1 "^Status:" | grep -q "finished"; then
          done_full=1
        fi
        ;;
      zfs)
        # `zpool scrub <pool>` both starts fresh AND resumes a paused scan
        # -- same command either way, ZFS tells them apart internally.
        nibble_t0=$(date +%s)
        zpool scrub "$target" {fd}>&- 2>/dev/null || true
        nibble_sleep "$nibble_sec" "$temp_devices" "$temp_pace_c" || { nibble_ok=0; yield_reason="interrupted before using its full nibble budget"; }
        status_out=$(zpool status "$target" 2>/dev/null)
        if printf '%s' "$status_out" | grep -q "scan:.*in progress"; then
          zpool scrub -p "$target" 2>/dev/null || true
        elif zfs_scan_finished_since "$status_out" "$nibble_t0"; then
          # Positive completion signal required -- absence of "in
          # progress" alone (e.g. from a failed/typo'd `zpool status`)
          # must NOT be misread as "done".
          done_full=1
        fi
        ;;
      xfs)
        # xfs_scrub has NO native checkpoint/resume -- and this heartbeat
        # is a fresh systemd oneshot invocation every tick, so a process
        # can't be frozen here and picked back up in a LATER invocation
        # (systemd's cgroup cleanup kills anything left behind when the
        # unit exits). So an xfs job runs in the BACKGROUND for as long
        # as it takes to finish within THIS one invocation, while this
        # loop monitors it every recheck_sec and SIGSTOPs/SIGCONTs it
        # live if conditions degrade (weekday boundary crossed, load/RAM
        # spike, or a drive gets too hot). SIGSTOP freezes the process in
        # place: NO progress is lost, unlike a timeout-based restart.
        # `nibbleMinutes` does not apply here (xfs jobs are exempt from
        # the "small chunks" budget -- there is no safe way to chunk a
        # process that can't checkpoint); the thermal/idle gate is the
        # safety mechanism instead of a time box. xfs_scrub -n itself
        # media-scans every data sector (not metadata-only), so this can
        # legitimately run for hours on a multi-TB drive.
        #
        # This is also why xfs never sets nibble_ok=0 WHILE the process is
        # still alive (paused or running): a SIGSTOPped xfs_scrub is inert
        # (no CPU/IO) but still holds its slot -- there is no checkpoint to
        # hand off, so "yielding" mid-run would mean either killing it
        # (discarding however many hours of media-scan progress it already
        # made, the exact outcome KillMode=process above exists to
        # prevent) or running a second job concurrently with it (real
        # parallelism, out of scope for a single serial heartbeat).
        # Pausing in place and waiting it out is the only progress-safe
        # option, so this branch intentionally blocks the tick for as long
        # as the process is running. Once it has actually EXITED, though,
        # that constraint is gone -- see the rc check below.
        if [ "$xfs_repair" = "1" ]; then
          xfs_scrub "$target" {fd}>&- &
        else
          xfs_scrub -n "$target" {fd}>&- &
        fi
        xfs_pid=$!
        # Recorded so a LATER tick (after this one gets killed by systemd,
        # e.g. a deploy restart) can recognize this orphaned-but-still-
        # running process and not double-launch a second xfs_scrub on the
        # same drive -- see the pre-check above. KillMode=process (below)
        # is what keeps this child alive through that kill in the first
        # place.
        echo "$xfs_pid" > "$xfs_pidfile"
        xfs_stopped=0
        while kill -0 "$xfs_pid" 2>/dev/null; do
          sleep "$recheck_sec"
          if is_safe "$temp_devices" "$temp_pace_c"; then
            if [ "$xfs_stopped" = "1" ]; then
              echo "nixstorage-scrub-heartbeat: $name (xfs) resuming (SIGCONT) -- conditions OK again"
              kill -CONT "$xfs_pid" 2>/dev/null || true
              xfs_stopped=0
            fi
          else
            if [ "$xfs_stopped" = "0" ]; then
              echo "nixstorage-scrub-heartbeat: $name (xfs) pausing (SIGSTOP) -- degraded conditions, no progress lost"
              kill -STOP "$xfs_pid" 2>/dev/null || true
              xfs_stopped=1
            fi
          fi
        done
        set +e
        wait "$xfs_pid"
        rc=$?
        set -e
        rm -f "$xfs_pidfile"
        if [ "$rc" -eq 0 ]; then
          done_full=1
        else
          echo "nixstorage-scrub-heartbeat: $name (xfs) exited rc=$rc (nonzero = issues found or error) -- not marking complete"
          # The process has now genuinely EXITED (not paused, not still
          # scanning) without producing a clean pass -- so, same as an
          # interrupted btrfs/zfs nibble, it stays "due" and would
          # otherwise re-win priority over everything behind it on every
          # future tick forever (observed live: a single cosmetic
          # filename warning on `shows` was enough to permanently starve
          # blackhole/solid, the exact failure this whole mechanism
          # exists to prevent). Yield the rest of this tick so a
          # lower-priority job gets a turn instead of waiting on this one
          # to either get fixed (e.g. the offending file renamed) or
          # never complete at all.
          nibble_ok=0
          yield_reason="exited rc=$rc without a clean pass"
        fi
        ;;
    esac

    if [ "$done_full" = "1" ]; then
      echo "$now" > "$stamp"
      echo "nixstorage-scrub-heartbeat: $name completed a full cycle"
    fi

    exec {fd}>&- # always a real fd now (see allocation above) -- always safe to close

    if [ "$nibble_ok" = "0" ]; then
      echo "nixstorage-scrub-heartbeat: $name yielded the rest of this tick ($yield_reason) -- trying the next due job"
      continue
    fi

    exit 0 # this job used its full turn -- only ONE job gets a full turn per tick, by design
  done

  echo "nixstorage-scrub-heartbeat: nothing due this tick"
''
