{
  config,
  lib,
  pkgs,
  ...
}:
let
  availableKernels = import ./available-kernels.nix { inherit lib; };
  inherit (availableKernels) kernels;
  recipePolicy =
    name:
    if name == "v1" then
      {
        bindNativeTools = true;
        preserveTargetSymvers = false;
        mergeZfsFeatures = false;
        protectedSources = [ ];
      }
    else
      let
        policy = builtins.fromJSON (builtins.readFile (./recipes + "/${name}/policy.json"));
        fields = [
          "bindNativeTools"
          "mergeZfsFeatures"
          "preserveTargetSymvers"
          "protectedSources"
        ];
      in
      assert builtins.isAttrs policy && builtins.attrNames policy == fields;
      assert builtins.all builtins.isBool [
        policy.bindNativeTools
        policy.preserveTargetSymvers
        policy.mergeZfsFeatures
      ];
      assert
        builtins.isList policy.protectedSources
        && builtins.all (
          path:
          builtins.isString path
          && builtins.match "[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*" path != null
          && builtins.all (part: part != "." && part != "..") (lib.splitString "/" path)
        ) policy.protectedSources;
      policy;

  # The OS's lib/overlays/config are intentionally outside the build boundary.
  pinKey =
    definition:
    "${definition.nixpkgs.rev}:${definition.nixpkgs.narHash}:x86_64-linux:${definition.recipe}";
  pinned = builtins.listToAttrs (
    builtins.concatLists (
      map (
        entry:
        map (definition: {
          name = pinKey definition;
          value =
            if definition.recipe == "v1" then
              import ./nixpkgs.nix definition.nixpkgs
            else
              import (./recipes + "/${definition.recipe}/environment.nix") definition.nixpkgs;
        }) (builtins.attrValues entry.builds)
      ) (builtins.attrValues kernels)
    )
  );

  getKernelBuild =
    selection:
    let
      selected = if builtins.isString selection then { kernelVersion = selection; } else selection;
      version = selected.kernelVersion;
      revision = selected.kernelBuildRevision or 1;
      revisionKey = toString revision;
      definition = kernels.${version}.builds.${revisionKey};
      resolved = pinned.${pinKey definition};
      policy = recipePolicy definition.recipe;
      recipeDirectory = "os/packages/linux/recipes/${definition.recipe}";
    in
    if
      !builtins.isAttrs selected
      || !(selected ? kernelVersion)
      || !builtins.isString version
      || !builtins.all (
        name:
        builtins.elem name [
          "kernelVersion"
          "kernelBuildRevision"
        ]
      ) (builtins.attrNames selected)
      || !builtins.isInt revision
      || revision < 1
    then
      throw "Kernel selection requires kernelVersion and a positive integer kernelBuildRevision (default 1)"
    else if !(kernels ? ${version}) then
      throw "Unsupported kernel version: ${version}"
    else if !(kernels.${version}.builds ? ${revisionKey}) then
      throw "Unsupported kernel build: ${version} revision ${revisionKey}"
    else
      {
        kernelVersion = version;
        inherit revision definition;
        inherit (resolved) pkgs;
        nixpkgsSource = resolved.source;
        inherit (policy) bindNativeTools preserveTargetSymvers;
        recipeSources = map (path: ../../.. + "/${path}") (
          policy.protectedSources
          ++ lib.optionals (definition.recipe != "v1") [
            "${recipeDirectory}/policy.json"
            "${recipeDirectory}/environment.nix"
          ]
        );
      }
      // lib.optionalAttrs (resolved ? recipeSource) { inherit (resolved) recipeSource; };

  makeKernel =
    kernelBuild: extra:
    let
      definition = kernelBuild.definition;
      inherit (kernelBuild.pkgs) stdenv;
    in
    assert
      definition.recipe != "historical-9e13"
      || ((definition.features or { }) == { } && (definition.zfs.patches or [ ]) == [ ]);
    kernelBuild.pkgs.callPackage
      (if definition.recipe == "historical-9e13" then ./recipes/historical-9e13 else ./default.nix)
      (
        {
          inherit kernelBuild;
          # The immutable builders read these aliases from stdenv. Supply
          # them only to generic.nix, using the recipe's own platform.
          callPackage = kernelBuild.pkgs.newScope {
            inherit (kernelBuild.pkgs) callPackage;
            stdenv = stdenv // {
              inherit (stdenv.hostPlatform) isLinux is64bit;
            };
          };
          inherit (kernelBuild) kernelVersion;
          url = "https://github.com/vpsfreecz/linux/archive/${definition.rev}.tar.gz";
          inherit (definition) sha256;
          structuredExtraConfig = definition.structuredExtraConfig or { };
          features = definition.features or { };
          kernelPatches = definition.kernelPatches or [ ];
        }
        // lib.optionalAttrs (definition.recipe == "git-tar") {
          # Keep the shared builder's file contract without changing other recipes.
          fetchurl =
            _:
            import ./recipes/git-tar/source.nix {
              inherit (kernelBuild) pkgs;
              inherit (definition) rev sha256;
            };
        }
        // extra
      );

  genKernelPackage = selection: makeKernel (getKernelBuild selection) { };

  genKernelPackageWithZfsBuiltin =
    {
      kernelVersion,
      kernelBuildRevision ? 1,
      zfsBuiltinPkg,
    }:
    let
      kernelBuild = getKernelBuild { inherit kernelVersion kernelBuildRevision; };
    in
    makeKernel kernelBuild {
      inherit zfsBuiltinPkg;
      # The historical source integration used a merge marker and produced
      # loadable in-tree ZFS. Preserve that construction and its exact output.
      features =
        if (recipePolicy kernelBuild.definition.recipe).mergeZfsFeatures then
          kernelBuild.pkgs.lib.mkMerge [
            (kernelBuild.definition.features or { })
            { zfsBuiltin = true; }
          ]
        else
          (kernelBuild.definition.features or { }) // { zfsBuiltin = true; };
    };

  genZfsBuiltinPackage =
    kernel:
    let
      kernelBuild = kernel.kernelBuild or (throw "Builtin ZFS requires a kernel.kernelBuild binding");
      historical = kernelBuild.definition.recipe == "historical-9e13";
    in
    (kernelBuild.pkgs.callPackage
      (if historical then kernelBuild.recipeSource + "/os/packages/zfs" else ../zfs)
      {
        configFile = "builtin";
        inherit kernel;
        inherit (kernelBuild.definition.zfs) rev sha256;
      }
    ).zfsStable
      (
        {
          enableDebug = config.system.vpsadminos.zfsDebug;
        }
        // kernelBuild.pkgs.lib.optionalAttrs (!historical) {
          extraPatches = kernelBuild.definition.zfs.patches or [ ];
        }
      );

  genZfsUserPackage =
    selection:
    let
      kernelBuild = getKernelBuild selection;
    in
    (pkgs.callPackage ../zfs {
      configFile = "user";
      inherit (kernelBuild.definition.zfs) rev sha256;
    }).zfsStable
      {
        enableDebug = config.system.vpsadminos.zfsDebug;
      };
in
{
  defaultVersion =
    if config.system.vpsadminos.enableUnstable then
      availableKernels.unstableKernelVersion
    else
      availableKernels.stableKernelVersion;
  inherit
    getKernelBuild
    genKernelPackage
    genKernelPackageWithZfsBuiltin
    genZfsBuiltinPackage
    genZfsUserPackage
    kernels
    ;
}
