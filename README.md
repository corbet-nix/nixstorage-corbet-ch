# nixstorage

`nixstorage` is the declarative storage layer of a NixOS fleet: the single
place that says which physical disks exist, how media is carved, what ZFS
shape a dataset has, which identities own paths on disk, where data surfaces
under `$HOME`, when a scrub may run, and what a storage-resource-management
pass observes. Each concern is a separate NixOS module under one
`nixstorage.*` namespace, and each module can be imported on its own.

Storage sits between a host and the consumers of its data. This repository
owns that layer, not any one storage architecture: it does not assume ZFS,
LVM, hardware RAID, or plain partitions as the thing underneath, and it never
touches a block device. Ownership is delegated by name to
[nixiam](https://git.corbet.ch/corbet-nix/nixiam-corbet-ch); network delivery,
backup, boot, and filesystem tooling belong to other members of the family.

## Modules

| Module | Namespace | What it does | Acts? |
|---|---|---|---|
| `modules/shape.nix` | `nixstorage.shape` | Declares dataset classes (`recordsize`, `compression`, extra properties) and assigns datasets to them. Validates class names and the `subtreeMountable` ancestor chain. | No: schema and assertions only. |
| `modules/delivery.nix` | `nixstorage.delivery` | Declares delivery categories: host `source`, `$HOME` leaf, XDG role, consumer scope, and delivery mechanism. | No: schema and assertions only. |
| `modules/disks.nix` | `nixstorage.disks` | Names each physical device once, by a stable `/dev/disk/by-*` path, so consumers read a name instead of retyping a path. | No: data only. |
| `modules/reconciler.nix` | `nixstorage.reconciler` | Converges on-disk uid/gid and top-directory mode for declared roots and leaves with an idempotent `chown -h`/`chmod` pass. | Yes: systemd oneshot plus optional timer. |
| `modules/layout.nix` | `nixstorage.layout` | Declares a GPT partition table and builds it as a plain disk-image file; optionally verifies a live device against the declaration. | Builds a file; the verify pass only reads a device. |
| `modules/scrub.nix` | `nixstorage.scrub` | Schedules idle-, RAM-, and temperature-gated `btrfs`/`xfs`/`zfs` scrubs through one heartbeat. | Yes: systemd oneshot plus timer. |
| `modules/csrm.nix` | `nixstorage.csrm` | Runs `csrm` (Storage Resource Management, dry-run only in v1) to observe buckets and volumes, project allowances, and write a plan plus Prometheus series. | Yes: two systemd oneshots and two timers. |

`shape`, `delivery`, and `disks` have no `enable` option: importing the file
is the switch, and the module only validates data. `reconciler`, `layout`,
`scrub`, and `csrm` each carry their own `enable` because they render units
or perform work.

## Flake outputs

`flake.nix` is a thin wrapper around `outputs.nix`. The flake supports
`x86_64-linux` only.

| Output | Contents |
|---|---|
| `nixosModules.shape` | `modules/shape.nix` |
| `nixosModules.delivery` | `modules/delivery.nix` |
| `nixosModules.reconciler` | `modules/reconciler.nix`, with `nixhost.lib.probeFact`/`collectProbes` closed over |
| `nixosModules.disks` | `modules/disks.nix` |
| `nixosModules.layout` | `modules/layout.nix` |
| `nixosModules.scrub` | `modules/scrub.nix` |
| `nixosModules.csrm` | `modules/csrm.nix` |
| `nixosModules.default` | Imports all seven NixOS modules above |
| `systemManagerModules.shape`, `.delivery`, `.reconciler`, `.disks`, `.layout` | The same five modules on system-manager's option surface |
| `systemManagerModules.default` | Imports the five system-manager modules above (`scrub` and `csrm` are NixOS-only) |
| `overlays.drbd` | `overlays/drbd.nix`: `drbd-reactor` and the two nixpkgs fixes the DRBD platform needs (`drbd` with the host keyutils library, `coccinelle` without its broken pcre input) |
| `packages.<system>.drbd-reactor` | `pkgs/drbd-reactor.nix`: LINBIT's DRBD event daemon with the promoter plugin, the static release of the `ck8s` repository (upstream tag plus our patches), fetched by version and checksum |
| `lib.partitionRoles` | The fixed partition-role catalogue (`esp`, `raw`, `luks`) |
| `lib.buildLayoutImage` | `{ pkgs }: <image builder>`, usable without the module system |
| `checks.<system>.*` | Evaluation, purity, leak, and build-level checks (see below) |
| `formatter.<system>` | `nixfmt-rfc-style` |

`packages.<system>` carries the one vendored package of the DRBD platform; everything else is modules and `lib`.

## Usage

```nix
# flake.nix (consumer side)
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    nixstorage.url = "git+https://git.corbet.ch/corbet-nix/nixstorage-corbet-ch.git?allRefs=1";
    nixiam.url = "git+https://git.corbet.ch/corbet-nix/nixiam-corbet-ch.git?allRefs=1";
  };

  outputs = { self, nixpkgs, nixstorage, nixiam, ... }: {
    nixosConfigurations.host-a = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        nixstorage.nixosModules.default
        nixiam.nixosModules.posix
        ./configuration.nix
      ];
    };
  };
}
```

`nixosModules.default` composes all seven modules. To use only one concern,
import the specific output (`nixosModules.shape`, `nixosModules.layout`, and
so on) instead. `nixosModules.reconciler` reads `nixiam.posix.*`
defensively, but any declared leaf must name an identity, so a host that
declares leaves also needs `nixiam.nixosModules.posix`.

```nix
# configuration.nix (excerpt)
nixstorage.shape.classes.appdata = {
  recordsize = "32K";
  compression = "zstd";
};

nixstorage.shape.datasets."tank/apps/data" = {
  class = "appdata";
  children = "reconcile";
};

nixstorage.delivery.categories.media = {
  source = "/tank/media";
  home = "media";
  xdg = "VIDEOS";
  scope = [ "common" ];
  mount = "zfs";
};

nixstorage.reconciler.enable = true;
nixstorage.reconciler.leaves."/tank/apps/data" = {
  identity = "example-app";
  mode = "0750";
};

nixiam.posix.enable = true;
nixiam.posix.identities.example-app = {
  uid = 3002;
  variant = "native";
};
```

```nix
# configuration.nix (excerpt) -- pre-pool media, independent of the dataset
# declarations above.
nixstorage.layout.images.example-disk = {
  sizeMiB = 512;
  partitions = [
    {
      name = "ESP";
      role = "esp";
      sizeMiB = 256;
      espLabel = "EXAMPLEESP";
      partUuid = "6f7c1e5a-9b3d-4a20-8f11-2c4d5e6f7a8b";
    }
    { name = "pool-member"; role = "raw"; sizeMiB = 128; }
    # Only the last partition may leave sizeMiB unset; it consumes the
    # remainder of the image.
    { name = "vault"; role = "luks"; }
  ];
};

nixstorage.layout.verify.enable = true;
nixstorage.layout.verify.onCalendar = "daily";
nixstorage.layout.verify.targets.example-disk = {
  device = "/dev/disk/by-id/example-disk";
  image = "example-disk";
};
# Or, when this host also declares nixstorage.disks:
#   nixstorage.layout.verify.targets.example-disk.fromDisk = "pool0";
```

`nixstorage.scrub` and `nixstorage.csrm` are independent of the other
modules. Enabling `csrm` requires a `package` and a `catalogue`; enabling
`scrub` requires at least one job with `fsType`, `target`, and
`minCycleDays`.

## Options

### `nixstorage.shape` (`modules/shape.nix`, schema only)

| Option | Type | Default | Purpose |
|---|---|---|---|
| `nixstorage.shape.classes` | attrs of submodule | `{ }` | Named dataset classes. |
| `nixstorage.shape.classes.<name>.recordsize` | string | required | ZFS `recordsize` declared for every dataset of this class. |
| `nixstorage.shape.classes.<name>.compression` | string | required | ZFS `compression` declared for every dataset of this class. |
| `nixstorage.shape.classes.<name>.properties` | attrs of string | `{ }` | Any additional ZFS property, carried in `zfs set` form. |
| `nixstorage.shape.datasets` | attrs of submodule | `{ }` | Declared datasets, keyed by full dataset path. |
| `nixstorage.shape.datasets.<name>.class` | null or string | `null` | Class this dataset converges to; `null` keeps it known but leaves its properties out of scope. |
| `nixstorage.shape.datasets.<name>.children` | enum `reconcile`, `inherit`, `ignore` | `"ignore"` | Whether convergence descends below this dataset and re-applies its class. |
| `nixstorage.shape.datasets.<name>.prune` | bool | `false` | Forbids every recursive or bulk walk beneath this dataset. |
| `nixstorage.shape.datasets.<name>.subtreeMountable` | bool | `false` | Forces `o+x` into the effective mode and asserts every declared ancestor is also `subtreeMountable`. |

### `nixstorage.delivery` (`modules/delivery.nix`, schema only)

| Option | Type | Default | Purpose |
|---|---|---|---|
| `nixstorage.delivery.categories` | attrs of submodule | `{ }` | Named delivery categories. |
| `nixstorage.delivery.categories.<name>.source` | string | required | Host path where the category's data lives. |
| `nixstorage.delivery.categories.<name>.home` | string | required | Single leaf name under `$HOME` (no `/`). |
| `nixstorage.delivery.categories.<name>.xdg` | null or string | `null` | XDG user-directory role this category fills. |
| `nixstorage.delivery.categories.<name>.xdgSubdirectory` | null or string | `null` | Subdirectory of the category that fills the XDG role; requires `xdg`. |
| `nixstorage.delivery.categories.<name>.scope` | list of string | `[ ]` | Free-form consumer-class tags. |
| `nixstorage.delivery.categories.<name>.mount` | enum `zfs`, `nfs`, `none` | required | Which delivery mechanism applies. |

### `nixstorage.disks` (`modules/disks.nix`, data only)

| Option | Type | Default | Purpose |
|---|---|---|---|
| `nixstorage.disks` | attrs of submodule | `{ }` | Named physical disks. |
| `nixstorage.disks.<name>.device` | string matching `/dev/disk/by-(id\|uuid\|partlabel\|partuuid\|label)/...` | required | Stable device path; raw `/dev/sdX` is rejected by the type. |
| `nixstorage.disks.<name>.role` | null or string | `null` | Operator description of what the disk is for; never interpreted. |
| `nixstorage.disks.<name>.model` | null or string | `null` | Model designation for human legibility only. |
| `nixstorage.disks.<name>.smr` | bool | `false` | Records that the disk is drive-managed SMR. |

The module also asserts that no device path is declared under two names.

### `nixstorage.reconciler` (`modules/reconciler.nix`, acts on ownership and mode)

| Option | Type | Default | Purpose |
|---|---|---|---|
| `nixstorage.reconciler.enable` | bool | `false` | Installs `nixstorage-reconcile`, renders `/etc/nixstorage/reconcile.json`, and defines the oneshot. |
| `nixstorage.reconciler.package` | package | the `nixstorage-reconcile` wrapper | Package run by the unit; override only to pin or patch a build. |
| `nixstorage.reconciler.dryRun` | bool | `false` | Adds `--dry-run` to the scheduled run. |
| `nixstorage.reconciler.onCalendar` | null or string | `null` | systemd `OnCalendar=` for the optional timer; `null` means manual invocation only. |
| `nixstorage.reconciler.ownership` | attrs of submodule | `{ }` | Tree roots, keyed by absolute path. |
| `nixstorage.reconciler.ownership.<path>.owner` | string | required | Numeric uid string or a name in `nixiam.posix.identities`. |
| `nixstorage.reconciler.ownership.<path>.group` | string | required | Numeric gid string, a name in `nixiam.posix.groups`, or a name in `nixiam.posix.identities`. |
| `nixstorage.reconciler.ownership.<path>.mode` | string matching `^[0-7]{4}$` | required | Four-digit octal mode for the top directory only. |
| `nixstorage.reconciler.ownership.<path>.recurse` | bool | required | `true` sweeps ownership through the whole tree; `false` touches the top directory only. |
| `nixstorage.reconciler.ownership.<path>.reconcile` | bool | `true` | `false` keeps the root declared and asserted but never touched. |
| `nixstorage.reconciler.leaves` | attrs of submodule | `{ }` | App leaves, keyed by absolute path. |
| `nixstorage.reconciler.leaves.<path>.identity` | string | required | Name in `nixiam.posix.identities`; there is no numeric alternative. |
| `nixstorage.reconciler.leaves.<path>.mode` | string matching `^[0-7]{4}$` | required | Four-digit octal mode for the leaf's top directory only. |
| `nixstorage.reconciler.prune` | list of string | `[ ]` | Extra absolute paths no recursive pass may descend beneath. |

The effective prune set also contains every `nixstorage.shape.datasets.<name>.prune = true`
dataset and every declared root or leaf whose effective `reconcile` is
`false`. Roots are processed before leaves; leaves are processed
shallowest-path-first; a path may not be both a root and a leaf.

### `nixstorage.layout` (`modules/layout.nix`, builds files and reads devices)

| Option | Type | Default | Purpose |
|---|---|---|---|
| `nixstorage.layout.images` | attrs of submodule | `{ }` | Named disk images. |
| `nixstorage.layout.images.<name>.sizeMiB` | null or positive int | `null` (asserted non-null) | Total image size in MiB. |
| `nixstorage.layout.images.<name>.sectorSize` | enum `512`, `4096` | `4096` | Logical sector size the GPT is built for. |
| `nixstorage.layout.images.<name>.partitions` | list of submodule | `[ ]` | Partition table, in on-disk order. |
| `nixstorage.layout.images.<name>.partitions.*.name` | string matching `^[A-Za-z0-9_.-]{1,36}$` | required | GPT partition name, unique within the image. |
| `nixstorage.layout.images.<name>.partitions.*.role` | enum `esp`, `raw`, `luks` | required | Role in the fixed catalogue; determines the GPT type GUID. |
| `nixstorage.layout.images.<name>.partitions.*.sizeMiB` | null or positive int | `null` | Partition size in MiB; `null` consumes the remainder and is legal only on the last entry. |
| `nixstorage.layout.images.<name>.partitions.*.partUuid` | null or string | `null` | Partition identity GUID; when set, must be 8-4-4-4-12 hex and unique within the image. |
| `nixstorage.layout.images.<name>.partitions.*.espLabel` | null or string matching `^[A-Z0-9_-]{1,11}$` | `null` | FAT volume label; accepted only when `role = "esp"`. |
| `nixstorage.layout.images.<name>.result` | package | computed, read-only | The image as one plain file; lazy until forced. |
| `nixstorage.layout.verify.enable` | bool | `false` | Installs `nixstorage-layout-verify`, renders `/etc/nixstorage/layout-verify.json`, and defines the oneshot. |
| `nixstorage.layout.verify.package` | package | the `nixstorage-layout-verify` wrapper | Package run by the unit; override only to pin or patch a build. |
| `nixstorage.layout.verify.onCalendar` | null or string | `null` | systemd `OnCalendar=` for the optional timer; `null` means manual invocation only. |
| `nixstorage.layout.verify.targets` | attrs of submodule | `{ }` | Live devices expected to match declared images. |
| `nixstorage.layout.verify.targets.<name>.fromDisk` | null or string | `null` | Name of a `nixstorage.disks.<name>` entry to resolve `device` from. |
| `nixstorage.layout.verify.targets.<name>.device` | null or string | resolved from `fromDisk`, else `null` | Stable `/dev/disk/by-*` path; an explicit value wins over `fromDisk`, and `null` fails an assertion. |
| `nixstorage.layout.verify.targets.<name>.image` | string | required | Declared image this device is expected to match. |

### `nixstorage.scrub` (`modules/scrub.nix`, NixOS only)

| Option | Type | Default | Purpose |
|---|---|---|---|
| `nixstorage.scrub.enable` | bool | `false` | Defines the heartbeat oneshot and timer. |
| `nixstorage.scrub.idle.allowedWeekdays` | list of int (1-7) | `[ 6 7 ]` | ISO weekdays on which scrubbing may start. |
| `nixstorage.scrub.idle.loadThreshold` | null or float | `0.5` | Proceed only when 1-minute load is below this factor times effective cores; `null` disables the gate. |
| `nixstorage.scrub.idle.memoryPressureFullMax` | null or float | `null` | Proceed only when PSI memory `full avg10` is below this percentage; `null` disables the gate. |
| `nixstorage.scrub.idle.effectiveCores` | null or float | `null` | Core count used by the load gate; `null` uses `nproc`. |
| `nixstorage.scrub.idle.minAvailablePercent` | float | `0.15` | Minimum `MemAvailable` fraction of `MemTotal`. |
| `nixstorage.scrub.idle.recheckIntervalSec` | positive int | `30` | Interval for re-checking idle conditions and temperature during a nibble. |
| `nixstorage.scrub.idle.heartbeatCalendar` | string | `"*:0/10"` | systemd `OnCalendar=` for the heartbeat. |
| `nixstorage.scrub.groups` | attrs of submodule | `{ }` | Named labels for jobs sharing a physical resource. |
| `nixstorage.scrub.jobs` | attrs of submodule | `{ }` | Scrub jobs. |
| `nixstorage.scrub.jobs.<name>.enable` | bool | `true` | Include this job in the generated list. |
| `nixstorage.scrub.jobs.<name>.priority` | int | `100` | Lower runs first; ties are broken by name. |
| `nixstorage.scrub.jobs.<name>.fsType` | enum `zfs`, `btrfs`, `xfs` | required | Scrub mechanism. |
| `nixstorage.scrub.jobs.<name>.target` | string | required | Mountpoint (btrfs/xfs) or pool name (zfs). |
| `nixstorage.scrub.jobs.<name>.group` | null or string | `null` | Key into `nixstorage.scrub.groups`. |
| `nixstorage.scrub.jobs.<name>.nibbleMinutes` | positive int | `10` | btrfs/zfs nibble duration per heartbeat. |
| `nixstorage.scrub.jobs.<name>.minCycleDays` | positive int | required | Minimum days between completed scrub cycles. |
| `nixstorage.scrub.jobs.<name>.xfsAutoRepair` | bool | `false` | Allow `xfs_scrub` to write repairs. |
| `nixstorage.scrub.jobs.<name>.mediaType` | enum `hdd`, `sata-ssd`, `nvme` | `"hdd"` | Picks the default temperature thresholds. |
| `nixstorage.scrub.jobs.<name>.tempDevices` | list of path | `[ ]` | Devices queried with `smartctl` for temperature; empty disables the thermal gate. |
| `nixstorage.scrub.jobs.<name>.tempPaceC` | positive int | `50`, `60`, or `80` by `mediaType` | Pause at or above this temperature. |
| `nixstorage.scrub.jobs.<name>.tempResumeC` | positive int | `45`, `55`, or `75` by `mediaType` | Informational hysteresis margin below `tempPaceC`. |

At most one job is active at a time. A job's name, target, group, and
temperature devices may not contain `:` or `,`, which delimit the internal
job encoding.

### `nixstorage.csrm` (`modules/csrm.nix`, NixOS only)

| Option | Type | Default | Purpose |
|---|---|---|---|
| `nixstorage.csrm.enable` | bool | `false` | Defines the `csrm` and `csrm-deep` oneshots and timers. |
| `nixstorage.csrm.package` | package | required | The `csrm` package. |
| `nixstorage.csrm.catalogue` | path | required | Storage catalogue (TOML). |
| `nixstorage.csrm.environmentFile` | null or path | `null` | systemd `EnvironmentFile` holding credentials. |
| `nixstorage.csrm.kubeconfig` | null or path | `null` | `KUBECONFIG` for volumes that declare `meta_pod`. |
| `nixstorage.csrm.extraPackages` | list of package | `[ ]` | Packages on `csrm`'s `PATH` (for example `psql`, `kubectl`). |
| `nixstorage.csrm.s3` | bool | `false` | Also list buckets that carry credentials. |
| `nixstorage.csrm.interval` | string | `"10min"` | Interval of the shallow collection timer. |
| `nixstorage.csrm.deepOnCalendar` | string | `"*-*-* 03:40:00"` | systemd `OnCalendar=` for the deep collection. |
| `nixstorage.csrm.textfileDir` | path | `"/var/lib/node-exporter-textfile"` | node_exporter textfile directory for the Prometheus series. |
| `nixstorage.csrm.memoryMax` | string | `"512M"` | `MemoryMax` of both units. |

## Cross-repo contract: nixiam

`nixstorage.reconciler` reads identity data from `nixiam` by name and never
stores a raw uid/gid for a leaf. The fields it consumes are:

- `nixiam.posix.identities.<name>`: `uid`, resolved `gid`, `variant`
  (`"native"` or `"puid"`), and `reconcile`.
- `nixiam.posix.groups.<name>`: shared-group `gid`, referenced by a tree
  root's `group`.
- `nixiam.posix.podSecurity.<name>`: the derived Kubernetes security
  context, which the reconciler asserts against the identity's uid/gid.

The dependency is one-way: `nixiam` must never learn a dataset name, a
storage path, or a pool name.

## Checks and tests

`checks.<system>` is produced for `x86_64-linux`. `nix flake check`
evaluates these outputs; no test boots a machine or touches a real device.

| Check | What it verifies |
|---|---|
| `eval-tests` | Aggregates every evaluation-level test below and fails if any result is false. It covers shape/delivery/reconciler fixtures, the disks assertions, the scrub assertions, the layout assertions, and the `disks` purity check from `nixtest.lib.mkPurityChecks`. |
| `modules-evaluate` | Forces `system.build.toplevel.drvPath` of a composed host built from `examples/host/configuration.nix`, `shape`, `delivery`, `reconciler`, `layout`, `scrub`, and `nixiam.nixosModules.posix`, proving the composition evaluates. |
| `leak-check` | Runs `nixtest.lib.mkLeakCheck` over the repository source to scan for known private patterns. |
| `scrub-idle-gate` | Builds the rendered heartbeat script and runs it against fixture `/proc` files, checking the load gate, memory-pressure gate, fail-closed behaviour, and the `MemAvailable` floor. |
| `csrm-renders` | Evaluates `csrm` with `enable = true` and asserts that both oneshots and both timers render, that the dry-run arguments are present, that no `evict` subcommand appears, and that the unit hardening is applied. |
| `layout-image-build-proof` | Builds a real image with `lib/image.nix` and checks its size, partition count, names, type GUIDs, the ESP's valid FAT filesystem, and that the `raw` slot remains all zero. |
| `layout-partuuid-proof` | Builds the same declaration twice on both the 512-byte `sgdisk` path and the 4096-byte `sfdisk` path, checking that a pinned `partUuid` reaches the image unchanged and survives a rebuild, while an unpinned partition still receives a generated GUID. |
| `layout-verify-detects-drift` | Runs `nixstorage-layout-verify` against a real built image with a faked `readlink`: a matching declaration exits 0 with no `FAIL` line, and a deliberately drifted size exits non-zero with a `FAIL` line. |

The evaluation checks inside `eval-tests` cover, among others:

- `shape`/`delivery`/`reconciler`: evaluation succeeds with the reconciler
  left at its defaults and no `nixiam` import; assertions are evaluated when
  `system.build.toplevel` is forced.
- `disks`: a raw `/dev/sdb` fails, a `/dev/disk/by-id/*` path is accepted,
  two names for one device fail, and distinct devices are accepted.
- `scrub`: an undeclared job `group` fails, a declared one is accepted, a
  `:` or `,` delimiter in a field fails, and the group-lockfile bash
  expansion survives Nix antiquotation.
- `layout`: missing `sizeMiB`, duplicate partition names, a non-last
  `null` size, `espLabel` on a non-`esp` role, malformed/truncated/duplicate
  `partUuid` values, oversized or exactly fitting partitions, lazy `result`,
  raw device nodes, dangling image references, timer rendering, and
  `fromDisk` resolution and override.

CI selects checks through `.ci/ccid.toml`. The `verify` job runs
`native` and `list` on push and pull request; the `heavy` job runs
`all-systems` manually. `.ci/run-cached.sh` executes the selected checks with
content-keyed result reuse.

## Integration with other nix* repos

Flake inputs that are family repos or other non-nixpkgs inputs:

| Input | Use |
|---|---|
| `nixiam` | Identity registry consumed by `nixstorage.reconciler`; `nixiam.nixosModules.posix` is composed with the modules in `checks/` and the example host. |
| `nixtest` | Test-only library used by `checks/` (`mkPurityChecks`, `mkLeakCheck`); no module is exported from it. |
| `nixhost` | `lib.probeFact` and `lib.collectProbes`, closed over when `nixosModules.reconciler` is exported. |

Sibling nix* repositories that list this repository as a flake input:
`nixlxc`.

The following repositories are related but are not flake inputs in either
direction:

- `nixshare` handles client-side network mounts for categories with
  `mount = "nfs"`.
- `nixbackup` owns replication, retention, and backup freshness.
- `nixfs` owns filesystem tooling, kernel modules, and pool import.
- `nixboot` consumes the `esp`-role partition that `nixstorage.layout`
  carves; its own `esp.fromLayout` reads `nixstorage.layout.*`
  defensively.
- `nixvault` consumes the `luks`-role slot that `nixstorage.layout` reserves
  but never formats.
- `nixluks` and `nixvault` read `nixstorage.disks` defensively.
- `nixnas` is the related appliance project.

## Safety model for media

`nixstorage.layout` never touches a block device.

- Building an image writes only a plain file. `lib/image.nix` uses
  `sgdisk`/`sfdisk` on a regular file and `mkfs.vfat -C` to create and format
  the ESP file. No loop device, mount, or root privilege is involved.
- Writing the finished image to real media is a human action outside this
  repository. There is no write tool here.
- `nixstorage-layout-verify` only reads a device with `sfdisk --json` and
  reports `PASS`/`FAIL`/`SKIP` per partition. Device paths must be stable
  `/dev/disk/by-*` symlinks, checked by an assertion at evaluation time and
  again by the script at run time.
- Neither image building nor verification is wired to activation or boot.

## Non-goals

- It does not implement network mounts. A category with `mount = "nfs"`
  describes a fact for a client-side mount module.
- It does not render a container's mount table.
- It does not back data up.
- It does not install filesystem tooling, load kernel modules, or import
  pools.
- It does not boot a host.
- It does not partition, format, mount, open, or write a real block device.
- It does not generate key material. The `luks` role is sized and typed, but
  `cryptsetup luksFormat` is left to a human on the real host.
- It does not create datasets or missing directories. The reconciler skips a
  declared path that is absent on disk, and no module currently applies
  `nixstorage.shape`'s `recordsize`/`compression` model.

## Repository layout

| Path | What |
|---|---|
| `flake.nix` | Thin flake: inputs and a call to `outputs.nix`. |
| `outputs.nix` | All flake outputs: modules, overlay, package, `lib`, `checks`, `formatter`. |
| `pkgs/drbd-reactor.nix` | The drbd-reactor package: the fetch of the `ck8s` release archive. |
| `overlays/drbd.nix` | The DRBD overlay: drbd-reactor plus the `drbd` and `coccinelle` fixes. |
| `modules/shape.nix` | Dataset classes and datasets (schema in `modules/shape/submodules.nix`). |
| `modules/delivery.nix` | Delivery categories. |
| `modules/disks.nix` | The physical-disk table. |
| `modules/reconciler.nix` | Reconciler options, assertions, and service wiring (schemas in `modules/reconciler/options.nix`, service in `modules/reconciler/service.nix`). |
| `modules/reconcile.sh` | The idempotent `chown -h`/`chmod` pass: roots, then leaves, shallow before deep, mis-owned only. |
| `modules/layout.nix` | Image declarations and the read-only verify surface (schemas in `modules/layout/submodules.nix`). |
| `modules/layout-verify.sh` | The read-only `sfdisk --json` drift check. |
| `modules/scrub.nix` | Scrub scheduling and heartbeat service (options in `modules/scrub/options.nix`, script in `modules/scrub/heartbeat.nix`). |
| `modules/csrm.nix` | `csrm` oneshots and timers. |
| `lib/image.nix` | Builds a resolved partition list into one plain disk-image file. |
| `lib/partition-roles.nix` | The fixed `esp`/`raw`/`luks` role catalogue. |
| `lib/layout-model.nix` | Layout assertions, resolved verify model, and rendered config. |
| `lib/reconcile-probes.nix`, `lib/reconcile-resolve.nix`, `lib/reconcile-modes.nix` | Identity probing, uid/gid resolution, and effective-mode computation for the reconciler. |
| `checks/` | Evaluation, purity, leak, and build-level tests. |
| `examples/host/configuration.nix` | A composed example used by `modules-evaluate`. It composes `shape`, `delivery`, `reconciler`, `layout`, and `scrub` with `nixiam.posix`; `disks` and `csrm` have their own checks. |
| `.ci/` | ccid check selection and the cached CI runner. |
| `experiments/` | Open questions and unmeasured defaults. |
| `studies/` | Written-up measurements, including subtree traversability and sandboxed image building. |
| `LICENSE-APACHE`, `LICENSE-MIT` | Dual licence, MIT OR Apache-2.0. |

## Status

Pre-alpha. All seven modules are present and checked in.

- `shape`, `delivery`, and `disks` are pure schema plus assertions.
- `reconciler` performs real ownership and top-directory-mode reconciliation.
- `layout` builds real image files and ships a read-only verify pass.
- `scrub` schedules real btrfs/xfs/zfs scrub work.
- `csrm` defines dry-run collection units and timers.

Known gap: no module yet runs `zfs set` to apply the `recordsize` and
`compression` values declared in `nixstorage.shape`. The reconciler is
scoped to ownership and mode.

## Related projects

`nixstorage` is one of several small, independently usable open-source
projects sharing a common design system:
[nixiam](https://git.corbet.ch/corbet-nix/nixiam-corbet-ch) (the identity half,
consumed here by name),
[nixshare](https://git.corbet.ch/corbet-nix/nixshare-corbet-ch),
[nixbackup](https://git.corbet.ch/corbet-nix/nixbackup-corbet-ch),
[nixboot](https://git.corbet.ch/corbet-nix/nixboot-corbet-ch),
[nixvault](https://git.corbet.ch/corbet-nix/nixvault-corbet-ch), and
[nixnas](https://git.corbet.ch/corbet-nix/nixnas).

## Licence

Outbound licence is `MIT OR Apache-2.0`. See `LICENSE-MIT` and `LICENSE-APACHE`; every source file carries `SPDX-License-Identifier: MIT OR Apache-2.0`.
