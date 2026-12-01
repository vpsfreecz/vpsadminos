{ pkgs }:
let
  # Synthetic depmod isolates aggregation/certificate semantics. A real RTNL
  # module join remains a separate required check of module indexing.
  depmod = pkgs.writeShellScriptBin "depmod" ''
    test "$#" = 6
    test "$1" = -b && test "$2" = "$out"
    test "$3" = -C && test "$4" = "$out/etc/depmod.d"
    test "$5" = -a && test "$6" = fixture-version
    cp "$out/dependencies.fixture" "$out/lib/modules/$6/modules.dep"
    touch "$out/depmod.called"
  '';
  aggregation = import ../aggregator.nix {
    inherit (pkgs) stdenvNoCC;
    kmod = depmod;
    modules = [ ];
    buildEnv = attrs: attrs;
  };
  script = pkgs.writeShellScript "test-kernel-module-aggregation" aggregation.postBuild;
  moduleArgs = {
    inherit (pkgs) lib;
    modulesPath = pkgs.path + "/nixos/modules";
    config.boot.kernelPackages.kernel.name = "fixture-kernel";
    pkgs = pkgs // {
      aggregateModules = _: throw "The global module aggregator must remain unused";
      callPackage =
        path: args:
        pkgs.lib.makeOverridable (import path) (
          {
            inherit (pkgs) stdenvNoCC;
            kmod = depmod;
            buildEnv = attrs: attrs;
          }
          // args
        );
    };
  };
  upstream = import (moduleArgs.modulesPath + "/system/boot/kernel.nix") moduleArgs;
  wrapped = import ../../../modules/system/boot/kernel.nix moduleArgs;
  joined = wrapped.options.system.modulesTree.apply [
    "/kernel-fixture"
    "/external-fixture"
  ];
in
assert joined.name == "fixture-kernel-modules";
assert
  joined.paths == [
    "/kernel-fixture"
    "/external-fixture"
  ];
assert
  joined.pathsToLink == [
    "/lib/modules"
    "/etc/depmod.d"
  ];
assert wrapped.options.system.modulesTree.default == upstream.options.system.modulesTree.default;
assert
  wrapped.options.system.modulesTree.type.name == upstream.options.system.modulesTree.type.name;
pkgs.runCommand "kernel-module-aggregation-tests"
  {
    nativeBuildInputs = [ pkgs.python3 ];
  }
  ''
    python3 ${./test.py} ${pkgs.bash}/bin/bash ${script}
    touch "$out"
  ''
