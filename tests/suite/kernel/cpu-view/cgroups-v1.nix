import ../../../make-test.nix (
  {
    pkgs,
    portable ? false,
  }:
  let
    common = import ../vpsadminos/common.nix { inherit pkgs; };
    scripts = import ../vpsadminos/cpu-view.nix {
      inherit common;
      includeAboveHost = !portable;
    };
  in
  {
    name = "kernel-cpu-view-cgroups-v1${pkgs.lib.optionalString portable "-portable"}";

    description = ''
      Test CPU view virtualization with cgroups v1
    '';

    tags = pkgs.lib.optional portable "ci";
    testScriptJobs = 6;

    machines.cgv1 = common.mkMachine {
      cgroupsVersion = 1;
      preferUnstable = !portable;
    };
    testScripts.cpu-view-cgroups-v1 = scripts.cpu-view-cgroups-v1;
  }
)
