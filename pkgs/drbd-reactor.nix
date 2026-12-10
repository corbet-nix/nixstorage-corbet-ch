# SPDX-License-Identifier: MIT OR Apache-2.0
# pkgs/drbd-reactor.nix
#
# drbd-reactor: LINBIT's DRBD event daemon with the promoter plugin (simple HA for DRBD
# resources). nixpkgs has no package for it, so this is a vendored derivation in nixpkgs shape;
# when nixpkgs gains one, this collapses to a version bump or disappears.
{
  lib,
  rustPlatform,
  fetchzip,
}:

rustPlatform.buildRustPackage rec {
  pname = "drbd-reactor";
  version = "1.9.0";

  # The release tarball (codeload), pinned by hash (of the unpacked tree).
  src = fetchzip {
    url = "https://github.com/LINBIT/drbd-reactor/archive/refs/tags/v${version}.tar.gz";
    hash = "sha256-6E/RITQLHeqDiDQqOhdyRa5nQiBFZuug+Izja3VPdrM=";
  };

  cargoHash = "sha256-y1LZ3ieC3hRjjYbaEUKzooC7vvu8twhDANdKwBde0ns=";

  # Current rustc denies clap 2's `crate_authors!` expansion (implicit autoref
  # of a raw pointer). The authors are static upstream metadata, so name them
  # directly; `--version` output is unchanged apart from the separator.
  postPatch = ''
    substituteInPlace src/bin/drbd-reactorctl.rs \
      --replace-fail '.author(crate_authors!("\n"))' \
        '.author("Roland Kammerer <roland.kammerer@linbit.com>, Moritz Wanzenböck <moritz.wanzenboeck@linbit.com>")'
  '';

  # Upstream `make install` places the binaries in /usr/sbin, the example
  # service in /lib/systemd/system and the man pages in /usr/share/man. A
  # NixOS module pulls the unit in through `systemd.packages` and runs the
  # store path below.
  postInstall = ''
    install -D -m 0644 example/drbd-reactor.service \
      "$out/lib/systemd/system/drbd-reactor.service"
    substituteInPlace "$out/lib/systemd/system/drbd-reactor.service" \
      --replace-fail "/usr/sbin/drbd-reactor" "$out/bin/drbd-reactor"
    install -D -m 0644 doc/drbd-reactor.1 doc/drbd-reactorctl.1 \
      -t "$out/share/man/man1/"
    install -D -m 0644 doc/drbd-reactor.toml.5 doc/drbd-reactor.promoter.5 \
      doc/drbd-reactor.debugger.5 doc/drbd-reactor.umh.5 \
      doc/drbd-reactor.prometheus.5 doc/drbd-reactor.agentx.5 \
      -t "$out/share/man/man5/"
  '';

  meta = {
    description = "Reacts to DRBD events via plugins.";
    homepage = "https://github.com/LINBIT/drbd-reactor";
    license = lib.licenses.asl20;
    mainProgram = "drbd-reactor";
    maintainers = [ ];
    platforms = lib.platforms.linux;
  };
}
