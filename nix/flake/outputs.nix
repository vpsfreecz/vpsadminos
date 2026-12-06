{
  inputs,
  nixpkgs,
  nixpkgsUnstable,
  root,
  self,
}:
let
  supportedSystems = [ "x86_64-linux" ];
  forAllSystems = nixpkgs.lib.genAttrs supportedSystems;
  availableKernels = import (root + "/os/packages/linux/available-kernels.nix") {
    lib = nixpkgs.lib;
  };
  kernelVersions = builtins.attrNames availableKernels.kernels;
  kernelBuilds = nixpkgs.lib.concatMap (
    kernelVersion:
    map
      (revision: {
        inherit kernelVersion;
        kernelBuildRevision = builtins.fromJSON revision;
      })
      (
        nixpkgs.lib.sort (a: b: builtins.fromJSON a < builtins.fromJSON b) (
          builtins.attrNames availableKernels.kernels.${kernelVersion}.builds
        )
      )
  ) (nixpkgs.lib.sort nixpkgs.lib.versionOlder kernelVersions);
  ciKernelOutputName =
    {
      kernelVersion,
      kernelBuildRevision,
      zfsBuiltin ? true,
    }:
    "ci-toplevel-kernel-"
    + nixpkgs.lib.replaceStrings [ "." "-" ] [ "_" "_" ] kernelVersion
    + "-r${toString kernelBuildRevision}"
    + nixpkgs.lib.optionalString (!zfsBuiltin) "-external-zfs";
  impermanence = inputs.impermanence;
  osOverlays = import (root + "/os/overlays") {
    inherit (inputs) netlinkrb ruby-lxc;
  };
  livepatchCiTools = forAllSystems (
    system:
    let
      pkgsBase = nixpkgs.legacyPackages.${system};
    in
    pkgsBase.buildEnv {
      name = "livepatch-ci-tools";
      paths = [
        (pkgsBase.lib.getBin pkgsBase.coreutils)
        (pkgsBase.lib.getBin pkgsBase.diffutils)
        (pkgsBase.lib.getBin pkgsBase.findutils)
        (pkgsBase.lib.getBin pkgsBase.gnugrep)
        pkgsBase.jq.bin
      ];
      pathsToLink = [ "/bin" ];
      ignoreCollisions = false;
    }
  );
  vpsadminosGithubRevFile = (root + "/.vpsadminos-git-rev");
  vpsadminosGithubRev =
    if self ? rev then
      self.rev
    else if self ? dirtyRev then
      builtins.substring 0 40 self.dirtyRev
    else if builtins.pathExists vpsadminosGithubRevFile then
      nixpkgs.lib.removeSuffix "\n" (builtins.readFile vpsadminosGithubRevFile)
    else
      null;
  nixpkgsRevision = if nixpkgs ? rev then nixpkgs.rev else null;
  nixpkgsRevisionFor =
    pkgs: if toString pkgs.path == toString nixpkgs.outPath then nixpkgsRevision else null;
  sourceVersionModule = import (root + "/os/lib/source-version.nix") { source = self; };
  containerOutputs = import (root + "/nix/flake/containers.nix") {
    inherit
      inputs
      nixpkgs
      nixpkgsUnstable
      root
      vpsadminosGithubRev
      ;
  };
  inherit (containerOutputs)
    containerStableModule
    containerReleaseModules
    containerStableSelector
    containerUnstableModule
    ;
  containerReleaseAliases = nixpkgs.lib.mapAttrs' (release: module: {
    name = "container_${nixpkgs.lib.replaceStrings [ "." ] [ "_" ] release}";
    value = module;
  }) containerReleaseModules;
  testFramework =
    let
      framework = rec {
        inherit sourceVersionModule;
        sourcePath = self.outPath;
        nixpkgsPath = nixpkgs.outPath;
        nixpkgsRevision = if nixpkgs ? rev then nixpkgs.rev else null;
        sourceInputs = {
          inherit (inputs) netlinkrb ruby-lxc vpsadminosRetained39f;
        };

        makeTest = testFn: args: import (sourcePath + "/tests/make-test.nix") testFn args;
        makeTemplate = templateFn: args: import (sourcePath + "/tests/make-template.nix") templateFn args;
        makeTestLib =
          args: import (sourcePath + "/test-runner/nix/lib.nix") (args // { testFramework = framework; });

        mkTests =
          {
            system,
            pkgsPath ? nixpkgs.outPath,
            testsRoot,
            suiteArgs ? { },
            testConfig ? { },
            configuration ? null,
          }:
          let
            allTests = import (testsRoot + "/all-tests.nix") {
              pkgs = pkgsPath;
              inherit
                system
                suiteArgs
                testConfig
                configuration
                ;
              testFramework = framework;
            };
          in
          builtins.mapAttrs (_: t: t.test.json) allTests;

        mkTestsMeta =
          {
            system,
            pkgsPath ? nixpkgs.outPath,
            testsRoot,
            suiteArgs ? { },
            testConfig ? { },
            configuration ? null,
          }:
          let
            nixpkgs' = import pkgsPath { inherit system; };
            lib' = nixpkgs'.lib;

            testLib = makeTestLib {
              pkgs = pkgsPath;
              inherit
                system
                configuration
                testConfig
                ;
              lib = lib';
              suitePath = testsRoot + "/suite";
              inherit suiteArgs;
            };

            allTests = import (testsRoot + "/all-tests.nix") {
              pkgs = pkgsPath;
              inherit
                system
                suiteArgs
                testConfig
                configuration
                ;
              testFramework = framework;
            };
          in
          testLib.metaFromAllTests allTests;
      };
    in
    framework;
  kernelCacheToplevelModule =
    { config, lib, ... }:
    let
      kernel = config.boot.kernelPackage;
      configurationKernel = config.boot.kernelForBuiltinsConfig;
      kernelBuild = config.boot.kernelBuild;
      zfs = if config.boot.zfsBuiltin then config.boot.zfsBuiltinPkg else config.boot.kernelPackages.zfs;
      kpatch =
        if kernelBuild.definition.recipe == "retained-39f" then
          kernelBuild.pkgs.callPackage (kernelBuild.recipeSource + "/os/packages/kpatch-build") { }
        else
          kernelBuild.pkgs.callPackage (root + "/os/packages/kpatch-build") {
            inherit (kernelBuild) bindNativeTools preserveTargetSymvers;
          };
      # Finite direct inputs of the selected native builders, not the recursive
      # build graph or a guarantee that every bootstrap input remains available.
      nativeInputs =
        drv:
        [
          drv
          drv.stdenv
          drv.stdenv.cc
          drv.stdenv.cc.bintools
        ]
        ++ lib.optional (drv ? src) drv.src
        ++ lib.optional (drv ? generateConfig) drv.generateConfig
        ++ lib.flatten (
          map (name: drv.${name} or [ ]) [
            "nativeBuildInputs"
            "buildInputs"
            "depsBuildBuild"
            "depsBuildHost"
            "depsHostHost"
            "propagatedNativeBuildInputs"
            "propagatedBuildInputs"
            "moduleBuildDependencies"
            "patches"
          ]
        );
      selectedBuilders = [
        kernel
        configurationKernel
        kernel.configfile
        configurationKernel.configfile
        zfs
      ]
      ++ config.boot.extraModulePackages
      ++ lib.optional config.services.live-patches.enable kpatch;
      # Interpolating a native path preserves it as a source dependency;
      # toString alone does not attach Nix context to a path value.
      pathReference = input: if builtins.isPath input then "${input}" else toString input;
      paths = lib.unique (
        map pathReference (
          [
            kernelBuild.nixpkgsSource
            kernel.dev
            configurationKernel.dev
          ]
          ++ lib.optional (kernelBuild ? recipeSource) kernelBuild.recipeSource
          ++ kernelBuild.recipeSources
          ++ lib.concatMap nativeInputs selectedBuilders
        )
      );
    in
    {
      system.systemBuilderCommands = ''
        ln -sf ${kernel.dev} $out/kernel-dev
        ln -sf ${configurationKernel.dev} $out/kernel-for-builtins-config-dev
        mkdir -p $out/kernel-build-inputs
        ${lib.concatImapStringsSep "\n" (
          i: path: "ln -s ${lib.escapeShellArg path} $out/kernel-build-inputs/${toString i}"
        ) paths}
      '';
    };

  vpsadminosSystem =
    {
      system,
      pkgs ? nixpkgs.legacyPackages.${system},
      modules ? [ ],
      specialArgs ? { },
      configuration ? null,
      platform ? null,
    }:
    let
      flakeVersionInfoModule =
        { lib, pkgs, ... }:
        {
          system.vpsadminos = {
            nixpkgsVersion = pkgs.lib.version;
            nixpkgsRevision = nixpkgsRevisionFor pkgs;
          };
        };
    in
    import (root + "/os/default.nix") (
      {
        inherit
          system
          platform
          ;
        importedPkgs = pkgs;
        nixpkgsPath = pkgs.path;
        modules = modules ++ [
          flakeVersionInfoModule
          sourceVersionModule
        ];
        extraArgs = specialArgs // {
          inherit (inputs) vpsadminosRetained39f;
        };
        inherit (inputs) netlinkrb ruby-lxc;
      }
      // nixpkgs.lib.optionalAttrs (configuration != null) { inherit configuration; }
    );

  mergeChecks =
    left: right:
    assert nixpkgs.lib.assertMsg (
      builtins.intersectAttrs left right == { }
    ) "Duplicate flake check name";
    left // right;
  livepatchPackageName =
    release: "livepatch-release-${nixpkgs.lib.replaceStrings [ "." ] [ "_" ] release}";
  mkLivepatchContext =
    system:
    let
      catalog = import (root + "/os/livepatches/batches") { lib = nixpkgs.lib; };
      catalogKernelVersions = nixpkgs.lib.unique (map (unit: unit.batch.kernelVersion) catalog);
      systems = builtins.listToAttrs (
        map (kernelVersion: {
          name = kernelVersion;
          value = vpsadminosSystem {
            inherit system;
            modules = [
              (root + "/os/configs/qemu.nix")
              (root + "/tests/configs/vpsadminos/livepatch.nix")
              {
                boot.kernelVersion = kernelVersion;
                boot.kernelBuildRevision =
                  if
                    builtins.elem kernelVersion [
                      "6.12.113"
                      "6.12.48"
                    ]
                  then
                    2
                  else
                    1;
              }
            ];
          };
        }) catalogKernelVersions
      );
      planFor =
        planCatalog: kernelVersion:
        let
          livepatchSystem = systems.${kernelVersion};
          pkgs = livepatchSystem.pkgs;
          kernel = livepatchSystem.config.boot.kernelPackage;
          zfsBuiltinPkg =
            if livepatchSystem.config.boot.zfsBuiltin then livepatchSystem.config.boot.zfsBuiltinPkg else null;
          kernelBuild = livepatchSystem.config.boot.kernelBuild;
          retained = kernelBuild.definition.recipe == "retained-39f";
          kpatchBuild =
            if retained then
              kernelBuild.pkgs.callPackage (kernelBuild.recipeSource + "/os/packages/kpatch-build") { }
            else
              kernelBuild.pkgs.callPackage (root + "/os/packages/kpatch-build") {
                inherit (kernelBuild) bindNativeTools preserveTargetSymvers;
              };
          targetLib = import (
            (if retained then kernelBuild.recipeSource else root) + "/os/livepatches/lib.nix"
          ) { lib = pkgs.lib; };
          configured = targetLib.mkConfiguredTarget (
            {
              inherit kernel zfsBuiltinPkg kernelVersion;
              toolchain = kernel.stdenv.cc;
            }
            // pkgs.lib.optionalAttrs retained { packageSource = kernelBuild.packageSource; }
          );
          configuredCatalog =
            if retained then
              import (root + "/os/packages/linux/recipes/retained-39f/catalog.nix") {
                catalog = planCatalog;
                inherit configured;
                inherit (kernelBuild) recipeSource;
                lib = pkgs.lib;
              }
            else
              planCatalog;
          selected = builtins.filter (unit: unit.batch.kernelVersion == kernelVersion) planCatalog;
          producerAttrs = builtins.listToAttrs (
            map (unit: {
              name = unit.batch.release;
              value = livepatchPackageName unit.batch.release;
            }) selected
          );
        in
        (import (root + "/os/livepatches/qualification.nix") { lib = pkgs.lib; }) {
          builder = {
            kpatchBuild = toString kpatchBuild;
            kpatchRevision = kpatchBuild.src.rev or "bea635fbbeb11c5f0f5c0d4ffce34c2e9d2e8a6a";
          };
          catalog = configuredCatalog;
          inherit producerAttrs system;
          target = configured.kernelTarget;
          kernelBuildRevision = kernelBuild.revision;
          plan = true;
          sourceRevision = if vpsadminosGithubRev == null then "unversioned" else vpsadminosGithubRev;
        };
      plans = map (planFor catalog) catalogKernelVersions;
      batchChecks =
        pkgs:
        nixpkgs.lib.foldl' mergeChecks { } (
          nixpkgs.lib.concatMap (
            unit:
            let
              inherit (unit.batch) kernelVersion;
              ordinal =
                member: builtins.fromJSON (pkgs.lib.removePrefix "${kernelVersion}." member.batch.release);
              check =
                (root + "/os/livepatches/batches")
                + "/${kernelVersion}/${toString (ordinal unit)}/qualification/check.nix";
              stack = builtins.filter (
                member: member.batch.kernelVersion == kernelVersion && ordinal member <= ordinal unit
              ) catalog;
            in
            nixpkgs.lib.optional (builtins.pathExists check) {
              "livepatch-qualification-${pkgs.lib.replaceStrings [ "." ] [ "_" ] unit.batch.release}" =
                import check
                  {
                    inherit pkgs;
                    plan = planFor stack kernelVersion;
                    ciTools = livepatchCiTools.${system};
                  };
            }
          ) catalog
        );
      concatField = field: nixpkgs.lib.concatMap (plan: plan.${field}) plans;
      sumCount = field: nixpkgs.lib.foldl' (total: plan: total + (plan.counts.${field} or 0)) 0 plans;
      sets = concatField "sets";
      releases = concatField "releases";
      rows = concatField "rows";
      coverage = concatField "coverage";
      matrixRows = nixpkgs.lib.concatMap (plan: plan.matrix.include) plans;
      qualification = {
        schemaVersion = 1;
        dormant = sets == [ ];
        selectedSets = builtins.length sets;
        inherit
          coverage
          releases
          rows
          sets
          system
          ;
        sourceRevision = if vpsadminosGithubRev == null then "unversioned" else vpsadminosGithubRev;
        matrix.include = matrixRows;
        counts = {
          catalogReleases = builtins.length catalog;
          normalizedReleases = builtins.length releases;
          plannedMembers = sumCount "plannedMembers";
          requiredProfilePlatformTuples = sumCount "requiredProfilePlatformTuples";
          activeOracles = sumCount "activeOracles";
          coverageTuples = builtins.length coverage;
          plannedRows = builtins.length rows;
          matrixRows = builtins.length matrixRows;
        };
      };
      packages = nixpkgs.lib.foldl' (
        result: kernelVersion:
        let
          livepatchSystem = systems.${kernelVersion};
          selected = builtins.filter (unit: unit.batch.kernelVersion == kernelVersion) catalog;
        in
        result
        // builtins.listToAttrs (
          map (unit: {
            name = livepatchPackageName unit.batch.release;
            value = livepatchSystem.config.system.build.livePatchModules.${unit.batch.release};
          }) selected
        )
      ) { } catalogKernelVersions;
    in
    {
      inherit packages qualification batchChecks;

    };
  testsOutputs = import (root + "/nix/flake/tests.nix") {
    inherit
      forAllSystems
      nixpkgs
      root
      testFramework
      ;
  };
  packagesOutputs = import (root + "/nix/flake/packages.nix") {
    inherit
      ciKernelOutputName
      forAllSystems
      kernelCacheToplevelModule
      kernelVersions
      kernelBuilds
      livepatchCiTools
      mkLivepatchContext
      nixpkgs
      osOverlays
      root
      vpsadminosSystem
      ;
    containerTemplates = containerOutputs.templates;
  };
  devShellOutputs = import (root + "/nix/flake/dev-shells.nix") {
    inherit
      forAllSystems
      inputs
      nixpkgs
      osOverlays
      root
      ;
  };
  defaultCheckOutputs = import (root + "/nix/flake/checks/default.nix") {
    inherit
      forAllSystems
      impermanence
      inputs
      nixpkgs
      nixpkgsUnstable
      root
      testFramework
      vpsadminosSystem
      ;
  };
  livepatchCheckOutputs = import (root + "/nix/flake/checks/livepatch.nix") {
    inherit
      forAllSystems
      livepatchCiTools
      livepatchPackageName
      mergeChecks
      mkLivepatchContext
      nixpkgs
      root
      testFramework
      ;
  };
