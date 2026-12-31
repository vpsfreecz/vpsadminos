args@{ pkgs, ... }:
import ../../../../2/qualification/helpers/network-backlog-unregister-serialization.nix (
  args
  // {
    profile = {
      fixId = "signalfd-immutable-signal-exclusion";
      oracleId = "signalfd-operation-safety";
      toolName = "signalfd-operation";
      operationLabel = "blocked self-signal poll and exact-once read through updated signalfd masks";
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
