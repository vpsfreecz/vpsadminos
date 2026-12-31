# Keep full-stack validator transport and executable entry guards in the release check.
{
  pkgs,
  plan,
  ciTools,
}:
let
  repo = ../../../../../..;
  inheritedCheck = import ../../1/qualification/check.nix { inherit pkgs plan ciTools; };
  sequenceRow = builtins.head (
    builtins.filter (
      row: row.scope == "fix" && row.oracleIds == [ "nfsd-sequence-operation-safety" ]
    ) plan.rows
  );
  helper = import ../../5/qualification/helpers/nfsd-sequence-operation-safety.nix {
    inherit pkgs;
    qualification = inheritedCheck.fixtureContextFor sequenceRow;
    oracle = { };
  };
  oracleScript = pkgs.writeText "livepatch-nfsd-sequence-oracle.rb" helper.oracleScripts.operation-safety;
  planFile = pkgs.writeText "livepatch-plan-full-stack.json" (builtins.toJSON plan);
in
assert builtins.length plan.rows == 36;
inheritedCheck.overrideAttrs (old: {
  buildCommand = old.buildCommand + ''
    ${pkgs.ruby}/bin/ruby -c ${oracleScript}
    ${pkgs.bash}/bin/bash ${repo}/tools/livepatch/tests/hybrid-validator-rows.sh \
      ${planFile} ${repo} ${oracleScript} ${pkgs.ruby}/bin/ruby bash \
      > "$out/hybrid-validator-rows.log"
  '';
})
