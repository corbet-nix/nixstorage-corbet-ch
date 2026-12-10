# SPDX-License-Identifier: MIT OR Apache-2.0
# overlays/drbd.nix
#
# The DRBD 9 userland a node of the storage platform needs and nixpkgs does not give as it
# stands. Three entries; each collapses to nothing when nixpkgs fixes the same thing upstream.
#
#   - drbd-reactor: LINBIT's event daemon with the promoter plugin (pkgs/drbd-reactor.nix).
#   - drbd: nixpkgs lists keyutils only in nativeBuildInputs (strictDeps), so drbd-utils' configure
#     does not find libkeyutils for the host and builds the stub of config_flags.c: every `tls-*`
#     key description is then sent to the kernel as serial 0 and tlshd logs "No certificates
#     found" on the first TLS handshake. The host library makes it the real one.
#   - coccinelle: current nixpkgs-unstable marks ocamlPackages.pcre broken (the legacy libpcre it
#     wraps is gone from the tree), and coccinelle still lists it as a build input, so every
#     consumer of coccinelle (among them the DRBD kernel module's drbd-kernel-compat generator) is
#     refused at evaluation. Coccinelle treats PCRE syntax as optional (configure's
#     --enable-pcre-syntax is automatic and turns itself off when libpcre is not found), so the
#     broken input is dropped here instead of unbreaking a package that cannot build without
#     legacy pcre.
final: prev: {
  drbd-reactor = final.callPackage ../pkgs/drbd-reactor.nix { };
  drbd = prev.drbd.overrideAttrs (old: {
    buildInputs = (old.buildInputs or [ ]) ++ [ final.keyutils ];
  });
  coccinelle = prev.coccinelle.overrideAttrs (old: {
    buildInputs = builtins.filter (
      d: (d.pname or "") != "pcre" || !(d.meta.broken or false)
    ) old.buildInputs;
  });
}
