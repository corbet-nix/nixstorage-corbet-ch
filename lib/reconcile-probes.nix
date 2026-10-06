# SPDX-License-Identifier: MIT OR Apache-2.0
# lib/reconcile-probes.nix -- nixiam.posix reads through probeFact.
# Extracted verbatim from modules/reconciler.nix (comment included: it documents
# why bare `or { }` reads are a defect class).
{ probeFact, config }:

let
  # ── nixiam.posix: read through `lib.probeFact` (github:corbet-nix/nixhost-corbet-ch,
  # `lib/facts.nix`), see header for why. A bare `config.nixiam.posix.… or { }` cannot tell "nixiam
  # not composed here" from "nixiam composed but `identities`/`groups`/`podSecurity` moved, was
  # renamed, or was rejected by its own type" -- both silently fall back to `{ }` with a bare `or`,
  # and the second one is a real defect (this exact shape is what cost `nixstorage.layout` real
  # weeks elsewhere in this family -- see nixhost's own `lib/facts.nix` header). `probeFact` tells
  # the two apart: `identities`/`groups`/`podSecurity` below still resolve to `{ }` either way (so
  # every throw-based assertion downstream that already depends on them keeps behaving exactly as
  # before), but each probe's own `.warnings` (spliced into `config.warnings` below) renders ONLY
  # for the composed-but-broken case.
  identitiesProbe = probeFact {
    inherit config;
    namespace = "nixiam.posix";
    path = "identities";
    fallback = { };
  };
  groupsProbe = probeFact {
    inherit config;
    namespace = "nixiam.posix";
    path = "allGroups";
    fallback = { };
  };
  podSecurityProbe = probeFact {
    inherit config;
    namespace = "nixiam.posix";
    path = "podSecurity";
    fallback = { };
  };

  # `posixDeclared` now answers "did `nixiam.posix.identities` actually resolve", collapsing
  # `probeFact`'s finer "absent" vs. "unresolved" split back to the one boolean the throw messages
  # below need -- both cases mean the same thing for THEM: there is no identity table here to
  # look a name up in, whatever the reason. The two states remain separately visible via
  # `identitiesProbe.warnings` for the one case (composed-but-broken) that is actually a defect.
  posixDeclared = identitiesProbe.state == "resolved";
  identities = identitiesProbe.value;
  groups = groupsProbe.value;
  podSecurity = podSecurityProbe.value;
in
{
  inherit
    identitiesProbe
    groupsProbe
    podSecurityProbe
    posixDeclared
    identities
    groups
    podSecurity
    ;
}
