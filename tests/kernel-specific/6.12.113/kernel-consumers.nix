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
      prefixReleases = map (ordinal: "6.12.113.${toString ordinal}") (lib.range 1 7);
      prefixCatalog = builtins.filter (unit: builtins.elem unit.batch.release prefixReleases) catalog;
      retainedReleases = prefixReleases ++ [ "6.12.113.8" ];
      retainedCatalog = builtins.filter (unit: builtins.elem unit.batch.release retainedReleases) catalog;
      expectedReleases =
        retainedReleases ++ map (ordinal: "6.12.113.${toString ordinal}") (lib.range 9 18);
      normalize =
        catalog:
        livepatchLib.normalizeCatalog {
          inherit catalog;
          builder = {
            kpatchBuild = toString kpatch;
            kpatchRevision = kpatch.src.rev;
          };
          target = configured.kernelTarget;
        };
      prefix = normalize prefixCatalog;
      retained = normalize retainedCatalog;
      normalized = normalize catalog;
      releases = map (entry: entry.batch.release) normalized;
      actual = config.system.build.livePatchModules;
      published = import ../../../os/livepatches/batches/6.12.113/1/compatibility.nix;
      managerConfig = auditJSON config.system.build.livePatchManagerConfig.text;
      monitor = auditJSON config.environment.etc."vpsadminos/livepatch-monitor.json".text;
      reference = batch: {
        inherit (batch)
          inputDigest
          moduleName
          payloadRevision
          release
          releaseOrdinal
          ;
      };
      next = (lib.last retained).batch;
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
          oracleIds = [ "conntrack-ipv6-fragment-operation-safety" ];
        };
      fragmentOwner = (builtins.elemAt normalized 5).batch;
      reader = (builtins.elemAt normalized 16).batch;
      transport = (builtins.elemAt normalized 17).batch;
      ancestors = map (entry: reference entry.batch) prefix;
      prefixUnchanged = lib.take (builtins.length prefixReleases) normalized == prefix;
      retainedUnchanged = lib.take (builtins.length retainedReleases) normalized == retained;
      extendedLineage = lib.imap0 (
        index: entry:
        let
          preceding = map (unit: reference unit.batch) (
            lib.take (builtins.length retainedReleases + index) normalized
          );
        in
        entry.batch.lineage.predecessorBatch == lib.last preceding
        && entry.batch.lineage.ancestors == preceding
      ) (lib.drop (builtins.length retainedReleases) normalized);
      changedBuilderBatch = builtins.head (
        livepatchLib.normalizeBatches {
          target = configured.kernelTarget;
          builder = {
            kpatchBuild = "${kpatch}-different-builder";
            kpatchRevision = kpatch.src.rev;
          };
          descriptors = map (unit: unit.batch) prefixCatalog;
        }
      );
    in
    assert releases == expectedReleases;
    assert map (entry: entry.batch.releaseOrdinal) normalized == lib.range 1 18;
    assert prefixUnchanged;
    assert retainedUnchanged;
    assert next.lineage.predecessorBatch == lib.last ancestors;
    assert next.lineage.ancestors == ancestors;
    assert lib.all (unchanged: unchanged) extendedLineage;
    assert reader.lineage.predecessorBatch == reference ((builtins.elemAt normalized 15).batch);
    assert
      reader.lineage.functions == [ (fragment // { predecessorOwner = reference fragmentOwner; }) ];
    assert transport.lineage.predecessorBatch == reference reader;
    assert transport.lineage.functions == [ (fragment // { predecessorOwner = reference reader; }) ];
    assert
      reader.build.expected.functions == [
        (fragmentFunction [
          "conntrack-ipv6-nexthdr-offset"
          "conntrack-ipv6-fragment-reader"
        ])
      ];
    assert
      transport.build.expected.functions == [
        (fragmentFunction [
          "conntrack-ipv6-nexthdr-offset"
          "conntrack-ipv6-fragment-reader"
          "conntrack-ipv6-fragment-transport"
        ])
      ];
    assert builtins.attrNames actual == lib.sort builtins.lessThan expectedReleases;
    assert lib.all (entry: actual.${entry.batch.release}.batch == entry.batch) normalized;
    assert map (entry: entry.release) managerConfig.batches == releases;
    assert
      map (entry: map (variant: variant.name) entry.variants) managerConfig.batches == map (
        entry: [ entry.batch.moduleName ] ++ map (variant: variant.artifact.moduleName) entry.compatibility
      ) normalized;
    assert
      binding.definition.recipe != "retained-113"
      || !config.boot.zfsBuiltin
      || refused (
        livepatchLib.normalizeCompatibility {
          batch = changedBuilderBatch;
          declaration = published;
        }
      );
    assert
      if config.boot.zfsBuiltin then
        lib.all (entry: entry.canonical.targetId == configured.kernelTarget.id) published.variants
        && map (entry: builtins.length entry.variants) managerConfig.batches == [ 2 ] ++ lib.replicate 17 1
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
            inherit prefixUnchanged;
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
