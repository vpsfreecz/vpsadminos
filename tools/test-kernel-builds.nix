# Native evaluation only. Acquire the declared immutable tree before running.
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
  inspect =
    generator: version:
    let
      selection = {
        kernelVersion = version;
        kernelBuildRevision = 1;
      };
      binding = generator.getKernelBuild selection;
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
    assert toString binding.nixpkgsSource == toString nixpkgsSource;
    assert toString binding.pkgs.path == toString nixpkgsSource;
    assert binding.pkgs.stdenv.cc.drvPath == kernel.stdenv.cc.drvPath;
    assert kernel.kernelBuild.definition == binding.definition;
    assert builtin.kernelBuild.definition == binding.definition;
    assert builtin.features.zfsBuiltin;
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
    extra:
    (lib.evalModules {
      specialArgs.pkgs = osPkgs;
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
  standard = moduleConfig { boot.zfsBuiltin = false; };
  builtinSystem = moduleConfig { boot.zfsBuiltin = true; };
  checks =
    assert (api.genKernelPackage "6.12.120").drvPath == primary."6.12.120".kernel.drvPath;
    assert refused (
      api.getKernelBuild {
        kernelVersion = "6.12.120";
        kernelBuildRevision = 0;
      }
    );
    assert refused (
      api.getKernelBuild {
        kernelVersion = "6.12.120";
        kernelBuildRevision = 2;
      }
    );
    assert refused (api.getKernelBuild "0.0.0");
    assert refused (
      api.getKernelBuild {
        kernelVersion = "6.12.120";
        extra = true;
      }
    );
    assert refused ((moduleConfig { boot.kernelPackage = osPkgs.hello; }).boot.kernelBuild);
    assert refused (
      (moduleConfig {
        boot.kernelPackage = api.genKernelPackage "6.12.113";
      }).boot.kernelBuild
    );
    assert standard.boot.kernelBuild.revision == 1 && builtinSystem.boot.kernelBuild.revision == 1;
    assert standard.boot.kernelPackage.drvPath == primary."6.12.120".kernel.drvPath;
    assert standard.boot.kernelPackages.zfs.drvPath == primary."6.12.120".external.drvPath;
    assert builtinSystem.boot.kernelPackage.drvPath == primary."6.12.120".builtin.drvPath;
    assert lib.all (version: primary.${version}.identities == changedOs.${version}.identities) versions;
    {
      inherit versions;
      pin = (api.getKernelBuild "6.12.120").definition.nixpkgs;
      identities = lib.mapAttrs (_: value: value.identities) primary;
      osUpdatePreservesBuilds = true;
      moduleBinding = standard.boot.kernelBuild.revision;
      compiler = (api.getKernelBuild "6.12.120").pkgs.stdenv.cc.drvPath;
      formatter = osPkgs.nixfmt.outPath;
    };
in
{
  inherit checks;
  # Inspect this finite plan only; never realize it in the source/eval gate.
  plan = [
    primary."6.12.113".kernel
    primary."6.12.113".kernel.configfile
    primary."6.12.113".builtin
    primary."6.12.113".external
  ];
}
