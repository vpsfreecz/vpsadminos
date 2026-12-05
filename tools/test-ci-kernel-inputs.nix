# Native evaluation only: inspect actual selected cache roots without building.
{ flake }:
let
  system = "x86_64-linux";
  pkgs = flake.inputs.nixpkgs.legacyPackages.${system};
  inherit (pkgs) lib;
  packages = flake.packages.${system};
  identity = package: {
    drv = package.drvPath;
    out = toString package;
  };
  # Same owning kernel/service modules and small option envelope as the existing
  # core/consumer fixtures. No second full OS is needed for expected roles.
  selectedConfig =
    selection:
    (lib.evalModules {
      specialArgs = {
        inherit pkgs;
        utils = { };
      };
      modules = [
        ../os/modules/config/kernel.nix
        ../os/modules/services/livepatches/default.nix
        ({ lib, ... }: {
          options = {
            system.vpsadminos = lib.mkOption {
              type = lib.types.raw;
              default = {
                zfsDebug = false;
                enableUnstable = false;
                revision = "cache-input-test";
              };
            };
            system.activationScripts = lib.mkOption {
              type = lib.types.attrsOf lib.types.unspecified;
              default = { };
            };
            system.build = lib.mkOption {
              type = lib.types.attrsOf lib.types.unspecified;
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
            boot.postBootCommands = lib.mkOption {
              type = lib.types.lines;
              default = "";
            };
            boot.initrd.kernelModules = lib.mkOption { type = lib.types.listOf lib.types.str; };
            boot.kernel.sysctl = lib.mkOption { type = lib.types.raw; };
            environment.etc = lib.mkOption {
              type = lib.types.attrsOf lib.types.unspecified;
              default = { };
            };
            environment.systemPackages = lib.mkOption {
              type = lib.types.listOf lib.types.package;
              default = [ ];
            };
            runit.services = lib.mkOption {
              type = lib.types.attrsOf lib.types.unspecified;
              default = { };
            };
            assertions = lib.mkOption {
              type = lib.types.listOf lib.types.raw;
              default = [ ];
            };
          };
        })
        {
          boot = selection;
          services.live-patches.enable = false;
        }
      ];
    }).config;
  livepatchSystem =
    version:
    flake.lib.vpsadminosSystem {
      inherit system;
      modules = [
        ../os/configs/qemu.nix
        ../tests/configs/vpsadminos/livepatch.nix
        { boot.kernelVersion = version; }
      ];
    };
  catalog = import ../os/livepatches/batches { inherit lib; };
  projectProducer =
    producer:
    let
      batch = producer.batch;
    in
    {
      producer = identity producer;
      inherit (batch)
        release
        moduleName
        inputDigest
        producerDigest
        ;
      manifestSha256 = builtins.hashString "sha256" (builtins.toJSON batch.manifest);
      generatedHeaderSha256 = builtins.hashString "sha256" batch.build.generatedHeader;
      frameworkSha256 = batch.build.framework.sha256;
      targetId = batch.kernelTarget.id;
      lineage = { inherit (batch.lineage) depth predecessorBatch ancestors; };
    };
in
{
  selected =
    selection:
    let
      config = selectedConfig selection;
      kernel = config.boot.kernelPackage;
      plain = config.boot.kernelForBuiltinsConfig;
      binding = config.boot.kernelBuild;
      name =
        "ci-toplevel-kernel-"
        + lib.replaceStrings [ "." "-" ] [ "_" "_" ] selection.kernelVersion
        + "-r${toString selection.kernelBuildRevision}"
        + lib.optionalString (!selection.zfsBuiltin) "-external-zfs";
      actual = packages.${name};
      commands = actual.buildCommand;
      context = builtins.getContext commands;
      extraDependencies = toString (actual.drvAttrs.extraDependencies or [ ]);
      extraDependencyContext = builtins.getContext extraDependencies;
      roles = {
        kernelOut = kernel;
        kernelDev = kernel.dev;
        plainOut = plain;
        plainDev = plain.dev;
        kernelConfig = kernel.configfile;
        plainConfig = plain.configfile;
        source = kernel.src;
        zfs = if selection.zfsBuiltin then config.boot.zfsBuiltinPkg else config.boot.kernelPackages.zfs;
        compiler = binding.pkgs.stdenv.cc;
        binutils = binding.pkgs.stdenv.cc.bintools;
        nixpkgsSource = "${binding.nixpkgsSource}";
      }
      // lib.optionalAttrs (binding ? recipeSource) { recipe = "${binding.recipeSource}"; };
      retained =
        value:
        builtins.replaceStrings [ (toString value) ] [ "" ] commands != commands
        && lib.all (
          drv:
          context ? ${drv}
          && lib.all (output: builtins.elem output (context.${drv}.outputs or [ ])) (
            (builtins.getContext (toString value)).${drv}.outputs or [ ]
          )
        ) (builtins.attrNames (builtins.getContext (toString value)));
    in
    assert lib.all retained (builtins.attrValues roles);
    assert !config.services.live-patches.enable;
    assert config.environment.etc."livepatch-store-path".text == "";
    assert
      !(config.system.build ? livePatchModules)
      && !(config.system.build ? livePatchManagerConfig)
      && !(config.system.build ? livePatchManager);
    assert !(config.environment.etc ? "vpsadminos/livepatch-monitor.json");
    assert lib.hasInfix ''cp "$extraDependenciesPath" "$out/extra-dependencies"'' commands;
    {
      inherit
        name
        selection
        context
        commands
        extraDependencies
        extraDependencyContext
        ;
      roles = builtins.mapAttrs (
        _: value: if lib.isDerivation value then identity value else { out = toString value; }
      ) roles;
      disabledService = {
        storePath = "";
        modules = false;
        manager = false;
        monitor = false;
      };
      registeredLivepatch = lib.any (unit: unit.batch.kernelVersion == selection.kernelVersion) catalog;
    };
  identities =
    let
      producer48 = packages.livepatch-release-6_12_48_1;
    in
    {
      historical48 = {
        producer = identity producer48;
        inherit (producer48) manifest targetIdentity;
      };
    }
    // lib.foldl' (
      result: version:
      let
        path = ../tests/kernel-specific + "/${version}/ci-kernel-inputs.nix";
      in
      result
      // lib.optionalAttrs (builtins.pathExists path) (
        import path {
          inherit
            packages
            lib
            projectProducer
            livepatchSystem
            ;
        }
      )
    ) { } (builtins.attrNames (import ../tests/kernel-specific { inherit lib; }))
    // {
      producerOutputs = map (
        unit:
        identity packages.${"livepatch-release-" + lib.replaceStrings [ "." ] [ "_" ] unit.batch.release}
      ) catalog;
    };
}
