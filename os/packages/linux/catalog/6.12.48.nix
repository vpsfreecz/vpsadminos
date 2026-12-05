{ lib }:
{
  dateAdded = "2025-09-20";
  builds."1" = {
    nixpkgs = {
      rev = "64ac961a07ffd23b52f06ae9f6e6fc84dad7906e";
      narHash = "sha256-ZFSdGT2a6iMRkmZY7tVc6Tuxuh2+udijk/COzwU+9Uo=";
    };
    recipe = "v1";
    rev = "5bbd15d9e42bca0ca4a8d102f5ea95cc71803e44";
    sha256 = "sha256-sJThPPzpW2gZinao9dLBpFokxwpsm3U4QxHvNk0S+GA=";
    zfs = {
      rev = "e0156ef58e8a113524efa45553e0321bf8c0f124";
      sha256 = "sha256-4Y73rsSguirDTHZHZATcMGeN3vWwlqEEWZOnBXJDNu8=";
    };
    kernelPatches = [ ];
  };
}
