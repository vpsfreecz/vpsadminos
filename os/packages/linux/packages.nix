{
  config,
  lib,
  pkgs,
  vpsadminosRetained39f ? config._module.args.vpsadminosRetained39f or null,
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
              import (./recipes + "/${definition.recipe}/environment.nix") (
                definition.nixpkgs
                // lib.optionalAttrs (definition.recipe == "retained-39f") {
                  inherit vpsadminosRetained39f;
                }
              );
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
      effectiveZfs =
        if definition.recipe == "retained-39f" then
          let
            original = import (resolved.recipeSource + "/os/packages/linux/available-kernels.nix") {
              lib = resolved.pkgs.lib;
            };
            frozen = original.kernels.${version}.zfs;
          in
          # Retained builders consume the frozen ordered patch paths. Keep the
          # current declaration as metadata, but refuse a different source pin.
          assert lib.assertMsg (
            frozen.rev == definition.zfs.rev
          ) "Retained ZFS revision differs from its declaration";
          assert lib.assertMsg (
            frozen.sha256 == definition.zfs.sha256
          ) "Retained ZFS hash differs from its declaration";
          frozen
        else
          definition.zfs;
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
        inherit revision definition effectiveZfs;
        inherit (resolved) pkgs;
        nixpkgsSource = resolved.source;
        packageSource = {
          revision = definition.nixpkgs.rev;
          narHash = definition.nixpkgs.narHash;
          sourcePath = resolved.source;
          actualPath = resolved.pkgs.path;
          normalCompiler = resolved.normalCompiler or resolved.pkgs.stdenv.cc;
        };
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
    in
    assert
      definition.recipe != "historical-9e13"
      || ((definition.features or { }) == { } && (definition.zfs.patches or [ ]) == [ ]);
    kernelBuild.pkgs.callPackage
      (
        if definition.recipe == "historical-9e13" then
          ./recipes/historical-9e13
        else if definition.recipe == "retained-39f" then
          ./recipes/retained-39f
        else
          ./default.nix
      )
      (
        {
          inherit kernelBuild;
          inherit (kernelBuild) kernelVersion;
          url = "https://github.com/vpsfreecz/linux/archive/${definition.rev}.tar.gz";
          inherit (definition) sha256;
          structuredExtraConfig = definition.structuredExtraConfig or { };
          features = definition.features or { };
          kernelPatches = definition.kernelPatches or [ ];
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
      retained = kernelBuild.definition.recipe == "retained-39f";
    in
    (kernelBuild.pkgs.callPackage
      (if historical || retained then kernelBuild.recipeSource + "/os/packages/zfs" else ../zfs)
      {
        configFile = "builtin";
        inherit kernel;
        inherit (kernelBuild.effectiveZfs) rev sha256;
      }
    ).zfsStable
      (
        {
          enableDebug = config.system.vpsadminos.zfsDebug;
        }
        // kernelBuild.pkgs.lib.optionalAttrs (!historical) {
          extraPatches = kernelBuild.effectiveZfs.patches or [ ];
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
