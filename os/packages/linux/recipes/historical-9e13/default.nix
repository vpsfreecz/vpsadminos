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
  defconfig ? null,
  extraConfig ? "",
  randstructSeed ? "",
  kernelPatches ? [ ],
  structuredExtraConfig ? { },
  postConfigPatches ? [ ],
  zfsBuiltinPkg ? null,
}:

with lib;

let
  baseFeatures = {
    iwlwifi = true;
    efiBootStub = true;
    needsCifsUtils = true;
    netfilterRPFilter = true;
    ia32Emulation = true;
  };
  originalFeatures =
    if zfsBuiltinPkg == null then
      { }
    else
      lib.mkMerge [
        { }
        { zfsBuiltin = true; }
      ];
in
# This recipe preserves the original 6.12.48 construction, not future changes.
assert kernelVersion == "6.12.48";
assert defconfig == null && extraConfig == "" && randstructSeed == "";
# NixOS reapplies the already exposed defaults through kernelPackages.apply.
assert features == originalFeatures || features == baseFeatures // originalFeatures;
assert kernelPatches == [ ] && structuredExtraConfig == { } && postConfigPatches == [ ];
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
  };

  kernelPatches = [ pkgs.kernelPatches.bridge_stp_helper ];

  inherit features;
})
