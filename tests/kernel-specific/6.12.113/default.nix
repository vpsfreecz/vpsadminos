{ kernelVersion }:
assert kernelVersion == "6.12.113";
assert builtins.pathExists ./kernel-builds.nix;
assert builtins.pathExists ./ci-kernel-inputs.nix;
assert builtins.pathExists ./kernel-consumers.nix;
{
  runnerTests = [
    # This CPU-affinity regression needs the exact numbered-livepatch target;
    # the moving stable selector cannot exercise it. Retire it with this kernel.
    "kernel/cpu-view/short-affinity"
    # Stable has shutdown_tree. This kernel exposes only the per-filesystem
    # NFS control. Retire this compatibility test with the kernel.
    "osctl/nfs-cancellation-legacy"
  ];
}
