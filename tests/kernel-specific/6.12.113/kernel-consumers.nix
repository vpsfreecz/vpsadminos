{
  system,
  pkgs,
  otherOsPkgs,
  lib,
  inspect,
  auditJSON,
  refused,
  ...
}:
let
  external = system pkgs "6.12.113" false { };
  builtin = system pkgs "6.12.113" true { };
  changedOsBuiltin = system otherOsPkgs "6.12.113" true { };
  inspectRetained =
    config:
    let
      binding = config.boot.kernelBuild;
      kernel = config.boot.kernelPackage;
      kpatch = binding.pkgs.callPackage ../../../os/packages/kpatch-build {
        inherit (binding) bindNativeTools preserveTargetSymvers;
      };
      livepatchLib = import ../../../os/livepatches/lib.nix { inherit lib; };
      configured = livepatchLib.mkConfiguredTarget {
        inherit kernel;
        zfsBuiltinPkg = if config.boot.zfsBuiltin then config.boot.zfsBuiltinPkg else null;
        kernelVersion = binding.kernelVersion;
        toolchain = kernel.stdenv.cc;
      };
      catalog = builtins.filter (unit: unit.batch.kernelVersion == binding.kernelVersion) (
        import ../../../os/livepatches/batches { inherit lib; }
      );
      normalized = livepatchLib.normalizeCatalog {
        inherit catalog;
        builder = {
          kpatchBuild = toString kpatch;
          kpatchRevision = kpatch.src.rev;
        };
        target = configured.kernelTarget;
      };
      published = import ../../../os/livepatches/batches/6.12.113/1/compatibility.nix;
      managerConfig = auditJSON config.system.build.livePatchManagerConfig.text;
      monitor = auditJSON config.environment.etc."vpsadminos/livepatch-monitor.json".text;
      # Test-only next descriptor; the product catalogue remains seven releases.
      tip = lib.last normalized;
      prefix = map (entry: entry.batch) normalized;
      descriptors = map (unit: unit.batch) catalog;
      tipReference = {
        inherit (tip.batch)
          inputDigest
          moduleName
          payloadRevision
          release
          releaseOrdinal
          ;
      };
      nextDescriptor = (lib.last descriptors) // {
        release = "6.12.113.8";
        lineage = (lib.last descriptors).lineage // {
          predecessorBatch = {
            release = tip.batch.release;
            payloadRevision = tip.batch.payloadRevision;
          };
          functions = map (f: {
            inherit (f) object symbol sympos;
            predecessorOwner = {
              release = tip.batch.release;
              payloadRevision = tip.batch.payloadRevision;
            };
          }) tip.batch.build.expected.functions;
        };
      };
      nextBatches = livepatchLib.normalizeBatches {
        target = configured.kernelTarget;
        builder = {
          kpatchBuild = toString kpatch;
          kpatchRevision = kpatch.src.rev;
        };
        descriptors = descriptors ++ [ nextDescriptor ];
      };
      next = lib.last nextBatches;
      changedBuilderBatch = builtins.head (
        livepatchLib.normalizeBatches {
          target = configured.kernelTarget;
          builder = {
            kpatchBuild = "${kpatch}-different-builder";
            kpatchRevision = kpatch.src.rev;
          };
          inherit descriptors;
        }
      );
    in
    assert
      binding.definition.recipe != "retained-113"
      || !config.boot.zfsBuiltin
      || (
        builtins.length nextBatches == 8
        && lib.take 7 nextBatches == prefix
        && next.lineage.predecessorBatch == tipReference
        && next.lineage.ancestors == tip.batch.lineage.ancestors ++ [ (tipReference) ]
        && refused (
          livepatchLib.normalizeCompatibility {
            batch = changedBuilderBatch;
            declaration = published;
          }
        )
      );
    assert
      if config.boot.zfsBuiltin then
        lib.all (entry: entry.canonical.targetId == configured.kernelTarget.id) published.variants
        &&
          map (entry: builtins.length entry.variants) managerConfig.batches == [
            2
            1
            1
            1
            1
            1
            1
          ]
        && builtins.elem (builtins.head published.variants).artifact.moduleName (
          map (variant: variant.name) (builtins.head managerConfig.batches).variants
        )
        &&
          monitor.acceptedBoots == map (boot: {
            inherit (boot) kernelImage kernelImageSha256 kernelNotesSha256;
            requiredModule = (builtins.head published.variants).artifact.moduleName;
          }) (builtins.head published.variants).acceptedBoots
      else
        lib.all (entry: entry.canonical.targetId != configured.kernelTarget.id) published.variants
        && lib.all (unit: unit.compatibility == [ ]) normalized
        && !(monitor ? acceptedBoots);
    (inspect config)
    // {
      successor =
        if config.boot.zfsBuiltin then
          {
            prefixUnchanged = lib.take 7 nextBatches == prefix;
            predecessor = next.lineage.predecessorBatch;
            ancestorCount = builtins.length next.lineage.ancestors;
          }
        else
          null;
    };
in
{
  external = inspectRetained external;
  builtin = inspectRetained builtin;
  builtinHelperUsesKernelBinding =
    assert
      toString otherOsPkgs.util-linux != toString changedOsBuiltin.boot.kernelBuild.pkgs.util-linux;
    assert
      map toString changedOsBuiltin.system.extraDependencies == [
        (toString changedOsBuiltin.boot.kernelBuild.pkgs.util-linux)
      ];
    assert changedOsBuiltin.boot.kernelPackage.drvPath == builtin.boot.kernelPackage.drvPath;
    true;
}
