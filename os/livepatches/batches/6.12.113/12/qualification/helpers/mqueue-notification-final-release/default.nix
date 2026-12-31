args@{ pkgs, ... }:
import ../../../../2/qualification/helpers/network-backlog-unregister-serialization.nix (
  args
  // {
    profile = {
      fixId = "mqueue-notification-final-release";
      oracleId = "mqueue-operation-safety";
      toolName = "mqueue-operation";
      operationLabel = "private unlinked POSIX message queue payload and priority round trip with last close";
      kernelModules = [ ];
      extraPackages = [ ];
      setupFixture = ":";
      oneIteration = ''
        # A timeout or abnormal child exit fails the worker; never count it.
        timeout --signal=KILL 5s ${pkgs.python3}/bin/python3 ${./operation.py}
        sleep 0.25
      '';
      cleanupFixture = ":";
    };
  }
)
