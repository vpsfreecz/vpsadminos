# Retained guest releases stay independent of the moving host input.
let
  pin =
    release: locked:
    let
      github = {
        type = "github";
        owner = "NixOS";
        repo = "nixpkgs";
      };
    in
    {
      input = builtins.getFlake "github:NixOS/nixpkgs/${locked.rev}?narHash=${locked.narHash}";
      node = {
        original = github // {
          ref = "nixos-${release}";
        };
        locked = github // locked;
      };
    };
in
{
  "25.11" = pin "25.11" {
    rev = "b6018f87da91d19d0ab4cf979885689b469cdd41";
    narHash = "sha256-twXPFqFsrrY5r28Zh7Homgcp2gUMBgQ6WDS98Q/3xFI=";
    lastModified = 1782847189;
  };
  "26.05" = pin "26.05" {
    rev = "9aa1957a97793db1ac0df0b9f6a9d1da286a24f9";
    narHash = "sha256-n1a5xx+EsopmJXtW7iCKm/ZdWxndx4FJT8ZFpGbvkXo=";
    lastModified = 1795963614;
  };
}
