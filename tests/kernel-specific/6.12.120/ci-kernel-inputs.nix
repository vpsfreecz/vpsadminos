{
  packages,
  lib,
  projectProducer,
  livepatchSystem,
  ...
}:
let
  producer = packages.livepatch-release-6_12_120_1;
  manager = builtins.fromJSON (
    builtins.unsafeDiscardStringContext (livepatchSystem "6.12.120")
      .config.system.build.livePatchManagerConfig.text
  );
in
assert builtins.length manager.batches == 1;
assert
  map (variant: variant.name) (builtins.head manager.batches).variants
  == [ producer.batch.moduleName ];
{
  retained120 = projectProducer producer;
  membership120 = map (batch: builtins.length batch.variants) manager.batches;
}
