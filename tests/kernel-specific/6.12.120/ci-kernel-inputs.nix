{
  packages,
  lib,
  projectProducer,
  livepatchSystem,
  ...
}:
let
  ordinals = lib.range 1 5;
  producers = map (ordinal: packages.${"livepatch-release-6_12_120_" + toString ordinal}) ordinals;
  producer = packages.livepatch-release-6_12_120_1;
  successor = packages.livepatch-release-6_12_120_2;
  manager = builtins.fromJSON (
    builtins.unsafeDiscardStringContext (livepatchSystem "6.12.120")
      .config.system.build.livePatchManagerConfig.text
  );
in
assert map (producer: producer.batch.releaseOrdinal) producers == ordinals;
assert
  map (batch: batch.release) manager.batches
  == map (ordinal: "6.12.120.${toString ordinal}") ordinals;
assert
  map (batch: batch.release) manager.batches == map (producer: producer.batch.release) producers;
assert
  map (batch: map (variant: variant.name) batch.variants) manager.batches
  == map (producer: [ producer.batch.moduleName ]) producers;
assert
  map (batch: builtins.length batch.variants) manager.batches == [
    1
    1
    1
    1
    1
  ];
{
  retained120 = projectProducer producer;
  successor120 = projectProducer successor;
  extended120 = map projectProducer (lib.drop 2 producers);
  membership120 = map (batch: builtins.length batch.variants) manager.batches;
}
