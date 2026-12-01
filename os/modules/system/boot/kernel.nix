{ pkgs, modulesPath, ... }@args:
# Keep the upstream options and module arguments, adapting only host module
# aggregation for our kernel's existing certificate-free module format.
import (modulesPath + "/system/boot/kernel.nix") (
  args
  // {
    pkgs = pkgs // {
      aggregateModules =
        modules: pkgs.callPackage ../../../packages/kmod/aggregator.nix { inherit modules; };
    };
  }
)
