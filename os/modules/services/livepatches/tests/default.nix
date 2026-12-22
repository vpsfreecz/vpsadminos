{
  pkgs ? import (builtins.getFlake (toString ../../../../..)).inputs.nixpkgs {
    config = { };
  },
}:

let
  lib = pkgs.lib;
  livepatchLib = import ../../../../livepatches/lib.nix { inherit lib; };
  testRoot = "/tmp/vpsadminos-livepatch-scalar-test";
  configValues = {
    CONFIG_GCC_PLUGIN_RANDSTRUCT = "n";
    CONFIG_MODVERSIONS = "y";
    CONFIG_MODULE_SIG_FORCE = "n";
    CONFIG_MODULE_UNLOAD = "y";
    CONFIG_PREEMPT_BUILD = "y";
    CONFIG_PREEMPT_RT = "n";
    CONFIG_RANDSTRUCT_FULL = "n";
    CONFIG_RANDSTRUCT_PERFORMANCE = "n";
    CONFIG_SMP = "y";
  };
  kernelConfig = configValues // {
    isSet = name: builtins.hasAttr "CONFIG_${name}" configValues;
    getValue = name: configValues."CONFIG_${name}" or null;
  };
  mkKernel = version: identity: {
    outPath = "/nix/store/synthetic-kernel-${identity}";
    dev = {
      outPath = "/nix/store/synthetic-kernel-${identity}-dev";
    };
    src = "/nix/store/synthetic-kernel-source";
    configfile = "/nix/store/synthetic-kernel-config";
    config = kernelConfig;
    modDirVersion = version;
    nativeBuildInputs = [ "/nix/store/synthetic-native-input" ];
    stdenv = {
      cc = "/nix/store/synthetic-toolchain-${identity}";
      hostPlatform.linuxArch = "x86_64";
    };
  };
  fixtureKernelVersion = "6.12.113";
  rootRelease = "${fixtureKernelVersion}.1";
  successorRelease = "${fixtureKernelVersion}.2";
  gapRelease = "${fixtureKernelVersion}.3";
  unrelatedKernelVersion = "6.12.999";
  unrelatedRelease = "${unrelatedKernelVersion}.1";
  configuredKernel = mkKernel fixtureKernelVersion "a";
  stableKernelOwner = import ../../../../packages/linux/packages.nix {
    config.system.vpsadminos.enableUnstable = false;
    inherit lib pkgs;
  };
  stableKernelVersion = stableKernelOwner.defaultVersion;
  stableKernel = stableKernelOwner.genKernelPackage stableKernelVersion;
  stableHasLivepatchMetadata = stableKernel.config.isSet "SMP";
  livepatchMetadataNames = [
    "SMP"
    "PREEMPT_BUILD"
    "PREEMPT_RT"
    "MODULE_UNLOAD"
    "MODVERSIONS"
    "MODULE_SIG_FORCE"
    "GCC_PLUGIN_RANDSTRUCT"
    "RANDSTRUCT_FULL"
    "RANDSTRUCT_PERFORMANCE"
  ];
  expectedLivepatchMetadata = [
    "y"
    "y"
    "n"
    "y"
    "y"
    "n"
    "n"
    "n"
    "n"
  ];
  missingLivepatchMetadata = map (_name: null) livepatchMetadataNames;
  livepatchMetadata = kernel: map kernel.config.getValue livepatchMetadataNames;
  providerKernel =
    overrides:
    pkgs.callPackage ../../../../packages/linux/generic.nix (
      {
        kernelBuild = stableKernel.kernelBuild;
        src = stableKernel.src;
        # Evaluation-only exercise of the provider's known metadata shape.
        version = "6.12.0";
        modDirVersion = "6.12.0";
        features = { };
        structuredExtraConfig = { };
        kernelPatches = [ pkgs.kernelPatches.bridge_stp_helper ];
        postConfigPatches = [ ];
        zfsBuiltinPkg = null;
      }
      // overrides
    );
  non612MetadataKernel = providerKernel {
    version = "6.13.0";
    modDirVersion = "6.13.0";
  };
  wrongArchitectureMetadataKernel = providerKernel {
    kernelArch = "arm64";
  };
  customDefconfigMetadataKernel = providerKernel {
    defconfig = "defconfig";
  };
  legacyOverrideMetadataKernel = providerKernel {
    extraConfig = "CONFIG_DEBUG_INFO y";
  };
  structuredOverrideMetadataKernel = providerKernel {
    structuredExtraConfig.DEBUG_INFO = lib.kernel.yes;
  };
  rtMetadataKernel = providerKernel {
    features.preempt_rt = true;
  };
  configPatchMetadataKernel = providerKernel {
    kernelPatches = [
      pkgs.kernelPatches.bridge_stp_helper
      {
        name = "synthetic-config-changing-patch";
        patch = ../../../../packages/livepatch-module/tests/fixtures/a.patch;
        extraConfig = "CONFIG_DEBUG_INFO y";
      }
    ];
  };
  structuredConfigPatchMetadataKernel = providerKernel {
    kernelPatches = [
      pkgs.kernelPatches.bridge_stp_helper
      {
        name = "synthetic-structured-config-changing-patch";
        patch = ../../../../packages/livepatch-module/tests/fixtures/a.patch;
        extraStructuredConfig.DEBUG_INFO = lib.kernel.yes;
      }
    ];
  };
  customHostConfigStdenv = pkgs.stdenv // {
    hostPlatform = pkgs.stdenv.hostPlatform // {
      linux-kernel = (pkgs.stdenv.hostPlatform.linux-kernel or { }) // {
        extraConfig = "CONFIG_DEBUG_INFO y";
      };
    };
  };
  hostOverrideMetadataKernel = providerKernel {
    stdenv = customHostConfigStdenv;
  };
  builder = {
    kpatchBuild = "/nix/store/synthetic-kpatch-build";
    kpatchRevision = "bea635fbbeb11c5f0f5c0d4ffce34c2e9d2e8a6a";
  };
  payloadFunction = {
    object = "vmlinux";
    symbol = "synthetic_target";
    sympos = 0;
  };
  descriptor = {
    release = rootRelease;
    kernelVersion = fixtureKernelVersion;
    payloadRevision = 1;
    mode = "additive";
    build = {
      targets = [ "vmlinux" ];
      expected = {
        callbacks = [ ];
        functions = [ payloadFunction ];
        imports = [ ];
        relocations = [ ];
        states = [ ];
      };
    };
    fixes = [
      {
        id = "synthetic-fix";
        patchIds = [ "synthetic-patch" ];
        cves = [ ];
        functions = [ payloadFunction ];
        oracleIds = [ "synthetic-oracle" ];
        prerequisites = [ ];
        provenance = {
          source = {
            repository = "vpsfreecz/linux";
            commit = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
          };
          status = "downstream-only";
          upstream = null;
          stable = null;
        };
      }
    ];
    patches = [
      {
        id = "synthetic-patch";
        path = ../../../../packages/livepatch-module/tests/fixtures/a.patch;
        fixIds = [ "synthetic-fix" ];
      }
    ];
    lineage = {
      predecessorBatch = null;
      functions = [ ];
      states = [ ];
    };
    runtime = {
      prevention = "synthetic prevention";
      removal = "synthetic removal";
      recovery = "synthetic recovery";
    };
  };
  stableDescriptor = descriptor // {
    release = "${stableKernelVersion}.1";
    kernelVersion = stableKernelVersion;
  };
  unrelatedDescriptor = descriptor // {
    release = unrelatedRelease;
    kernelVersion = unrelatedKernelVersion;
  };
  successorDescriptor = descriptor // {
    release = successorRelease;
    payloadRevision = 2;
    lineage = descriptor.lineage // {
      predecessorBatch = {
        release = descriptor.release;
        payloadRevision = descriptor.payloadRevision;
      };
      functions = [
        {
          inherit (payloadFunction) object symbol sympos;
          predecessorOwner = {
            release = descriptor.release;
            payloadRevision = descriptor.payloadRevision;
          };
        }
      ];
    };
  };
  thirdDescriptor = successorDescriptor // {
    release = gapRelease;
    payloadRevision = 3;
    lineage = successorDescriptor.lineage // {
      predecessorBatch = {
        release = successorDescriptor.release;
        payloadRevision = successorDescriptor.payloadRevision;
      };
      functions = [
        {
          inherit (payloadFunction) object symbol sympos;
          predecessorOwner = {
            release = successorDescriptor.release;
            payloadRevision = successorDescriptor.payloadRevision;
          };
        }
      ];
    };
  };
  gapDescriptor = thirdDescriptor;
  mkCatalogUnit = batchDescriptor: {
    batch = batchDescriptor;
    qualification = {
      schemaVersion = 1;
      release = batchDescriptor.release;
      requiredGenericProfiles = [ ];
      platforms = { };
      oracles = {
        "synthetic-fix" = {
          schemaVersion = 1;
          fixId = "synthetic-fix";
          oracles = [ "synthetic-oracle" ];
        };
      };
    };
    documentation = {
      page = "os/livepatches/synthetic";
      anchor = "release-${lib.replaceStrings [ "." ] [ "-" ] batchDescriptor.release}";
    };
  };
  catalogUnit = mkCatalogUnit descriptor;
  successorCatalogUnit = mkCatalogUnit successorDescriptor;
  thirdCatalogUnit = mkCatalogUnit thirdDescriptor;
  fullCatalog = [
    catalogUnit
    successorCatalogUnit
    thirdCatalogUnit
  ];
  stableCatalogUnit = mkCatalogUnit stableDescriptor;
  unrelatedCatalogUnit = mkCatalogUnit unrelatedDescriptor;
  configuredTarget = livepatchLib.mkConfiguredTarget {
    kernel = configuredKernel;
    kernelVersion = fixtureKernelVersion;
    toolchain = configuredKernel.stdenv.cc;
    zfsBuiltinPkg = null;
  };
  stableTargetKernel =
    if stableHasLivepatchMetadata then stableKernel else mkKernel stableKernelVersion "stable";
  stableConfiguredTarget = livepatchLib.mkConfiguredTarget {
    kernel = stableTargetKernel;
    kernelVersion = stableKernelVersion;
    toolchain = stableTargetKernel.stdenv.cc;
    zfsBuiltinPkg = null;
  };
  rootNormalizedCatalog = livepatchLib.normalizeCatalog {
    inherit builder;
    catalog = [ catalogUnit ];
    target = configuredTarget.kernelTarget;
  };
  normalizedCatalog = livepatchLib.normalizeCatalog {
    inherit builder;
    catalog = fullCatalog;
    target = configuredTarget.kernelTarget;
  };
  batches = map (unit: unit.batch) normalizedCatalog;
  batch = builtins.head batches;
  stableNormalizedCatalog = livepatchLib.normalizeCatalog {
    inherit builder;
    catalog = [ stableCatalogUnit ];
    target = stableConfiguredTarget.kernelTarget;
  };
  stableBatch = (builtins.head stableNormalizedCatalog).batch;
  stableRelease = stableBatch.release;
  expectedBatch = (builtins.head rootNormalizedCatalog).batch;
  assertRootIdentity =
    assert batch == expectedBatch;
    true;
  inherit (batch) installPath moduleName;
  function = builtins.head batch.build.expected.functions;
  mkModulePackage =
    selectedBatch:
    let
      selectedManifest = pkgs.writeText "${selectedBatch.moduleName}-manifest.json" (
        builtins.toJSON selectedBatch.manifest
      );
    in
    (pkgs.runCommand "${selectedBatch.moduleName}-synthetic-module" { nativeBuildInputs = [ pkgs.jq ]; }
      ''
        module="$out/${selectedBatch.installPath}"
        evidence="$out/share/vpsadminos-livepatch"
        mkdir -p "$(dirname "$module")" "$evidence"
        printf 'synthetic livepatch module %s bytes\n' ${lib.escapeShellArg selectedBatch.release} > "$module"
        sha=$(sha256sum "$module" | cut -d ' ' -f 1)
        cp ${selectedManifest} "$evidence/manifest.json"
        jq -n --arg name ${lib.escapeShellArg selectedBatch.moduleName} --arg sha "$sha" \
          '{
            buildInvocation: {
              flags: ["--non-replace"],
              nonReplaceRequested: true
            },
            module: { name: $name, sha256: $sha }
          }' > "$evidence/inspection.json"
        jq -n '{ schemaVersion: 1, matches: true, mismatches: {} }' \
          > "$evidence/closure.json"
      ''
    ).overrideAttrs
      {
        passthru = {
          batch = selectedBatch;
          kernelTarget = selectedBatch.kernelTarget;
          manifest = selectedBatch.manifest;
          targetIdentity = configuredTarget.targetBuild.identity;
        };
      };
  modulePackages = map mkModulePackage batches;
  modulePackagesByRelease = builtins.listToAttrs (
    lib.imap0 (index: selectedBatch: {
      name = selectedBatch.release;
      value = builtins.elemAt modulePackages index;
    }) batches
  );
  modulePackage = modulePackagesByRelease.${rootRelease};
  legacyBuilder = builder // {
    kpatchBuild = "/nix/store/cccccccccccccccccccccccccccccccc-previous-builder";
  };
  legacyBatch = livepatchLib.normalizeBatch {
    builder = legacyBuilder;
    inherit descriptor;
    predecessors = [ ];
    target = configuredTarget.kernelTarget;
  };
  legacyBytes = "synthetic livepatch module ${rootRelease} bytes\n";
  legacyNote = "legacy note";
  legacyInspection = {
    buildInvocation = {
      flags = [ "--non-replace" ];
      nonReplaceRequested = true;
    };
    module = {
      name = legacyBatch.moduleName;
      sha256 = builtins.hashString "sha256" legacyBytes;
    };
  };
  legacyClosure = {
    schemaVersion = 1;
    matches = true;
    mismatches = { };
  };
  legacyPackage =
    (pkgs.runCommand "${legacyBatch.moduleName}-retained-fixture" { } ''
      module="$out/${legacyBatch.installPath}"
      evidence="$out/share/vpsadminos-livepatch"
      mkdir -p "$(dirname "$module")" "$evidence"
      printf '%s' ${lib.escapeShellArg legacyBytes} > "$module"
      printf '%s' ${lib.escapeShellArg (builtins.toJSON legacyBatch.manifest)} > "$evidence/manifest.json"
      printf '%s' ${lib.escapeShellArg (builtins.toJSON legacyInspection)} > "$evidence/inspection.json"
      printf '%s' ${lib.escapeShellArg (builtins.toJSON legacyClosure)} > "$evidence/closure.json"
      printf '%s' ${lib.escapeShellArg legacyNote} > "$evidence/build-id.note"
    '').overrideAttrs
      {
        passthru = {
          batch = legacyBatch;
          manifest = legacyBatch.manifest;
          kernelTarget = legacyBatch.kernelTarget;
          targetIdentity = configuredTarget.targetBuild.identity;
        };
      };
  legacyCompatibility = {
    acceptedBoots = [
      {
        kernelImage = "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-linux-${fixtureKernelVersion}/bzImage";
        kernelImageSha256 = builtins.hashString "sha256" "fixture older kernel image";
        kernelNotesSha256 = builtins.hashString "sha256" "fixture older kernel notes";
        sourceRevision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
        nixpkgsRevision = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
      }
    ];
    canonical = {
      inherit (batch) moduleName inputDigest;
      targetId = batch.kernelTarget.id;
      manifestSha256 = builtins.hashString "sha256" (builtins.toJSON batch.manifest);
      moduleSha256 = builtins.hashString "sha256" legacyBytes;
      buildIdHex = "63616e6f6e6963616c206e6f7465";
    };
    artifact = {
      producer = "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-${legacyBatch.moduleName}-1";
      deriver = "/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-${legacyBatch.moduleName}-1.drv";
      narUrl = "https://cache.vpsadminos.org/nar/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-fixture.nar";
      narSha256 = builtins.hashString "sha256" "synthetic NAR";
      narSize = 1;
      inherit (legacyBatch)
        moduleName
        installPath
        inputDigest
        producerDigest
        ;
      kpatchBuild = legacyBuilder.kpatchBuild;
      moduleSha256 = builtins.hashString "sha256" legacyBytes;
      manifestSha256 = builtins.hashString "sha256" (builtins.toJSON legacyBatch.manifest);
      inspectionSha256 = builtins.hashString "sha256" (builtins.toJSON legacyInspection);
      closureSha256 = builtins.hashString "sha256" (builtins.toJSON legacyClosure);
      buildIdHex = "6c6567616379206e6f7465";
      buildIdSha256 = builtins.hashString "sha256" legacyNote;
    };
    equivalence = {
      scope = "exact-release-1-filter-object-builder-change";
      reference = "fixture/explicit-published-predecessor";
      elfSectionComparisonSha256 = builtins.hashString "sha256" "synthetic exact comparison";
    };
  };
  compatibilityDeclaration = {
    schemaVersion = 1;
    variants = [ legacyCompatibility ];
  };
  compatibilityCatalogUnit = catalogUnit // {
    compatibility = compatibilityDeclaration;
  };
  invalidCompatibility =
    declaration:
    !(builtins.tryEval (
      builtins.deepSeq (livepatchLib.normalizeCompatibility { inherit batch declaration; }) true
    )).success;
  otherConfiguredTarget = livepatchLib.mkConfiguredTarget {
    kernel = mkKernel fixtureKernelVersion "different-target";
    kernelVersion = fixtureKernelVersion;
    toolchain = "/nix/store/synthetic-other-toolchain";
    zfsBuiltinPkg = null;
  };
  scopeCompatibility =
    target: declaration:
    (builtins.head (
      livepatchLib.normalizeCatalog {
        inherit builder target;
        catalog = [ (catalogUnit // { compatibility = declaration; }) ];
      }
    )).compatibility;
  invalidScopedCompatibility =
    target: declaration:
    !(builtins.tryEval (builtins.deepSeq (scopeCompatibility target declaration) true)).success;
  offTargetMutations = [
    { extra = true; }
    { canonical = { }; }
    { artifact = { }; }
    { acceptedBoots = false; }
    {
      canonical = legacyCompatibility.canonical // {
        targetId = "Invalid_target";
      };
    }
    {
      canonical = legacyCompatibility.canonical // {
        targetId = null;
      };
    }
    {
      canonical = legacyCompatibility.canonical // {
        moduleName = "wrong";
      };
    }
    {
      canonical = legacyCompatibility.canonical // {
        buildIdHex = "zz";
      };
    }
    {
      artifact = legacyCompatibility.artifact // {
        buildIdHex = "zz";
      };
    }
    {
      artifact = legacyCompatibility.artifact // {
        producer = "/tmp/mutable";
      };
    }
    {
      artifact = legacyCompatibility.artifact // {
        deriver = legacyCompatibility.artifact.producer;
      };
    }
    {
      artifact = legacyCompatibility.artifact // {
        kpatchBuild = "/tmp/mutable";
      };
    }
    {
      artifact = legacyCompatibility.artifact // {
        narUrl = "https://untrusted.invalid/fixture.nar";
      };
    }
    {
      artifact = legacyCompatibility.artifact // {
        narSize = 0;
      };
    }
    {
      artifact = legacyCompatibility.artifact // {
        moduleName = "wrong";
      };
    }
    {
      artifact = legacyCompatibility.artifact // {
        installPath = "../wrong";
      };
    }
    {
      equivalence = legacyCompatibility.equivalence // {
        extra = true;
      };
    }
    {
      equivalence = legacyCompatibility.equivalence // {
        scope = "same-version";
      };
    }
    {
      acceptedBoots = [
        ((builtins.head legacyCompatibility.acceptedBoots) // { kernelNotesSha256 = "bad"; })
      ];
    }
  ]
  ++
    map
      (field: {
        canonical = legacyCompatibility.canonical // {
          ${field} = "bad";
        };
      })
      [
        "inputDigest"
        "manifestSha256"
        "moduleSha256"
      ]
  ++
    map
      (field: {
        artifact = legacyCompatibility.artifact // {
          ${field} = "bad";
        };
      })
      [
        "narSha256"
        "inputDigest"
        "producerDigest"
        "moduleSha256"
        "manifestSha256"
        "inspectionSha256"
        "closureSha256"
        "buildIdSha256"
      ];
  offTargetBootMutations =
    map
      (mutation: {
        acceptedBoots = [ ((builtins.head legacyCompatibility.acceptedBoots) // mutation) ];
      })
      [
        { extra = true; }
        { kernelImage = "/tmp/mutable"; }
        { kernelImageSha256 = "bad"; }
        { sourceRevision = "bad"; }
        { nixpkgsRevision = "bad"; }
      ]
    ++ [
      { acceptedBoots = [ { } ]; }
      { acceptedBoots = legacyCompatibility.acceptedBoots ++ legacyCompatibility.acceptedBoots; }
    ];
  mutateLegacyPackage =
    name: mutation:
    pkgs.runCommand name { nativeBuildInputs = [ pkgs.jq ]; } ''
      cp -R ${legacyPackage}/. "$out"
      chmod -R u+w "$out"
      ${mutation}
    '';
  wrongLegacyBytes = mutateLegacyPackage "retained-fixture-wrong-bytes" ''
    printf 'changed module' > "$out/${legacyBatch.installPath}"
    sha=$(sha256sum "$out/${legacyBatch.installPath}" | cut -d' ' -f1)
    jq --arg sha "$sha" '.module.sha256 = $sha' "$out/share/vpsadminos-livepatch/inspection.json" > "$out/changed-inspection"
    mv "$out/changed-inspection" "$out/share/vpsadminos-livepatch/inspection.json"
  '';
  wrongLegacyManifest = mutateLegacyPackage "retained-fixture-wrong-manifest" ''
    printf '{}' > "$out/share/vpsadminos-livepatch/manifest.json"
  '';
  wrongLegacyInspection = mutateLegacyPackage "retained-fixture-wrong-inspection" ''
    printf '{}' > "$out/share/vpsadminos-livepatch/inspection.json"
  '';
  wrongLegacyClosure = mutateLegacyPackage "retained-fixture-wrong-closure" ''
    printf '{}' > "$out/share/vpsadminos-livepatch/closure.json"
  '';
  mutateModulePackage =
    name: mutation:
    (pkgs.runCommand name { nativeBuildInputs = [ pkgs.jq ]; } ''
      cp -R ${modulePackage}/. "$out"
      chmod -R u+w "$out"
      ${mutation}
    '').overrideAttrs
      {
        passthru = {
          inherit batch;
          kernelTarget = batch.kernelTarget;
          manifest = batch.manifest;
          targetIdentity = configuredTarget.targetBuild.identity;
        };
      };
  alterModulePackage =
    name: jqFilter:
    mutateModulePackage name ''
      inspection="$out/share/vpsadminos-livepatch/inspection.json"
      jq ${lib.escapeShellArg jqFilter} "$inspection" > "$inspection.tmp"
      mv "$inspection.tmp" "$inspection"
    '';
  replaceRequestedPackage = alterModulePackage "${moduleName}-replace-requested" ''
    .buildInvocation = {
      flags: [],
      nonReplaceRequested: false
    }
  '';
  wrongIdentityPackage = alterModulePackage "${moduleName}-wrong-identity" ''
    .module.name = "wrong_module"
  '';
  missingArtifactPackage = mutateModulePackage "${moduleName}-missing-artifact" ''
    rm "$out/${batch.installPath}"
  '';
  wrongManifestPackage = mutateModulePackage "${moduleName}-wrong-manifest" ''
    printf '{}\n' > "$out/share/vpsadminos-livepatch/manifest.json"
  '';
  wrongHashPackage = alterModulePackage "${moduleName}-wrong-hash" ''
    .module.sha256 = "0000000000000000000000000000000000000000000000000000000000000000"
  '';
  malformedInspectionPackage = mutateModulePackage "${moduleName}-malformed-inspection" ''
    printf '{\n' > "$out/share/vpsadminos-livepatch/inspection.json"
  '';
  malformedClosurePackage = mutateModulePackage "${moduleName}-malformed-closure" ''
    printf '{\n' > "$out/share/vpsadminos-livepatch/closure.json"
  '';
  unreadableInspectionPackage = mutateModulePackage "${moduleName}-unreadable-inspection" ''
    rm "$out/share/vpsadminos-livepatch/inspection.json"
    ln -s /proc/self/mem "$out/share/vpsadminos-livepatch/inspection.json"
  '';
  unreadableClosurePackage = mutateModulePackage "${moduleName}-unreadable-closure" ''
    rm "$out/share/vpsadminos-livepatch/closure.json"
    ln -s /proc/self/mem "$out/share/vpsadminos-livepatch/closure.json"
  '';
  unreadableHashPackage = mutateModulePackage "${moduleName}-unreadable-hash" ''
    rm "$out/${batch.installPath}"
    ln -s /proc/self/mem "$out/${batch.installPath}"
  '';
  kernelImage = pkgs.writeText "synthetic-kernel-image" "synthetic kernel image\n";
  kernelNotes = pkgs.writeText "synthetic-kernel-notes" "synthetic kernel notes\n";
  selectSyntheticBatch = lib.concatMapStringsSep "\n" (selectedBatch: ''
    ${lib.escapeShellArg selectedBatch.moduleName})
      ordinal=${toString selectedBatch.unameLevel.releaseOrdinal}
      published_release=${lib.escapeShellArg selectedBatch.unameLevel.publishedRelease}
      rollback_release=${lib.escapeShellArg selectedBatch.unameLevel.rollbackRelease}
      ;;
  '') (batches ++ [ legacyBatch ]);
  fakeInsmod = pkgs.writeShellScript "livepatch-synthetic-insmod" ''
    root=${lib.escapeShellArg testRoot}
    module_file="$1"
    module_base="''${module_file##*/}"
    module_name="''${module_base%.ko}"
    case "$module_name" in
      ${selectSyntheticBatch}
      *) echo "unexpected module $module_name" >&2; exit 2 ;;
    esac
    patch="$root/sys/kernel/livepatch/$module_name"
    control="$root/control"
    sys_module="$root/sys/module/$module_name"
    scenario=$(cat "$control/scenario")
    order=
    if [ -f "$control/insmod-order" ]; then
      order=$(cat "$control/insmod-order")
    fi
    printf '%s%s\n' "$order" "$ordinal" > "$control/insmod-order"
    if [ "$scenario" = "insmod-rejection-$ordinal" ]; then
      echo 'synthetic insertion rejected' >&2
      exit 2
    fi
    mkdir -p "$sys_module/notes"
    if [ "$module_name" = ${lib.escapeShellArg legacyBatch.moduleName} ]; then
      printf '%s' ${lib.escapeShellArg legacyNote} > "$sys_module/notes/.note.gnu.build-id"
    else
      printf 'canonical note' > "$sys_module/notes/.note.gnu.build-id"
    fi
    printf '%s\n' "$module_name" >> "$control/insmod-names"

    write_state() {
      mkdir -p "$patch/vmlinux/synthetic_target,1"
      printf '%s\n' "$1" > "$patch/enabled"
      printf '%s\n' "$2" > "$patch/transition"
      printf '%s\n' "$3" > "$patch/replace"
      printf '%s\n' "$4" > "$patch/vmlinux/patched"
    }

    case "$scenario:$ordinal" in
      insmod-failure-*:$ordinal)
        failure_ordinal="''${scenario##*-}"
        if [ "$failure_ordinal" = "$ordinal" ]; then
          write_state 1 1 0 1
          exit 1
        fi
        write_state 1 0 0 1
        printf '%s\n' "$published_release" > "$control/uname"
        ;;
      timeout-*:$ordinal)
        failure_ordinal="''${scenario##*-}"
        if [ "$failure_ordinal" = "$ordinal" ]; then
          write_state 1 1 0 1
        else
          write_state 1 0 0 1
          printf '%s\n' "$published_release" > "$control/uname"
        fi
        ;;
      replace-*:$ordinal)
        failure_ordinal="''${scenario##*-}"
        if [ "$failure_ordinal" = "$ordinal" ]; then
          write_state 1 0 1 1
        else
          write_state 1 0 0 1
          printf '%s\n' "$published_release" > "$control/uname"
        fi
        ;;
      malformed-*:$ordinal)
        failure_ordinal="''${scenario##*-}"
        write_state 1 0 0 1
        if [ "$failure_ordinal" = "$ordinal" ]; then
          printf 'malformed\n' > "$patch/enabled"
        else
          printf '%s\n' "$published_release" > "$control/uname"
        fi
        ;;
      missing-state-*:$ordinal)
        failure_ordinal="''${scenario##*-}"
        write_state 1 0 0 1
        if [ "$failure_ordinal" = "$ordinal" ]; then
          rm "$patch/enabled"
        else
          printf '%s\n' "$published_release" > "$control/uname"
        fi
        ;;
      missing-coverage-*:$ordinal)
        failure_ordinal="''${scenario##*-}"
        write_state 1 0 0 1
        printf '%s\n' "$published_release" > "$control/uname"
        if [ "$failure_ordinal" = "$ordinal" ]; then
          printf '0\n' > "$patch/vmlinux/patched"
          rm -rf "$patch/vmlinux/synthetic_target,1"
        fi
        ;;
      wrong-uname-*:$ordinal)
        failure_ordinal="''${scenario##*-}"
        write_state 1 0 0 1
        if [ "$failure_ordinal" != "$ordinal" ]; then
          printf '%s\n' "$published_release" > "$control/uname"
        fi
        ;;
      forward-read-*:$ordinal)
        write_state 1 0 0 1
        if [ "''${scenario##*-}" = "$ordinal" ]; then
          printf '1\n' > "$patch/transition"
          printf '%s\n' "$patch/transition" > "$control/forward-read-file"
          printf '%s\n' "$published_release" > "$control/forward-read-release"
        else
          printf '%s\n' "$published_release" > "$control/uname"
        fi
        ;;
      delayed-*:$ordinal)
        failure_ordinal="''${scenario##*-}"
        if [ "$failure_ordinal" = "$ordinal" ]; then
          write_state 1 1 0 1
          (
            sleep 0.10
            printf '%s\n' "$published_release" > "$control/uname"
            printf '0\n' > "$patch/transition"
          ) &
        else
          write_state 1 0 0 1
          printf '%s\n' "$published_release" > "$control/uname"
        fi
        ;;
      stable:*|serialized:*|marker-publication-failure-*:$ordinal)
        write_state 1 0 0 1
        printf '%s\n' "$published_release" > "$control/uname"
        ;;
      *)
        echo "unknown synthetic scenario $scenario for ordinal $ordinal" >&2
        exit 2
        ;;
    esac
  '';
  fakeDate = pkgs.writeShellScript "livepatch-synthetic-date" ''
    root=${lib.escapeShellArg testRoot}
    for transition_file in "$root"/sys/kernel/livepatch/*/transition; do
      [ -e "$transition_file" ] || continue
      transition=$(cat "$transition_file")
      if [ "$transition" != 0 ]; then
        echo "applied-at requested while transition=$transition" >&2
        exit 1
      fi
    done
    count=0
    if [ -f "$root/control/date-count" ]; then
      count=$(cat "$root/control/date-count")
    fi
    scenario=$(cat "$root/control/scenario")
    if [ "$scenario" = "marker-publication-failure-$((count + 1))" ]; then
      echo "synthetic applied-marker publication failure" >&2
      exit 1
    fi
    printf '%s\n' "$((count + 1))" > "$root/control/date-count"
    printf '2026-11-12T12:00:00Z\n'
  '';
  fakeUname = pkgs.writeShellScript "livepatch-synthetic-uname" ''
    test "$1" = -r
    cat ${lib.escapeShellArg "${testRoot}/control/uname"}
  '';
  fakeDisable = pkgs.writeShellScript "livepatch-synthetic-disable" ''
    root=${lib.escapeShellArg testRoot}
    patch="''${1%/enabled}"
    module_name="''${patch##*/}"
    case "$module_name" in
      ${selectSyntheticBatch}
      *) echo "unexpected module $module_name" >&2; exit 2 ;;
    esac
    control="$root/control"
    scenario=$(cat "$control/scenario")
    order=
    if [ -f "$control/disable-order" ]; then
      order=$(cat "$control/disable-order")
    fi
    printf '%s%s\n' "$order" "$ordinal" > "$control/disable-order"

    case "$scenario:$ordinal" in
      reverse-read-*:$ordinal)
        printf '0\n' > "$1"
        if [ "''${scenario##*-}" = "$ordinal" ]; then
          printf '1\n' > "$patch/transition"
          printf '%s\n' "$patch/enabled" > "$control/reverse-read-file"
          printf '%s\n' "$rollback_release" > "$control/reverse-read-release"
        else
          printf '%s\n' "$rollback_release" > "$control/uname"
          rm -rf "$patch"
        fi
        ;;
      reverse-timeout-*:$ordinal)
        failure_ordinal="''${scenario##*-}"
        printf '0\n' > "$1"
        printf '1\n' > "$patch/transition"
        if [ "$failure_ordinal" != "$ordinal" ]; then
          printf '%s\n' "$rollback_release" > "$control/uname"
          printf '0\n' > "$patch/transition"
          rm -rf "$patch"
        fi
        ;;
      disable-failure-*:$ordinal)
        failure_ordinal="''${scenario##*-}"
        if [ "$failure_ordinal" = "$ordinal" ]; then
          exit 1
        fi
        printf '0\n' > "$1"
        printf '%s\n' "$rollback_release" > "$control/uname"
        rm -rf "$patch"
        ;;
      reverse-stable:*|cancel-forward-completion-race:*|rmmod-failure-*:$ordinal)
        if [ "$scenario" = cancel-forward-completion-race ]; then
          printf '%s\n' "$published_release" > "$control/uname"
          printf 'published\n' > "$control/cancel-forward-race"
        fi
        printf '0\n' > "$1"
        printf '1\n' > "$patch/transition"
        printf '%s\n' "$rollback_release" > "$control/uname"
        printf '0\n' > "$patch/transition"
        rm -rf "$patch"
        ;;
      *)
        echo "unexpected disable scenario $scenario" >&2
        exit 2
        ;;
    esac
  '';
  fakeRmmod = pkgs.writeShellScript "livepatch-synthetic-rmmod" ''
    root=${lib.escapeShellArg testRoot}
    control="$root/control"
    module_name="$1"
    case "$module_name" in
      ${selectSyntheticBatch}
      *) echo "unexpected module $module_name" >&2; exit 2 ;;
    esac
    order=
    if [ -f "$control/rmmod-order" ]; then
      order=$(cat "$control/rmmod-order")
    fi
    printf '%s%s\n' "$order" "$ordinal" > "$control/rmmod-order"
    printf '%s\n' "$module_name" >> "$control/rmmod-names"
    scenario=$(cat "$control/scenario")
    if [ "$scenario" = "rmmod-failure-$ordinal" ]; then
      exit 1
    fi
    rm -rf "$root/sys/module/$module_name"
  '';

  # Intercept only a read armed by fakeDisable, after the real enabled read.
  # No worker or timing assumption is needed to remove state between reads.
  stateReadCat = pkgs.writeShellScript "livepatch-synthetic-state-cat" ''
    control=${lib.escapeShellArg "${testRoot}/control"}
    if [ "$#" -eq 1 ] && [ -f "$control/forward-read-file" ] &&
       [ "$1" = "$(${pkgs.coreutils}/bin/cat "$control/forward-read-file")" ]; then
      ${pkgs.coreutils}/bin/cat "$1" || exit
      rm "$control/forward-read-file"
      printf '%s\n' "$1" > "$control/forward-read-observed"
      printf '0\n' > "$1"
      scenario=$(${pkgs.coreutils}/bin/cat "$control/scenario")
      case "$scenario" in
        forward-read-wrong-uname-*) printf 'wrong-release\n' > "$control/uname" ;;
        *) ${pkgs.coreutils}/bin/cat "$control/forward-read-release" > "$control/uname" ;;
      esac
      case "$scenario" in
        forward-read-missing-coverage-*) printf '0\n' > "''${1%/transition}/vmlinux/patched" ;;
      esac
      exit 0
    fi
    if [ "$#" -eq 1 ] && [ -f "$control/reverse-read-file" ] &&
       [ "$1" = "$(${pkgs.coreutils}/bin/cat "$control/reverse-read-file")" ]; then
      ${pkgs.coreutils}/bin/cat "$1" || exit
      rm "$control/reverse-read-file"
      patch="''${1%/enabled}"
      scenario=$(${pkgs.coreutils}/bin/cat "$control/scenario")
      release=$(${pkgs.coreutils}/bin/cat "$control/reverse-read-release")
      printf '%s\n' "$1" > "$control/reverse-read-observed"
      case "$scenario" in
        reverse-read-missing-*) rm "$patch/transition" ;;
        reverse-read-unreadable-*)
          printf '%s\n' "$patch/transition" > "$control/unreadable-state-file"
          ;;
        reverse-read-invalid-*) printf 'invalid\n' > "$patch/transition" ;;
        *)
          rm -rf "$patch"
          case "$scenario" in
            reverse-read-wrong-release-*) printf 'wrong-release\n' > "$control/uname" ;;
            reverse-read-no-release-*) rm "$control/uname" ;;
            *) printf '%s\n' "$release" > "$control/uname" ;;
          esac
          case "$scenario" in
            reverse-read-file-*) printf 'unexpected\n' > "$patch" ;;
            reverse-read-symlink-*) ln -s "$patch-missing" "$patch" ;;
            reverse-read-inaccessible-root-*) chmod 000 "''${patch%/*}" ;;
          esac
          ;;
      esac
      exit 0
    fi
    if [ "$#" -eq 1 ] && [ -f "$control/unreadable-state-file" ] &&
       [ "$1" = "$(${pkgs.coreutils}/bin/cat "$control/unreadable-state-file")" ]; then
      exit 42
    fi
    exec ${pkgs.coreutils}/bin/cat "$@"
  '';
  stateReadCoreutils = pkgs.symlinkJoin {
    name = "livepatch-synthetic-coreutils";
    paths = [ pkgs.coreutils ];
    postBuild = ''
      rm "$out/bin/cat"
      ln -s ${stateReadCat} "$out/bin/cat"
    '';
  };

  syntheticLivepatchTest = {
    catalog = fullCatalog;
    inherit builder;
    kpatchBuild = builder.kpatchBuild;
    livepatchModule =
      {
        batch,
        kpatchBuild,
        targetBuild,
      }:
      assert toString kpatchBuild == builder.kpatchBuild;
      assert targetBuild == configuredTarget.targetBuild;
      modulePackagesByRelease.${batch.release};
    inherit kernelImage kernelNotes;
    runtime = {
      appliedDir = "${testRoot}/run/vpsadminos/livepatches";
      procRoot = "${testRoot}/proc";
      enable = pkgs.writeShellScript "livepatch-synthetic-enable" ''
        patch="''${1%/enabled}"
        name="''${patch##*/}"
        case "$name" in
          ${selectSyntheticBatch}
          *) exit 2 ;;
        esac
        printf '%s\n' "$ordinal" >> ${lib.escapeShellArg "${testRoot}/control/enable-order"}
        if [ "$(cat ${lib.escapeShellArg "${testRoot}/control/scenario"})" = cancel-lost-race ]; then
          rm -rf "$patch"
          printf '%s\n' "$rollback_release" > ${lib.escapeShellArg "${testRoot}/control/uname"}
          exit 1
        fi
        printf '1\n' > "$1"
        printf '0\n' > "$patch/transition"
        printf '%s\n' "$published_release" > ${lib.escapeShellArg "${testRoot}/control/uname"}
      '';
      date = fakeDate;
      disable = fakeDisable;
      insmod = fakeInsmod;
      livepatchRoot = "${testRoot}/sys/kernel/livepatch";
      lockFile = "${testRoot}/run/lock/vpsadminos-livepatch";
      modulesRoot = "${testRoot}/lib/modules";
      bootedModulesTree = "${testRoot}/run/booted-system/kernel-modules";
      storeRoot = "${testRoot}/nix/store";
      pollAttempts = 5;
      pollInterval = "0.05";
      rmmod = fakeRmmod;
      sysModuleRoot = "${testRoot}/sys/module";
      uname = fakeUname;
    };
  };
  compatibilityTest = syntheticLivepatchTest // {
    catalog = [
      compatibilityCatalogUnit
      successorCatalogUnit
      thirdCatalogUnit
    ];
    retainedModule =
      { artifact }:
      assert artifact == legacyCompatibility.artifact;
      legacyPackage;
  };
  legacyOwnerTest = syntheticLivepatchTest // {
    catalog = [ catalogUnit ];
    builder = legacyBuilder;
    kpatchBuild = legacyBuilder.kpatchBuild;
    livepatchModule =
      { batch, ... }:
      assert batch == legacyBatch;
      legacyPackage;
  };
  compatibilityPackageTest = package: compatibilityTest // { retainedModule = _: package; };
  emptyCatalogTest = syntheticLivepatchTest // {
    catalog = [ ];
  };
  alteredUnrelatedCatalogTest = syntheticLivepatchTest // {
    catalog = [ unrelatedCatalogUnit ];
  };
  rootOnlyTest = syntheticLivepatchTest // {
    catalog = [ catalogUnit ];
  };
  activationRecorder = pkgs.writeShellScript "livepatch-activation-recorder" ''
    root="''${LIVEPATCH_ACTIVATION_TEST_ROOT:?}"
    mkdir -p "$root"
    count=0
    if [ -f "$root/count" ]; then
      count=$(cat "$root/count")
    fi
    printf '%s\n' "$((count + 1))" > "$root/count"
    printf '%s\n' "$*" >> "$root/calls"
    if [ -e "$root/fail" ]; then
      exit 42
    fi
  '';
  activationLivepatchTest = syntheticLivepatchTest // {
    manager = activationRecorder;
  };
  mkModuleTest =
    package:
    syntheticLivepatchTest
    // {
      livepatchModule =
        {
          batch,
          kpatchBuild,
          targetBuild,
        }:
        assert toString kpatchBuild == builder.kpatchBuild;
        assert targetBuild == configuredTarget.targetBuild;
        if batch.release == rootRelease then package else modulePackagesByRelease.${batch.release};
    };
  stableProductionCallerTest = syntheticLivepatchTest // {
    catalog = [ stableCatalogUnit ];
    livepatchModule =
      {
        batch,
        kpatchBuild,
        targetBuild,
      }:
      assert batch == stableBatch;
      assert toString kpatchBuild == builder.kpatchBuild;
      assert targetBuild == stableConfiguredTarget.targetBuild;
      modulePackage
      // {
        inherit batch;
        kernelTarget = batch.kernelTarget;
        manifest = batch.manifest;
        targetIdentity = targetBuild.identity;
      };
  };
  ordinalTwoTest = syntheticLivepatchTest // {
    catalog = [ (mkCatalogUnit successorDescriptor) ];
  };
  gapTest = syntheticLivepatchTest // {
    catalog = [ (mkCatalogUnit gapDescriptor) ];
  };
  multiReleaseTest = syntheticLivepatchTest // {
    catalog = [
      catalogUnit
      (mkCatalogUnit successorDescriptor)
    ];
  };
  serviceModuleArgs = builtins.functionArgs (import ../default.nix);
  mkSpecialArgs =
    livepatchTest:
    {
      pkgs = pkgs // {
        coreutils = stateReadCoreutils;
      };
      utils = { };
    }
    // lib.optionalAttrs (livepatchTest != null) { inherit livepatchTest; };
  evalService =
    {
      kernelVersion ? fixtureKernelVersion,
      kernelPackage ? mkKernel kernelVersion "${lib.replaceStrings [ "." ] [ "-" ] kernelVersion}",
      livepatchTest ? null,
      loadOnBoot ? true,
      loadOnSwitch ? false,
      autoApproveTaskPause ? false,
    }:
    (lib.evalModules {
      specialArgs = mkSpecialArgs livepatchTest;
      modules = [
        ../default.nix
        {
          options = {
            boot.kernelPackage = lib.mkOption { type = lib.types.attrs; };
            boot.kernelVersion = lib.mkOption { type = lib.types.str; };
            boot.kernelBuild = lib.mkOption { type = lib.types.raw; };
            boot.postBootCommands = lib.mkOption {
              type = lib.types.lines;
              default = "";
            };
            boot.zfsBuiltin = lib.mkOption { type = lib.types.bool; };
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
            system.build = lib.mkOption {
              type = lib.types.attrsOf lib.types.unspecified;
              default = { };
            };
            system.activationScripts = lib.mkOption {
              type = lib.types.attrsOf lib.types.unspecified;
              default = { };
            };
          };
          config = {
            boot = {
              inherit kernelPackage;
              inherit kernelVersion;
              kernelBuild.pkgs = pkgs;
              zfsBuiltin = false;
            };
            services.live-patches = {
              enable = true;
              inherit loadOnBoot loadOnSwitch autoApproveTaskPause;
            };
          };
        }
      ];
    }).config;
  compatibilityConfig = evalService {
    kernelVersion = fixtureKernelVersion;
    kernelPackage = configuredKernel;
    livepatchTest = compatibilityTest;
    loadOnBoot = false;
    loadOnSwitch = false;
  };
  legacyOwnerConfig = evalService {
    kernelVersion = fixtureKernelVersion;
    kernelPackage = configuredKernel;
    livepatchTest = legacyOwnerTest;
  };
  brokenCompatibilityManagers =
    map
      (
        package:
        (evalService {
          kernelVersion = fixtureKernelVersion;
          kernelPackage = configuredKernel;
          livepatchTest = compatibilityPackageTest package;
        }).system.build.livePatchManager
      )
      [
        wrongLegacyBytes
        wrongLegacyManifest
        wrongLegacyInspection
        wrongLegacyClosure
      ];
  compatibilityMetadata = builtins.fromJSON (
    builtins.unsafeDiscardStringContext
      compatibilityConfig.environment.etc."vpsadminos/livepatch-monitor.json".text
  );
  legacyNamesFile = pkgs.writeText "livepatch-compatibility-names.json" (
    builtins.toJSON {
      module = legacyBatch.moduleName;
      canonicalModule = batch.moduleName;
      note = legacyNote;
    }
  );
  emptyPrivateCatalogConfig = evalService {
    livepatchTest = emptyCatalogTest;
  };
  alteredUnrelatedCatalogConfig = evalService {
    kernelVersion = fixtureKernelVersion;
    kernelPackage = configuredKernel;
    livepatchTest = alteredUnrelatedCatalogTest;
  };
  aggregateConfig = evalService {
    kernelVersion = "6.12.48";
    livepatchTest = syntheticLivepatchTest;
  };
  retiredConfig = evalService {
    kernelVersion = "6.12.95";
    livepatchTest = syntheticLivepatchTest;
  };
  genericConfig = evalService {
    kernelVersion = fixtureKernelVersion;
    kernelPackage = configuredKernel;
    livepatchTest = syntheticLivepatchTest;
  };
  rootOnlyConfig = evalService {
    kernelVersion = fixtureKernelVersion;
    kernelPackage = configuredKernel;
    livepatchTest = rootOnlyTest;
  };
  mkPolicyConfig =
    loadOnBoot: loadOnSwitch:
    evalService {
      kernelVersion = fixtureKernelVersion;
      kernelPackage = configuredKernel;
      livepatchTest = activationLivepatchTest;
      inherit loadOnBoot loadOnSwitch;
    };
  approvedPolicy = evalService {
    kernelPackage = configuredKernel;
    livepatchTest = activationLivepatchTest;
    autoApproveTaskPause = true;
  };
  approvedBoot = pkgs.writeText "livepatch-approved-boot" approvedPolicy.boot.postBootCommands;
  policy00 = mkPolicyConfig false false;
  policy01 = mkPolicyConfig false true;
  policy10 = mkPolicyConfig true false;
  policy11 = mkPolicyConfig true true;
  policies = [
    policy00
    policy01
    policy10
    policy11
  ];
  policyIdentity =
    policy:
    lib.mapAttrs (_release: module: {
      inherit (module)
        drvPath
        kernelTarget
        manifest
        targetIdentity
        ;
      inherit (module.batch)
        inputDigest
        installPath
        moduleName
        producerDigest
        ;
      batch = module.batch;
    }) policy.system.build.livePatchModules;
  policyIdentity0 = policyIdentity policy00;
  oldRuntimeResult = builtins.tryEval (
    builtins.deepSeq (livepatchLib.normalizeCatalog {
      inherit builder;
      catalog = [
        (mkCatalogUnit (
          descriptor
          // {
            runtime = descriptor.runtime // {
              bootAutoload = false;
            };
          }
        ))
      ];
      target = configuredTarget.kernelTarget;
    }) true
  );
  boot10 = pkgs.writeText "livepatch-activation-boot-10" policy10.boot.postBootCommands;
  boot11 = pkgs.writeText "livepatch-activation-boot-11" policy11.boot.postBootCommands;
  switch01 = pkgs.writeText "livepatch-activation-switch-01" (
    policy01.system.activationScripts.livePatches.text
  );
  switch11 = pkgs.writeText "livepatch-activation-switch-11" (
    policy11.system.activationScripts.livePatches.text
  );
  replaceRequestedConfig = evalService {
    kernelVersion = fixtureKernelVersion;
    kernelPackage = configuredKernel;
    livepatchTest = mkModuleTest replaceRequestedPackage;
  };
  wrongIdentityConfig = evalService {
    kernelVersion = fixtureKernelVersion;
    kernelPackage = configuredKernel;
    livepatchTest = mkModuleTest wrongIdentityPackage;
  };
  missingArtifactConfig = evalService {
    kernelVersion = fixtureKernelVersion;
    kernelPackage = configuredKernel;
    livepatchTest = mkModuleTest missingArtifactPackage;
  };
  wrongManifestConfig = evalService {
    kernelVersion = fixtureKernelVersion;
    kernelPackage = configuredKernel;
    livepatchTest = mkModuleTest wrongManifestPackage;
  };
  wrongHashConfig = evalService {
    kernelVersion = fixtureKernelVersion;
    kernelPackage = configuredKernel;
    livepatchTest = mkModuleTest wrongHashPackage;
  };
  malformedInspectionConfig = evalService {
    kernelVersion = fixtureKernelVersion;
    kernelPackage = configuredKernel;
    livepatchTest = mkModuleTest malformedInspectionPackage;
  };
  malformedClosureConfig = evalService {
    kernelVersion = fixtureKernelVersion;
    kernelPackage = configuredKernel;
    livepatchTest = mkModuleTest malformedClosurePackage;
  };
  unreadableInspectionConfig = evalService {
    kernelVersion = fixtureKernelVersion;
    kernelPackage = configuredKernel;
    livepatchTest = mkModuleTest unreadableInspectionPackage;
  };
  unreadableClosureConfig = evalService {
    kernelVersion = fixtureKernelVersion;
    kernelPackage = configuredKernel;
    livepatchTest = mkModuleTest unreadableClosurePackage;
  };
  unreadableHashConfig = evalService {
    kernelVersion = fixtureKernelVersion;
    kernelPackage = configuredKernel;
    livepatchTest = mkModuleTest unreadableHashPackage;
  };
  mismatchedTargetResult = builtins.tryEval (
    (evalService {
      kernelVersion = fixtureKernelVersion;
      kernelPackage = mkKernel fixtureKernelVersion "b";
      livepatchTest = syntheticLivepatchTest;
    }).system.build.livePatchManager.drvPath
  );
  stableProductionConfig = evalService {
    kernelVersion = stableKernelVersion;
    kernelPackage = stableTargetKernel;
    livepatchTest = stableProductionCallerTest;
  };
  ordinalTwoResult = builtins.tryEval (
    (evalService {
      kernelVersion = fixtureKernelVersion;
      kernelPackage = configuredKernel;
      livepatchTest = ordinalTwoTest;
    }).system.build.livePatchManager.drvPath
  );
  gapResult = builtins.tryEval (
    (evalService {
      kernelVersion = fixtureKernelVersion;
      kernelPackage = configuredKernel;
      livepatchTest = gapTest;
    }).system.build.livePatchManager.drvPath
  );
  multiReleaseConfig = evalService {
    kernelVersion = fixtureKernelVersion;
    kernelPackage = configuredKernel;
    livepatchTest = multiReleaseTest;
  };
  genericMonitor = builtins.fromJSON (
    builtins.unsafeDiscardStringContext
      genericConfig.environment.etc."vpsadminos/livepatch-monitor.json".text
  );
  moduleNamesFile = pkgs.writeText "livepatch-synthetic-module-names.json" (
    builtins.toJSON (map (selectedBatch: selectedBatch.moduleName) batches)
  );
