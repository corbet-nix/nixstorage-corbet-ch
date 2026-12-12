# drbd-reactor: LINBIT's DRBD event daemon with the promoter plugin (simple HA for DRBD resources), and drbd-reactorctl. The release
# of the ck8s repository: the upstream tag with our patches, its tests run, built as static x86_64 Linux binaries when it was shipped
# (ck8s patches/drbd-reactor.pin), fetched by version and checksum; nothing is compiled here. The archive also holds the upstream
# example unit and the man pages. To move to a new release, change `release`, `version` and the hash together: the hash is the
# release's SHA256SUMS line for the archive, as SRI (`nix hash convert --hash-algo sha256 --to sri <hex>`).
{ lib
, stdenvNoCC
, fetchurl
,
}:

stdenvNoCC.mkDerivation rec {
  pname = "drbd-reactor";
  version = "1.9.0";
  # the ck8s release that ships this drbd-reactor version
  release = "0.1.0";

  src = fetchurl {
    url = "https://git.corbet.ch/corbet-infra/ck8s/releases/download/v${release}/drbd-reactor-${version}-linux-amd64.tar.gz";
    hash = "sha256-vvujnEs4xI5ogQj5YegAp3fbg4uRGN1E1vMhxqm7GH8=";
  };

  dontBuild = true;
  # the binaries stay byte-identical to the release (static: nothing to patch, already stripped)
  dontFixup = true;

  # The archive places the binaries in bin/, the upstream example service in lib/systemd/system (naming /usr/sbin/drbd-reactor) and
  # the man pages in share/man. A NixOS module pulls the unit in through `systemd.packages` and runs
  # the store path below.
  installPhase = ''
    runHook preInstall
    install -D -m 0755 -t "$out/bin" bin/drbd-reactor bin/drbd-reactorctl
    install -D -m 0644 lib/systemd/system/drbd-reactor.service "$out/lib/systemd/system/drbd-reactor.service"
    substituteInPlace "$out/lib/systemd/system/drbd-reactor.service" \
      --replace-fail "/usr/sbin/drbd-reactor" "$out/bin/drbd-reactor"
    install -D -m 0644 -t "$out/share/man/man1/" share/man/man1/*
    install -D -m 0644 -t "$out/share/man/man5/" share/man/man5/*
    runHook postInstall
  '';

  meta = {
    description = "Reacts to DRBD events via plugins.";
    homepage = "https://github.com/LINBIT/drbd-reactor";
    license = lib.licenses.asl20;
    mainProgram = "drbd-reactor";
    maintainers = [ ];
    platforms = [ "x86_64-linux" ];
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
  };
}
