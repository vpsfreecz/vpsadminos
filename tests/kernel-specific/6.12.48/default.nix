{ kernelVersion }:
let
  originalBootPath = builtins.getEnv "VPSADMINOS_LIVEPATCH_ORIGINAL_BOOT";
in
{
  # Linux 6.12.48 is the livepatch target that exposes the same-value bridge
  # MAC/VID-0 FDB regression; the stable kernel cannot exercise that target.
  # Retire this focused registration with its kernel catalog entry.
  runnerTests = [
    "osctl/lxcbr-fdb-${kernelVersion}"
  ]
  ++ (
    if originalBootPath == "" then
      [ ]
    else
      [
        {
          # This transition needs the exact original 6.12.48 boot bytes. Stable
          # cannot exercise its booted-module authority after a userspace switch.
          test = "upgrade/livepatch-6.12.48-from-9e13be53e3da";
          args.originalBoot = builtins.fromJSON (builtins.readFile originalBootPath);
        }
      ]
  );
}
