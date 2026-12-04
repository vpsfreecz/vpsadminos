{
  inputs,
  nixpkgs,
  nixpkgsUnstable,
  root,
  vpsadminosGithubRev,
}:
let
  impermanence = inputs.impermanence;
  nixpkgsContainerStable = inputs.nixpkgsContainerStable;
  flakeLock = builtins.fromJSON (builtins.readFile (root + "/flake.lock"));
  stableNixpkgsNode = flakeLock.nodes.${flakeLock.nodes.root.inputs.nixpkgs};
  containerStableNixpkgsNode = flakeLock.nodes.${flakeLock.nodes.root.inputs.nixpkgsContainerStable};
  unstableNixpkgsNode = flakeLock.nodes.${flakeLock.nodes.root.inputs.nixpkgsUnstable};
  impermanenceNode = flakeLock.nodes.${flakeLock.nodes.root.inputs.impermanence};
  containerStableModule = import (root + "/os/lib/nixos-container/stable/vpsadminos.nix");
  containerReleaseModules = {
    "22.11" = import (root + "/os/lib/nixos-container/stable/vpsadminos-22.11.nix");
    "23.05" = import (root + "/os/lib/nixos-container/stable/vpsadminos-23.05.nix");
    "23.11" = import (root + "/os/lib/nixos-container/stable/vpsadminos-23.11.nix");
    "24.05" = import (root + "/os/lib/nixos-container/stable/vpsadminos-24.05.nix");
    "24.11" = import (root + "/os/lib/nixos-container/stable/vpsadminos-24.11.nix");
    "25.05" = import (root + "/os/lib/nixos-container/stable/vpsadminos-25.05.nix");
    "25.11" = import (root + "/os/lib/nixos-container/stable/vpsadminos-25.11.nix");
    "26.05" = import (root + "/os/lib/nixos-container/stable/vpsadminos-26.05.nix");
    "26.11" = import (root + "/os/lib/nixos-container/stable/vpsadminos-26.11.nix");
  };
  containerStableSelector =
    { lib, ... }:
    {
      # Imports must use the guest evaluator's lib, before config is available.
      imports = [
        (containerReleaseModules.${lib.trivial.release} or (throw (
          "vpsAdminOS: unsupported stable NixOS release '${lib.trivial.release}'. "
          + "Known stable releases: ${nixpkgs.lib.concatStringsSep ", " (builtins.attrNames containerReleaseModules)}. "
          + "Update the vpsadminos input, or explicitly select nixosModules.containerUnstable when using unstable."
        ))
        )
      ];
    };
  containerUnstableModule = import (root + "/os/lib/nixos-container/unstable/vpsadminos.nix");
in
{
  inherit
    containerStableModule
    containerReleaseModules
    containerStableSelector
    containerUnstableModule
    ;

  templates =
    system:
    let
      mkNixosTemplate =
        {
          module,
          nixpkgsInput,
          nixpkgsNode,
        }:
        nixpkgsInput.lib.nixosSystem {
          inherit system;
          pkgs = nixpkgsInput.legacyPackages.${system};
          modules = [ module ];
          specialArgs = {
            inherit
              impermanenceNode
              flakeLock
              impermanence
              nixpkgsNode
              vpsadminosGithubRev
              ;
          };
        };

      templateStableSystem = mkNixosTemplate {
        module = (root + "/os/lib/nixos-container/stable/minimal.nix");
        nixpkgsInput = nixpkgs;
        nixpkgsNode = stableNixpkgsNode;
      };
      templateStableImpermanenceSystem = mkNixosTemplate {
        module = (root + "/os/lib/nixos-container/stable/impermanence.nix");
        nixpkgsInput = nixpkgs;
        nixpkgsNode = stableNixpkgsNode;
      };
      template2611System = mkNixosTemplate {
        module = (root + "/os/lib/nixos-container/stable/minimal.nix");
        nixpkgsInput = nixpkgsContainerStable;
        nixpkgsNode = containerStableNixpkgsNode;
      };
      template2611ImpermanenceSystem = mkNixosTemplate {
        module = (root + "/os/lib/nixos-container/stable/impermanence.nix");
        nixpkgsInput = nixpkgsContainerStable;
        nixpkgsNode = containerStableNixpkgsNode;
      };
      templateUnstableSystem = mkNixosTemplate {
        module = (root + "/os/lib/nixos-container/unstable/minimal.nix");
        nixpkgsInput = nixpkgsUnstable;
        nixpkgsNode = unstableNixpkgsNode;
      };
      templateUnstableImpermanenceSystem = mkNixosTemplate {
        module = (root + "/os/lib/nixos-container/unstable/impermanence.nix");
        nixpkgsInput = nixpkgsUnstable;
        nixpkgsNode = unstableNixpkgsNode;
      };
    in
    {
      stable = templateStableSystem.config.system.build.tarball;
      "26_11" = template2611System.config.system.build.tarball;
      unstable = templateUnstableSystem.config.system.build.tarball;
      impermanence-stable = templateStableImpermanenceSystem.config.system.build.impermanenceTarball;
      impermanence-26_11 = template2611ImpermanenceSystem.config.system.build.impermanenceTarball;
      impermanence-unstable = templateUnstableImpermanenceSystem.config.system.build.impermanenceTarball;
    };
}
