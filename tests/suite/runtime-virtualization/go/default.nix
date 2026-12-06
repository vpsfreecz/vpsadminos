{ distro }:
{
  scripts."${distro}-go" = builtins.replaceStrings [ "@DISTRO@" ] [ distro ] (
    builtins.readFile ./script.rb
  );
}
