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
  kernelVersionEnv = builtins.getEnv "VPSADMINOS_PROXY_EXEC_KERNEL_VERSION";
  linuxSource = /. + linuxSnapshot;
  linuxMakefile =
    if linuxSnapshot == "" then
      [ ]
    else
      lib.splitString "\n" (builtins.readFile (linuxSource + "/Makefile"));
  linuxMakeVariable =
    name:
    let
      line = lib.findFirst (line: lib.hasPrefix "${name} =" line) null linuxMakefile;
    in
    if line == null then
      throw "Linux snapshot Makefile does not define ${name}"
    else
      lib.removePrefix " " (lib.removePrefix "${name} =" line);
  snapshotKernelVersion =
    if linuxSnapshot == "" then
      null
    else
      "${linuxMakeVariable "VERSION"}.${linuxMakeVariable "PATCHLEVEL"}.${linuxMakeVariable "SUBLEVEL"}${linuxMakeVariable "EXTRAVERSION"}";

  requestedKernelVersion =
    if kernelVersionEnv == "" then kernelPackages.defaultVersion else kernelVersionEnv;
  kernelVersion =
    if snapshotKernelVersion == null then
      requestedKernelVersion
    else if builtins.hasAttr snapshotKernelVersion kernelPackages.kernels then
      snapshotKernelVersion
    else
      throw "Linux snapshot ${snapshotKernelVersion} has no maintained kernel configuration";
  kernelBuild = kernelPackages.getKernelBuild {
    inherit kernelVersion;
    inherit (config.boot) kernelBuildRevision;
  };
  kernelPkgs = kernelBuild.pkgs;
  kernelDef = kernelBuild.definition;

  baseStructuredExtraConfig =
    if builtins.hasAttr "structuredExtraConfig" kernelDef then kernelDef.structuredExtraConfig else { };

  proxyStructuredExtraConfig =
    baseStructuredExtraConfig
    // (with lib.kernel; {
      PSI = lib.mkForce no;
      SCHED_CLASS_EXT = lib.mkForce no;
      SCHED_PROXY_EXEC = yes;
      LOCK_TORTURE_TEST = lib.mkForce module;
    });

  kernelFeatures = if builtins.hasAttr "features" kernelDef then kernelDef.features else { };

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
        structuredExtraConfig = proxyStructuredExtraConfig;
        features = kernelFeatures;
        enableBuildId = (kernelFeatures.livepatch or null) != null;
        zfsBuiltinPkg = null;
      });

  pinnedKernel = kernelPkgs.callPackage ../packages/linux {
    inherit kernelBuild;
    inherit kernelVersion;
    url = "https://github.com/vpsfreecz/linux/archive/${kernelDef.rev}.tar.gz";
    sha256 = kernelDef.sha256;
    structuredExtraConfig = proxyStructuredExtraConfig;
    features = kernelFeatures;
    kernelPatches = kernelDef.kernelPatches or [ ];
    postConfigPatches = kernelDef.postConfigPatches or [ ];
  };

  selectedKernel = if localKernel != null then localKernel else pinnedKernel;
in
{
  imports = [ ./local-dev-qemu.nix ];

  boot.kernelVersion = lib.mkIf (localKernelStage == "") (lib.mkForce selectedKernel.version);
  boot.kernelPackage = lib.mkIf (localKernelStage == "") (lib.mkForce selectedKernel);
  boot.zfsBuiltin = lib.mkForce false;

  boot.qemu.memory = lib.mkForce 3072;
  boot.qemu.cpus = lib.mkForce 4;
  boot.qemu.cpu.cores = lib.mkForce 4;
  boot.qemu.cpu.threads = lib.mkForce 1;
  boot.qemu.cpu.sockets = lib.mkForce 1;
}
