import ../../make-test.nix (
  { pkgs }:
  let
    availableKernels = import ../../../os/packages/linux/available-kernels.nix {
      inherit (pkgs) lib;
    };
    inherit (availableKernels) stableKernelVersion;
    # This fixture follows the stable default, whose build revision is always 1.
    stableKernel = availableKernels.kernels.${stableKernelVersion}.builds."1";
  in
  import ./nfs-cancellation-common.nix {
    inherit pkgs;
    name = "osctl-nfs-cancellation";
    description = ''
      Stable-kernel NFS cancellation, teardown lifetime and client isolation
    '';
    expectedKernelRelease = stableKernelVersion;
    expectedKernelRevision = stableKernel.rev;
    machine = import ../../machines/vpsadminos/with-tank.nix {
      inherit pkgs;
      config =
        { lib, ... }:
        {
          boot.kernelVersion = lib.mkForce stableKernelVersion;
          boot.kernelBuildRevision = lib.mkForce 1;
          services.nfs.server.enable = true;
          osctl.exportfs.enable = true;
          services.live-patches.enable = false;
        };
    };
  }
)
