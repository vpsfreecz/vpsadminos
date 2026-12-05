{ lib }:
{
  dateAdded = "2026-11-30";
  builds."1" = {
    nixpkgs = {
      rev = "64ac961a07ffd23b52f06ae9f6e6fc84dad7906e";
      narHash = "sha256-ZFSdGT2a6iMRkmZY7tVc6Tuxuh2+udijk/COzwU+9Uo=";
    };
    recipe = "v1";
    rev = "51d3bf4c5324ac7d915770e82bba230dcd67959d";
    sha256 = "sha256-TsKx9JuHExFiZ40YfscNXNoU1I4XPx6KPv6NKm/Nsxc=";
    zfs = {
      rev = "481845fca6ae3f61ca2262c1a5693a58ae364650";
      sha256 = "sha256-/zeZH5EJYa0zaNcbMUoeHp6UnHNAMUrjgok/VgWI88A=";
      patches = [ ../../zfs/zfs235-free-account.patch ];
    };
    kernelPatches = [ ];
  };
}
