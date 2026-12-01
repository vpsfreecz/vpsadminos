{
  catalog,
  configured,
  lib,
  recipeSource,
}:
let
  batchLib = import ../../../../livepatches/lib.nix { inherit lib; };
  frozenBatchLib = import (recipeSource + "/os/livepatches/lib.nix") { inherit lib; };
  frozen48 = import (recipeSource + "/os/livepatches/batches/6.12.48/1") {
    batchLib = frozenBatchLib;
  };
  bind =
    unit:
    let
      descriptor =
        if unit.batch.release == "6.12.113.1" then
          ../../../../livepatches/batches/6.12.113/1
        else
          ../../../../livepatches/batches/6.12.113/2;
      selected = import descriptor {
        inherit batchLib;
        target = configured.kernelTarget;
        context = configured.expectationContext;
      };
    in
    unit // { batch = selected.batch; };
in
assert toString recipeSource == "/nix/store/34pqc5fibag77lfi0h1gpxvjr9rnkmkr-source";
assert configured.expectationContext.packageSource != null;
map (
  unit:
  if
    configured.kernelTarget.kernelVersion == "6.12.113"
    && builtins.elem unit.batch.release [
      "6.12.113.1"
      "6.12.113.2"
    ]
  then
    bind unit
  else if configured.kernelTarget.kernelVersion == "6.12.48" && unit.batch.release == "6.12.48.1" then
    unit // { batch = frozen48.batch; }
  else
    unit
) catalog
