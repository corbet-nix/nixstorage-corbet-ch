# SPDX-License-Identifier: MIT OR Apache-2.0
{
  description = "Declarative storage, as ONE layer between hosts and the consumers of data: the physical disk table every other module reads by name, pre-pool media layout (a GPT partition table -- sizes, sector size, roles -- built as a pure derivation emitting a plain FILE, plus a read-only drift check against live media), ZFS dataset shape (recordsize/compression convergence), and category-based delivery (source -> $HOME -> XDG -> scope), reconciled by one idempotent pass. Ownership -- uid/gid and its Kubernetes securityContext twin -- is deliberately NOT here; a dataset names its owner by a string key into nixiam instead.";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

    # nixstorage answers "where and what shape"; nixiam answers "who". A root's owner/group may
    # be a literal numeric uid/gid, but an app leaf's identity is ALWAYS a STRING KEY into
    # `nixiam.posix.identities.<name>`, never a raw uid/gid copied into this repo -- so the
    # on-disk owner and a workload's securityContext can never independently drift (see README's
    # "Why nixstorage depends on nixiam, and never the reverse"). This dependency is permanently
    # one-way: nixiam must never learn a dataset name or a pool path.
    nixiam = {
      url = "git+https://git.corbet.ch/corbet-nix/nixiam-corbet-ch.git?allRefs=1";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # A different CATEGORY of input from nixiam above, and the distinction matters because this
    # family's rule is "no flake input on a sibling". nixtest is a lib-only TEST FIXTURE -- no
    # NixOS module, no `enable`, nothing that acts on a host -- and is never composed into
    # anything this flake exports; it is reached only from `checks`.
    #
    # An input rather than a vendored copy, deliberately: a hand-kept copy of
    # nixtest.lib.mkPurityChecks silently stopped matching the original once (it never gained the
    # `factPaths` plain-data proof the real one grew), so a derivation sitting in
    # nixstorage.disks would have passed silently while the check still reported success. One
    # recipe taken as a dependency cannot drift from itself the way a hand-kept copy did.
    nixtest = {
      url = "git+https://git.corbet.ch/corbet-nix/nixtest-corbet-ch.git?allRefs=1";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # A third category again: nixhost is a lib-only dependency like nixtest (no NixOS module of
    # ITS shape composed here), but unlike nixtest it IS reached from a real exported module, not
    # only from `checks`. `reconciler.nix`'s own `config.nixiam.posix.identities`/`.groups`/
    # `.podSecurity` reads are exactly the cross-namespace defensive-read defect class nixhost's
    # `lib.probeFact`/`lib.collectProbes` (`lib/facts.nix`) exists to fix -- a bare
    # `config.nixfoo.bar or fallback` cannot tell "nixfoo not composed here" from "nixfoo composed
    # but `bar` moved/renamed/rejected", and the second one already cost this family real weeks
    # over (`nixstorage.layout`, this repo's own README/Status records it). `probeFact`/
    # `collectProbes` are closed over as plain function arguments when `reconciler.nix` is
    # exported below, never `_module.args` -- the same partially-applied-before-the-module-system-
    # sees-it pattern this family uses for `nixfsCatalogue` (see infra's own flake.nix comment on
    # `mkNixnas`) -- so a consumer importing `nixosModules.reconciler` sees an ordinary module
    # function and never needs to know `probeFact` exists.
    nixhost = {
      url = "git+https://git.corbet.ch/corbet-nix/nixhost-corbet-ch.git?allRefs=1";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    args@{
      self,
      nixpkgs,
      nixiam,
      nixtest,
      nixhost,
    }:
    import ./outputs.nix args;
}
