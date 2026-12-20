{
  ciKernelOutputName,
  containerTemplates,
  forAllSystems,
  kernelCacheToplevelModule,
  kernelVersions,
  kernelBuilds,
  livepatchCiTools,
  mkLivepatchContext,
  nixpkgs,
  osOverlays,
  root,
  vpsadminosSystem,
}:
{
  packages = forAllSystems (
    system:
    let
      pkgsBase = nixpkgs.legacyPackages.${system};
      pkgsWithOverlays = pkgsBase.extend (nixpkgs.lib.composeManyExtensions osOverlays);

      mkQemuSystem =
        extraModules:
        vpsadminosSystem {
          inherit system;
          modules = [ (root + "/os/configs/qemu.nix") ] ++ extraModules;
        };

      qemuSystem = mkQemuSystem [ ];
      ciQemuSystem = mkQemuSystem [ kernelCacheToplevelModule ];

      kernelCiQemuSystems = builtins.listToAttrs (
        nixpkgs.lib.concatMap (
          selection:
          map
            (zfsBuiltin: {
              name = ciKernelOutputName (selection // { inherit zfsBuiltin; });
              value = mkQemuSystem [
                kernelCacheToplevelModule
                {
                  boot = selection // {
                    inherit zfsBuiltin;
                  };
                  services.live-patches.enable = false;
                }
              ];
            })
            [
              true
              false
            ]
        ) kernelBuilds
      );

      ciKernelToplevelPackages = builtins.mapAttrs (
        _: kernelSystem: kernelSystem.config.system.build.toplevel
      ) kernelCiQemuSystems;
      # Preserve the published version-only entry points as build-1 builtin aliases.
      ciKernelAliases = builtins.listToAttrs (
        map (kernelVersion: {
          name = "ci-toplevel-kernel-" + nixpkgs.lib.replaceStrings [ "." "-" ] [ "_" "_" ] kernelVersion;
          value =
            ciKernelToplevelPackages.${
              ciKernelOutputName {
                inherit kernelVersion;
                kernelBuildRevision = 1;
              }
            };
        }) kernelVersions
      );

      isoSystem = vpsadminosSystem {
        inherit system;
        modules = [
          { imports = [ (root + "/os/configs/iso.nix") ]; }
        ];
      };

      isoLocalSystem = vpsadminosSystem {
        inherit system;
        modules = [
          {
            imports = [
              (root + "/os/configs/iso.nix")
              (root + "/os/configs/qemu.nix")
            ];
          }
        ];
      };

      templates = containerTemplates system;
      templatePackages = nixpkgs.lib.mapAttrs' (name: value: {
        name = "template-${name}";
        inherit value;
      }) templates;
    in
    (
      {
        default = qemuSystem.config.system.build.runvm;
        livepatch-ci-tools = livepatchCiTools.${system};
        qemu = qemuSystem.config.system.build.runvm;
        toplevel = qemuSystem.config.system.build.toplevel;
        ci-toplevel = ciQemuSystem.config.system.build.toplevel;
        qemu-script = qemuSystem.config.system.build.runvmScript;
        vpsadminos-rebuild = qemuSystem.config.system.build.vpsadminos-rebuild;
        os-rebuild = qemuSystem.config.system.build.os-rebuild;
        iso = isoSystem.config.system.build.isoImage;
        iso-local = isoLocalSystem.config.system.build.runvm;
        template = templates.stable;
        template-impermanence = templates.impermanence-stable;
        ctptywrapper = pkgsWithOverlays.ctptywrapper;
        rtnl-hold = pkgsWithOverlays.rtnl-hold;
        test-runner = import (root + "/test-runner/nix/package.nix") {
          pkgs = pkgsWithOverlays;
        };
      }
      // templatePackages
      // ciKernelToplevelPackages
      // ciKernelAliases
      // (mkLivepatchContext system).packages
    )
  );

}
