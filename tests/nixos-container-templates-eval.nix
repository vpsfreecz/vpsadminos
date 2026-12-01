# Capture the actual template modules' writeText outputs without building tarballs.
let
  vpsadminos = builtins.getFlake "git+file://${toString ../.}";
  primary = vpsadminos.inputs.nixpkgs;
  containerStable = vpsadminos.inputs.nixpkgsContainerStable;
  unstable = vpsadminos.inputs.nixpkgsUnstable;
  lib = primary.lib;
  system = "x86_64-linux";
  flakeLock = builtins.fromJSON (builtins.readFile ../flake.lock);
  sourceRoot = flakeLock.nodes.${flakeLock.root};
  containerStableNode = flakeLock.nodes.${sourceRoot.inputs.nixpkgsContainerStable};
  unstableNode = flakeLock.nodes.${sourceRoot.inputs.nixpkgsUnstable};
  impermanenceNode = flakeLock.nodes.${sourceRoot.inputs.impermanence};
  revision = vpsadminos.rev or (builtins.substring 0 40 vpsadminos.dirtyRev);
  routes = {
    stable = {
      input = containerStable;
      node = containerStableNode;
    };
    "26.11" = {
      input = containerStable;
      node = containerStableNode;
    };
    unstable = {
      input = unstable;
      node = unstableNode;
    };
  };
  check = name: condition: if condition then true else throw "NixOS template check failed: ${name}";
  evaluateTemplate =
    route: includeImpermanence:
    let
      nixpkgs = routes.${route}.input;
      nixpkgsNode = routes.${route}.node;
      guestLib = nixpkgs.lib;
      pkgs = nixpkgs.legacyPackages.${system};
      isUnstable = route == "unstable";
      expectedRelease = if isUnstable then guestLib.trivial.release else "26.11";
      expectedRef = if isUnstable then "nixos-unstable" else "nixos-26.11";
      variant = if includeImpermanence then "impermanence" else "minimal";
      channel = if isUnstable then "unstable" else "stable";
      moduleDir = vpsadminos.outPath + "/os/lib/nixos-container/${channel}";
      template = moduleDir + "/${variant}.nix";
      modulesPath = "${nixpkgs}/nixos/modules";
      specialArgs = {
        inherit flakeLock impermanenceNode nixpkgsNode;
        impermanence = vpsadminos.inputs.impermanence;
        vpsadminosGithubRev = revision;
      };
      # Read files from the actual first-boot cp commands, not another renderer.
      rendered = import template (
        specialArgs
        // {
          inherit modulesPath;
          lib = guestLib;
          pkgs = pkgs // {
            writeText = builtins.toFile;
          };
          config.nix.package.out = "/nix-package";
        }
      );
      copyLines = lib.filter (line: lib.hasPrefix "cp /nix/store/" line) (
        map lib.trim (lib.splitString "\n" rendered.boot.postBootCommands)
      );
      files = builtins.listToAttrs (
        map (
          line:
          let
            words = lib.splitString " " line;
          in
          {
            name = builtins.baseNameOf (builtins.elemAt words 2);
            value = builtins.elemAt words 1;
          }
        ) copyLines
      );
      guestLock = builtins.fromJSON (builtins.readFile files."flake.lock");
      guestFlake = import files."flake.nix";
      # Undo only the namespace conversion and compare every actual source node.
      sourceEdge =
        edge:
        if builtins.isList edge then
          assert builtins.head edge == "vpsadminos";
          builtins.tail edge
        else if edge == "vpsadminos" then
          flakeLock.root
        else
          lib.removePrefix "vpsadminos-" edge;
      sourceInputs = inputs: lib.mapAttrs (_: sourceEdge) inputs;
      sourceNames = builtins.attrNames (builtins.removeAttrs flakeLock.nodes [ flakeLock.root ]);
      copiedGraph = check "${route}/${variant} complete source graph" (
        builtins.attrNames guestLock.nodes == builtins.sort builtins.lessThan (
          [
            "root"
            "nixpkgs"
            "vpsadminos"
          ]
          ++ map (name: "vpsadminos-${name}") sourceNames
        )
        && sourceInputs guestLock.nodes.vpsadminos.inputs == sourceRoot.inputs
        && lib.all (
          name:
          let
            copied = guestLock.nodes."vpsadminos-${name}";
          in
          (
            copied
            // lib.optionalAttrs (copied ? inputs) {
              inputs = sourceInputs copied.inputs;
            }
          ) == flakeLock.nodes.${name}
        ) sourceNames
      );
      # Resolve the configuration path beside the actual generated flake text.
      resolvedFlake = builtins.toFile "resolved-template-flake.nix" (
        lib.replaceStrings [ "./configuration.nix" ] [ files."configuration.nix" ] (
          builtins.readFile files."flake.nix"
        )
      );
      guestInputs = {
        inherit nixpkgs vpsadminos;
      }
      // lib.optionalAttrs includeImpermanence {
        impermanence = vpsadminos.inputs.impermanence;
      };
      config = ((import resolvedFlake).outputs guestInputs).nixosConfigurations.vps.config;
      moduleName = if isUnstable then "containerUnstable" else "containerStable";
      expectedModule =
        if isUnstable then
          vpsadminos.nixosModules.containerUnstable
        else
          vpsadminos.nixosModules.containers.${expectedRelease};
      explicit = nixpkgs.lib.nixosSystem {
        inherit system;
        modules = [
          expectedModule
          files."configuration.nix"
        ]
        ++ lib.optional includeImpermanence vpsadminos.inputs.impermanence.nixosModules.impermanence;
        specialArgs.inputs = guestInputs;
      };
      imageConfig =
        (nixpkgs.lib.nixosSystem {
          inherit system pkgs specialArgs;
          modules = [ template ];
        }).config;
      suffix = lib.replaceStrings [ "." ] [ "_" ] route;
      package = "template-${lib.optionalString includeImpermanence "impermanence-"}${suffix}";
      build = if includeImpermanence then "impermanenceTarball" else "tarball";
      rawFile = if isUnstable then "vpsadminos.nix" else "vpsadminos-${expectedRelease}.nix";
      baseImports =
        (import (moduleDir + "/base.nix") {
          inherit modulesPath pkgs;
          lib = guestLib;
        }).imports;
      name = "${route}/${variant}";
    in
    rec {
      inputLock =
        copiedGraph
        && check "${name} input lock" (
          guestFlake.inputs.nixpkgs.url == "github:NixOS/nixpkgs/${expectedRef}"
          && builtins.parseFlakeRef guestFlake.inputs.nixpkgs.url == nixpkgsNode.original
          && builtins.parseFlakeRef guestFlake.inputs.vpsadminos.url == guestLock.nodes.vpsadminos.original
          && guestLock.version == flakeLock.version
          && guestLock.root == "root"
          &&
            guestLock.nodes.root.inputs == (
              {
                nixpkgs = "nixpkgs";
                vpsadminos = "vpsadminos";
              }
              // lib.optionalAttrs includeImpermanence {
                impermanence = "vpsadminos-${sourceRoot.inputs.impermanence}";
              }
            )
          && guestLock.nodes.nixpkgs == { inherit (nixpkgsNode) locked original; }
          && nixpkgs.rev == nixpkgsNode.locked.rev
          && nixpkgs.narHash == nixpkgsNode.locked.narHash
          && guestLock.nodes.vpsadminos.locked.rev == revision
          && (
            !includeImpermanence
            || builtins.parseFlakeRef guestFlake.inputs.impermanence.url == impermanenceNode.original
          )
        );
      guest =
        inputLock
        && check name (
          config.system.nixos.release == expectedRelease
          && config.system.stateVersion == expectedRelease
          && config.boot.isContainer
          && config.system.build.toplevel.drvPath == explicit.config.system.build.toplevel.drvPath
          && lib.hasInfix "vpsadminos.nixosModules.${moduleName}" (builtins.readFile files."flake.nix")
          && (
            !includeImpermanence
            || (
              lib.any (
                directory: directory.directory == "/var/lib/nixos"
              ) config.environment.persistence."/persistent".directories
              && lib.any (file: file.file == "/etc/machine-id") config.environment.persistence."/persistent".files
            )
          )
        );
      image =
        assert
          guest
          && check "${name} tarball release, module and package" (
            imageConfig.system.nixos.release == expectedRelease
            && imageConfig.system.stateVersion == expectedRelease
            && builtins.elem (toString (moduleDir + "/${rawFile}")) (map toString baseImports)
            && imageConfig.system.build.${build}.drvPath == vpsadminos.packages.${system}.${package}.drvPath
          );
        {
          inherit package variant nixpkgsNode;
          release = imageConfig.system.nixos.release;
          module = "${channel}/${rawFile}";
          drvPath = vpsadminos.packages.${system}.${package}.drvPath;
        };
      lock =
        assert inputLock;
        guestLock;
    };
  templates = lib.concatMapAttrs (route: _: {
    "${route}" = evaluateTemplate route false;
    "${route}-impermanence" = evaluateTemplate route true;
  }) routes;
  packages = vpsadminos.packages.${system};
in
assert lib.all (name: !(builtins.hasAttr name packages)) [
  "template-25_11"
  "template-impermanence-25_11"
  "template-26_05"
  "template-impermanence-26_05"
];
builtins.mapAttrs (_: template: template.guest) templates
// {
  aliases = check "generic templates track dedicated stable 26.11" (
    packages.template.drvPath == packages.template-stable.drvPath
    && packages.template-impermanence.drvPath == packages.template-impermanence-stable.drvPath
    && packages.template-stable.drvPath == packages.template-26_11.drvPath
    && packages.template-impermanence-stable.drvPath == packages.template-impermanence-26_11.drvPath
  );
  inputLocks = builtins.mapAttrs (_: template: template.inputLock) templates;
  images = builtins.mapAttrs (_: template: template.image) templates;
  locks = builtins.mapAttrs (_: template: template.lock) templates;
}
