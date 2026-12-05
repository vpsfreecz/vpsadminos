{
  primary,
  moduleConfig,
  osPkgs,
  otherOsPkgs,
  api,
  ...
}:
let
  retainedBuiltinSystem = moduleConfig osPkgs {
    boot.kernelVersion = "6.12.120";
    boot.zfsBuiltin = true;
  };
  changedOsRetainedBuiltinSystem = moduleConfig otherOsPkgs {
    boot.kernelVersion = "6.12.120";
    boot.zfsBuiltin = true;
  };
  selected = primary."6.12.120";
  binding = selected.kernel.kernelBuild;
  expectedPin = version: api.kernels.${version}.builds."1".nixpkgs;
in
{
  retained120Checks =
    assert retainedBuiltinSystem.boot.kernelBuild.definition.nixpkgs == expectedPin "6.12.120";
    assert
      map toString retainedBuiltinSystem.system.extraDependencies == [
        (toString retainedBuiltinSystem.boot.kernelBuild.pkgs.util-linux)
      ];
    assert
      map toString changedOsRetainedBuiltinSystem.system.extraDependencies
      == map toString retainedBuiltinSystem.system.extraDependencies;
    assert
      changedOsRetainedBuiltinSystem.boot.kernelPackage.drvPath
      == retainedBuiltinSystem.boot.kernelPackage.drvPath;
    assert binding.definition.recipe == "retained-113";
    assert
      binding.definition.nixpkgs == {
        rev = "3c1b4aef12b6d7161428c0a4caf721a9ebc69277";
        narHash = "sha256-OLXAYm7X3o5DT6GcQrD/RzZ5EzR1gPrAja/KVTvVoYI=";
      };
    assert !binding.bindNativeTools && !binding.preserveTargetSymvers;
    assert !(selected.builtin.features.zfsBuiltin or false);
    assert retainedBuiltinSystem.boot.kernelPackage.drvPath == selected.builtin.drvPath;
    {
      inherit (selected) identities;
      helper = {
        drv = binding.pkgs.util-linux.drvPath;
        out = toString binding.pkgs.util-linux;
      };
      runtimeUpdatePreservesBinding = true;
    };
}
