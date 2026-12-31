args@{ pkgs, ... }:
import ../../../../2/qualification/helpers/network-backlog-unregister-serialization.nix (
  args
  // {
    profile = {
      fixId = "file-capability-empty-write-validation";
      oracleId = "file-capability-operation-safety";
      toolName = "file-capability-operation";
      operationLabel = "valid file-capability roundtrips and retained metadata under the initial mapping";
      kernelModules = [ ];
      extraPackages = [ ];
      setupFixture = ''
        mkdir -m 0700 "$state_dir/fixture"
        mount -t tmpfs -o size=1m,mode=0700,noexec,nosuid,nodev tmpfs "$state_dir/fixture"
        ${pkgs.python3}/bin/python3 ${./operation.py} prepare "$state_dir"
      '';
      oneIteration = ''
        # This descriptor remains open in the worker across every transition.
        if [ ! -e /proc/$$/fd/9 ]; then
          exec 9<"$state_dir/fixture/retained"
        fi
        ${pkgs.python3}/bin/python3 ${./operation.py} iterate "$state_dir"
        # Bound the finite worker budget without weakening per-boundary progress.
        sleep 0.25
      '';
      cleanupFixture = ''
        ${pkgs.python3}/bin/python3 ${./operation.py} cleanup "$state_dir"
        umount "$state_dir/fixture"
        rmdir "$state_dir/fixture"
        rm "$state_dir/identity.json"
      '';
    };
  }
)
