{
  config,
  lib,
  pkgs,
  ...
}:
let
  availableKernels = import ./available-kernels.nix { inherit lib; };
  inherit (availableKernels) kernels;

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
          value = import ./nixpkgs.nix definition.nixpkgs;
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
      };

  makeKernel =
    kernelBuild: extra:
    let
      definition = kernelBuild.definition;
    in
    kernelBuild.pkgs.callPackage ./default.nix (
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
      # This API takes plain attributes, not a module merge marker.
      features = (kernelBuild.definition.features or { }) // {
        zfsBuiltin = true;
      };
    };

  genZfsBuiltinPackage =
    kernel:
    let
      kernelBuild = kernel.kernelBuild or (throw "Builtin ZFS requires a kernel.kernelBuild binding");
    in
    (kernelBuild.pkgs.callPackage ../zfs {
      configFile = "builtin";
      inherit kernel;
      inherit (kernelBuild.definition.zfs) rev sha256;
    }).zfsStable
      {
        enableDebug = config.system.vpsadminos.zfsDebug;
        extraPatches = kernelBuild.definition.zfs.patches or [ ];
      };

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
