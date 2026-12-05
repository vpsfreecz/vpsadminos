import ../../../make-test.nix (
  { pkgs }:
  let
    common = import ../vpsadminos/common.nix { inherit pkgs; };
    availableKernels = import ../../../../os/packages/linux/available-kernels.nix {
      inherit (pkgs) lib;
    };
    kernelBuildRevision = 1;
    nativeAffinity = {
      stable = {
        version = availableKernels.stableKernelVersion;
        rev =
          availableKernels.kernels.${availableKernels.stableKernelVersion}.builds.${toString kernelBuildRevision}.rev;
      };
      unstable = {
        version = availableKernels.unstableKernelVersion;
        rev =
          availableKernels.kernels.${availableKernels.unstableKernelVersion}.builds.${toString kernelBuildRevision}.rev;
      };
      probes = import ../vpsadminos/sched-getaffinity-probes.nix { inherit pkgs; };
    };
    scripts = import ../vpsadminos/cpu-view.nix { inherit common nativeAffinity; };
  in
  {
    name = "kernel-cpu-view-cgroups-v2";

    description = ''
      Test CPU view virtualization with cgroups v2
    '';

    tags = [ "ci" ];
    testScriptJobs = 6;

    machines = {
      # Keep the existing 6.18-only quota/cpuset semantics on unstable.
      cgv2 = common.mkMachine {
        cgroupsVersion = 2;
        extraConfig =
          { lib, ... }:
          {
            boot.qemu.memory = 4096;
            boot.kernelBuildRevision = lib.mkForce kernelBuildRevision;
          };
      };
      stable = common.mkMachine {
        cgroupsVersion = 2;
        extraConfig =
          { lib, ... }:
          {
            boot.qemu.memory = 4096;
            system.vpsadminos.enableUnstable = lib.mkForce false;
            boot.kernelBuildRevision = lib.mkForce kernelBuildRevision;
            boot.qemu.extraQemuOptions = [
              "-machine"
              "smp.cpus=8,smp.maxcpus=128,smp.cores=128,smp.threads=1,smp.sockets=1"
            ];
            services.live-patches.enable = lib.mkForce false;
          };
      };
    };
    testScripts.cpu-view-cgroups-v2 = scripts.cpu-view-cgroups-v2;
  }
)
