args@{ pkgs, ... }:
import ../../../../2/qualification/helpers/network-backlog-unregister-serialization.nix (
  args
  // {
    profile = {
      fixId = "gro-gso-payload-validation";
      oracleId = "gro-operation-safety";
      toolName = "gro-operation";
      operationLabel = "private multi-segment TCP with verified sender TSO off and receiver GRO on then off";
      kernelModules = [ ];
      extraPackages = [ pkgs.ethtool ];
      setupFixture = ":";
      oneIteration = ''
        # Never count a setup, guard, cleanup, timeout or abnormal-exit failure.
        timeout --signal=KILL 20s ${pkgs.python3}/bin/python3 ${../network_operation.py} gro
        sleep 0.25
      '';
      cleanupFixture = ":";
    };
  }
)
