# Immutable sources shared by the pure check and registered upgrade suite.
{
  system,
  nixpkgsUnstable ? null,
  impermanence ? null,
}:
let
  # Historical package inputs belong to the persisted-state fixtures only.
  historical = {
    "25.11" = {
      type = "github";
      owner = "NixOS";
      repo = "nixpkgs";
      rev = "b6018f87da91d19d0ab4cf979885689b469cdd41";
      narHash = "sha256-twXPFqFsrrY5r28Zh7Homgcp2gUMBgQ6WDS98Q/3xFI=";
      lastModified = 1782847189;
    };
    "26.05" = {
      type = "github";
      owner = "NixOS";
      repo = "nixpkgs";
      rev = "9aa1957a97793db1ac0df0b9f6a9d1da286a24f9";
      narHash = "sha256-n1a5xx+EsopmJXtW7iCKm/ZdWxndx4FJT8ZFpGbvkXo=";
      lastModified = 1795963614;
    };
  };
  lock = builtins.fromJSON (builtins.readFile ../../flake.lock);
  fetch = locked: builtins.fetchTree ({ type = "github"; } // locked);
  fromLock = name: fetch lock.nodes.${lock.nodes.root.inputs.${name}}.locked;
  release = source: {
    inherit source;
    lib = (import (source + "/lib")) // {
      nixosSystem = args: import (source + "/nixos/lib/eval-config.nix") (args // { inherit system; });
    };
  };
  oldMetadata = {
    owner = "vpsfreecz";
    repo = "vpsadminos";
    rev = "1150e37b1cc997b1728f2fda806a3433ef55b798";
    narHash = "sha256-PdZ1g1KtuxL/3T1E01jKhj3Npmkd4G8EJIzS0OSiaMA=";
  };
in
{
  releases =
    builtins.mapAttrs (
      version: pin:
      let
        guest = release (fetch pin).outPath;
      in
      assert guest.lib.trivial.release == version;
      guest
    ) historical
    // {
      unstable = release (
        if nixpkgsUnstable == null then (fromLock "nixpkgsUnstable").outPath else nixpkgsUnstable.outPath
      );
    };
  impermanenceModule =
    (if impermanence == null then (fromLock "impermanence").outPath else impermanence.outPath)
    + "/nixos.nix";
  oldSource = (fetch oldMetadata).outPath;
  inherit oldMetadata;
}
