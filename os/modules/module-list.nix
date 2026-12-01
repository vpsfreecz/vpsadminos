{ nixpkgsPath }:
(import ./nixos-modules.nix { inherit nixpkgsPath; })
++ [
  ./system/boot/initrd-ssh.nix
  ./system/boot/console.nix
]
++ (import ./os-modules.nix)
