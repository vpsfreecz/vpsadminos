import ../../../make-test.nix (
  {
    pkgs,
    releaseKernel ? null,
  }:
  let
    common = import ../vpsadminos/common.nix { inherit pkgs; };
    availableKernels = import ../../../../os/packages/linux/available-kernels.nix {
      inherit (pkgs) lib;
    };
    kernelBuildRevision = 1;
    ordinaryKernel = {
      version = if releaseKernel == null then availableKernels.stableKernelVersion else releaseKernel;
      rev = availableKernels.kernels.${ordinaryKernel.version}.builds.${toString kernelBuildRevision}.rev;
    };
    nativeAffinity = {
      stable = {
        version = availableKernels.stableKernelVersion;
        rev =
          availableKernels.kernels.${availableKernels.stableKernelVersion}.builds.${toString kernelBuildRevision}.rev;
      };
      probes = import ../vpsadminos/sched-getaffinity-probes.nix { inherit pkgs; };
    };
    scripts = import ../vpsadminos/cpu-view.nix {
      inherit common ordinaryKernel;
      includeAboveHost = releaseKernel != null;
      nativeAffinity = if releaseKernel == null then nativeAffinity else null;
    };
  in
  {
    name = "kernel-cpu-view-cgroups-v2${
      pkgs.lib.optionalString (releaseKernel != null) "-${releaseKernel}"
    }";

    description = ''
      Test CPU view virtualization with cgroups v2
    '';

    tags = pkgs.lib.optional (releaseKernel == null) "ci";
    testScriptJobs = 6;

    machines = {
      # The shared ordinary matrix has eight possible CPUs, not the wide topology.
      cgv2 = common.mkMachine {
        cgroupsVersion = 2;
        preferUnstable = releaseKernel != null;
        extraConfig =
          { lib, ... }:
          {
            boot.qemu.memory = 4096;
            system.vpsadminos.enableUnstable = lib.mkIf (releaseKernel == null) (lib.mkForce false);
            boot.kernelBuildRevision = lib.mkForce kernelBuildRevision;
          };
      };
    }
    // pkgs.lib.optionalAttrs (releaseKernel == null) {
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
