{
  lib,
  stdenv,
  rustPlatform,
  clang,
  libbpf,
  elfutils,
  zlib,
  rustfmt,
}:

rustPlatform.buildRustPackage {
  pname = "rtnl-hold";
  version = "1.0.0";
  src = lib.cleanSource ../../../rtnl-hold;
  cargoLock.lockFile = ../../../rtnl-hold/Cargo.lock;
  nativeBuildInputs = [
    clang.cc
    rustfmt
  ];
  buildInputs = [
    libbpf
    elfutils
    zlib
  ];
  # Clang's BPF target needs both sets of headers without host compiler flags.
  env.C_INCLUDE_PATH = "${lib.getDev libbpf}/include:${stdenv.cc.libc_dev}/include";
  cargoTestFlags = [ "--all-targets" ];

  doInstallCheck = true;
  installCheckPhase = ''
    runHook preInstallCheck
    $out/bin/rtnl-hold --help
    for invalid in 0 301 -1 1s; do
      $out/bin/rtnl-hold "$invalid" && exit 1
      test "$?" -eq 2
    done
    runHook postInstallCheck
  '';

  meta = {
    description = "Capture global RTNL hold time by container on demand";
    mainProgram = "rtnl-hold";
    platforms = [ "x86_64-linux" ];
    license = lib.licenses.gpl2Only;
  };
}
