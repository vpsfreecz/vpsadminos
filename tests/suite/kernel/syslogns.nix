import ../../make-test.nix (
  { pkgs }:
  let
    common = import ./vpsadminos/common.nix { inherit pkgs; };
    availableKernels = import ../../../os/packages/linux/available-kernels.nix {
      inherit (pkgs) lib;
    };
    kernelBuildRevision = 1;
    stableKernel = {
      version = availableKernels.stableKernelVersion;
      rev =
        availableKernels.kernels.${availableKernels.stableKernelVersion}.builds.${toString kernelBuildRevision}.rev;
    };
  in
  {
    name = "kernel-syslogns";
    # No comparable whole-parent timing for the two-guest fixture yet.
    schedulingCost = 10;

    description = ''
      Test syslog namespace behavior
    '';

    tags = [ "ci" ];
    testScriptJobs = 6;

    machines.cgv2 = common.mkMachine { cgroupsVersion = 2; };
    machines.stable = common.mkMachine {
      cgroupsVersion = 2;
      extraConfig =
        { lib, ... }:
        {
          system.vpsadminos.enableUnstable = lib.mkForce false;
          boot.kernelBuildRevision = lib.mkForce kernelBuildRevision;
          services.live-patches.enable = lib.mkForce false;
        };
    };
    testScripts = import ./vpsadminos/syslogns.nix { inherit stableKernel; };
  }
)
