import ./ct-exec-base.nix {
  schedulingCost = 5;
  name = "v1";
  config =
    { config, ... }:
    {
      boot.enableUnifiedCgroupHierarchy = false;
    };
}
