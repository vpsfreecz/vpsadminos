args@{ pkgs, ... }:
import ../../../../2/qualification/helpers/network-backlog-unregister-serialization.nix (
  args
  // {
    profile = {
      fixId = "message-memory-accounting";
      oracleId = "message-operation-safety";
      toolName = "message-operation";
      operationLabel = "private SysV message type and payload round trip with final queue removal";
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
