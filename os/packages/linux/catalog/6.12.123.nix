{ lib }:
{
  dateAdded = "2026-12-20";
  builds."1" = {
    nixpkgs = {
      rev = "1fbe61b5b2777efca71359c92e61e1a638760997";
      narHash = "sha256-vJFigjmXHH8iHNqF5rExgZeRZktXNgyxaGLo+jFnY28=";
    };
    recipe = "git-tar";
    rev = "22b531a15b21fb6631fecb059e1684163570d626";
    sha256 = "sha256-UzAMrVkPgGahunRXXo0C4oI0+9OSNbEgD5rETRC37/0=";
    zfs = {
      rev = "481845fca6ae3f61ca2262c1a5693a58ae364650";
      sha256 = "sha256-/zeZH5EJYa0zaNcbMUoeHp6UnHNAMUrjgok/VgWI88A=";
      patches = [ ../../zfs/zfs235-free-account.patch ];
    };
    kernelPatches = [ ];
  };
}
