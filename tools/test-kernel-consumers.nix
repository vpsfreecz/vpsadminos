# Native evaluation only: use A's already acquired exact pin, never realize.
{ nixpkgsSource }:
let
  basePkgs = import nixpkgsSource {
    system = "x86_64-linux";
    config = { };
    overlays = [ ];
  };
  inherit (basePkgs) lib;
  # Match rendered commands literally; regex patterns cannot carry store context.
  hasLiteral = needle: text: builtins.replaceStrings [ needle ] [ "" ] text != text;
  # mkDerivation selects development outputs for dependencies. Compare both
  # that output and its derivation instead of entire multi-output attrsets.
  inputIdentity = input: {
    path = toString input;
    inherit (input) drvPath;
  };
  expectedInputs = inputs: map (input: inputIdentity (lib.getDev input)) inputs;
  # JSON parsing is an audit view only; the actual derivations retain context.
  auditJSON = text: builtins.fromJSON (builtins.unsafeDiscardStringContext text);
  # A genuine current-runtime variation makes the libbpf split observable even
  # when the bootstrap kernel pin and current OS pin initially happen to match.
  pkgs = basePkgs.extend (
    _: prev: {
      libbpf = prev.libbpf.overrideAttrs (old: {
        pname = "${old.pname}-consumer-runtime";
      });
    }
  );
  system =
    version: builtin: extra:
    (lib.evalModules {
      specialArgs = {
        inherit pkgs;
        utils = { };
      };
      modules = [
        ../os/modules/config/kernel.nix
        ../os/modules/services/livepatches/default.nix
        ../os/modules/services/ebpf-livepatch/default.nix
        ({ lib, ... }: {
          options = {
            system.vpsadminos = lib.mkOption {
              type = lib.types.raw;
              default = {
                zfsDebug = false;
                enableUnstable = false;
                revision = "consumer-test";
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
          config = {
            boot.kernelVersion = version;
            boot.zfsBuiltin = builtin;
            services.live-patches = {
              enable = true;
              loadOnBoot = false;
              loadOnSwitch = false;
            };
            services.ebpf-livepatch = {
              enable = true;
              autoLoad = false;
              programs.override_uname = { };
            };
          };
        })
        extra
      ];
    }).config;
  external = system "6.12.113" false { };
  builtin = system "6.12.113" true { };
  api = import ../os/packages/linux/packages.nix {
    inherit lib pkgs;
    config.system.vpsadminos = {
      zfsDebug = false;
      enableUnstable = false;
    };
  };
  refused = value: !(builtins.tryEval (builtins.deepSeq value true)).success;
  serviceSource = builtins.readFile ../os/modules/services/livepatches/default.nix;
  flakeSource = builtins.readFile ../nix/flake/outputs.nix;
  inspect =
    config:
    let
      binding = config.boot.kernelBuild;
      kernel = config.boot.kernelPackage;
      kernelPkgs = binding.pkgs;
      kpatch = kernelPkgs.callPackage ../os/packages/kpatch-build { };
      livepatchLib = import ../os/livepatches/lib.nix { inherit lib; };
      zfsBuiltinPkg = if config.boot.zfsBuiltin then config.boot.zfsBuiltinPkg else null;
      configured = livepatchLib.mkConfiguredTarget {
        inherit kernel zfsBuiltinPkg;
        kernelVersion = binding.kernelVersion;
        toolchain = kernel.stdenv.cc;
      };
      catalog = builtins.filter (unit: unit.batch.kernelVersion == binding.kernelVersion) (
        import ../os/livepatches/batches { inherit lib; }
      );
      normalized = livepatchLib.normalizeCatalog {
        inherit catalog;
        builder = {
          kpatchBuild = toString kpatch;
          kpatchRevision = kpatch.src.rev;
        };
        target = configured.kernelTarget;
      };
      batch = (builtins.head normalized).batch;
      published = import ../os/livepatches/batches/6.12.113/1/compatibility.nix;
      managerConfig = auditJSON config.system.build.livePatchManagerConfig.text;
      monitor = auditJSON config.environment.etc."vpsadminos/livepatch-monitor.json".text;
      producer = (kernelPkgs.callPackage ../os/packages/livepatch-module { }) {
        inherit batch;
        kpatchBuild = kpatch;
        targetBuild = configured.targetBuild;
      };
      ebpf = pkgs.callPackage ../os/packages/ebpf-livepatch {
        inherit kernel;
        kernelBuildPkgs = kernelPkgs;
        programs = {
          override_uname.linkFields = [
            "uname_fentry"
            "uname_fexit"
          ];
        };
      };
    in
    assert binding.revision == 1;
    assert toString kernelPkgs.path == toString nixpkgsSource;
    assert producer.drvPath == config.system.build.livePatchModules.${batch.release}.drvPath;
    assert producer.stdenv.drvPath == kernelPkgs.stdenv.drvPath;
    assert
      map inputIdentity producer.depsBuildBuild == expectedInputs [ kernelPkgs.buildPackages.stdenv.cc ];
    assert builtins.elem (inputIdentity (lib.getDev kernelPkgs.binutils)) (
      map inputIdentity producer.nativeBuildInputs
    );
    assert hasLiteral "export CC=${kernelPkgs.stdenv.cc}/bin/" producer.buildPhase;
    assert hasLiteral "HOSTCC=${kernelPkgs.buildPackages.stdenv.cc}/bin/" producer.buildPhase;
    assert hasLiteral "GCC=\"${kernelPkgs.stdenv.cc}/bin/" kpatch.postPatch;
    assert hasLiteral "HOSTLD=${kernelPkgs.buildPackages.stdenv.cc.bintools}/bin/" kpatch.postPatch;
    assert builtins.length kpatch.patches == 6;
    assert map inputIdentity ebpf.vmlinux_h.nativeBuildInputs == expectedInputs [ kernelPkgs.bpftools ];
    assert
      map inputIdentity ebpf.bpfObjs.override_uname.nativeBuildInputs
      == expectedInputs [ kernelPkgs.clang ];
    assert hasLiteral "-I${lib.getDev kernelPkgs.libbpf}/include"
      ebpf.bpfObjs.override_uname.buildPhase;
    assert
      map inputIdentity ebpf.loader.buildInputs == expectedInputs [
        pkgs.libbpf
        pkgs.elfutils
        pkgs.zlib
      ];
    assert toString pkgs.libbpf != toString kernelPkgs.libbpf;
    assert hasLiteral "-I${lib.getDev pkgs.libbpf}/include" ebpf.loader.buildPhase;
    assert ebpf.loader.stdenv.drvPath == pkgs.stdenv.drvPath;
    assert lib.any (package: package.drvPath == ebpf.loader.drvPath) config.environment.systemPackages;
    assert lib.all (entry: entry.assertion) config.assertions;
    assert config.boot.zfsUserPackage.stdenv.drvPath == pkgs.stdenv.drvPath;
    assert lib.all (entry: entry.canonical.targetId != configured.kernelTarget.id) published.variants;
    assert lib.all (unit: unit.compatibility == [ ]) normalized;
    assert lib.all (entry: builtins.length entry.variants == 1) managerConfig.batches;
    assert (builtins.head (builtins.head managerConfig.batches).variants).name == batch.moduleName;
    assert !(monitor ? acceptedBoots);
    assert
      toString config.boot.zfsUserPackage.src == toString (
        if config.boot.zfsBuiltin then config.boot.zfsBuiltinPkg.src else config.boot.kernelPackages.zfs.src
      );
    {
      revision = binding.revision;
      pin = binding.definition.nixpkgs;
      kernel = kernel.drvPath;
      config = kernel.configfile.drvPath;
      producer = producer.drvPath;
      kpatch = kpatch.drvPath;
      compiler = kernelPkgs.stdenv.cc.drvPath;
      hostCompiler = kernelPkgs.buildPackages.stdenv.cc.drvPath;
      binutils = kernelPkgs.binutils.drvPath;
      btf = ebpf.vmlinux_h.drvPath;
      bpf = ebpf.bpfObjs.override_uname.drvPath;
      loader = ebpf.loader.drvPath;
      buildLibbpf = kernelPkgs.libbpf.drvPath;
      runtimeLibbpf = pkgs.libbpf.drvPath;
      zfsKernel =
        (if config.boot.zfsBuiltin then config.boot.zfsBuiltinPkg else config.boot.kernelPackages.zfs)
        .drvPath;
      zfsUser = config.boot.zfsUserPackage.drvPath;
      runtimeManager = config.system.build.livePatchManager.drvPath;
      runtimeConfig = config.system.build.livePatchManagerConfig.text;
      targetId = configured.kernelTarget.id;
      recordedTargetIds = map (entry: entry.canonical.targetId) published.variants;
      # Check the rendered command against the exact upstream text separately.
      # This does not realize the source or apply the six package patches.
      kpatchPostPatch = kpatch.postPatch;
    };
in
{
  checks = {
    external = inspect external;
    builtin = inspect builtin;
    # No scalar owner currently remains in the catalogue. Keep this dormant
    # branch bound in source; it gets no fabricated payload or execution claim.
    scalarSourceBound =
      assert lib.all (part: lib.hasInfix part serviceSource) [
        "patches = kernelPkgs.callPackage buildLivePatch"
        "depsBuildBuild = [ kernelPkgs.buildPackages.stdenv.cc ];"
        "export CC=\${kernelPkgs.stdenv.cc}/bin/"
        "export HOSTCC=\${kernelPkgs.buildPackages.stdenv.cc}/bin/"
        "export LD=\${kernelPkgs.stdenv.cc.bintools}/bin/"
      ];
      true;
    flakeContextSource =
      assert lib.hasInfix "kernelBuild = livepatchSystem.config.boot.kernelBuild;" flakeSource;
      assert lib.hasInfix
        ''kpatchBuild = kernelBuild.pkgs.callPackage (root + "/os/packages/kpatch-build") { };''
        flakeSource;
      true;
    unsupportedRevision =
      assert refused (
        api.getKernelBuild {
          kernelVersion = "6.12.113";
          kernelBuildRevision = 0;
        }
      );
      true;
    unavailableRevision =
      assert refused (
        api.getKernelBuild {
          kernelVersion = "6.12.113";
          kernelBuildRevision = 2;
        }
      );
      true;
    unsupportedOverride =
      assert refused (
        (system "6.12.113" false {
          boot.kernelPackage = pkgs.hello;
        }).boot.kernelBuild
      );
      true;
  };
}
