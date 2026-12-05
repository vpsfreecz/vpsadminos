{ rev, narHash }:
let
  resolved = import ../../nixpkgs.nix { inherit rev narHash; };
in
assert rev == "3c1b4aef12b6d7161428c0a4caf721a9ebc69277";
{
  inherit (resolved) source;
  pkgs = import resolved.source {
    system = "x86_64-linux";
    config = { };
    # Preserve the helper paths embedded by the deployed 113 construction.
    overlays = [
      (_: prev: {
        util-linux = prev.util-linux.override { systemdSupport = false; };
      })
    ];
  };
}
