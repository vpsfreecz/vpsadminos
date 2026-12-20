{ lib }:
{
  dateAdded = "2026-12-20";
  builds."1" = {
    nixpkgs = {
      rev = "278fc0985ac9e8660f513971a9192699f0b63dd1";
      narHash = "sha256-UgwRsfGoNoMjKFOyAY/xWPsF2XcxUUAt54h///W4ceU=";
    };
    recipe = "v2";
    rev = "3a5b415a9f267ea289cb5b208c2f5ffe9f1ec1df";
    sha256 = "sha256-L2QtUa+UTFAjVgPHKfh/b/C88Xz8oONxFDcAOVGAzN4=";
    zfs = {
      rev = "481845fca6ae3f61ca2262c1a5693a58ae364650";
      sha256 = "sha256-/zeZH5EJYa0zaNcbMUoeHp6UnHNAMUrjgok/VgWI88A=";
      patches = [ ../../zfs/zfs235-free-account.patch ];
    };
    kernelPatches = [ ];
  };
}
