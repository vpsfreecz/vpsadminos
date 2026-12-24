# Native evaluation only. Supply current OS pkgs; acquire all declared build pins first.
{ nixpkgsSource }:
let
  osPkgs = import nixpkgsSource {
    system = "x86_64-linux";
    config = { };
    overlays = [ ];
  };
  inherit (osPkgs) lib;
  otherOsPkgs = osPkgs.extend (
    _: prev: {
      util-linux = prev.util-linux.override { systemdSupport = false; };
    }
  );
  config.system.vpsadminos = {
    zfsDebug = false;
    enableUnstable = false;
  };
  packages = pkgs: import ../os/packages/linux/packages.nix { inherit config lib pkgs; };
  api = packages osPkgs;
  other = packages otherOsPkgs;
  versions = builtins.attrNames api.kernels;
  stableVersion = api.defaultVersion;
  otherVersion = builtins.head (builtins.filter (version: version != stableVersion) versions);
  missingRevision =
    1 + lib.foldl' lib.max 0 (map lib.toInt (builtins.attrNames api.kernels.${stableVersion}.builds));
  expectedPin = version: api.kernels.${version}.builds."1".nixpkgs;
  inspect =
    generator: version:
    let
      selection = {
        kernelVersion = version;
        kernelBuildRevision = 1;
      };
      binding = generator.getKernelBuild selection;
      declaredSource =
        (
          if version == "6.12.48" then
            import ../os/packages/linux/recipes/historical-9e13/environment.nix (expectedPin version)
          else
            import ../os/packages/linux/nixpkgs.nix (expectedPin version)
        ).source;
      kernel = generator.genKernelPackage selection;
      zfs = generator.genZfsBuiltinPackage kernel;
      builtin = generator.genKernelPackageWithZfsBuiltin (selection // { zfsBuiltinPkg = zfs; });
      external = (binding.pkgs.linuxPackagesFor kernel).extend (
        _: super: {
          zfs =
            (super.callPackage ../os/packages/zfs {
              inherit kernel;
              configFile = "kernel";
              inherit (binding.definition.zfs) rev sha256;
            }).zfsStable
              { extraPatches = binding.definition.zfs.patches or [ ]; };
        }
      );
    in
    assert binding.revision == 1 && binding.kernelVersion == version;
    assert binding.definition.nixpkgs == expectedPin version;
    assert toString binding.nixpkgsSource == toString declaredSource;
    assert toString binding.pkgs.path == toString declaredSource;
    assert binding.pkgs.stdenv.cc.drvPath == kernel.stdenv.cc.drvPath;
    assert kernel.kernelBuild.definition == binding.definition;
    assert builtin.kernelBuild.definition == binding.definition;
    assert
      binding.definition.recipe != "git-tar"
      || (
        let
          expected = import ../os/packages/linux/recipes/git-tar/source.nix {
            inherit (binding) pkgs;
            inherit (binding.definition) rev sha256;
          };
        in
        kernel.src.drvPath == expected.drvPath
        && builtin.src.drvPath == expected.drvPath
        && builtins.elem ../os/packages/linux/recipes/git-tar/source.nix binding.recipeSources
      );
    assert
      if version == "6.12.48" then
        !(builtin.features.zfsBuiltin or false) && builtin.config.CONFIG_ZFS == "m"
      else if binding.definition.recipe == "v1" then
        builtin.features.zfsBuiltin
      else
        true;
    assert kernel.modDirVersion == version && builtin.modDirVersion == version;
    assert builtins.elem binding.pkgs.buildPackages.stdenv.cc kernel.depsBuildBuild;
    assert builtins.elem binding.pkgs.buildPackages.stdenv.cc kernel.configfile.depsBuildBuild;
    assert toString zfs.src == toString external.zfs.src;
    {
      inherit kernel builtin zfs;
      external = external.zfs;
      identities = {
        kernel = kernel.drvPath;
        config = kernel.configfile.drvPath;
        builtin = builtin.drvPath;
        builtinConfig = builtin.configfile.drvPath;
        zfs = zfs.drvPath;
        externalZfs = external.zfs.drvPath;
      };
    };
  primary = lib.genAttrs versions (inspect api);
  changedOs = lib.genAttrs versions (inspect other);
  refused = value: !(builtins.tryEval (builtins.deepSeq value true)).success;
  # Exercise the actual module with a small option envelope and genuine pkgs.
  moduleConfig =
    pkgs: extra:
    (lib.evalModules {
      specialArgs = { inherit pkgs; };
      modules = [
        ../os/modules/config/kernel.nix
        ({ lib, ... }: {
          options = {
            system.vpsadminos = lib.mkOption {
              type = lib.types.raw;
              default = config.system.vpsadminos;
            };
            system.activationScripts = lib.mkOption {
              type = lib.types.raw;
              default = { };
            };
            system.extraDependencies = lib.mkOption {
              type = lib.types.listOf lib.types.package;
              default = [ ];
            };
            boot.kernelPackages = lib.mkOption { type = lib.types.raw; };
            boot.kernelModules = lib.mkOption { type = lib.types.listOf lib.types.str; };
            boot.kernelParams = lib.mkOption { type = lib.types.listOf lib.types.str; };
            boot.extraModprobeConfig = lib.mkOption { type = lib.types.lines; };
            boot.initrd.kernelModules = lib.mkOption { type = lib.types.listOf lib.types.str; };
            boot.kernel.sysctl = lib.mkOption { type = lib.types.raw; };
          };
        })
        extra
      ];
    }).config;
  standard = moduleConfig osPkgs { boot.zfsBuiltin = false; };
  builtinSystem = moduleConfig osPkgs { boot.zfsBuiltin = true; };
  changedOsBuiltinSystem = moduleConfig otherOsPkgs { boot.zfsBuiltin = true; };
  # Preserve the finite historical projection for comparison with the frozen
  # original constructor receipt. This evaluates no build outputs.
  historical = primary."6.12.48";
  historicalBinding = historical.kernel.kernelBuild;
  originalPkgs = import historicalBinding.nixpkgsSource {
    system = "x86_64-linux";
    config = { };
    overlays = import (historicalBinding.recipeSource + "/os/overlays");
  };
  projection = kernel: {
    drv = kernel.drvPath;
    out = kernel.outPath;
    dev = kernel.dev.outPath;
    sourceDrv = kernel.src.drvPath;
    source = kernel.src.outPath;
    configDrv = kernel.configfile.drvPath;
    config = kernel.configfile.outPath;
    configRequest = builtins.hashString "sha256" kernel.configfile.kernelConfig;
    compiler = kernel.stdenv.cc.drvPath;
    bintools = kernel.stdenv.cc.bintools.drvPath;
    hardeningDisable = kernel.hardeningDisable;
    makeFlags = kernel.makeFlags;
    nativeBuildInputs = map (p: p.drvPath) kernel.nativeBuildInputs;
    depsBuildBuild = map (p: p.drvPath) kernel.depsBuildBuild;
  };
  historicalSystem = moduleConfig osPkgs { boot.kernelVersion = "6.12.48"; };
  historicalChecks =
    assert historicalBinding.definition.nixpkgs == expectedPin "6.12.48";
    assert historical.kernel.kernelBuild.pkgs.util-linux.drvPath == originalPkgs.util-linux.drvPath;
    assert historical.kernel.kernelBuild.pkgs.util-linux.outPath == originalPkgs.util-linux.outPath;
    assert historical.kernel.kernelBuild.preserveTargetSymvers;
    assert historical.builtin.configfile.kernelConfig == historical.kernel.configfile.kernelConfig;
    assert historical.builtin.config.CONFIG_ZFS == "m";
    assert !(historical.builtin.features.zfsBuiltin or false);
    assert historicalSystem.boot.kernelPackage.drvPath == historical.builtin.drvPath;
    assert
      map toString historicalSystem.system.extraDependencies == [ (toString originalPkgs.util-linux) ];
    assert refused ((historical.kernel.override { extraConfig = "CONFIG_SMP=n"; }).config);
    assert (historical.kernel.override { randstructSeed = ""; }).drvPath == historical.kernel.drvPath;
    assert
      (historical.builtin.override { features = historical.builtin.features; }).drvPath
      == historical.builtin.drvPath;
    assert refused (
      (historical.builtin.override {
        features = historical.builtin.features // {
          preempt_rt = true;
        };
      }).config
    );
    assert refused ((historical.kernel.override { randstructSeed = "unsupported"; }).config);
    assert refused ((historical.kernel.override { features.preempt_rt = true; }).config);
    assert refused ((historical.kernel.override { defconfig = "allnoconfig"; }).config);
    assert refused ((historical.kernel.override { structuredExtraConfig.SMP = lib.kernel.no; }).config);
    {
      plain = projection historical.kernel;
      integrated = projection historical.builtin;
      zfs = {
        drv = historical.zfs.drvPath;
        out = historical.zfs.outPath;
        source = historical.zfs.src.outPath;
        sourceDrv = historical.zfs.src.drvPath;
      };
      helper = {
        drv = originalPkgs.util-linux.drvPath;
        out = originalPkgs.util-linux.outPath;
      };
      configMetadata = builtins.removeAttrs historical.builtin.config [
        "isSet"
        "getValue"
        "isYes"
        "isNo"
        "isModule"
        "isEnabled"
        "isDisabled"
      ];
      recipeSource = toString historicalBinding.recipeSource;
      nixpkgsSource = toString historicalBinding.nixpkgsSource;
      compiler = historicalBinding.pkgs.stdenv.cc.drvPath;
      hostCompiler = historicalBinding.pkgs.buildPackages.stdenv.cc.drvPath;
      pahole = historicalBinding.pkgs.pahole.drvPath;
    };
  checks =
    assert (api.genKernelPackage stableVersion).drvPath == primary.${stableVersion}.kernel.drvPath;
    assert refused (
      api.getKernelBuild {
        kernelVersion = stableVersion;
        kernelBuildRevision = 0;
      }
    );
    assert refused (
      api.getKernelBuild {
        kernelVersion = stableVersion;
        kernelBuildRevision = missingRevision;
      }
    );
    assert refused (api.getKernelBuild "0.0.0");
    assert refused (
      api.getKernelBuild {
        kernelVersion = stableVersion;
        extra = true;
      }
    );
    assert refused ((moduleConfig osPkgs { boot.kernelPackage = osPkgs.hello; }).boot.kernelBuild);
    assert refused (
      (moduleConfig osPkgs {
        boot.kernelPackage = api.genKernelPackage otherVersion;
      }).boot.kernelBuild
    );
    assert standard.boot.kernelBuild.revision == 1 && builtinSystem.boot.kernelBuild.revision == 1;
    assert standard.boot.kernelPackage.drvPath == primary.${stableVersion}.kernel.drvPath;
    assert standard.boot.kernelPackages.zfs.drvPath == primary.${stableVersion}.external.drvPath;
    assert builtinSystem.boot.kernelPackage.drvPath == primary.${stableVersion}.builtin.drvPath;
    assert standard.system.extraDependencies == [ ];
    assert
      map toString builtinSystem.system.extraDependencies == [
        (toString builtinSystem.boot.kernelBuild.pkgs.util-linux)
      ];
    assert
      toString otherOsPkgs.util-linux != toString changedOsBuiltinSystem.boot.kernelBuild.pkgs.util-linux;
    assert
      map toString changedOsBuiltinSystem.system.extraDependencies
      == map toString builtinSystem.system.extraDependencies;
    assert
      changedOsBuiltinSystem.boot.kernelPackage.drvPath == builtinSystem.boot.kernelPackage.drvPath;
    assert lib.all (version: primary.${version}.identities == changedOs.${version}.identities) versions;
    {
      inherit versions stableVersion;
      pin = (api.getKernelBuild stableVersion).definition.nixpkgs;
      identities = lib.mapAttrs (_: value: value.identities) primary;
      osUpdatePreservesBuilds = true;
      moduleBinding = standard.boot.kernelBuild.revision;
      builtinRuntimeDependencies = map toString builtinSystem.system.extraDependencies;
      compiler = (api.getKernelBuild stableVersion).pkgs.stdenv.cc.drvPath;
      formatter = osPkgs.nixfmt.outPath;
    };
