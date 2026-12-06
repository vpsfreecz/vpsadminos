{
  pkgs,
  plan,
  ciTools,
}:
let
  repo = ../../../../../..;
  newRelease = "6.12.113.7";
  previousRelease = "6.12.113.6";
  oracleId = "container-affinity-operation-safety";
  operationLabel = "native and compat host-sized self-affinity with exact nonempty mask";
  targetSet =
    assert builtins.length plan.sets == 1;
    builtins.head plan.sets;
  rebasePreviousRow =
    row:
    row
    // {
      setId = previousRelease;
      rowId = pkgs.lib.replaceStrings [ "${targetSet.id}--" ] [ "${previousRelease}--" ] row.rowId;
    };
  previousMembers = builtins.filter (member: member.release != newRelease) targetSet.members;
  previousReleases = builtins.filter (release: release.release != newRelease) plan.releases;
  previousOracles = builtins.filter (oracle: oracle.id != oracleId) targetSet.oracles;
  previousRows = map rebasePreviousRow (
    builtins.filter (row: row.oracleIds != [ oracleId ]) plan.rows
  );
  previousCoverage = map rebasePreviousRow (
    builtins.filter (entry: entry.oracleId != oracleId) plan.coverage
  );
  compactRows =
    rows:
    map (row: {
      inherit (row)
        expectedOutcome
        profileId
        rowId
        runnerClass
        setId
        timeoutClass
        ;
    }) rows;
  previousSet = targetSet // {
    id = previousRelease;
    tipRelease = previousRelease;
    members = previousMembers;
    oracleIds = map (oracle: oracle.id) previousOracles;
    oracles = previousOracles;
  };
  previousSetRows = builtins.filter (row: row.scope == "set") previousRows;
  previousPlan = plan // {
    selectedSets = 1;
    releases = previousReleases;
    sets = [ previousSet ];
    rows = previousRows;
    coverage = previousCoverage;
    matrix.include = compactRows previousRows;
    counts = {
      catalogReleases = builtins.length previousReleases;
      normalizedReleases = builtins.length previousReleases;
      plannedMembers = builtins.length previousMembers;
      requiredProfilePlatformTuples = builtins.length previousSetRows;
      activeOracles = builtins.length previousOracles;
      coverageTuples = builtins.length previousCoverage;
      plannedRows = builtins.length previousRows;
      matrixRows = builtins.length previousRows;
    };
  };
  previousCheck = import ../../6/qualification/check.nix {
    inherit pkgs ciTools;
    plan = previousPlan;
  };
  fullCheck = import ../../1/qualification/check.nix { inherit pkgs plan ciTools; };
  affinityRows = builtins.filter (
    row: row.scope == "fix" && row.oracleIds == [ oracleId ] && row.platformId == "amd"
  ) plan.rows;
  affinityRow =
    assert builtins.length affinityRows == 1;
    builtins.head affinityRows;
  affinityOracles = builtins.filter (oracle: oracle.id == oracleId) targetSet.oracles;
  affinityOracle =
    assert builtins.length affinityOracles == 1;
    builtins.head affinityOracles;
  helper = import ./helpers/container-affinity-short-mask.nix {
    inherit pkgs;
    oracle = affinityOracle;
    qualification = fullCheck.fixtureContextFor affinityRow;
  };
  oracleScript = pkgs.writeText "livepatch-container-affinity-oracle.rb" (
    helper.oracleScripts.operation-safety
  );
  helperModule = builtins.head helper.modules;
  helperOperationTool = builtins.head (helperModule { }).environment.systemPackages;
  helperOperationScript = "${helperOperationTool}/bin/container-affinity-operation";
  planFile = pkgs.writeText "livepatch-plan-release-7.json" (builtins.toJSON plan);
  captureFile = pkgs.writeText "livepatch-capture-release-7.json" (
    builtins.toJSON fullCheck.fixtureCapture
  );
in
assert targetSet.id == newRelease;
assert targetSet.tipRelease == newRelease;
assert
  map (member: member.release) targetSet.members == [
    "6.12.113.1"
    "6.12.113.2"
    "6.12.113.3"
    "6.12.113.4"
    "6.12.113.5"
    "6.12.113.6"
    "6.12.113.7"
  ];