in

assert serviceModuleArgs ? specialArgs;
assert !(serviceModuleArgs ? livepatchTest);
assert !(mkSpecialArgs null ? livepatchTest);
assert (mkSpecialArgs syntheticLivepatchTest).livepatchTest == syntheticLivepatchTest;
assert
  if stableHasLivepatchMetadata then
    lib.all (
      value:
      builtins.elem value [
        "y"
        "n"
      ]
    ) (livepatchMetadata stableKernel)
  else
    livepatchMetadata stableKernel == missingLivepatchMetadata;
assert livepatchMetadata (providerKernel { }) == expectedLivepatchMetadata;
assert livepatchMetadata non612MetadataKernel == missingLivepatchMetadata;
assert livepatchMetadata wrongArchitectureMetadataKernel == missingLivepatchMetadata;
assert livepatchMetadata customDefconfigMetadataKernel == missingLivepatchMetadata;
assert livepatchMetadata legacyOverrideMetadataKernel == missingLivepatchMetadata;
assert livepatchMetadata structuredOverrideMetadataKernel == missingLivepatchMetadata;
assert livepatchMetadata rtMetadataKernel == missingLivepatchMetadata;
assert livepatchMetadata configPatchMetadataKernel == missingLivepatchMetadata;
assert livepatchMetadata structuredConfigPatchMetadataKernel == missingLivepatchMetadata;
assert livepatchMetadata hostOverrideMetadataKernel == missingLivepatchMetadata;
assert
  builtins.attrNames descriptor == [
    "build"
    "fixes"
    "kernelVersion"
    "lineage"
    "mode"
    "patches"
    "payloadRevision"
    "release"
    "runtime"
  ];
