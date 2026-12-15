{ lib }:
{
  dateAdded = "2026-12-14";
  builds."1" = {
    nixpkgs = {
      rev = "ff8c1669a92f2e940794464130164ea73ed8c9a6";
      narHash = "sha256-8pBgmprtVWV3hA7J31K7NwHl9W8G9B27mjrBEAHa/yM=";
    };
    recipe = "v2";
    rev = "94dbb72c4b3a0c0dff5062e710206b688087d0ad";
    sha256 = "sha256-oeFLtGS3Ay70IpatDNymgS4g7tetk6X8oEgx8oW7EXo=";
    zfs = {
      rev = "481845fca6ae3f61ca2262c1a5693a58ae364650";
      sha256 = "sha256-/zeZH5EJYa0zaNcbMUoeHp6UnHNAMUrjgok/VgWI88A=";
      patches = [ ../../zfs/zfs235-free-account.patch ];
    };
    kernelPatches = (import ../kernel-specific/6.12.122).kernelPatches;
  };
}
