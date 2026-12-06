import ../../make-template.nix (
  { distro, cgroupVersion }: {
    instance = "${distro}-v${toString cgroupVersion}";
    test =
      { pkgs }:
      (import ./common.nix {
        inherit pkgs cgroupVersion;
        nativeVariant = distro;
      })
      // {
        name = "runtime-native-image-${distro}-v${toString cgroupVersion}";
        description = "Native Image in one dedicated ${distro} cgroup v${toString cgroupVersion} VM";
      };
  }
)
