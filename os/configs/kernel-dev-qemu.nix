{
  config,
  pkgs,
  lib,
  ...
}:

let
  kernelPackages = import ../packages/linux/packages.nix {
    inherit config lib pkgs;
  };

  linuxSnapshot = builtins.getEnv "VPSADMINOS_LINUX_SNAPSHOT";
  localKernelStage = builtins.getEnv "VPSADMINOS_LOCAL_KERNEL_STAGE";
  linuxSource = /. + linuxSnapshot;
  linuxMakefile = lib.splitString "\n" (builtins.readFile (linuxSource + "/Makefile"));
  linuxMakeVariable =
    name:
    let
      line = lib.findFirst (line: lib.hasPrefix "${name} =" line) null linuxMakefile;
    in
    if line == null then
      throw "Linux snapshot Makefile does not define ${name}"
    else
      lib.removePrefix " " (lib.removePrefix "${name} =" line);
  snapshotKernelVersion = "${linuxMakeVariable "VERSION"}.${linuxMakeVariable "PATCHLEVEL"}.${linuxMakeVariable "SUBLEVEL"}${linuxMakeVariable "EXTRAVERSION"}";
  kernelVersion =
    if linuxSnapshot == "" then
      kernelPackages.defaultVersion
    else if builtins.hasAttr snapshotKernelVersion kernelPackages.kernels then
      snapshotKernelVersion
    else
      throw "Local Linux snapshot ${snapshotKernelVersion} has no exact catalogue build; selecting another version's build environment is unsupported";
  kernelBuild = kernelPackages.getKernelBuild {
    inherit kernelVersion;
    inherit (config.boot) kernelBuildRevision;
  };
  kernelPkgs = kernelBuild.pkgs;
  kernelDef = kernelBuild.definition;
  structuredExtraConfig = kernelDef.structuredExtraConfig or { };
  kernelFeatures = kernelDef.features or { };

  localKernel =
    if linuxSnapshot == "" then
      null
    else
      kernelPkgs.callPackage ../packages/linux/generic.nix (rec {
        inherit kernelBuild;
        version = snapshotKernelVersion;
        modDirVersion = version;
        extraMeta.branch = lib.concatStringsSep "." (lib.take 2 (lib.splitString "." version));
        src = linuxSource;
        kernelPatches = [ kernelPkgs.kernelPatches.bridge_stp_helper ] ++ (kernelDef.kernelPatches or [ ]);
        postConfigPatches = kernelDef.postConfigPatches or [ ];
        inherit structuredExtraConfig;
        features = kernelFeatures;
        enableBuildId = (kernelFeatures.livepatch or null) != null;
        zfsBuiltinPkg = null;
      });
in
{
  imports = [
    ./qemu.nix
    ./local-dev-qemu.nix
  ];

  boot.kernelVersion = lib.mkIf (localKernelStage == "") (
    lib.mkForce (if localKernel == null then kernelVersion else localKernel.version)
  );
  boot.kernelPackage = lib.mkIf (localKernelStage == "" && localKernel != null) (
    lib.mkForce localKernel
  );
  boot.zfsBuiltin = lib.mkForce false;
}
