{ lib }:
{
  dateAdded = "2026-12-30";
  builds."1" = {
    nixpkgs = {
      rev = "2b3e32f383b898dd2d63f0133062d3f176925674";
      narHash = "sha256-AV/dLwfn0HGrHFC0+CuFF8jTvdygZOooMIMN8dcycwc=";
    };
    recipe = "git-tar";
    rev = "f8e713f74c5fc96f2763057b16fbad71bce3b908";
    sha256 = "sha256-xQN5LpLpWPf71WWzFoXOcup2gMBvPGVEVPyk+iHhWuI=";
    zfs = {
      rev = "481845fca6ae3f61ca2262c1a5693a58ae364650";
      sha256 = "sha256-/zeZH5EJYa0zaNcbMUoeHp6UnHNAMUrjgok/VgWI88A=";
      patches = [ ../../zfs/zfs235-free-account.patch ];
    };
    kernelPatches = [ ];
  };
}
