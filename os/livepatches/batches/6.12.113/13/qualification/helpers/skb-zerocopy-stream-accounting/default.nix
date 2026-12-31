args@{ pkgs, ... }:
import ../../../../2/qualification/helpers/network-backlog-unregister-serialization.nix (
  args
  // {
    profile = {
      fixId = "skb-zerocopy-stream-accounting";
      oracleId = "skb-zerocopy-stream-operation-safety";
      toolName = "skb-zerocopy-stream-operation";
      operationLabel = "private scatter-gather capable TCP zerocopy send with exact delivery and completion ID zero";
      kernelModules = [ ];
      extraPackages = [ pkgs.ethtool ];
      setupFixture = ":";
      oneIteration = ''
        # Never count a setup, guard, cleanup, timeout or abnormal-exit failure.
        timeout --signal=KILL 20s ${pkgs.python3}/bin/python3 ${../network_operation.py} zerocopy
        sleep 0.25
      '';
      cleanupFixture = ":";
    };
  }
)
