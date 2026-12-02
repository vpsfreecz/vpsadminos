{ kernelVersion }:
{
  # Linux 6.12.48 is the livepatch target that exposes the same-value bridge
  # MAC/VID-0 FDB regression; the stable kernel cannot exercise that target.
  # Retire this focused registration with its kernel catalog entry.
  runnerTests = [ "osctl/lxcbr-fdb-${kernelVersion}" ];
}
