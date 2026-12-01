{ lib, recipeSource }:
let
  batchLib = import ../../../livepatches/lib.nix { inherit lib; };
  catalog = import ../../../livepatches/batches { inherit lib; };
  select48 = units: builtins.head (builtins.filter (unit: unit.batch.release == "6.12.48.1") units);
  current = select48 catalog;
  configured = {
    kernelTarget.kernelVersion = "6.12.48";
    expectationContext.packageSource = { };
  };
  adapt =
    source:
    import ../../linux/recipes/retained-39f/catalog.nix {
      inherit catalog configured lib;
      recipeSource = source;
    };
  retainedCatalog = adapt recipeSource;
  retained = select48 retainedCatalog;
  frozen = import (recipeSource + "/os/livepatches/batches/6.12.48/1") {
    batchLib = import (recipeSource + "/os/livepatches/lib.nix") { inherit lib; };
  };
  build1 = import ../../../livepatches/batches/6.12.48/1 { inherit batchLib; };
in
assert toString recipeSource == "/nix/store/34pqc5fibag77lfi0h1gpxvjr9rnkmkr-source";
assert retained.batch == frozen.batch;
assert builtins.removeAttrs retained [ "batch" ] == builtins.removeAttrs current [ "batch" ];
assert retained.qualification == current.qualification;
assert retained.documentation == current.documentation;
assert builtins.length retained.batch.build.expected.imports == 20;
assert current.batch == build1.batch;
assert builtins.length build1.batch.build.expected.imports == 27;
assert builtins.length retainedCatalog == builtins.length catalog;
assert builtins.all (
  index:
  let
    unit = builtins.elemAt catalog index;
  in
  unit.batch.release == "6.12.48.1" || builtins.elemAt retainedCatalog index == unit
) (lib.range 0 (builtins.length catalog - 1));
assert
  !(builtins.tryEval (builtins.deepSeq (adapt "/nix/store/wrong-retained-source") true)).success;
{
  retainedImports = builtins.length retained.batch.build.expected.imports;
  build1Imports = builtins.length build1.batch.build.expected.imports;
  onlyBatchReplaced = true;
  currentQualificationAndDocumentation = true;
  exactFrozenSourceRequired = true;
}
