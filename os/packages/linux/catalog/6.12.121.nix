{ lib }:
{
  dateAdded = "2026-12-06";
  rev = "06c6191d104083b0d667f12bc3b7e9df20f2c397";
  sha256 = "sha256-rBATvrQYoj7zXp6rf9Sdtjl+s9wIugVYNqCzpCX20yQ=";
  zfs = {
    rev = "481845fca6ae3f61ca2262c1a5693a58ae364650";
    sha256 = "sha256-/zeZH5EJYa0zaNcbMUoeHp6UnHNAMUrjgok/VgWI88A=";
    patches = [ ../../zfs/zfs235-free-account.patch ];
  };
}
