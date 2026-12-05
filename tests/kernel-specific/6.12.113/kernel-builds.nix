{
  primary,
  moduleConfig,
  osPkgs,
  api,
  ...
}:
let
  retained113Checks =
    let
      selected = primary."6.12.113";
      system = moduleConfig osPkgs { boot.kernelVersion = "6.12.113"; };
    in
    assert selected.kernel.kernelBuild.definition.recipe == "retained-113";
    assert !selected.kernel.kernelBuild.bindNativeTools;
    assert !selected.kernel.kernelBuild.preserveTargetSymvers;
    assert !(selected.builtin.features.zfsBuiltin or false);
    assert system.boot.kernelPackage.drvPath == selected.builtin.drvPath;
    assert
      map toString system.system.extraDependencies
      == [ (toString system.boot.kernelBuild.pkgs.util-linux) ];
    assert (api.genKernelPackage "6.12.113").drvPath == selected.kernel.drvPath;
    {
      inherit (selected) identities;
      helper = toString system.boot.kernelBuild.pkgs.util-linux;
    };
in
{
  inherit retained113Checks;
}
