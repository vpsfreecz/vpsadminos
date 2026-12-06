import ../../make-test.nix (
  { pkgs }:
  (import ./common.nix {
    inherit pkgs;
    cgroupVersion = 1;
  })
  // {
    name = "runtime-virtualization-cgroups-v1";
    description = "Current Ubuntu runtimes and raw interfaces under cgroups v1";
  }
)
