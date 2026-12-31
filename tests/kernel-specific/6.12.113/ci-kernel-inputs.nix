{
  packages,
  lib,
  projectProducer,
  livepatchSystem,
  ...
}:
let
  ordinals = lib.range 1 14;
  producers = map (ordinal: packages.${"livepatch-release-6_12_113_" + toString ordinal}) ordinals;
  published = import ../../../os/livepatches/batches/6.12.113/1/compatibility.nix;
  manager = builtins.fromJSON (
    builtins.unsafeDiscardStringContext (livepatchSystem "6.12.113")
      .config.system.build.livePatchManagerConfig.text
  );
in
assert map (producer: producer.batch.releaseOrdinal) producers == ordinals;
assert
  map (batch: batch.release) manager.batches
  == map (ordinal: "6.12.113.${toString ordinal}") ordinals;
assert
  map (batch: batch.release) manager.batches == map (producer: producer.batch.release) producers;
assert
  map (batch: map (variant: variant.name) batch.variants) manager.batches == lib.imap0 (
    index: producer:
    [ producer.batch.moduleName ]
    ++ lib.optionals (index == 0) (map (variant: variant.artifact.moduleName) published.variants)
  ) producers;
assert map (batch: builtins.length batch.variants) manager.batches == [ 2 ] ++ lib.replicate 13 1;
{
  retained113 = map projectProducer (lib.take 7 producers);
  successor113 = projectProducer (builtins.elemAt producers 7);
  extended113 = map projectProducer (lib.drop 8 producers);
  membership113 = map (batch: builtins.length batch.variants) manager.batches;
}
