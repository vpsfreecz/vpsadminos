args:
let
  protocolGroups = {
    v3-v40 = [
      "3"
      "4.0"
    ];
    v41-v42 = [
      "4.1"
      "4.2"
    ];
  };
  makeTest =
    {
      name,
      protocols,
      tags,
    }:
    { pkgs }:
    let
      availableKernels = import ../../../os/packages/linux/available-kernels.nix {
        inherit (pkgs) lib;
      };
      inherit (availableKernels) stableKernelVersion;
      stableKernel = availableKernels.kernels.${stableKernelVersion};
    in
    import ./nfs-cancellation-common.nix {
      inherit pkgs;
      inherit name protocols tags;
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
            services.nfs.server.enable = true;
            osctl.exportfs.enable = true;
            services.live-patches.enable = false;
          };
      };
    };
in
if (args.templateArgs or null) != null || (args.templateArgsInJson or null) != null then
  import ../../make-template.nix (
    { group }:
    if builtins.isString group && builtins.hasAttr group protocolGroups then
      {
        instance = group;
        test = makeTest {
          name = "osctl-nfs-cancellation-${group}";
          protocols = protocolGroups.${group};
          tags = [ "ci" ];
        };
      }
    else
      throw "NFS cancellation group must be v3-v40 or v41-v42"
  ) args
else
  import ../../make-test.nix (makeTest {
    name = "osctl-nfs-cancellation";
    protocols = [
      "3"
      "4.0"
      "4.1"
      "4.2"
    ];
    tags = [ "nfs-cancellation-full" ];
  }) args
