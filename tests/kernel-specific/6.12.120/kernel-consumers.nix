{
  system,
  pkgs,
  lib,
  inspect,
  auditJSON,
  ...
}:
let
  inspectMode =
    integrated:
    let
      config = system pkgs "6.12.120" integrated { };
      binding = config.boot.kernelBuild;
      kernel = config.boot.kernelPackage;
      kpatch = binding.pkgs.callPackage ../../../os/packages/kpatch-build {
        inherit (binding) bindNativeTools preserveTargetSymvers;
      };
      livepatchLib = import ../../../os/livepatches/lib.nix { inherit lib; };
      configured = livepatchLib.mkConfiguredTarget {
        inherit kernel;
        kernelVersion = binding.kernelVersion;
        toolchain = kernel.stdenv.cc;
        zfsBuiltinPkg = if integrated then config.boot.zfsBuiltinPkg else null;
      };
      builder = {
        kpatchBuild = toString kpatch;
        kpatchRevision = kpatch.src.rev;
      };
      catalog = builtins.filter (unit: unit.batch.kernelVersion == binding.kernelVersion) (
        import ../../../os/livepatches/batches { inherit lib; }
      );
      normalize =
        catalog:
        livepatchLib.normalizeCatalog {
          inherit catalog builder;
          target = configured.kernelTarget;
        };
      prefix = normalize (builtins.filter (unit: unit.batch.release == "6.12.120.1") catalog);
      normalized = normalize catalog;
      prefixUnchanged = lib.take 1 normalized == prefix;
      batches = map (entry: entry.batch) normalized;
      releases = map (batch: batch.release) batches;
      root = (builtins.head prefix).batch;
      predecessor = {
        inherit (root)
          inputDigest
          moduleName
          payloadRevision
          release
          releaseOrdinal
          ;
      };
      successor = lib.last batches;
      actual = config.system.build.livePatchModules;
      manager = auditJSON config.system.build.livePatchManagerConfig.text;
    in
    assert
      releases == [
        "6.12.120.1"
        "6.12.120.2"
      ];
    assert prefixUnchanged && root.releaseOrdinal == 1;
    assert successor.lineage.predecessorBatch == predecessor;
    assert successor.lineage.ancestors == [ predecessor ];
    assert builtins.attrNames actual == releases;
    assert lib.all (batch: actual.${batch.release}.batch == batch) batches;
    assert lib.all (entry: entry.compatibility == [ ]) normalized;
    assert map (batch: batch.release) manager.batches == releases;
    assert
      map (batch: map (variant: variant.name) batch.variants) manager.batches
      == map (batch: [ batch.moduleName ]) batches;
    (inspect config)
    // {
      successor = {
        inherit prefixUnchanged;
        predecessor = successor.lineage.predecessorBatch;
        ancestorCount = builtins.length successor.lineage.ancestors;
      };
    };
in
{
  retained120 = {
    external = inspectMode false;
    integrated = inspectMode true;
  };
}