assert emptyCatalogTest.catalog == [ ];
assert !(emptyPrivateCatalogConfig.system.build ? livePatchModules);
assert !(emptyPrivateCatalogConfig.system.build ? livePatchManager);
assert !(emptyPrivateCatalogConfig.environment.etc ? "vpsadminos/livepatch-monitor.json");
assert emptyPrivateCatalogConfig.runit.services.live-patches.run == "sleep inf";
assert emptyPrivateCatalogConfig.runit.services.live-patches.finish == "";
assert alteredUnrelatedCatalogTest.catalog == [ unrelatedCatalogUnit ];
assert !(alteredUnrelatedCatalogConfig.system.build ? livePatchModules);
assert !(alteredUnrelatedCatalogConfig.system.build ? livePatchManager);
assert !(alteredUnrelatedCatalogConfig.environment.etc ? "vpsadminos/livepatch-monitor.json");
assert alteredUnrelatedCatalogConfig.runit.services.live-patches.run == "sleep inf";
assert alteredUnrelatedCatalogConfig.runit.services.live-patches.finish == "";
assert !(aggregateConfig.system.build ? livePatchModules);
assert !(aggregateConfig.system.build ? livePatchManager);
assert !(aggregateConfig.system.build ? livePatches);
assert aggregateConfig.runit.services.live-patches.run == "sleep inf";
assert aggregateConfig.runit.services.live-patches.finish == "";
assert !(aggregateConfig.environment.etc ? "vpsadminos/livepatch-monitor.json");
assert !(retiredConfig.system.build ? livePatchModules);
assert !(retiredConfig.system.build ? livePatchManager);
assert !(retiredConfig.system.build ? livePatches);
assert !(retiredConfig.environment.etc ? "vpsadminos/livepatch-monitor.json");
assert retiredConfig.runit.services.live-patches.run == "sleep inf";
assert retiredConfig.runit.services.live-patches.finish == "";
assert genericConfig.runit.services.live-patches.run == "sleep inf";
assert genericConfig.runit.services.live-patches.finish == "";
assert !policy11.services.live-patches.autoApproveTaskPause;
assert lib.hasInfix "load --yes" approvedPolicy.boot.postBootCommands;
assert policy00.boot.postBootCommands == "";
assert policy01.boot.postBootCommands == "";
assert !(policy00.system.activationScripts ? livePatches);
assert !(policy10.system.activationScripts ? livePatches);
assert policy00.services.live-patches.loadOnBoot == false;
assert policy00.services.live-patches.loadOnSwitch == false;
assert policy01.services.live-patches.loadOnBoot == false;
assert policy01.services.live-patches.loadOnSwitch == true;
assert policy10.services.live-patches.loadOnBoot == true;
assert policy10.services.live-patches.loadOnSwitch == false;
assert policy11.services.live-patches.loadOnBoot == true;
assert policy11.services.live-patches.loadOnSwitch == true;
assert lib.all (policy: policyIdentity policy == policyIdentity0) policies;
assert !oldRuntimeResult.success;
assert genericConfig.environment.etc."vpsadminos/livepatch-monitor.json".text != "";
assert genericConfig.system.build.livePatchModules.${rootRelease} == modulePackage;
assert !mismatchedTargetResult.success;
assert !ordinalTwoResult.success;
assert !gapResult.success;
assert
  builtins.attrNames multiReleaseConfig.system.build.livePatchModules == [
    rootRelease
    successorRelease
  ];
