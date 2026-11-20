# SPDX-License-Identifier: MIT OR Apache-2.0
# modules/csrm.nix
#
# nixstorage.csrm -- runs csrm (Storage Resource Management, github/corbet-libre/csrm) on a host: it OBSERVES every declared bucket and volume,
# projects the account allowances and writes the eviction PLAN and Prometheus series. csrm v1 is DRY-RUN ONLY: nothing here deletes or freezes anything.
#
# Same family rule as the other modules of this repo: the module declares options and renders units; the CATALOGUE (what exists, which account allowance each provider has)
# is data owned by the deploying repository (infra catalog/storage), handed in as a file. This module never creates a bucket (tofu does) and never sits in a data path.
#
# Two units: `csrm` (shallow, every `interval`: metadata sums, cheap) and `csrm-deep` (daily: trash and cache garbage queries, heavier). Both write the state
# file and the node_exporter textfile atomically. Credentials come ONLY from `environmentFile` (CSRM_<NAME>_ACCESS_KEY / _SECRET_KEY, CSRM_META_*): never from the catalogue.
{ config, lib, pkgs, ... }:
let
  cfg = config.nixstorage.csrm;
  inherit (lib) mkEnableOption mkOption mkIf types;
  common = {
    Type = "oneshot";
    EnvironmentFile = mkIf (cfg.environmentFile != null) cfg.environmentFile;
    Nice = 19;
    IOSchedulingClass = "idle";
    CPUSchedulingPolicy = "idle";
    MemoryMax = cfg.memoryMax;
    StateDirectory = "csrm";
    ReadWritePaths = [ cfg.textfileDir ];
    NoNewPrivileges = true;
    ProtectSystem = "strict";
    ProtectHome = true;
    PrivateTmp = true;
    PrivateDevices = true;
    ProtectKernelTunables = true;
    ProtectControlGroups = true;
    RestrictSUIDSGID = true;
    LockPersonality = true;
    SystemCallArchitectures = "native";
  };
  environment = {
    CSRM_CATALOGUE = "${cfg.catalogue}";  # interpolation, not toString: the store path keeps its context and stays a dependency of the unit
    CSRM_STATE = "/var/lib/csrm/observations.json";
    PATH = lib.mkForce (lib.makeBinPath cfg.extraPackages);
  } // lib.optionalAttrs (cfg.kubeconfig != null) { KUBECONFIG = toString cfg.kubeconfig; };
  run = extra: "${cfg.package}/bin/csrm run ${lib.optionalString cfg.s3 "--s3 "}${extra} --textfile ${cfg.textfileDir}/csrm.prom";
in
{
  options.nixstorage.csrm = {
    enable = mkEnableOption "csrm, Storage Resource Management (dry-run only in v1)";
    package = mkOption {
      type = types.package;
      description = "The csrm package (built from corbet-libre/csrm by the deploying repository).";
    };
    catalogue = mkOption {
      type = types.path;
      description = "The storage catalogue (TOML), generated from the deploying repository's single declared source.";
    };
    environmentFile = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = "systemd EnvironmentFile with the credentials (CSRM_<NAME>_ACCESS_KEY, CSRM_<NAME>_SECRET_KEY, CSRM_META_*). Never part of the catalogue.";
    };
    kubeconfig = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = "KUBECONFIG for volumes that declare `meta_pod` (kubectl exec into the pgEdge copy on this host's own cluster).";
    };
    extraPackages = mkOption {
      type = types.listOf types.package;
      default = [ ];
      description = "Packages on csrm's PATH (psql for meta_env URLs, kubectl for meta_pod).";
    };
    s3 = mkOption {
      type = types.bool;
      default = false;
      description = "Also list the buckets that carry credentials (within the provider's call budget).";
    };
    interval = mkOption {
      type = types.str;
      default = "10min";
      description = "How often the shallow collection runs (the detection interval of the projection).";
    };
    deepOnCalendar = mkOption {
      type = types.str;
      default = "*-*-* 03:40:00";
      description = "When the deep collection (trash and cache garbage) runs.";
    };
    textfileDir = mkOption {
      type = types.path;
      default = "/var/lib/node-exporter-textfile";
      description = "node_exporter textfile directory the series are written to.";
    };
    memoryMax = mkOption {
      type = types.str;
      default = "512M";
      description = "MemoryMax of both units.";
    };
  };

  config = mkIf cfg.enable {
    systemd.services.csrm = {
      description = "csrm: collect, project and plan (dry run)";
      inherit environment;
      serviceConfig = common // { ExecStart = run ""; TimeoutStartSec = "10min"; };
    };
    systemd.timers.csrm = {
      wantedBy = [ "timers.target" ];
      timerConfig = { OnBootSec = "3min"; OnUnitActiveSec = cfg.interval; Persistent = true; };
    };
    systemd.services.csrm-deep = {
      description = "csrm: deep collection (JuiceFS trash and cache garbage)";
      inherit environment;
      serviceConfig = common // { ExecStart = run "--deep"; TimeoutStartSec = "1h"; };
    };
    systemd.timers.csrm-deep = {
      wantedBy = [ "timers.target" ];
      timerConfig = { OnCalendar = cfg.deepOnCalendar; Persistent = true; RandomizedDelaySec = "10min"; };
    };
  };
}
