args@{ pkgs, ... }:
import ../../../../2/qualification/helpers/network-backlog-unregister-serialization.nix (
  args
  // {
    profile = {
      fixId = "cpu-nanosleep-timer-cleanup";
      oracleId = "cpu-nanosleep-operation-safety";
      toolName = "cpu-nanosleep-operation";
      operationLabel = "successful process-CPU-clock sleep with live helper progress and joined cleanup";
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