in
{
  lib = {
    inherit
      availableKernels
      kernelVersions
      kernelBuilds
      ;
    vpsadminosSystem = vpsadminosSystem;
    livepatchQualificationPlanner = import (root + "/os/livepatches/qualification.nix") {
      lib = nixpkgs.lib;
    };
    inherit testFramework;
  };
  nixpkgsPath = nixpkgs.outPath;

  livepatchQualification = forAllSystems (system: (mkLivepatchContext system).qualification);

  overlays = {
    all = osOverlays;
    default = nixpkgs.lib.composeManyExtensions osOverlays;
    minify = import (root + "/os/overlays/minify.nix");
    osctl = import (root + "/os/overlays/osctl.nix") {
      inherit (inputs) netlinkrb ruby-lxc;
    };
    packages = import (root + "/os/overlays/packages.nix");
    ruby = import (root + "/os/overlays/ruby.nix");
  };

  nixosModules = {
    vpsadminos =
      { pkgs, ... }:
      {
        imports = import (root + "/os/modules/module-list.nix") { nixpkgsPath = pkgs.path; };
        system.vpsadminos = {
          nixpkgsVersion = pkgs.lib.version;
          nixpkgsRevision = nixpkgsRevisionFor pkgs;
        };
      };

    containers = containerReleaseModules;
    container = containerStableSelector;
    containerStable = containerStableSelector;
    containerUnstable = containerUnstableModule;
  }
  // containerReleaseAliases;

  nixosConfigurations = {
    container = containerStableModule;
    containerStable = containerStableModule;
    containerUnstable = containerUnstableModule;
  };

  checks = nixpkgs.lib.mapAttrs (
    system: systemChecks: mergeChecks systemChecks livepatchCheckOutputs.checks.${system}
  ) defaultCheckOutputs.checks;
}
// testsOutputs
// packagesOutputs
// devShellOutputs
