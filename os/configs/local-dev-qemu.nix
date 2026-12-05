{
  config,
  pkgs,
  lib,
  ...
}:
let
  devLib = ../lib/dev;

  localKernelStage = builtins.getEnv "VPSADMINOS_LOCAL_KERNEL_STAGE";
  localZfsStage = builtins.getEnv "VPSADMINOS_LOCAL_ZFS_STAGE";
  localZfsStagePath = if localZfsStage == "" then null else /. + localZfsStage;

  stagedKernel =
    if localKernelStage == "" then
      null
    else
      throw "VPSADMINOS_LOCAL_KERNEL_STAGE imports a prebuilt image without its original kernel build binding; livepatch/module combinations are unsupported. Build an exact catalogue-version source snapshot with its selected package set instead.";

  stagedZfsKernel =
    if localZfsStage == "" then
      null
    else
      assert stagedKernel != null;
      import (devLib + "/local-zfs-package.nix") {
        inherit pkgs lib;
        stage = localZfsStage;
        kind = "kernel";
        kernel = stagedKernel;
      };

  stagedZfsUser =
    if localZfsStagePath == null || !(builtins.pathExists (localZfsStagePath + "/user/out")) then
      null
    else
      import (devLib + "/local-zfs-package.nix") {
        inherit pkgs lib;
        stage = localZfsStage;
        kind = "user";
      };

  kernelPackagesWithStagedZfs =
    if stagedKernel == null then
      null
    else
      (pkgs.linuxPackagesFor stagedKernel).extend (
        self: super: {
          zfs = stagedZfsKernel;
        }
      );
in
lib.mkIf (stagedKernel != null || stagedZfsKernel != null || stagedZfsUser != null) {
  boot.kernelVersion = lib.mkIf (stagedKernel != null) (lib.mkForce stagedKernel.version);
  boot.kernelPackage = lib.mkIf (stagedKernel != null) (lib.mkForce stagedKernel);
  boot.kernelPackages = lib.mkIf (stagedZfsKernel != null) (lib.mkForce kernelPackagesWithStagedZfs);
  boot.zfsUserPackage = lib.mkIf (stagedZfsUser != null) (lib.mkForce stagedZfsUser);
  boot.zfsBuiltin = lib.mkIf (stagedKernel != null || stagedZfsKernel != null) (lib.mkForce false);
}