assert stableDescriptor.kernelVersion == stableKernelOwner.defaultVersion;
assert stableKernel.modDirVersion == stableKernelOwner.defaultVersion;
assert stableBatch.kernelTarget.kernelVersion == stableKernelOwner.defaultVersion;
assert
  stableProductionConfig.system.build.livePatchModules.${stableRelease}.kernelTarget
  == stableConfiguredTarget.kernelTarget;
assert
  stableProductionConfig.system.build.livePatchModules.${stableRelease}.targetIdentity
  == stableConfiguredTarget.targetBuild.identity;
assert otherConfiguredTarget.kernelTarget.id != batch.kernelTarget.id;
assert scopeCompatibility otherConfiguredTarget.kernelTarget compatibilityDeclaration == [ ];
assert
  builtins.length (scopeCompatibility configuredTarget.kernelTarget compatibilityDeclaration) == 1;
assert
  !(builtins.tryEval (
    builtins.deepSeq (livepatchLib.normalizeCompatibility {
      batch = batch // {
        kernelTarget = otherConfiguredTarget.kernelTarget;
      };
      declaration = compatibilityDeclaration;
    }) true
  )).success;
assert builtins.all (
  mutation:
  if
    invalidScopedCompatibility otherConfiguredTarget.kernelTarget {
      schemaVersion = 1;
      variants = [ (legacyCompatibility // mutation) ];
    }
  then
    true
  else
    throw "off-target mutation was accepted: ${builtins.toJSON mutation}"
) (offTargetMutations ++ offTargetBootMutations);
assert builtins.all
  (declaration: invalidScopedCompatibility otherConfiguredTarget.kernelTarget declaration)
  [
    (compatibilityDeclaration // { schemaVersion = 2; })
    (compatibilityDeclaration // { extra = true; })
    {
      schemaVersion = 1;
      variants = false;
    }
    {
      schemaVersion = 1;
      variants = [ false ];
    }
    {
      schemaVersion = 1;
      variants = [
        legacyCompatibility
        legacyCompatibility
      ];
    }
    {
      schemaVersion = 1;
      variants = [
        legacyCompatibility
        (
          legacyCompatibility
          // {
            artifact = legacyCompatibility.artifact // {
              producer = "/nix/store/cccccccccccccccccccccccccccccccc-another-producer";
            };
          }
        )
      ];
    }
    {
      schemaVersion = 1;
      variants = [
        legacyCompatibility
        (
          legacyCompatibility
          // {
            artifact = legacyCompatibility.artifact // {
              inputDigest = builtins.hashString "sha256" "different artifact";
              moduleName = "lp_612113_1_${
                builtins.substring 0 12 (builtins.hashString "sha256" "different artifact")
              }";
              installPath = "lib/modules/6.12.113/extra/lp_612113_1_${
                builtins.substring 0 12 (builtins.hashString "sha256" "different artifact")
              }.ko";
            };
          }
        )
      ];
    }
  ];
