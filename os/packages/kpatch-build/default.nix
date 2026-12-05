{
  pkgs,
  getopt,
  fetchFromGitHub,
  ...
}:
pkgs.stdenv.mkDerivation rec {
  name = "kpatch-build";
  version = "0.9.11";
  src = fetchFromGitHub {
    owner = "dynup";
    repo = "kpatch";
    rev = "bea635fbbeb11c5f0f5c0d4ffce34c2e9d2e8a6a";
    sha256 = "sha256-bVoNNtzNGCd1+8RmxDeLPr/6g4KdYmDFuCmJYET5AIU=";
  };
  patches = [
    ./0001-kpatch-build-register-system-states.patch
    ./0002-kpatch-build-group-module-targets.patch
    ./0003-kpatch-build-sort-diff-objects.patch
    ./0004-kpatch-build-skip-unreconcilable-objects.patch
    ./0005-kpatch-build-coalesce-livepatch-text.patch
    ./0006-kpatch-build-order-callback-objects.patch
  ];
  postPatch = ''
    substituteInPlace ./kpatch-build/kpatch-build --replace /bin/bash "${pkgs.bashInteractive}/bin/bash"
    substituteInPlace ./kpatch-build/kpatch-build --replace "getopt" "${getopt}/bin/getopt"
    substituteInPlace ./kpatch-build/kpatch-build --replace "DEBUG=0" 'DEBUG="''${DEBUG:-3}"'
    # kpatch otherwise uses every host CPU even when the Nix build was
    # explicitly admitted with a smaller --cores budget.
    substituteInPlace ./kpatch-build/kpatch-build --replace 'CPUS="$(getconf _NPROCESSORS_ONLN)"' 'CPUS="''${NIX_BUILD_CORES:-$(getconf _NPROCESSORS_ONLN)}"'
    grep -Fq 'CPUS="''${NIX_BUILD_CORES:-$(getconf _NPROCESSORS_ONLN)}"' ./kpatch-build/kpatch-build
    substituteInPlace ./kpatch-build/kpatch-build --replace "../patch/tmp_output.o" "\$TEMPDIR/patch/tmp_output.o"
    # Upstream resets these variables instead of honoring CC/LD from the
    # producer environment. Bind the native checks and MAKEVARS explicitly.
    substituteInPlace ./kpatch-build/kpatch-build \
      --replace-fail 'GCC="''${CROSS_COMPILE:-}gcc"' 'GCC="${pkgs.stdenv.cc}/bin/${pkgs.stdenv.cc.targetPrefix}gcc"' \
      --replace-fail 'LD="''${CROSS_COMPILE:-}ld"' 'LD="${pkgs.stdenv.cc.bintools}/bin/${pkgs.stdenv.cc.bintools.targetPrefix}ld"' \
      --replace-fail 'READELF="''${CROSS_COMPILE:-}readelf"' 'READELF="${pkgs.binutils}/bin/readelf"' \
      --replace-fail 'OBJCOPY="''${CROSS_COMPILE:-}objcopy"' 'OBJCOPY="${pkgs.binutils}/bin/objcopy"' \
      --replace-fail 'MAKEVARS+=("CC=''${KPATCH_CC_PREFIX}''${GCC}")' \
        'MAKEVARS+=("CC=''${KPATCH_CC_PREFIX}''${GCC}" "HOSTCC=${pkgs.buildPackages.stdenv.cc}/bin/${pkgs.buildPackages.stdenv.cc.targetPrefix}cc")' \
      --replace-fail 'MAKEVARS+=("LD=''${KPATCH_CC_PREFIX}''${LD}")' \
        'MAKEVARS+=("LD=''${KPATCH_CC_PREFIX}''${LD}" "HOSTLD=${pkgs.buildPackages.stdenv.cc.bintools}/bin/${pkgs.buildPackages.stdenv.cc.bintools.targetPrefix}ld")'
  '';
  buildInputs = with pkgs; [
    gnumake
    elfutils
  ];
  buildPhase = ''
    make -j$NIX_BUILD_CORES CC=${pkgs.stdenv.cc}/bin/${pkgs.stdenv.cc.targetPrefix}cc
  '';
  installPhase = ''
    mkdir -p $out/${name}
    cp kpatch-build/kpatch-{build,cc} $out/${name}/
    cp kpatch-build/create-diff-object $out/${name}/
    cp kpatch-build/create-klp-module $out/${name}/
    cp -r kpatch-build/gcc-plugins $out/${name}/
    cp -r kmod $out/
  '';
  fixupPhase = ''
    patchShebangs $out/${name}/*
  '';
}
