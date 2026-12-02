{
  pkgs,
  plan,
  ciTools,
}:
let
  repo = ../../../../../..;
  fixtures = import ../../1/qualification/check.nix { inherit pkgs plan ciTools; };
  fixturePkgs = pkgs // {
    # Retain the emitted body and its Python input; only omit the bin directory.
    writeShellScriptBin =
      name: text:
      pkgs.writeText "${name}-fixture.sh" ''
        #!${pkgs.bash}/bin/bash
        ${text}
      '';
  };
  row = builtins.head (
    builtins.filter (
      candidate: candidate.oracleIds == [ "tcp-reqsk-migration-timer-operation-safety" ]
    ) plan.rows
  );
  helper = import ./helpers/tcp-reqsk-migration-timer-lifetime.nix {
    pkgs = fixturePkgs;
    qualification = fixtures.fixtureContextFor row;
    oracle = { };
  };
  operation = builtins.head ((builtins.head helper.modules) { }).environment.systemPackages;
  oracle = pkgs.writeText "reqsk-oracle.rb" helper.oracleScripts.operation-safety;
  planFile = pkgs.writeText "reqsk-plan.json" (builtins.toJSON plan);
in
pkgs.runCommand "livepatch-reqsk-acceptance"
  {
    nativeBuildInputs = [
      ciTools
      pkgs.python3
      pkgs.ruby
      pkgs.shellcheck
    ];
  }
  ''
    mkdir "$out"
    bash -n ${operation}
    bash -n ${repo}/os/livepatches/batches/6.12.113/3/qualification/validators/tcp-reqsk-migration-timer-lifetime.sh
    shellcheck ${operation} ${repo}/os/livepatches/batches/6.12.113/3/qualification/validators/tcp-reqsk-migration-timer-lifetime.sh
    ruby -c ${oracle}
    python3 ${./reqsk-acceptance.py} ${operation} ${oracle} ${planFile} \
      ${repo}/os/livepatches/batches/6.12.113/3/qualification/validators/tcp-reqsk-migration-timer-lifetime.sh \
      > "$out/reqsk-acceptance.log" 2>&1
  ''
