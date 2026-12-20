{ kernel, pkgs }:
kernel.stdenv.mkDerivation {
  pname = "rtnl-watchdog-test-fixture";
  version = kernel.modDirVersion;
  src = ./.;
  nativeBuildInputs = kernel.moduleBuildDependencies ++ [ pkgs.gnumake ];
  hardeningDisable = [ "pic" ];
  dontStrip = true;
  buildPhase = ''
    runHook preBuild
    make -C ${kernel.dev}/lib/modules/${kernel.modDirVersion}/build M="$PWD" modules
    runHook postBuild
  '';
  installPhase = ''
    runHook preInstall
    install -Dm444 rtnl_fixture.ko \
      "$out/lib/modules/${kernel.modDirVersion}/extra/rtnl_fixture.ko"
    runHook postInstall
  '';
}