in
{
  inherit checks historicalChecks;
  gitTarSourceChecks =
    let
      rev = "0123456789abcdef0123456789abcdef01234567";
      sha256 = lib.fakeHash;
      args = { inherit pkgs rev sha256; };
      source = import ../os/packages/linux/recipes/git-tar/source.nix args;
      pkgs = osPkgs // {
        fetchgit =
          options:
          assert
            options == {
              name = "source";
              url = "https://github.com/vpsfreecz/linux.git";
              inherit rev;
              hash = sha256;
              fetchSubmodules = false;
              fetchLFS = false;
              leaveDotGit = false;
            };
          osPkgs.writeTextDir "tracked" "fixture";
      };
    in
    assert source.name == "linux-${rev}.tar.gz";
    assert source.sourceTree.drvPath == (osPkgs.writeTextDir "tracked" "fixture").drvPath;
    assert (source.outputHash or null) == null;
    assert !(source.preferLocalBuild or false) && (source.allowSubstitutes or true);
    assert
      !(builtins.tryEval (
        (import ../os/packages/linux/recipes/git-tar/source.nix (args // { rev = "refs/heads/main"; }))
        .drvPath
      )).success;
    true;
  # Inspect this finite plan only; never realize it in the source/eval gate.
  plan = [
    primary.${stableVersion}.kernel
    primary.${stableVersion}.kernel.configfile
    primary.${stableVersion}.builtin
    primary.${stableVersion}.external
  ];
}
// lib.foldl' (
  result: version:
  let
    path = ../tests/kernel-specific + "/${version}/kernel-builds.nix";
  in
  result
  // lib.optionalAttrs (builtins.pathExists path) (
    import path {
      inherit
        primary
        moduleConfig
        osPkgs
        otherOsPkgs
        api
        ;
    }
  )
) { } (builtins.attrNames (import ../tests/kernel-specific { inherit lib; }))
