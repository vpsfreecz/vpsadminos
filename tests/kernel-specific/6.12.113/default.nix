{ kernelVersion }:
{
  # This CPU-affinity regression needs the exact numbered-livepatch target;
  # the moving stable selector cannot exercise it. Retire it with this kernel.
  runnerTests = [ "kernel/cpu-view/short-affinity" ];
}
