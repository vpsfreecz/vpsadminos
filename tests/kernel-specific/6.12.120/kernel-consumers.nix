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
      normalized = livepatchLib.normalizeCatalog {
        inherit catalog builder;
        target = configured.kernelTarget;
      };
      batch = (builtins.head normalized).batch;
      actual = config.system.build.livePatchModules.${batch.release};
      descriptor = (builtins.head catalog).batch;
      predecessor = { inherit (batch) release payloadRevision; };
      nextDescriptor = descriptor // {
        release = "6.12.120.2";
        lineage = descriptor.lineage // {
          predecessorBatch = predecessor;
          functions = map (
            function: function // { predecessorOwner = predecessor; }
          ) descriptor.build.expected.functions;
        };
      };
      extended = livepatchLib.normalizeBatches {
        inherit builder;
        target = configured.kernelTarget;
        descriptors = [
          descriptor
          nextDescriptor
        ];
      };
      successor = builtins.elemAt extended 1;
      manager = auditJSON config.system.build.livePatchManagerConfig.text;
    in
    assert builtins.length normalized == 1 && batch.releaseOrdinal == 1;
    assert batch == actual.batch;
    assert (builtins.head extended) == actual.batch;
    assert manager.batches != [ ] && builtins.length manager.batches == 1;
    assert map (variant: variant.name) (builtins.head manager.batches).variants == [ batch.moduleName ];
    assert (builtins.head normalized).compatibility == [ ];
    assert successor.lineage.predecessorBatch.moduleName == batch.moduleName;
    assert successor.lineage.predecessorBatch.inputDigest == batch.inputDigest;
    assert successor.lineage.predecessorBatch.release == batch.release;
    assert successor.lineage.predecessorBatch.payloadRevision == batch.payloadRevision;
    assert successor.lineage.ancestors == [ successor.lineage.predecessorBatch ];
    (inspect config)
    // {
      successor = {
        prefixUnchanged = true;
        predecessor = successor.lineage.predecessorBatch;
        ancestorCount = 1;
      };
    };
in
{
  retained120 = {
    external = inspectMode false;
    integrated = inspectMode true;
  };
}
