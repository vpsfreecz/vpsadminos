{ rev, narHash }:
let
  # Archive names are part of the historical constructor's source identity.
  source = builtins.fetchTarball {
    name = "${rev}.tar.gz";
    url = "https://github.com/NixOS/nixpkgs/archive/${rev}.tar.gz";
    sha256 = narHash;
  };
  osRevision = "9e13be53e3dafd8dfa8ff251919b432bbd04608e";
  # Recreate native file-path context, as in the original relative imports.
  recipeSource =
    /.
    + builtins.unsafeDiscardStringContext (
      builtins.fetchTarball {
        name = "${osRevision}.tar.gz";
        url = "https://github.com/vpsfreecz/vpsadminos/archive/${osRevision}.tar.gz";
        sha256 = "02klmk1ipvnshjs6lk5gdxxap1a3f1m3c122lhpb4xl1a0shjf3a";
      }
    );
in
assert rev == "d2ed99647a4b195f0bcc440f76edfa10aeb3b743";
{
  inherit source recipeSource;
  pkgs = import source {
    system = "x86_64-linux";
    config = { };
    # The original ZFS integration embeds these exact mount/umount helpers.
    overlays = [
      (_: prev: {
        util-linux = prev.util-linux.override {
          systemdSupport = false;
          systemd = null;
        };
      })
    ];
  };
}
