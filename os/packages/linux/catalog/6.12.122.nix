{ lib }:
{
  dateAdded = "2026-12-14";
  builds."1" = {
    nixpkgs = {
      rev = "ff8c1669a92f2e940794464130164ea73ed8c9a6";
      narHash = "sha256-8pBgmprtVWV3hA7J31K7NwHl9W8G9B27mjrBEAHa/yM=";
    };
    recipe = "v2";
    rev = "94fd94e70368d92109f5191be0ca9c37cbf208fd";
    sha256 = "sha256-u1n5xcc6x5IHmK2mqRtAPSVRdgVVSeX9NSUJExBm+r0=";
    zfs = {
      rev = "481845fca6ae3f61ca2262c1a5693a58ae364650";
      sha256 = "sha256-/zeZH5EJYa0zaNcbMUoeHp6UnHNAMUrjgok/VgWI88A=";
      patches = [ ../../zfs/zfs235-free-account.patch ];
    };
    kernelPatches = [ ];
  };
}
