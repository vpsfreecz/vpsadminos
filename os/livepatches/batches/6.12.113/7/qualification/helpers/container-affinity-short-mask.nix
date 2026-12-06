args@{ pkgs, ... }:
let
  probes = pkgs.stdenvNoCC.mkDerivation {
    pname = "livepatch-affinity-probes";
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
          ${../../../../../../../tests/suite/kernel/vpsadminos/sched-getaffinity-to-json.go}
      done
    '';
    installPhase = ''
      install -Dm755 affinity-amd64 $out/bin/affinity-amd64
      install -Dm755 affinity-386 $out/bin/affinity-386
    '';
  };
in
import ../../../2/qualification/helpers/network-backlog-unregister-serialization.nix (
  args
  // {
    profile = {
      fixId = "container-affinity-short-mask";
      oracleId = "container-affinity-operation-safety";
      toolName = "container-affinity-operation";
      operationLabel = "native and compat host-sized self-affinity with exact nonempty mask";
      kernelModules = [ ];
      extraPackages = [ probes ];
      cleanupFixture = ":";
      setupFixture = ":";
      # Ordinary host-sized queries exercise both real entry ABIs at every
      # boundary. Short virtual-mask reproduction belongs to product CI.
      oneIteration = ''
        ${pkgs.python3}/bin/python3 - ${probes}/bin/affinity-amd64 ${probes}/bin/affinity-386 <<'PYTHON'
        import json
        import os
        import pathlib
        import subprocess
        import sys

        possible = pathlib.Path("/sys/devices/system/cpu/possible").read_text().strip()
        highest = max(int(part.split("-")[-1]) for part in possible.split(","))
        size = ((highest + 1 + 63) // 64) * 8
        expected = sorted(os.sched_getaffinity(0))
        if not expected:
            raise SystemExit("empty ordinary affinity")
        for probe, bits in zip(sys.argv[1:], (64, 32)):
            result = json.loads(subprocess.check_output([probe, str(size)], text=True))
            if (result["word_bits"] != bits or result["requested_bytes"] != size
                    or result["errno"] != 0 or result["return_value"] <= 0
                    or result["return_value"] > size
                    or result["cpus"] != expected):
                raise SystemExit("ordinary affinity mismatch: " + json.dumps(result))
        PYTHON
      '';
    };
  }
)
