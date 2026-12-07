import ./ct-exec-base.nix {
  schedulingCost = 5;
  name = "v2";
  config =
    { config, ... }:
    {
      boot.enableUnifiedCgroupHierarchy = true;
    };
}
