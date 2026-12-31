args@{ pkgs, ... }:
import ../../../../2/qualification/helpers/network-backlog-unregister-serialization.nix (
  args
  // {
    profile = {
      fixId = "skcipher-receive-iterator-progress";
      oracleId = "skcipher-operation-safety";
      toolName = "skcipher-operation";
      operationLabel = "synchronous single-block CBC socket I/O with exact count and bytes";
      kernelModules = [
        "af_alg"
        "algif_skcipher"
      ];
      extraPackages = [ ];
      setupFixture = ":";
      oneIteration = ''
        # Never count a setup, guard, cleanup, timeout or abnormal-exit failure.
        timeout --signal=KILL 20s ${pkgs.python3}/bin/python3 ${../skcipher_operation.py}
        sleep 0.25
      '';
      cleanupFixture = ":";
    };
  }
)
