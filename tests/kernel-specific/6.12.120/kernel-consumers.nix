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
      retainedReleases = map (ordinal: "6.12.120.${toString ordinal}") (lib.range 1 2);
      retained = normalize (
        builtins.filter (unit: builtins.elem unit.batch.release retainedReleases) catalog
      );
      normalized = normalize catalog;
      prefixUnchanged = lib.take 1 normalized == prefix;
      retainedUnchanged = lib.take 2 normalized == retained;
      batches = map (entry: entry.batch) normalized;
      releases = map (batch: batch.release) batches;
      root = (builtins.head prefix).batch;
      reference = batch: {
        inherit (batch)
          inputDigest
          moduleName
          payloadRevision
          release
          releaseOrdinal
          ;
      };
      predecessor = reference root;
      fragment = {
        object = "nf_defrag_ipv6";
        symbol = "nf_ct_frag6_gather";
        sympos = 0;
      };
      fragmentFunction =
        semanticFixes:
        fragment
        // {
          semanticFixes = lib.sort builtins.lessThan semanticFixes;
          oracleIds = [ "conntrack-ipv6-transport-operation-safety" ];
        };
      reader = builtins.elemAt batches 3;
      transport = builtins.elemAt batches 4;
      # Keep the existing .2 successor projection independent of the new tip.
      successor = builtins.elemAt batches 1;
      extendedLineage = lib.imap0 (
        index: entry:
        let
          preceding = map (unit: reference unit.batch) (lib.take (2 + index) normalized);
        in
        entry.batch.lineage.predecessorBatch == lib.last preceding
        && entry.batch.lineage.ancestors == preceding
      ) (lib.drop 2 normalized);
      actual = config.system.build.livePatchModules;
      manager = auditJSON config.system.build.livePatchManagerConfig.text;
    in
    assert releases == map (ordinal: "6.12.120.${toString ordinal}") (lib.range 1 5);
    assert map (batch: batch.releaseOrdinal) batches == lib.range 1 5;
    assert prefixUnchanged && root.releaseOrdinal == 1;
    assert root.lineage.predecessorBatch == null && root.lineage.ancestors == [ ];
    assert retainedUnchanged;
    assert successor.lineage.predecessorBatch == predecessor;
    assert successor.lineage.ancestors == [ predecessor ];
    assert lib.all (unchanged: unchanged) extendedLineage;
    assert reader.lineage.predecessorBatch == reference (builtins.elemAt batches 2);
    # The reader is this target's first gather owner, not a missing function.
    assert reader.lineage.functions == [ ];
    assert transport.lineage.predecessorBatch == reference reader;
    assert transport.lineage.functions == [ (fragment // { predecessorOwner = reference reader; }) ];
    assert
      reader.build.expected.functions == [
        (fragmentFunction [
          "conntrack-ipv6-fragment-reader"
        ])
      ];
    assert
      transport.build.expected.functions == [
        (fragmentFunction [
          "conntrack-ipv6-fragment-reader"
          "conntrack-ipv6-fragment-transport"
        ])
      ];
    assert builtins.attrNames actual == releases;
    assert lib.all (batch: actual.${batch.release}.batch == batch) batches;
    assert lib.all (entry: entry.compatibility == [ ]) normalized;
    assert map (batch: batch.release) manager.batches == releases;
    assert
      map (batch: builtins.length batch.variants) manager.batches == [
        1
        1
        1
        1
        1
      ];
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
