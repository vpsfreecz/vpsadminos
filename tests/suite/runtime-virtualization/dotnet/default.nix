{ distro }:

let
  script =
    family:
    builtins.replaceStrings [ "@DISTRO@" "@FAMILY@" ] [ distro family ] (
      builtins.readFile ./assertions.rb + "\n" + builtins.readFile ./script.rb
    );
in
{
  scripts = {
    "${distro}-dotnet" = script "dotnet";
  }
  // (
    if distro == "ubuntu-24_04" then
      {
        "${distro}-dotnet-regression" = script "dotnet-regression";
      }
    else
      { }
  );
}
