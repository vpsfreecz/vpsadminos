{
  packages,
  lib,
  projectProducer,
  livepatchSystem,
  ...
}:
{
  retained113 = map (
    ordinal: projectProducer packages.${"livepatch-release-6_12_113_" + toString ordinal}
  ) (lib.range 1 7);
  membership113 =
    map (batch: builtins.length batch.variants)
      (builtins.fromJSON (
        builtins.unsafeDiscardStringContext (livepatchSystem "6.12.113")
          .config.system.build.livePatchManagerConfig.text
      )).batches;
}
