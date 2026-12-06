{ pkgs }:
# Static native and real IA32 executables, without cross libc or a guest compiler.
pkgs.stdenvNoCC.mkDerivation {
  pname = "sched-getaffinity-to-json";
  version = "1";
  dontUnpack = true;
  strictDeps = true;
  nativeBuildInputs = [ pkgs.go ];
  CGO_ENABLED = "0";
  GOOS = "linux";
  GO111MODULE = "off";
  GOTOOLCHAIN = "local";

  buildPhase = ''
    export GOCACHE="$TMPDIR/go-cache"
    for arch in amd64 386; do
      GOARCH="$arch" go build -p "$NIX_BUILD_CORES" -trimpath \
        -ldflags=-linkmode=internal -o "affinity-$arch" \
        ${./sched-getaffinity-to-json.go}
    done
  '';

  installPhase = ''
    install -Dm755 affinity-amd64 $out/bin/affinity-amd64
    install -Dm755 affinity-386 $out/bin/affinity-386
  '';
}
