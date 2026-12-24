pin:
let
  resolved = import ../../nixpkgs.nix pin;
  nativePkgs = resolved.pkgs;
  nativeStdenv = nativePkgs.stdenv;

  # The v1 builders read the PC kernel settings removed from Nixpkgs 26.11.
  hostPlatform = nativeStdenv.hostPlatform // {
    linux-kernel = {
      name = "pc";
      baseConfig = "defconfig";
      autoModules = true;
      target = "bzImage";
    };
  };
  stdenv = nativeStdenv // {
    inherit hostPlatform;
    buildPlatform = hostPlatform;
  };

  # Pass the same environment through nested callPackage calls in the builders.
  callPackage = nativePkgs.newScope { inherit callPackage pkgs stdenv; };
  pkgs = nativePkgs // {
    inherit callPackage stdenv;
  };
in
assert nativeStdenv.hostPlatform.system == "x86_64-linux";
assert nativeStdenv.hostPlatform == nativeStdenv.buildPlatform;
{
  inherit (resolved) source;
  inherit pkgs;
}
