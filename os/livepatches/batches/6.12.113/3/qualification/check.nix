{
  pkgs,
  plan,
  ciTools,
}:
let
  inheritedCheck = import ../../1/qualification/check.nix { inherit pkgs plan ciTools; };
  reqskCheck = import ./reqsk-acceptance.nix { inherit pkgs plan ciTools; };
in
inheritedCheck.overrideAttrs (old: {
  buildCommand = old.buildCommand + ''
    cp ${reqskCheck}/reqsk-acceptance.log "$out/reqsk-acceptance.log"
  '';
})
