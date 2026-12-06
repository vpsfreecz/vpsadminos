# Run with nix eval --impure --raw --file tests/source-version-eval.nix.
let
  flake = builtins.getFlake (toString ../.);
  lib = flake.inputs.nixpkgs.lib;
  provider = {
    outPath = "/provider-os";
    rev = "0123456789abcdef0123456789abcdef01234567";
    shortRev = "0123456";
  };
  captured = {
    sourcePath = "/provider-os";
    revision = "abcdef0123456789abcdef0123456789abcdef01";
    shortRev = "abcdef0";
    dirty = true;
  };
  evaluate =
    source: sourceInfo: overrides:
    (lib.evalModules {
      modules = [
        {
          options.system.vpsadminos = {
            revision = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
            };
            revisionDirty = lib.mkOption {
              type = lib.types.bool;
              default = false;
            };
            versionSuffix = lib.mkOption {
              type = lib.types.str;
              default = "pre-git";
            };
          };
        }
        (import ../os/lib/source-version.nix { inherit source sourceInfo; })
        { system.vpsadminos = overrides; }
      ];
    }).config.system.vpsadminos;
  clean = evaluate provider null { };
  dirty = evaluate {
    outPath = "/provider-os";
    dirtyRev = "${provider.rev}-dirty";
    dirtyShortRev = "0123456-dirty";
  } null { };
  snapshot = evaluate provider captured { };
  external = evaluate provider (captured // { sourcePath = "/external-caller"; }) { };
  unknown = evaluate { outPath = "/unknown"; } null { };
  packaged = evaluate provider (
    captured
    // {
      revision = null;
      shortRev = null;
      dirty = null;
    }
  ) { revision = "packaged-revision"; };
  # Select the real option declarations and automatic Git definitions. A fixed
  # ordinary-checkout boundary makes this independent of the check's own .git
  # file/directory form and exercises their actual override priorities.
  ordinaryGitMetadata =
    source: sourceInfo: overrides:
    let
      evidenceKernel = {
        modDirVersion = "fixture";
        configfile = "/kernel.config";
        src = null;
      };
      realVersion =
        config: options:
        import ../os/modules/misc/version.nix {
          inherit options;
          # Unrelated kernel/version fields needed by the real evidence JSON.
          config = config // {
            boot = {
              kernelVersion = "fixture";
              kernelPackage = evidenceKernel;
              kernelPackages.kernel = evidenceKernel;
              kernel.sysctl = { };
            };
            system = config.system // {
              vpsadminos = {
                version = "fixture";
                nixpkgsVersion = "fixture";
                nixpkgsRevision = null;
              }
              // config.system.vpsadminos;
            };
          };
          pkgs = { };
          lib = lib // {
            pathIsDirectory = _: true;
            commitIdFromGitRepo = _: provider.rev;
          };
        };
      evaluated = lib.evalModules {
        modules = [
          (
            { config, options, ... }:
            let
              version = realVersion config options;
            in
            {
              options.system.vpsadminos = lib.getAttrs [
                "revision"
                "revisionDirty"
                "versionSuffix"
              ] version.options.system.vpsadminos;
              config.system.vpsadminos = lib.getAttrs [
                "revision"
                "versionSuffix"
              ] version.config.system.vpsadminos;
            }
          )
          (import ../os/lib/source-version.nix { inherit source sourceInfo; })
          { system.vpsadminos = overrides; }
        ];
      };
    in
    {
      metadata = evaluated.config.system.vpsadminos;
      evidence =
        builtins.fromJSON
          (realVersion evaluated.config evaluated.options)
          .config.environment.etc."vpsadminos/security-evidence.json".text;
    };
  ordinaryNative = ordinaryGitMetadata (
    provider
    // {
      rev = captured.revision;
      shortRev = captured.shortRev;
    }
  ) null { };
  ordinaryCaptured = ordinaryGitMetadata provider captured { };
  ordinaryOverride = ordinaryGitMetadata provider captured {
    revision = "explicit";
    revisionDirty = false;
    versionSuffix = ".explicit";
  };
  ordinaryShortOverride = ordinaryGitMetadata provider captured { revision = "0123456"; };
  ordinaryNullOverride = ordinaryGitMetadata provider captured { revision = null; };
  ordinaryAbsent = ordinaryGitMetadata { outPath = "/unknown"; } null { };
  ordinaryUnknown = ordinaryGitMetadata provider (
    captured
    // {
      revision = null;
      shortRev = null;
      dirty = null;
    }
  ) { };
  # Read the normal machine's lazy kernel parameters, without forcing its
  # system toplevel or changing make-test's result schema.
  observationPrefix = "source-version-eval=";
  machineObservation =
    framework: extraArgs: module:
    let
      test =
        import ./make-test.nix
          ({ pkgs }: {
            name = "source-version";
            description = "source version module evaluation";
            machine.config = module;
            testScript = "";
          })
          {
            pkgs = flake.inputs.nixpkgs.outPath;
            testFramework = framework;
            inherit extraArgs;
          };
    in
    builtins.fromJSON (
      builtins.unsafeDiscardStringContext (
        lib.removePrefix observationPrefix (
          lib.findFirst (lib.hasPrefix observationPrefix) (throw "Missing source-version observation")
            test.config.machines.machine.kernelParams
        )
      )
    );
  machineMetadata =
    framework: overrides:
    machineObservation framework { } (
      { config, ... }:
      {
        system.vpsadminos = overrides;
        boot.kernelParams = [
          (
            observationPrefix
            + builtins.toJSON {
              inherit (config.system.vpsadminos) revision revisionDirty versionSuffix;
            }
          )
        ];
      }
    );
  sourceArgument =
    specialArgs:
    let
      retained = specialArgs.vpsadminosRetained39f or null;
    in
    {
      available = specialArgs ? vpsadminosRetained39f;
      isNull = retained == null;
      exactInput = retained == flake.inputs.vpsadminosRetained39f;
      revision = if retained == null then null else retained.rev;
      sourcePath = if retained == null then null else toString retained.outPath;
      narHash = if retained == null then null else retained.narHash;
    };
  machineSourceArgument =
    framework: extraArgs:
    machineObservation framework extraArgs (
      { specialArgs, ... }:
      {
        boot.kernelParams = [ (observationPrefix + builtins.toJSON (sourceArgument specialArgs)) ];
      }
    );
  missingInputFramework = flake.lib.testFramework // {
    sourceInputs = builtins.removeAttrs flake.lib.testFramework.sourceInputs [
      "vpsadminosRetained39f"
    ];
  };
  forwardedSource = machineSourceArgument flake.lib.testFramework { };
  missingSource = machineSourceArgument missingInputFramework { };
  legacySource = machineSourceArgument null { };
  callerNullSource = machineSourceArgument flake.lib.testFramework { vpsadminosRetained39f = null; };
  callerSource = machineSourceArgument flake.lib.testFramework {
    vpsadminosRetained39f = {
      rev = "caller-retained-revision";
      outPath = "/caller-retained-source";
      narHash = "caller-retained-nar";
    };
  };
  retainedIdentity =
    config:
    let
      binding = config.boot.kernelBuild;
      packageSource = binding.packageSource;
      releases =
        map
          (
            ordinal:
            let
              release = "6.12.113.${toString ordinal}";
              producer = config.system.build.livePatchModules.${release};
            in
            {
              inherit release;
              producerDrv = producer.drvPath;
              producerOut = producer.outPath;
              moduleName = producer.batch.moduleName;
              modulePath = "${producer}/${producer.batch.manifest.installPath}";
              inputDigest = producer.batch.inputDigest;
              target = producer.kernelTarget;
              targetIdentity = producer.targetIdentity;
            }
          )
          [
            1
            2
          ];
    in
    {
      kernelVersion = config.boot.kernelVersion;
      inherit (binding) revision;
      recipe = binding.definition.recipe;
      recipeSource = toString binding.recipeSource;
      packageSetSource = toString binding.pkgs.path;
      kernelDrv = config.boot.kernelPackage.drvPath;
      kernelOut = config.boot.kernelPackage.outPath;
      packageSource = {
        inherit (packageSource) revision narHash;
        sourcePath = toString packageSource.sourcePath;
        actualPath = toString packageSource.actualPath;
        normalCompiler = toString packageSource.normalCompiler;
      };
      inherit releases;
    };
  retainedModule = {
    boot.kernelVersion = "6.12.113";
    boot.kernelBuildRevision = 2;
  };
  machineRetainedIdentity =
    framework: extraArgs:
    machineObservation framework extraArgs (
      { config, ... }:
      {
        imports = [ retainedModule ];
        boot.kernelParams = [ (observationPrefix + builtins.toJSON (retainedIdentity config)) ];
      }
    );
  normalRetained = machineRetainedIdentity flake.lib.testFramework { };
  publicRetained =
    retainedIdentity
      (flake.lib.vpsadminosSystem {
        system = "x86_64-linux";
        modules = [
          ../os/configs/qemu.nix
          retainedModule
        ];
      }).config;
  retainedRejected =
    framework: extraArgs:
    !(builtins.tryEval (builtins.deepSeq (machineRetainedIdentity framework extraArgs) true)).success;
  framework = flake.lib.testFramework // {
    sourceVersionModule = import ../os/lib/source-version.nix {
      source = provider;
      sourceInfo = captured;
    };
  };
  constructed = machineMetadata framework { };
  legacy = machineMetadata (builtins.removeAttrs framework [ "sourceVersionModule" ]) {
    revision = "legacy-explicit";
  };
  explicit = machineMetadata framework {
    revision = "explicit";
    versionSuffix = ".explicit";
    revisionDirty = false;
  };
  override = evaluate provider captured {
    revision = "explicit";
    revisionDirty = false;
    versionSuffix = ".explicit";
  };
