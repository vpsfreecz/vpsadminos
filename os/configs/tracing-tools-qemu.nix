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
  kernelVersionEnv = builtins.getEnv "VPSADMINOS_TRACING_KERNEL_VERSION";

  requestedKernelVersion =
    if kernelVersionEnv == "" then kernelPackages.defaultVersion else kernelVersionEnv;
  snapshotMakefile =
    if linuxSnapshot == "" then
      [ ]
    else
      lib.splitString "\n" (builtins.readFile ((/. + linuxSnapshot) + "/Makefile"));
  snapshotVariable =
    name:
    let
      line = lib.findFirst (value: lib.hasPrefix "${name} =" value) null snapshotMakefile;
    in
    if line == null then
      throw "Linux snapshot Makefile does not define ${name}"
    else
      lib.removePrefix " " (lib.removePrefix "${name} =" line);
  snapshotVersion = "${snapshotVariable "VERSION"}.${snapshotVariable "PATCHLEVEL"}.${snapshotVariable "SUBLEVEL"}${snapshotVariable "EXTRAVERSION"}";
  kernelVersion =
    if linuxSnapshot == "" then
      requestedKernelVersion
    else if builtins.hasAttr snapshotVersion kernelPackages.kernels then
      snapshotVersion
    else
      throw "Linux snapshot ${snapshotVersion} has no exact catalogue build environment";
  kernelBuild = kernelPackages.getKernelBuild {
    inherit kernelVersion;
    inherit (config.boot) kernelBuildRevision;
  };
  kernelPkgs = kernelBuild.pkgs;
  kernelDef = kernelBuild.definition;

  structuredExtraConfig =
    if builtins.hasAttr "structuredExtraConfig" kernelDef then kernelDef.structuredExtraConfig else { };
  kernelFeatures = if builtins.hasAttr "features" kernelDef then kernelDef.features else { };

  localKernel =
    if linuxSnapshot == "" then
      null
    else
      kernelPkgs.callPackage ../packages/linux/generic.nix (rec {
        inherit kernelBuild;
        version = kernelVersion;
        modDirVersion = lib.concatStringsSep "." (lib.take 3 (lib.splitString "." "${version}.0"));
        extraMeta.branch = lib.concatStringsSep "." (lib.take 2 (lib.splitString "." version));
        src = /. + linuxSnapshot;
        kernelPatches = [ kernelPkgs.kernelPatches.bridge_stp_helper ] ++ (kernelDef.kernelPatches or [ ]);
        postConfigPatches = kernelDef.postConfigPatches or [ ];
        inherit structuredExtraConfig;
        features = kernelFeatures;
        enableBuildId = (kernelFeatures.livepatch or null) != null;
        zfsBuiltinPkg = null;
      });
in
{
  imports = [ ./local-dev-qemu.nix ];

  boot.kernelVersion = lib.mkIf (localKernelStage == "") (lib.mkForce kernelVersion);
  boot.kernelPackage = lib.mkIf (localKernelStage == "" && localKernel != null) (
    lib.mkForce localKernel
  );
  boot.zfsBuiltin = lib.mkIf (localKernel != null) (lib.mkForce false);
}