assert builtins.all
  (
    mutation:
    invalidScopedCompatibility configuredTarget.kernelTarget {
      schemaVersion = 1;
      variants = [ (legacyCompatibility // mutation) ];
    }
  )
  [
    {
      canonical = legacyCompatibility.canonical // {
        moduleName = "wrong";
      };
    }
    {
      canonical = legacyCompatibility.canonical // {
        inputDigest = builtins.hashString "sha256" "different";
      };
    }
    {
      canonical = legacyCompatibility.canonical // {
        manifestSha256 = builtins.hashString "sha256" "different";
      };
    }
    {
      artifact = legacyCompatibility.artifact // {
        manifestSha256 = builtins.hashString "sha256" "different";
      };
    }
  ];
assert compatibilityConfig.boot.postBootCommands == "";
assert !(compatibilityConfig.system.activationScripts ? livePatches);
assert compatibilityMetadata.schemaVersion == 3;
assert compatibilityMetadata.appliedMarkerDirectory == syntheticLivepatchTest.runtime.appliedDir;
assert
  compatibilityMetadata.acceptedBoots == map (boot: {
    inherit (boot) kernelImage kernelImageSha256 kernelNotesSha256;
    requiredModule = legacyBatch.moduleName;
  }) legacyCompatibility.acceptedBoots;