in
assert
  clean.revision == provider.rev && !clean.revisionDirty && clean.versionSuffix == ".git.0123456";
assert
  dirty.revision == provider.rev
  && dirty.revisionDirty
  && dirty.versionSuffix == ".git.0123456-dirty";
assert
  snapshot.revision == captured.revision
  && snapshot.revisionDirty
  && snapshot.versionSuffix == ".git.abcdef0";
assert external == clean;
assert unknown.revision == null && unknown.versionSuffix == "pre-git";
assert packaged.revision == "packaged-revision";
assert
  override == {
    revision = "explicit";
    revisionDirty = false;
    versionSuffix = ".explicit";
  };
assert constructed == snapshot;
assert legacy.revision == "legacy-explicit";
assert explicit == override;
assert ordinaryNative.metadata == (snapshot // { revisionDirty = false; });
assert
  ordinaryNative.evidence.revision == captured.revision && !ordinaryNative.evidence.revisionDirty;
assert ordinaryCaptured.metadata == snapshot;
assert
  ordinaryCaptured.evidence.revision == captured.revision && ordinaryCaptured.evidence.revisionDirty;
assert ordinaryOverride.metadata == override;
assert ordinaryOverride.evidence.revision == "explicit" && !ordinaryOverride.evidence.revisionDirty;
assert ordinaryShortOverride.evidence.revision == "0123456";
assert ordinaryNullOverride.evidence.revision == null;
assert
  ordinaryAbsent.metadata == {
    revision = "0123456";
    versionSuffix = ".git.0123456";
    revisionDirty = true;
  };
assert ordinaryAbsent.evidence.revision == provider.rev && ordinaryAbsent.evidence.revisionDirty;
assert ordinaryUnknown == ordinaryAbsent;
assert
  builtins.attrNames flake.lib.testFramework.sourceInputs == [
    "netlinkrb"
    "ruby-lxc"
    "vpsadminosRetained39f"
  ];
assert forwardedSource.available && !forwardedSource.isNull && forwardedSource.exactInput;
assert forwardedSource.revision == flake.inputs.vpsadminosRetained39f.rev;
assert forwardedSource.sourcePath == toString flake.inputs.vpsadminosRetained39f.outPath;
assert forwardedSource.narHash == flake.inputs.vpsadminosRetained39f.narHash;
assert !missingSource.available && missingSource.isNull && !missingSource.exactInput;
assert legacySource == missingSource;
assert callerNullSource == (missingSource // { available = true; });
assert
  callerSource == {
    available = true;
    isNull = false;
    exactInput = false;
    revision = "caller-retained-revision";
    sourcePath = "/caller-retained-source";
    narHash = "caller-retained-nar";
  };
assert normalRetained == publicRetained;
assert normalRetained.kernelVersion == "6.12.113" && normalRetained.revision == 2;
assert normalRetained.recipe == "retained-39f";
assert normalRetained.recipeSource == "/nix/store/34pqc5fibag77lfi0h1gpxvjr9rnkmkr-source";
assert retainedRejected missingInputFramework { };
assert retainedRejected null { };
assert retainedRejected flake.lib.testFramework { vpsadminosRetained39f = null; };
"source identity preserves provider, snapshot and explicit metadata\n"
