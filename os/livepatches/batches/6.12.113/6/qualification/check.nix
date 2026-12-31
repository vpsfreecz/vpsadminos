{
  pkgs,
  plan,
  ciTools,
}:
let
  repo = ../../../../../..;
  newRelease = "6.12.113.6";
  previousRelease = "6.12.113.5";
  previousAgingSettings =
    (import ../../5/qualification/default.nix).profileSettings."set/vendor-aged-transition";
  oracleId = "conntrack-ipv6-fragment-operation-safety";
  operationLabel = "valid IPv6 fragment reassembly with conntrack and nftables counter progress";
  targetSet =
    assert builtins.length plan.sets == 1;
    builtins.head plan.sets;
  rebasePreviousRow =
    row:
    row
    // {
      setId = previousRelease;
      rowId = pkgs.lib.replaceStrings [ "${targetSet.id}--" ] [ "${previousRelease}--" ] row.rowId;
    }
    // pkgs.lib.optionalAttrs (row ? aging && row.aging != null) {
      # This synthetic .5 plan keeps its actual tip's development aging policy.
      aging = row.aging // {
        inherit (previousAgingSettings) developmentDwellSeconds releaseDwellSeconds;
        evidenceClass = previousAgingSettings.selectedEvidenceClass;
        dwellSeconds =
          if previousAgingSettings.selectedEvidenceClass == "development-short" then
            previousAgingSettings.developmentDwellSeconds
          else
            previousAgingSettings.releaseDwellSeconds;
      };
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
  previousCheck = import ../../5/qualification/check.nix {
    inherit pkgs ciTools;
    plan = previousPlan;
  };
  fullCheck = import ../../1/qualification/check.nix { inherit pkgs plan ciTools; };
  fragmentRows = builtins.filter (
    row: row.scope == "fix" && row.oracleIds == [ oracleId ] && row.platformId == "amd"
  ) plan.rows;
  fragmentRow =
    assert builtins.length fragmentRows == 1;
    builtins.head fragmentRows;
  fragmentOracles = builtins.filter (oracle: oracle.id == oracleId) targetSet.oracles;
  fragmentOracle =
    assert builtins.length fragmentOracles == 1;
    builtins.head fragmentOracles;
  helper = import ./helpers/conntrack-ipv6-nexthdr-offset.nix {
    inherit pkgs;
    oracle = fragmentOracle;
    qualification = fullCheck.fixtureContextFor fragmentRow;
  };
  oracleScript = pkgs.writeText "livepatch-conntrack-ipv6-fragment-oracle.rb" (
    helper.oracleScripts.operation-safety
  );
  helperModule = builtins.head helper.modules;
  helperOperationTool = builtins.head (helperModule { }).environment.systemPackages;
  helperOperationScript = "${helperOperationTool}/bin/conntrack-ipv6-fragment-operation";
  planFile = pkgs.writeText "livepatch-plan-release-6.json" (builtins.toJSON plan);
  captureFile = pkgs.writeText "livepatch-capture-release-6.json" (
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
  ];
assert builtins.length plan.rows == 25;
assert builtins.length previousRows == 24;
fullCheck.overrideAttrs (old: {
  buildCommand = old.buildCommand + ''
    cp ${previousCheck}/reqsk-acceptance.log "$out/reqsk-acceptance-release-5.log"
    cp ${previousCheck}/hybrid-validator-rows.log "$out/hybrid-validator-rows-release-5.log"
    ${pkgs.ruby}/bin/ruby -c ${oracleScript} >/dev/null

    work=$(mktemp -d "$TMPDIR/conntrack-ipv6-validator.XXXXXX")
    trap 'rm -rf -- "$work"' EXIT HUP INT TERM
    operation_tool=${helperOperationScript}
    test -x "$operation_tool"
    ! grep -Fq 'Ip6ReasmOKs' "$operation_tool"
    test "$(grep -Fc \
      'nft -j list counter inet livepatch_fragment received_fragments' \
      "$operation_tool")" -eq 2
    grep -Fq \
      'fragment_delta=$((received_fragments_after - received_fragments_before))' \
      "$operation_tool"
    grep -Fq 'test "$fragment_delta" -ge 2' "$operation_tool"
    grep -Fq \
      'ip6 saddr fd42:612:113::1 udp dport 38006 ct state new,established counter name accepted_udp accept' \
      "$operation_tool"

    awk '
      /^[[:space:]]*chain predefrag \{[[:space:]]*$/ { capture = 1 }
      capture { print }
      capture && /^[[:space:]]*\}[[:space:]]*$/ { exit }
    ' "$operation_tool" | sed 's/^[[:space:]]*//' > "$work/predefrag.nft"
    grep -Fxq 'chain predefrag {' "$work/predefrag.nft"
    grep -Fxq \
      'type filter hook prerouting priority -450; policy accept;' \
      "$work/predefrag.nft"
    grep -Fxq \
      'ip6 saddr fd42:612:113::1 ip6 daddr fd42:612:113::2 ip6 nexthdr 44 counter name received_fragments' \
      "$work/predefrag.nft"
    if grep -Eq '(^|[[:space:]])(ct|udp|tcp)([[:space:]]|$)' \
      "$work/predefrag.nft"; then
      echo 'pre-defragmentation rule depends on conntrack or transport state' >&2
      exit 1
    fi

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
        ${repo}/os/livepatches/batches/6.12.113/6/qualification/validators/conntrack-ipv6-nexthdr-offset.sh \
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
      and (.validator.members | length) == 6
      and (.validator.checkpoints | length) == 13
    ' "$work/positive/result.json" >/dev/null

    jq '.workload.ordinaryOperation = "wrong operation"' "$work/marker.json" \
      > "$work/wrong-operation.json"
    if run_validator wrong-operation "$work/wrong-operation.json" \
      > "$work/wrong-operation.stdout" 2> "$work/wrong-operation.stderr"; then
      echo 'wrong fragment operation label unexpectedly accepted' >&2
      exit 1
    fi
    test ! -e "$work/wrong-operation/result.json"
    printf 'release-6 conntrack IPv6 validator acceptance passed\n' \
      > "$out/conntrack-ipv6-validator.log"
  '';
})
