# Native evaluation only: supply ambient OS pkgs and acquire declared build pins first.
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
  otherOsPkgs = pkgs.extend (
    _: prev: {
      util-linux = prev.util-linux.override { systemdSupport = false; };
    }
  );
  system =
    runtimePkgs: version: builtin: extra:
    (lib.evalModules {
      specialArgs = {
        pkgs = runtimePkgs;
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
  retained48 = system pkgs "6.12.48" false { };
  historical48 = system pkgs "6.12.48" true { };
  stableSystem =
    builtin: runtimePkgs:
    system runtimePkgs "6.12.121" builtin {
      services.live-patches.enable = lib.mkForce false;
      services.ebpf-livepatch.enable = lib.mkForce false;
    };
  inspectStable =
    builtin:
    let
      selected = stableSystem builtin pkgs;
      changed = stableSystem builtin otherOsPkgs;
      binding = selected.boot.kernelBuild;
      kernel = selected.boot.kernelPackage;
      kernelZfs = if builtin then selected.boot.zfsBuiltinPkg else selected.boot.kernelPackages.zfs;
    in
    assert selected.boot.kernelVersion == "6.12.121" && binding.revision == 1;
    assert
      builtins.filter (unit: unit.batch.kernelVersion == binding.kernelVersion) (
        import ../os/livepatches/batches { inherit lib; }
      ) == [ ];
    assert
      binding.definition.nixpkgs == {
        rev = "3c1b4aef12b6d7161428c0a4caf721a9ebc69277";
        narHash = "sha256-OLXAYm7X3o5DT6GcQrD/RzZ5EzR1gPrAja/KVTvVoYI=";
      };
    assert toString binding.pkgs.path == toString binding.nixpkgsSource;
    assert kernel.stdenv.drvPath == binding.pkgs.stdenv.drvPath;
    assert builtins.elem binding.pkgs.buildPackages.stdenv.cc kernel.configfile.depsBuildBuild;
    assert
      map toString selected.system.extraDependencies
      == lib.optional builtin (toString binding.pkgs.util-linux);
    assert
      map toString changed.system.extraDependencies == map toString selected.system.extraDependencies;
    assert changed.boot.kernelPackage.drvPath == kernel.drvPath;
    assert selected.boot.zfsUserPackage.stdenv.drvPath == pkgs.stdenv.drvPath;
    assert toString selected.boot.zfsUserPackage.src == toString kernelZfs.src;
    {
      version = binding.kernelVersion;
      revision = binding.revision;
      pin = binding.definition.nixpkgs;
      kernel = kernel.drvPath;
      config = kernel.configfile.drvPath;
      zfsKernel = kernelZfs.drvPath;
      zfsUser = selected.boot.zfsUserPackage.drvPath;
      helpers = map toString selected.system.extraDependencies;
    };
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
      kpatch = kernelPkgs.callPackage ../os/packages/kpatch-build {
        inherit (binding) bindNativeTools preserveTargetSymvers;
      };
      defaultKpatch = kernelPkgs.callPackage ../os/packages/kpatch-build {
        inherit (binding) bindNativeTools;
      };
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
      expectedHistoricalStack = [
        {
          release = "6.12.48.1";
          releaseOrdinal = 1;
          payloadRevision = 2;
        }
        {
          release = "6.12.48.2";
          releaseOrdinal = 2;
          payloadRevision = 1;
        }
        {
          release = "6.12.48.3";
          releaseOrdinal = 3;
          payloadRevision = 1;
        }
        {
          release = "6.12.48.4";
          releaseOrdinal = 4;
          payloadRevision = 1;
        }
      ];
      batch = (builtins.head normalized).batch;
      managerConfig = auditJSON config.system.build.livePatchManagerConfig.text;
      monitor = auditJSON config.environment.etc."vpsadminos/livepatch-monitor.json".text;
      producer =
        (kernelPkgs.callPackage ../os/packages/livepatch-module { inherit (binding) bindNativeTools; })
          {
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
    assert
      binding.kernelVersion != "6.12.48"
      || (
        map (unit: {
          inherit (unit.batch) release releaseOrdinal payloadRevision;
        }) normalized == expectedHistoricalStack
        &&
          map (entry: {
            inherit (entry) release ordinal;
            moduleName = (builtins.head entry.variants).name;
          }) managerConfig.batches == map (unit: {
            inherit (unit.batch) release moduleName;
            ordinal = unit.batch.releaseOrdinal;
          }) normalized
      );
    assert
      map toString config.system.extraDependencies
      == lib.optional config.boot.zfsBuiltin (toString kernelPkgs.util-linux);
    assert
      binding.definition.nixpkgs.rev == (
        if binding.kernelVersion == "6.12.48" then
          "d2ed99647a4b195f0bcc440f76edfa10aeb3b743"
        else
          api.kernels.${binding.kernelVersion}.builds.${toString binding.revision}.nixpkgs.rev
      );
    assert
      configured.kernelTarget.vermagic == "${kernel.modDirVersion} SMP preempt mod_unload modversions";
    assert configured.targetBuild.dev.outPath == kernel.dev.outPath;
    assert configured.targetBuild.configFile.outPath == kernel.configfile.outPath;
    assert configured.targetBuild.source.outPath == kernel.src.outPath;
    assert configured.targetBuild.vmlinux == "${kernel.dev}/vmlinux";
    assert
      configured.kernelTarget.identity.moduleSymvers
      == "${kernel.dev}/lib/modules/${kernel.modDirVersion}/build/Module.symvers";
    assert
      binding.definition.recipe != "historical-9e13"
      || !config.boot.zfsBuiltin
      || (
        kernel.config.CONFIG_ZFS == "m"
        && !(kernel.features.zfsBuiltin or false)
        && configured.targetBuild.zfsBuiltinPkg.drvPath == config.boot.zfsBuiltinPkg.drvPath
        && config.boot.kernelPackages.zfs.name == "zfs"
        && kernel.config.CONFIG_MODULE_SIG_FORCE == "n"
        && kernel.config.CONFIG_GCC_PLUGIN_RANDSTRUCT == "n"
        && kernel.config.CONFIG_RANDSTRUCT_FULL == "n"
        && kernel.config.CONFIG_RANDSTRUCT_PERFORMANCE == "n"
      );
    assert toString kernelPkgs.path == toString binding.nixpkgsSource;
    assert producer.drvPath == config.system.build.livePatchModules.${batch.release}.drvPath;
    assert producer.stdenv.drvPath == kernelPkgs.stdenv.drvPath;
    assert
      map inputIdentity producer.depsBuildBuild == expectedInputs [ kernelPkgs.buildPackages.stdenv.cc ];
    assert builtins.elem (inputIdentity (lib.getDev kernelPkgs.binutils)) (
      map inputIdentity producer.nativeBuildInputs
    );
    assert
      if binding.bindNativeTools then
        (
          hasLiteral "export CC=${kernelPkgs.stdenv.cc}/bin/" producer.buildPhase
          && hasLiteral "HOSTCC=${kernelPkgs.buildPackages.stdenv.cc}/bin/" producer.buildPhase
          && hasLiteral "GCC=\"${kernelPkgs.stdenv.cc}/bin/" kpatch.postPatch
          && hasLiteral "HOSTLD=${kernelPkgs.buildPackages.stdenv.cc.bintools}/bin/" kpatch.postPatch
          && lib.all (part: hasLiteral part kpatch.postPatch) [
            "--replace-fail '\"$TOOLCHAINCMD\" =~ ^(.*-)?gcc$' '\"\${TOOLCHAINCMD##*/}\" =~ ^(.*-)?gcc$'"
            "--replace-fail '\"$TOOLCHAINCMD\" =~ ^(.*-)?clang$' '\"\${TOOLCHAINCMD##*/}\" =~ ^(.*-)?clang$'"
            "--replace-fail '\"$TOOLCHAINCMD\" =~ ^(.*-)?ld ||' '\"\${TOOLCHAINCMD##*/}\" =~ ^(.*-)?ld ||'"
            "--replace-fail '\"$TOOLCHAINCMD\" =~ ^(.*-)?ld.lld ]]' '\"\${TOOLCHAINCMD##*/}\" =~ ^(.*-)?ld.lld ]]'"
          ]
          && kpatch.doCheck
          && hasLiteral "timeout 30s" kpatch.checkPhase
          && hasLiteral "${../os/packages/kpatch-build/test-kpatch-cc.sh} ./kpatch-build/kpatch-cc" kpatch.checkPhase
        )
      else
        (
          !(hasLiteral "export CC=" producer.buildPhase)
          && !(hasLiteral "HOSTCC=" producer.buildPhase)
          && !(hasLiteral "GCC=\"" kpatch.postPatch)
          && !(kpatch.doCheck or false)
          && !(kpatch ? checkPhase)
        );
    assert binding.preserveTargetSymvers == (binding.definition.recipe == "historical-9e13");
    assert (kpatch.drvPath != defaultKpatch.drvPath) == binding.preserveTargetSymvers;
    assert
      map (patch: builtins.baseNameOf (toString patch)) kpatch.patches == [
        "0001-kpatch-build-register-system-states.patch"
        "0002-kpatch-build-group-module-targets.patch"
        "0003-kpatch-build-sort-diff-objects.patch"
        "0004-kpatch-build-skip-unreconcilable-objects.patch"
        "0005-kpatch-build-coalesce-livepatch-text.patch"
        "0006-kpatch-build-order-callback-objects.patch"
      ]
      ++ lib.optional binding.preserveTargetSymvers "0007-kpatch-build-preserve-target-symvers.patch";
    assert
      !binding.preserveTargetSymvers
      || hasLiteral "${../os/packages/kpatch-build/test-target-symvers.sh} ./kpatch-build/kpatch-build" kpatch.checkPhase;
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
    assert
      map (entry: builtins.length entry.variants) managerConfig.batches
      == map (unit: 1 + builtins.length unit.compatibility) normalized;
    assert (builtins.head (builtins.head managerConfig.batches).variants).name == batch.moduleName;
    assert !lib.all (unit: unit.compatibility == [ ]) normalized || !(monitor ? acceptedBoots);
    assert
      toString config.boot.zfsUserPackage.src == toString (
        if config.boot.zfsBuiltin then config.boot.zfsBuiltinPkg.src else config.boot.kernelPackages.zfs.src
      );
    {
      revision = binding.revision;
      release = batch.release;
      ordinal = batch.releaseOrdinal;
      payloadRevision = batch.payloadRevision;
      releases = map (entry: entry.release) managerConfig.batches;
      variantCounts = map (entry: builtins.length entry.variants) managerConfig.batches;
      builtinRuntimeDependencies = map toString config.system.extraDependencies;
      pin = binding.definition.nixpkgs;
      kernel = kernel.drvPath;
      config = kernel.configfile.drvPath;
      producer = producer.drvPath;
      kpatch = kpatch.drvPath;
      defaultKpatch = defaultKpatch.drvPath;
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
      manifest = batch.manifest;
      successor = null;
      recordedTargetIds = lib.concatMap (
        unit: map (entry: entry.canonical.targetId) (unit.compatibility.variants or [ ])
      ) catalog;
      # Check the rendered command against the exact upstream text separately.
      # This does not realize the source or apply the six package patches.
      kpatchPostPatch = kpatch.postPatch;
    };
in
{
  historicalChecks = {
    external = inspect retained48;
    integrated = inspect historical48;
  };
  checks = {
    perf =
      let
        # A host update must not change the kernel's patched tracing tool.
        different = pkgs.extend (_: prev: { perf = prev.hello; });
        host = different.extend (import ../os/overlays/packages.nix);
        selected = (stableSystem true pkgs).boot;
        changed = (stableSystem true host).boot;
        perf = selected.kernelPackages.perf;
      in
      assert host.perf.drvPath == different.perf.drvPath;
      assert changed.kernelPackages.perf.drvPath == perf.drvPath;
      assert perf.src == selected.kernelBuild.pkgs.perf.src;
      assert builtins.elem ../os/packages/perf/0001-perf-maps-fix-index-lookup-and-removal.patch
        perf.patches;
      true;
    retained48 = inspect retained48;
    historical48 = inspect historical48;
    stableExternal = inspectStable false;
    stableBuiltin = inspectStable true;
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
      assert lib.hasInfix "inherit (kernelBuild) bindNativeTools preserveTargetSymvers;" flakeSource;
      assert
        builtins.length (
          lib.splitString "inherit (kernelBuild) bindNativeTools preserveTargetSymvers;" flakeSource
        ) == 3;
      assert lib.hasInfix "++ kernelBuild.recipeSources" flakeSource;
      true;
    unsupportedRevision =
      assert refused (
        api.getKernelBuild {
          kernelVersion = api.defaultVersion;
          kernelBuildRevision = 0;
        }
      );
      true;
    unavailableRevision =
      assert refused (
        api.getKernelBuild {
          kernelVersion = api.defaultVersion;
          kernelBuildRevision =
            1
            + lib.foldl' lib.max 0 (
              map lib.toInt (builtins.attrNames api.kernels.${api.defaultVersion}.builds)
            );
        }
      );
      true;
    unsupportedOverride =
      assert refused (
        (system pkgs api.defaultVersion false {
          boot.kernelPackage = pkgs.hello;
        }).boot.kernelBuild
      );
      true;
  }
  // lib.foldl' (
    result: version:
    let
      path = ../tests/kernel-specific + "/${version}/kernel-consumers.nix";
    in
    result
    // lib.optionalAttrs (builtins.pathExists path) (
      import path {
        inherit
          system
          pkgs
          otherOsPkgs
          lib
          inspect
          auditJSON
          refused
          ;
      }
    )
  ) { } (builtins.attrNames (import ../tests/kernel-specific { inherit lib; }));
}
