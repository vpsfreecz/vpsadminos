args@{ pkgs, ... }:
import ../../../../2/qualification/helpers/network-backlog-unregister-serialization.nix (
  args
  // {
    profile = {
      fixId = "ipv6-fragment-ownership";
      oracleId = "ipv6-fragment-operation-safety";
      toolName = "ipv6-fragment-operation";
      operationLabel = "private low-MTU UDP6 reassembly counters and exact datagram delivery";
      kernelModules = [ ];
      extraPackages = [ pkgs.ethtool ];
      setupFixture = ":";
      oneIteration = ''
        # Never count a setup, guard, cleanup, timeout or abnormal-exit failure.
        timeout --signal=KILL 20s ${pkgs.python3}/bin/python3 ${../network_operation.py} fragment
        sleep 0.25
      '';
      cleanupFixture = ":";
    };
  }
)