assert !(genericMonitor ? acceptedBoots);
assert
  (builtins.head (
    livepatchLib.normalizeCompatibility {
      inherit batch;
      declaration = compatibilityDeclaration // {
        variants = [ (builtins.removeAttrs legacyCompatibility [ "acceptedBoots" ]) ];
      };
    }
  )).acceptedBoots == [ ];
assert builtins.all
  (
    acceptedBoots:
    invalidCompatibility {
      schemaVersion = 1;
      variants = [ (legacyCompatibility // { inherit acceptedBoots; }) ];
    }
  )
  (
    [
      null
      { }
      [ null ]
      [ { } ]
      (legacyCompatibility.acceptedBoots ++ legacyCompatibility.acceptedBoots)
      [ (builtins.removeAttrs (builtins.head legacyCompatibility.acceptedBoots) [ "kernelNotesSha256" ]) ]
    ]
    ++ map (mutation: [ ((builtins.head legacyCompatibility.acceptedBoots) // mutation) ]) [
      {
        kernelImage = "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-linux-${fixtureKernelVersion}/../bzImage";
      }
      { kernelImage = "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-linux-0.0/bzImage"; }
      { kernelImage = "/tmp/kernel/bzImage"; }
      { kernelImage = null; }
      { kernelImageSha256 = "BAD"; }
      { kernelNotesSha256 = 1; }
      { sourceRevision = "short"; }
      { nixpkgsRevision = null; }
      { requiredModule = legacyBatch.moduleName; }
    ]
  );
assert !(genericMonitor ? appliedMarkerDirectory);
assert
  (builtins.head compatibilityMetadata.modules).acceptedVariants == [
    {
      module = batch.moduleName;
      buildIdHex = legacyCompatibility.canonical.buildIdHex;
    }
    {
      module = legacyBatch.moduleName;
      buildIdHex = legacyCompatibility.artifact.buildIdHex;
    }
  ];
assert invalidCompatibility (compatibilityDeclaration // { schemaVersion = 2; });
assert invalidCompatibility (
  compatibilityDeclaration
  // {
    variants = [
      legacyCompatibility
      legacyCompatibility
    ];
  }
);
assert builtins.all
  (
    mutation:
    invalidCompatibility {
      schemaVersion = 1;
      variants = [ (legacyCompatibility // mutation) ];
    }
  )
  [
    {
      equivalence = legacyCompatibility.equivalence // {
        scope = "same-version";
      };
    }
    {
      canonical = legacyCompatibility.canonical // {
        targetId = "wrong-target";
      };
    }
    {
      canonical = legacyCompatibility.canonical // {
        inputDigest = builtins.hashString "sha256" "wrong";
      };
    }
    {
      canonical = legacyCompatibility.canonical // {
        manifestSha256 = builtins.hashString "sha256" "wrong-protocol-or-coverage";
      };
    }
    {
      artifact = legacyCompatibility.artifact // {
        manifestSha256 = builtins.hashString "sha256" "wrong-manifest";
      };
    }
    {
      artifact = legacyCompatibility.artifact // {
        installPath = "../wrong";
      };
    }
    {
      artifact = legacyCompatibility.artifact // {
        moduleName = "same_ordinal_fake";
      };
    }
    {
      artifact = legacyCompatibility.artifact // {
        narUrl = "https://untrusted.invalid/fixture.nar";
      };
    }
  ];
