import ../../make-test.nix (
  { pkgs }:
  (import ./common.nix {
    inherit pkgs;
    cgroupVersion = 2;
  })
  // {
    name = "runtime-virtualization-cgroups-v2";
    description = "Current Ubuntu and Arch runtimes and raw interfaces under cgroups v2";
  }
)
