{ lib }:
{
  dateAdded = "2026-10-17";
  builds."1" = {
    nixpkgs = {
      rev = "3c1b4aef12b6d7161428c0a4caf721a9ebc69277";
      narHash = "sha256-OLXAYm7X3o5DT6GcQrD/RzZ5EzR1gPrAja/KVTvVoYI=";
    };
    recipe = "retained-113";
    rev = "1dfea587406b7dd79973831d1677fb2418e5e9aa";
    sha256 = "sha256-IvyBosmZkpWxAK4Bz0sQ+RBwUQZwN+GtBxwjBY1lAdQ=";
    zfs = {
      rev = "481845fca6ae3f61ca2262c1a5693a58ae364650";
      sha256 = "sha256-/zeZH5EJYa0zaNcbMUoeHp6UnHNAMUrjgok/VgWI88A=";
      patches = [ ../../zfs/zfs235-free-account.patch ];
    };
    kernelPatches = [ ];
  };
  builds."2" = {
    nixpkgs = {
      rev = "3fdd4fc17f987c7eff63ee7f0bc376e8eb90e495";
      narHash = "sha256-xcFPCx9jwVrzyrPS6SuFmnaHUbNlw9C5qQWEfx/ksBg=";
    };
    recipe = "retained-39f";
    rev = "1dfea587406b7dd79973831d1677fb2418e5e9aa";
    sha256 = "sha256-IvyBosmZkpWxAK4Bz0sQ+RBwUQZwN+GtBxwjBY1lAdQ=";
    zfs = {
      rev = "481845fca6ae3f61ca2262c1a5693a58ae364650";
      sha256 = "sha256-/zeZH5EJYa0zaNcbMUoeHp6UnHNAMUrjgok/VgWI88A=";
      patches = [ ../../zfs/zfs235-free-account.patch ];
    };
    kernelPatches = [ ];
  };
}
