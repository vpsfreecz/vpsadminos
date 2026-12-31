args:
import ../../make-test.nix (
  { pkgs }:
  let
    common = import ./vpsadminos/common.nix { inherit pkgs; };
    loadavg = import ./vpsadminos/loadavg.nix { inherit pkgs common; };
    # Keep ordinary CI and diagnostic selectors combined unless requested.
    splitControls = args.testConfig.livepatchRegression.splitControls or false;

    testScripts =
      (import ./vpsadminos/misc.nix { inherit common splitControls; })
      // (import ./vpsadminos/tmpfs.nix { inherit common; })
      // (import ./vpsadminos/uptime.nix { inherit common; });
  in
  {
    name = "kernel-vpsadminos";

    description = ''
      Test vpsAdminOS kernel customizations
    '';

    tags = [ "ci" ];

    testScriptJobs = 6;

    machines = {
      cgv1 = common.mkMachine {
        cgroupsVersion = 1;
        preferUnstable = false;
      };
      cgv2 = common.mkMachine {
        cgroupsVersion = 2;
        preferUnstable = false;
        extraConfig = loadavg.machineConfig;
      };
    };

    inherit testScripts;
  }
) args
