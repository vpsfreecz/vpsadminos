{ distro }:

let
  script =
    family:
    builtins.replaceStrings [ "@DISTRO@" "@FAMILY@" ] [ distro family ] (builtins.readFile ./test.rb);
in
{
  scripts = {
    "${distro}-hotspot" = script "hotspot";
    "${distro}-graal-jvm" = script "graal-jvm";
    "${distro}-native-image" = script "native-image";
  };
}
