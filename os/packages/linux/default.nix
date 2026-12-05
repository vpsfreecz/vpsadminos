{
  pkgs,
  lib,
  callPackage,
  buildPackages,
  fetchurl,
  perl,
  buildLinux,
  elfutils,
  kernelVersion,
  url,
  sha256,
  features,
  kernelBuild,
  kernelPatches ? [ ],
  structuredExtraConfig ? { },
  postConfigPatches ? [ ],
  zfsBuiltinPkg ? null,
  ...
}:

with lib;

let
  revisionPatches = kernelPatches;
in
callPackage ./generic.nix (rec {
  version = kernelVersion;

  inherit zfsBuiltinPkg kernelBuild;

  # modDirVersion needs to be x.y.z, will automatically add .0 if needed
  modDirVersion = concatStrings (intersperse "." (take 3 (splitString "." "${version}.0")));

  # branchVersion needs to be x.y
  extraMeta.branch = concatStrings (intersperse "." (take 2 (splitString "." version)));

  src = fetchurl {
    inherit url;
    inherit sha256;
    # Give transient failures time to clear. Partial-transfer resumes can start
    # another curl retry window, so this is not a whole-fetch deadline.
    curlOptsList = [
      "--no-retry-all-errors"
      "--retry"
      "3"
      "--retry-delay"
      "30"
      "--connect-timeout"
      "30"
      "--max-time"
      "600"
      "--retry-max-time"
      "1800"
    ];
  };

  kernelPatches = [
    pkgs.kernelPatches.bridge_stp_helper
  ]
  ++ revisionPatches;

  inherit structuredExtraConfig postConfigPatches;

  inherit features;
  enableBuildId = (features.livepatch or null) != null;
})
