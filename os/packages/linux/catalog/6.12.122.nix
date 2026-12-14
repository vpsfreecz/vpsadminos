{ lib }:
{
  dateAdded = "2026-12-14";
  builds."1" = {
    nixpkgs = {
      rev = "3c1b4aef12b6d7161428c0a4caf721a9ebc69277";
      narHash = "sha256-OLXAYm7X3o5DT6GcQrD/RzZ5EzR1gPrAja/KVTvVoYI=";
    };
    recipe = "v1";
    rev = "94dbb72c4b3a0c0dff5062e710206b688087d0ad";
    sha256 = "sha256-oeFLtGS3Ay70IpatDNymgS4g7tetk6X8oEgx8oW7EXo=";
    zfs = {
      rev = "481845fca6ae3f61ca2262c1a5693a58ae364650";
      sha256 = "sha256-/zeZH5EJYa0zaNcbMUoeHp6UnHNAMUrjgok/VgWI88A=";
      patches = [ ../../zfs/zfs235-free-account.patch ];
    };
    kernelPatches = [ ];
  };
}
