# Private boot wrapper for the adjacent historical transition, not a kernel recipe.
{ originalBoot, candidate }:
let
  baseline = "9e13be53e3dafd8dfa8ff251919b432bbd04608e";
  expected = {
    narHash = "sha256-Nj/vqk4/VHEI5LriAUguxocEeiQoTYkt60lNeDpcBCM=";
    imageSha256 = "721a990efbeeaaa858b7d40595fed95e0a6e09e8e120f3290ddb650fbad5da51";
    configSha256 = "17d9f022289d2d38b1436eb06195bc0f48e5417c429b459165a5dea656b979eb";
    notesSha256 = "9eaee5ea5e5544e6132fa275cdb07ebdb072cbef6755b11ec50c8ed71b0800ba";
  };
  require = condition: message: if condition then true else throw "original48 boot input: ${message}";
  shape = require (
    builtins.isAttrs originalBoot
    &&
      builtins.attrNames originalBoot == [
        "configSha256"
        "imageSha256"
        "kernelPath"
        "narHash"
        "notesSha256"
      ]
    && builtins.all builtins.isString (builtins.attrValues originalBoot)
  ) "expected exactly the five original-boot fields";
  profile = require (
    builtins.removeAttrs originalBoot [ "kernelPath" ] == expected
  ) "binding does not name the immutable historical byte profile";
  pathCheck = require (
    builtins.match "/nix/store/[0-9abcdfghijklmnpqrsvwxyz]{32}-original48-boot-input" originalBoot.kernelPath
    != null
    && builtins.pathExists (originalBoot.kernelPath + "/bzImage")
    && builtins.pathExists (originalBoot.kernelPath + "/lib/modules/6.12.48/modules.dep")
  ) "missing distinct original48 snapshot";
  kernel = builtins.path {
    path = /. + originalBoot.kernelPath;
    name = "original48-boot-input";
    sha256 = expected.narHash;
    recursive = true;
  };
  bytes = require (
    toString kernel == originalBoot.kernelPath
    && builtins.hashFile "sha256" (kernel + "/bzImage") == expected.imageSha256
  ) "snapshot NAR or image differs from the original";
  environment = import ../../../../../os/packages/linux/recipes/historical-9e13/environment.nix {
    rev = "d2ed99647a4b195f0bcc440f76edfa10aeb3b743";
    narHash = "sha256-h1BW2y7CY4LI9w61R02wPaOYfmYo82FyRqHIwukQ6SY=";
  };
  # Only this opt-in invocation supplies the old module lookup. Both the current
  # OS factory and make-test retain their explicit current Nixpkgs arguments.
  lookup = require (
    toString (builtins.findFile builtins.nixPath "nixpkgs") == toString environment.source
  ) "set invocation-local NIX_PATH=nixpkgs=<historical environment.source>";
  inherit (environment.pkgs) lib;
  moduleRoot = kernel + "/lib/modules/6.12.48";
  depRows = map (line: lib.splitString ":" line) (
    builtins.filter (line: line != "") (
      lib.splitString "\n" (builtins.readFile (moduleRoot + "/modules.dep"))
    )
  );
  moduleName =
    path:
    lib.replaceStrings [ "-" ] [ "_" ] (
      builtins.head (lib.splitString ".ko" (builtins.baseNameOf path))
    );
  builtinModules = lib.splitString "\n" (builtins.readFile (moduleRoot + "/modules.builtin"));
  requiredModules = [
    "virtio"
    "virtio_pci"
    "virtio_net"
    "virtio_rng"
    "virtio_blk"
    "virtio_console"
    "squashfs"
    "nfsd"
    "sunrpc"
    "auth_rpcgss"
    "zfs"
  ];
  regularModule =
    path:
    builtins.match "kernel/[A-Za-z0-9_+./-]+\\.ko(\\.(xz|zst|gz))?" path != null
    && !(lib.hasInfix ".." path)
    &&
      ((builtins.readDir (moduleRoot + "/${builtins.dirOf path}")).${builtins.baseNameOf path} or null)
      == "regular";
  modulePresent =
    name:
    let
      rows = builtins.filter (row: moduleName (builtins.head row) == name) depRows;
    in
    if rows == [ ] then
      builtins.length (builtins.filter (path: moduleName path == name) builtinModules) == 1
    else
      builtins.length rows == 1
      && builtins.length (builtins.head rows) == 2
      && builtins.all regularModule (
        [ (builtins.head (builtins.head rows)) ]
        ++ builtins.filter (path: path != "") (lib.splitString " " (builtins.elemAt (builtins.head rows) 1))
      );
  modulesPresent = require (builtins.all modulePresent requiredModules) "missing original boot, storage, network or NFS module dependency";
  machine = import (environment.recipeSource + "/tests/machines/with-empty.nix") {
    pkgs = environment.pkgs;
    config = { lib, ... }: {
      boot.kernelVersion = lib.mkForce "6.12.48";
      boot.initrd.withHwSupport = false;
      services.live-patches.enable = false;
      # This baseline predates the eBPF livepatch service.
      system.build.kernel = lib.mkForce kernel;
      system.modulesTree = lib.mkForce [ kernel ];
      system.extraDependencies = [ candidate ];
      # The old toplevel builder links kernelPackages independently of build.kernel.
      # Replace only this disposable boot wrapper's links after normal assembly.
      system.extraSystemBuilderCmds = lib.mkAfter ''
        ln -sfn ${kernel}/bzImage "$out/kernel"
        ln -sfn ${kernel} "$out/kernel-modules"
        test "$(readlink -f "$out/kernel")" = ${kernel}/bzImage
        test "$(readlink -f "$out/kernel-modules")" = ${kernel}
      '';
    };
  };
  os = import (environment.recipeSource + "/os") {
    configuration = null;
    pkgs = environment.source;
    system = "x86_64-linux";
    modules = [ machine.config ];
  };
in
builtins.deepSeq [ shape profile pathCheck bytes modulesPresent lookup ] {
  inherit
    baseline
    expected
    kernel
    os
    requiredModules
    ;
  # Config/notes hashes reuse the accepted extraction facts for this exact image;
  # reading the binding is not a new extraction or direct measurement of them.
}
