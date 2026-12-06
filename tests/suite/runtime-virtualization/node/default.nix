{ distro }:
{
  scripts."${distro}-node" = builtins.replaceStrings [ "@DISTRO@" ] [ distro ] (
    builtins.readFile ./script.rb
  );
}
