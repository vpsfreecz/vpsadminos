{
  runCommand,
  fetchurl,
  nix,
  coreutils,
  binutils,
  lib,
}:
{ artifact }:
let
  nar = fetchurl {
    name = "${artifact.moduleName}.nar";
    url = artifact.narUrl;
    sha256 = artifact.narSha256;
  };
  evidence = "share/vpsadminos-livepatch";
  hashes = {
    ${artifact.installPath} = artifact.moduleSha256;
    "${evidence}/manifest.json" = artifact.manifestSha256;
    "${evidence}/inspection.json" = artifact.inspectionSha256;
    "${evidence}/closure.json" = artifact.closureSha256;
  };
  checks = lib.concatStringsSep "\n" (
    lib.mapAttrsToList (path: hash: ''
      test -f "$out/${path}"
      printf '%s  %s\n' ${lib.escapeShellArg hash} "$out/${path}" | sha256sum --check --status
    '') hashes
  );
in
runCommand "${artifact.moduleName}-retained"
  {
    nativeBuildInputs = [
      (lib.getBin nix)
      coreutils
      binutils
    ];
    passthru.originalArtifact = artifact;
  }
  ''
    test "$(stat --format=%s ${nar})" = ${toString artifact.narSize}
    nix-store --restore "$out" < ${nar}
    ${checks}
    objcopy --dump-section .note.gnu.build-id="$out/${evidence}/build-id.note" \
      "$out/${artifact.installPath}" "$TMPDIR/build-id-input-copy"
    printf '%s  %s\n' ${lib.escapeShellArg artifact.buildIdSha256} \
      "$out/${evidence}/build-id.note" | sha256sum --check --status
  ''
