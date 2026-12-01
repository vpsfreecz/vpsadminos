{
  pkgs,
  lib,
  callPackage,
  buildPackages,
  stdenv,
  fetchurl,
  perl,
  buildLinux,
  elfutils,
  kernelVersion,
  url,
  sha256,
  features,
  structuredExtraConfig ? { },
  postConfigPatches ? [ ],
  zfsBuiltinPkg ? null,
  ...
}:

with lib;

callPackage ./generic.nix (rec {
  version = kernelVersion;

  inherit zfsBuiltinPkg;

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
  ++ ((import ./kernel-specific.nix { inherit lib; }).${kernelVersion}.kernelPatches or [ ])
  # GCC 16 removed the cast helpers used by these inspected 6.12 sources.
  # Recheck the upstream header before extending this bound for a new import.
  ++
    optional
      (
        versions.majorMinor kernelVersion == "6.12"
        && versionAtLeast "6.12.120" kernelVersion
        && stdenv.cc.isGNU
        && versionAtLeast stdenv.cc.version "16"
      )
      {
        name = "gcc-16-plugin-const-casts";
        patch = ./gcc-16-plugin-const-casts.patch;
      };

  inherit structuredExtraConfig postConfigPatches;

  inherit features;
  enableBuildId = (features.livepatch or null) != null;
})
