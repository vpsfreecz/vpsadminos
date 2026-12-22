{
  packages,
  lib,
  projectProducer,
  livepatchSystem,
  ...
}:
let
  producers = map (ordinal: packages.${"livepatch-release-6_12_113_" + toString ordinal}) (
    lib.range 1 8
  );
  published = import ../../../os/livepatches/batches/6.12.113/1/compatibility.nix;
  manager = builtins.fromJSON (
    builtins.unsafeDiscardStringContext (livepatchSystem "6.12.113")
      .config.system.build.livePatchManagerConfig.text
  );
in
assert
  map (batch: batch.release) manager.batches == map (producer: producer.batch.release) producers;
assert
  map (batch: map (variant: variant.name) batch.variants) manager.batches == lib.imap0 (
    index: producer:
    [ producer.batch.moduleName ]
    ++ lib.optionals (index == 0) (map (variant: variant.artifact.moduleName) published.variants)
  ) producers;
{
  retained113 = map projectProducer (lib.take 7 producers);
  successor113 = projectProducer (lib.last producers);
  membership113 = map (batch: builtins.length batch.variants) manager.batches;
}
