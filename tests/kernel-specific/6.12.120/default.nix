{ kernelVersion }:
assert builtins.pathExists ./kernel-builds.nix;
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
