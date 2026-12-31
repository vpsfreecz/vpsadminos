args@{ pkgs, ... }:
import ../../../../2/qualification/helpers/network-backlog-unregister-serialization.nix (
  args
  // {
    profile = {
      fixId = "tun-napi-deletion-serialization";
      oracleId = "tun-napi-operation-safety";
      toolName = "tun-napi-operation";
      operationLabel = "private nonpersistent TAP deletion with one idle attached NAPI queue";
      kernelModules = [ "tun" ];
      extraPackages = [ ];
      setupFixture = ":";
      oneIteration = ''
        # Never count a setup, guard, cleanup, timeout or abnormal-exit failure.
        timeout --signal=KILL 20s ${pkgs.python3}/bin/python3 ${../tun_operation.py}
        sleep 0.25
      '';
      cleanupFixture = ":";
    };
  }
)
