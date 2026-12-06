{ distro }:
{
  scripts."${distro}-beam" = builtins.replaceStrings [ "@DISTRO@" ] [ distro ] (
    builtins.readFile ./script.rb
  );
}
