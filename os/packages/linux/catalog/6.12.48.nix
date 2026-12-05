{ lib }:
{
  dateAdded = "2025-09-20";
  builds."1" = {
    nixpkgs = {
      rev = "d2ed99647a4b195f0bcc440f76edfa10aeb3b743";
      narHash = "sha256-h1BW2y7CY4LI9w61R02wPaOYfmYo82FyRqHIwukQ6SY=";
    };
    recipe = "historical-9e13";
    rev = "5bbd15d9e42bca0ca4a8d102f5ea95cc71803e44";
    sha256 = "sha256-sJThPPzpW2gZinao9dLBpFokxwpsm3U4QxHvNk0S+GA=";
    zfs = {
      rev = "e0156ef58e8a113524efa45553e0321bf8c0f124";
      sha256 = "sha256-4Y73rsSguirDTHZHZATcMGeN3vWwlqEEWZOnBXJDNu8=";
    };
    kernelPatches = [ ];
  };
}
