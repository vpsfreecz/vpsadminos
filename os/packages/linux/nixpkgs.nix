{ rev, narHash }:
let
  source = builtins.fetchTarball {
    url = "https://github.com/NixOS/nixpkgs/archive/${rev}.tar.gz";
    sha256 = narHash;
  };
in
{
  inherit source;
  pkgs = import source {
    system = "x86_64-linux";
    config = { };
    overlays = [ ];
  };
}
