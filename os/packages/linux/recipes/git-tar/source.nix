{
  pkgs,
  rev,
  sha256,
}:
assert builtins.match "[0-9a-f]{40}" rev != null;
let
  sourceTree = pkgs.fetchgit {
    name = "source";
    url = "https://github.com/vpsfreecz/linux.git";
    inherit rev;
    hash = sha256; # Recursive NAR hash of the Git checkout, not a tarball hash.
    fetchSubmodules = false;
    fetchLFS = false;
    leaveDotGit = false;
  };
in
pkgs.runCommand "linux-${rev}.tar.gz"
  {
    nativeBuildInputs = [
      pkgs.gnutar
      pkgs.gzip
    ];
    passthru = { inherit sourceTree; };
  }
  ''
    set -euo pipefail
    export LC_ALL=C
    # Rename member paths only; do not rewrite symlink targets.
    tar --create --file=- --format=gnu --sort=name --mtime=@0 \
      --owner=0 --group=0 --numeric-owner --hard-dereference \
      --transform='flags=rSH;s,^\.,linux-${rev},' -C ${sourceTree} . \
      | gzip -n > "$out"
  ''