assert genericMonitor.schemaVersion == 2;
assert genericMonitor.kernelVersion == fixtureKernelVersion;
assert builtins.length genericMonitor.modules == 3;
assert
  map (entry: entry.patchVersion) genericMonitor.modules == [
    1
    2
    3
  ];
assert map (entry: entry.module) genericMonitor.modules == map (entry: entry.moduleName) batches;
assert batch.mode == "additive";
assert batch.unameLevel.protocol == "vpsadminos-additive-uname-v1";
assert batch.unameLevel.releaseOrdinal == 1;
assert batch.unameLevel.predecessorOrdinal == null;
assert batch.unameLevel.rollbackRelease == fixtureKernelVersion;
assert batch.unameLevel.publishedRelease == rootRelease;
assert builtins.length batch.build.expected.callbacks == 3;
assert builtins.length batch.build.expected.states == 1;
pkgs.runCommand "livepatch-stack-manager-unit" { nativeBuildInputs = [ pkgs.python3 ]; } ''
  empty_manager=${lib.escapeShellArg "${builtins.head emptyPrivateCatalogConfig.environment.systemPackages}/bin/live-patches"}
  test "$("$empty_manager" load)" = "Live Patching not enabled in machine config or no patches available"
  test ! -e ${lib.escapeShellArg "${testRoot}/run/vpsadminos/livepatches"}
  manager=${genericConfig.system.build.livePatchManager}/bin/live-patches
  if ${pkgs.gnugrep}/bin/grep -F 'check_boot_identity' "$manager" || \
     ${pkgs.gnugrep}/bin/grep -F 'running boot-kernel' "$manager" || \
     ${pkgs.gnugrep}/bin/grep -F '/sys/kernel/notes' "$manager"; then
    echo 'generated manager retains boot-image or notes admission' >&2
    exit 1
  fi
  python ${./test_tasks.py} ${../live_patches.py} ${genericConfig.system.build.livePatchManagerConfig}
  test -s ${genericConfig.system.build.livePatchManager}/share/man/man8/live-patches.8
  test "$(${pkgs.man-db}/bin/man -w -M ${genericConfig.system.build.livePatchManager}/share/man live-patches)" = ${genericConfig.system.build.livePatchManager}/share/man/man8/live-patches.8
  ${pkgs.shellcheck}/bin/shellcheck -s sh ${genericConfig.system.build.livePatchManager}/bin/live-patches
  ${pkgs.gnugrep}/bin/grep -q 'TH.*LIVE' ${genericConfig.system.build.livePatchManager}/share/man/man8/live-patches.8
  if ${pkgs.gnugrep}/bin/grep -F '${pkgs.asciidoctor}' ${genericConfig.system.build.livePatchManager}/share/man/man8/live-patches.8; then
    echo 'manpage retains a build-time renderer reference' >&2
    exit 1
  fi
  python ${./test_config.py} ${../live_patches.py} ${genericConfig.system.build.livePatchManagerConfig}
  python ${./test_manager.py} \
    ${lib.escapeShellArg pkgs.runtimeShell} \
    "$manager" \
    ${lib.escapeShellArg testRoot} \
    ${lib.escapeShellArg kernelImage} \
    ${lib.escapeShellArg kernelNotes} \
    ${moduleNamesFile} \
    ${rootOnlyConfig.system.build.livePatchManager}/bin/live-patches \
    ${replaceRequestedConfig.system.build.livePatchManager}/bin/live-patches \
    ${wrongIdentityConfig.system.build.livePatchManager}/bin/live-patches \
    ${missingArtifactConfig.system.build.livePatchManager}/bin/live-patches \
    ${wrongManifestConfig.system.build.livePatchManager}/bin/live-patches \
    ${wrongHashConfig.system.build.livePatchManager}/bin/live-patches \
    ${malformedInspectionConfig.system.build.livePatchManager}/bin/live-patches \
    ${malformedClosureConfig.system.build.livePatchManager}/bin/live-patches \
    ${unreadableInspectionConfig.system.build.livePatchManager}/bin/live-patches \
    ${unreadableClosureConfig.system.build.livePatchManager}/bin/live-patches \
    ${unreadableHashConfig.system.build.livePatchManager}/bin/live-patches \
    ${compatibilityConfig.system.build.livePatchManager}/bin/live-patches \
    ${legacyOwnerConfig.system.build.livePatchManager}/bin/live-patches \
    ${legacyNamesFile} \
    ${../live_patches.py} \
    ${genericConfig.system.build.livePatchManagerConfig} \
    ${lib.concatMapStringsSep " " (
      manager: "${manager}/bin/live-patches"
    ) brokenCompatibilityManagers}

  activation_root="$TMPDIR/activation"
  export LIVEPATCH_ACTIVATION_TEST_ROOT="$activation_root"
  call_count() {
    if [ -f "$activation_root/count" ]; then
      cat "$activation_root/count"
    else
      printf '0\n'
    fi
  }
  reset_calls() {
    rm -rf "$activation_root"
    mkdir -p "$activation_root"
  }
  run_switch() {
    booted_present="$1"
    script="$2"
    test() {
      case "$*" in
        '-e /run/booted-system')
          builtin test "$booted_present" = 1
          ;;
        *)
          builtin test "$@"
          ;;
      esac
    }
    . "$script"
    unset -f test
  }

  reset_calls
  ${pkgs.runtimeShell} ${approvedBoot}
  test "$(cat "$activation_root/calls")" = 'load --yes'

  reset_calls
  ${pkgs.runtimeShell} ${boot10}
  test "$(call_count)" = 1
  test "$(cat "$activation_root/calls")" = load

  reset_calls
  ${pkgs.runtimeShell} ${boot11}
  test "$(call_count)" = 1

  reset_calls
  run_switch 0 ${switch01}
  test "$(call_count)" = 0
  run_switch 1 ${switch01}
  test "$(call_count)" = 1
  run_switch 1 ${switch01}
  run_switch 1 ${switch01}
  test "$(call_count)" = 3

  reset_calls
  run_switch 0 ${switch11}
  test "$(call_count)" = 0
  run_switch 1 ${switch11}
  test "$(call_count)" = 1

  reset_calls
  touch "$activation_root/fail"
  ${pkgs.runtimeShell} ${boot10}
  test "$(call_count)" = 1

  test ${lib.escapeShellArg policy00.runit.services.live-patches.run} = 'sleep inf'
  test -z ${lib.escapeShellArg policy00.runit.services.live-patches.finish}
  test ${lib.escapeShellArg policy11.runit.services.live-patches.run} = 'sleep inf'
  test -z ${lib.escapeShellArg policy11.runit.services.live-patches.finish}
  touch "$out"
''
