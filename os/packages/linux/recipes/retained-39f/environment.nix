{
  rev,
  narHash,
  vpsadminosRetained39f,
}:
let
  retained = vpsadminosRetained39f;
  recipeSource = retained.outPath;
  source = retained.inputs.nixpkgs.outPath;
  originalPkgs = retained.inputs.nixpkgs.legacyPackages.x86_64-linux;
  original = retained.lib.vpsadminosSystem {
    system = "x86_64-linux";
    pkgs = originalPkgs;
    modules = [
      (recipeSource + "/os/configs/qemu.nix")
      (recipeSource + "/tests/configs/vpsadminos/livepatch.nix")
    ];
  };
in
assert retained != null;
assert rev == "3fdd4fc17f987c7eff63ee7f0bc376e8eb90e495";
assert narHash == "sha256-xcFPCx9jwVrzyrPS6SuFmnaHUbNlw9C5qQWEfx/ksBg=";
assert retained.rev == "39fcd309b5c9889e0cb716477d42c764b84a8832";
assert retained.narHash == "sha256-N4rheGpZ7E+a78ugnr+yDB0nBs6UWXa2dxzN5yWlh4E=";
assert toString recipeSource == "/nix/store/34pqc5fibag77lfi0h1gpxvjr9rnkmkr-source";
assert retained.inputs.nixpkgs.rev == rev;
assert retained.inputs.nixpkgs.narHash == narHash;
{
  inherit source recipeSource;
  inherit (original) pkgs;
  normalCompiler = originalPkgs.stdenv.cc;
}
