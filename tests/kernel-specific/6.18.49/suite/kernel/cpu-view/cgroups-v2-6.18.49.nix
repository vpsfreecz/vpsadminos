args:
import ../../../../../suite/kernel/cpu-view/cgroups-v2.nix (
  args
  // {
    releaseKernel = "6.18.49";
    modules = (args.modules or [ ]) ++ [
      ({ lib, ... }: { boot.kernelVersion = lib.mkForce "6.18.49"; })
    ];
  }
)
