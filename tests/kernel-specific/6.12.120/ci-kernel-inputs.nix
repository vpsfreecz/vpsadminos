{
  packages,
  projectProducer,
  livepatchSystem,
  ...
}:
let
  producer = packages.livepatch-release-6_12_120_1;
  successor = packages.livepatch-release-6_12_120_2;
  manager = builtins.fromJSON (
    builtins.unsafeDiscardStringContext (livepatchSystem "6.12.120")
      .config.system.build.livePatchManagerConfig.text
  );
in
assert
  map (batch: batch.release) manager.batches == [
    producer.batch.release
    successor.batch.release
  ];
assert
  map (batch: map (variant: variant.name) batch.variants) manager.batches == [
    [ producer.batch.moduleName ]
    [ successor.batch.moduleName ]
  ];
{
  retained120 = projectProducer producer;
  successor120 = projectProducer successor;
  membership120 = map (batch: builtins.length batch.variants) manager.batches;
}
