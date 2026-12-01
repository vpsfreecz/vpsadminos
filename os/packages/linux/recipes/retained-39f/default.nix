{
  lib,
  kernelBuild,
  kernelVersion,
  kernelPatches ? [ ],
  ...
}@args:
let
  original = import (kernelBuild.recipeSource + "/os/packages/linux/available-kernels.nix") {
    inherit lib;
  };
  definition = original.kernels.${kernelVersion};
  kernel = kernelBuild.pkgs.callPackage (kernelBuild.recipeSource + "/os/packages/linux") (
    builtins.removeAttrs args [
      "lib"
      "kernelBuild"
      "kernelPatches"
    ]
  );
in
assert builtins.elem kernelVersion [
  "6.12.113"
  "6.12.48"
];
assert kernelBuild.definition.rev == definition.rev;
assert kernelBuild.definition.sha256 == definition.sha256;
assert kernelBuild.definition.zfs.rev == definition.zfs.rev;
assert kernelBuild.definition.zfs.sha256 == definition.zfs.sha256;
assert kernelPatches == [ ];
# This adds the selected-build binding without rebuilding any output.
lib.extendDerivation true { inherit kernelBuild; } kernel
