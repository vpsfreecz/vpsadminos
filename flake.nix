{
  description = "vpsAdminOS flake";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/release-26.11";
  inputs.nixpkgsContainerStable.url = "github:NixOS/nixpkgs/nixos-26.11";
  inputs.nixpkgsUnstable.url = "github:NixOS/nixpkgs/nixos-unstable";
  # Retained kernel recipes need this full flake and its independent input graph.
  inputs.vpsadminosRetained39f.url = "git+https://github.com/vpsfreecz/vpsadminos.git?rev=39fcd309b5c9889e0cb716477d42c764b84a8832";
  inputs.impermanence.url = "github:nix-community/impermanence";
  inputs.netlinkrb = {
    url = "github:vpsfreecz/netlinkrb";
    flake = false;
  };
  inputs.ruby-lxc = {
    url = "github:vpsfreecz/ruby-lxc/2026-06-03-nixos-26-05-port";
    flake = false;
  };

  outputs =
    inputs@{
      self,
      nixpkgs,
      nixpkgsUnstable,
      ...
    }:
    import ./nix/flake/outputs.nix {
      inherit
        inputs
        nixpkgs
        nixpkgsUnstable
        self
        ;
      root = ./.;
    };
}
