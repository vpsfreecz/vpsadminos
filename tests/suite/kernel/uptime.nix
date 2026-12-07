import ../../make-test.nix (
  { pkgs }:
  let
    common = import ./vpsadminos/common.nix { inherit pkgs; };
  in
  {
    name = "kernel-uptime";
    schedulingCost = 5;

    description = ''
      Test container uptime virtualization
    '';

    tags = [ ];
    testScriptJobs = 6;

    machines.cgv2 = common.mkMachine { cgroupsVersion = 2; };
    testScripts = import ./vpsadminos/uptime.nix { inherit common; };
  }
)
