import ../../make-test.nix (
  { pkgs }:
  let
    common = import ./vpsadminos/common.nix { inherit pkgs; };
    loadavg = import ./vpsadminos/loadavg.nix { inherit pkgs common; };
  in
  {
    name = "kernel-loadavg";
    schedulingCost = 20;

    description = ''
      Test load average virtualization
    '';

    tags = [ "ci" ];
    testScriptJobs = 6;

    machines.cgv2 = common.mkMachine {
      cgroupsVersion = 2;
      preferUnstable = false;
      extraConfig = loadavg.machineConfig;
    };

    testScripts = loadavg.testScripts;
  }
)