assert builtins.length plan.rows == 26;
assert builtins.length previousRows == 25;
fullCheck.overrideAttrs (old: {
  buildCommand = old.buildCommand + ''
    cp ${previousCheck}/conntrack-ipv6-validator.log "$out/conntrack-ipv6-validator-release-6.log"
    ${pkgs.ruby}/bin/ruby -c ${oracleScript} >/dev/null
    ${pkgs.bash}/bin/bash -n ${helperOperationScript}

    work=$(mktemp -d "$TMPDIR/container-affinity-validator.XXXXXX")
    trap 'rm -rf -- "$work"' EXIT HUP INT TERM

    sha=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa

    jq -nc --arg oracleId ${pkgs.lib.escapeShellArg oracleId} --arg sha "$sha" \
      --slurpfile plan ${planFile} --slurpfile capture ${captureFile} '
      $plan[0] as $plan
      | ([$plan.rows[] | select(.scope == "fix" and .oracleIds == [$oracleId])]
        | if length == 1 then .[0] else error("targeted row is not unique") end) as $row
      | ([$plan.sets[] | select(.id == $row.setId)]
        | if length == 1 then .[0] else error("target set is not unique") end) as $set
      | ([$capture[0].sets[] | select(.id == $row.setId)]
        | if length == 1 then .[0] else error("captured target set is not unique") end) as $capturedSet
      | ($set.members | map(.release)) as $releases
      | [range(($releases | length) - 1; -1; -1) as $index
          | {
              removedRelease: $releases[$index],
              release: (if $index == 0 then $set.kernelVersion else $releases[$index - 1] end),
              moduleRemoved: true
            }
        ] as $reverse
      | {
          schemaVersion: 1,
          oracleId: $oracleId,
          rowId: $row.rowId,
          setId: $row.setId,
          platformId: $row.platformId,
          runnerClass: $row.runnerClass,
          release: $set.tipRelease,
          nativeRelease: $set.kernelVersion,
          memberReleases: $releases,
          identities: ($capturedSet.members | map(.identity)),
          workload: {
            operations: (1 + (2 * ($releases | length))),
            ordinaryOperation: ${builtins.toJSON operationLabel},
            checkpoints: [range(1; 2 + (2 * ($releases | length)))]
          },
          forward: {
            orderedReleases: $releases,
            replace: 0,
            boundaries: ($releases | map({release: ., enabled: 1, transition: 0, replace: 0}))
          },
          reverse: {
            orderedReleases: ($reverse | map(.release)),
            modulesRemoved: true,
            boundaries: $reverse
          },
          kernelHealth: "clean"
        }
    ' > "$work/marker.json"

    run_validator() {
      label=$1
      marker=$2
      state="$work/$label"
      semantic="$state/os-test-validator/test-runner.log"
      row_id=$(jq -er '.rowId' "$marker")
      mkdir -p "$(dirname -- "$semantic")"
      printf '0\n' > "$state/runner.status"
      printf '1 tests successful\n' > "$state/test.log"
      printf 'VPSADMINOS_LIVEPATCH_ORACLE_RESULT %s\n' "$(cat "$marker")" > "$semantic"
      ${pkgs.bash}/bin/bash \
        ${repo}/os/livepatches/batches/6.12.113/7/qualification/validators/container-affinity-short-mask.sh \
        --plan ${planFile} \
        --capture ${captureFile} \
        --row-id "$row_id" \
        --state-dir "$state" \
        --runner-log "$state/test.log" \
        --semantic-log "$semantic" \
        --runner-status 0 \
        --output "$state/result.json"
    }

    run_validator positive "$work/marker.json"
    jq -e '
      .schemaVersion == 1
      and .accepted == true
      and .validator.id == ${builtins.toJSON oracleId}
      and .validator.status == "accepted"
      and (.validator.members | length) == 7
      and (.validator.checkpoints | length) == 15
    ' "$work/positive/result.json" >/dev/null

    jq '.workload.ordinaryOperation = "wrong operation"' "$work/marker.json" \
      > "$work/wrong-operation.json"
    if run_validator wrong-operation "$work/wrong-operation.json" \
      > "$work/wrong-operation.stdout" 2> "$work/wrong-operation.stderr"; then
      echo 'wrong affinity operation label unexpectedly accepted' >&2
      exit 1
    fi
    test ! -e "$work/wrong-operation/result.json"
    printf 'release-7 container affinity validator acceptance passed\n' \
      > "$out/container-affinity-validator.log"
  '';
})
