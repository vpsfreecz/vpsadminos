{ kernelVersion }:
assert builtins.pathExists ./kernel-builds.nix;
assert builtins.pathExists ./ci-kernel-inputs.nix;
assert builtins.pathExists ./kernel-consumers.nix;
{
  # This CPU-affinity regression needs the exact numbered-livepatch target;
  # the moving stable selector cannot exercise it. Retire it with this kernel.
  runnerTests = [
    {
      template = "kernel/cpu-view/short-affinity";
      instances = [ { kernelVersion = "6.12.120"; } ];
    }
  ];
}
