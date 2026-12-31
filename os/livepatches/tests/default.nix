{
  livepatchCiTools,
  livepatchPackageName,
  mkLivepatchContext,
  nixpkgs,
  pkgs,
  root,
  system,
}:

let
  lib = pkgs.lib;
  planner = import (root + "/os/livepatches/qualification.nix") { inherit lib; };
  target.kernelVersion = "6.12.113";
  profiles = [
    "set/vendor-aged-transition"
    "set/vendor-busy-transition"
    "set/vendor-failure-recovery"
    "set/vendor-lifecycle"
  ];
  platforms = {
    amd.runnerClass = "amd-livepatch";
    intel.runnerClass = "intel-kvm";
  };
  developmentAging = {
    developmentDwellSeconds = 300;
    releaseDwellSeconds = 1800;
    selectedEvidenceClass = "development-short";
  };
  mkOracle = fixId: oracleId: {
    schemaVersion = 1;
    inherit fixId;
    oracles = [
      {
        id = oracleId;
        scope = "fix";
        role = "fixed-path";
        applicablePlatforms = [
          "amd"
          "intel"
        ];
        timeoutClass = "oracle";
        expectedOutcome = "success";
        testAdapter = "os/livepatches/batches/6.12.113/1/qualification/helpers/${fixId}.nix";
        validator = "os/livepatches/batches/6.12.113/1/qualification/validators/${fixId}.sh";
      }
    ];
  };
  mkEntry =
    ordinal: fixId: oracleId: evidenceClass:
    let
      release = "6.12.113.${toString ordinal}";
    in
    {
      batch = {
        inherit release;
        kernelTarget.kernelVersion = target.kernelVersion;
        payloadRevision = 1;
        unameLevel.releaseOrdinal = ordinal;
        lineage.predecessorBatch =
          if ordinal == 1 then null else { release = "6.12.113.${toString (ordinal - 1)}"; };
        fixes = [
          {
            id = fixId;
            oracleIds = [ oracleId ];
          }
        ];
        oracleIds = [ oracleId ];
      };
      qualification = {
        schemaVersion = 1;
        inherit release;
        requiredGenericProfiles = profiles;
        inherit platforms;
        profileSettings."set/vendor-aged-transition" = developmentAging // {
          selectedEvidenceClass = evidenceClass;
        };
        oracles = [ (mkOracle fixId oracleId) ];
      };
    };
  rootEntry = mkEntry 1 "fix-a" "oracle-a" "development-short";
  successorEntry = mkEntry 2 "fix-b" "oracle-b" "development-short";
  mkPlan =
    entries:
    planner {
      builder = { };
      catalog = [ ];
      inherit target system;
      normalizedReleases = entries;
      plan = true;
      kernelBuildRevision = 1;
      producerAttrs = builtins.listToAttrs (
        map (entry: {
          name = entry.batch.release;
          value = livepatchPackageName entry.batch.release;
        }) entries
      );
      sourceRevision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    };
  planOne = mkPlan [ rootEntry ];
  planTwo = mkPlan [
    rootEntry
    successorEntry
  ];
  releasePlan = mkPlan [ (mkEntry 1 "fix-a" "oracle-a" "release") ];
  agedRows = plan: builtins.filter (row: row.role == "aged-transition") plan.rows;
  livepatchContext = mkLivepatchContext system;
  testPrefixes = livepatchContext.qualificationTestPrefixes;
  testOrdinals = lib.range 6 14;
  testPrefixName = n: "r6_12_113_${toString n}";
  normalPlan = livepatchContext.qualification;
  normalSet = lib.findFirst (set: set.kernelVersion == "6.12.113") null normalPlan.sets;
  normalReleases = builtins.filter (release: release.kernelVersion == "6.12.113") normalPlan.releases;
  checkTestPrefix =
    n:
    let
      prefix = testPrefixes.${testPrefixName n};
      set = builtins.head prefix.sets;
      members = lib.take n normalSet.members;
      oracleIds = builtins.concatLists (map (member: member.oracleIds) members);
      oracles = builtins.filter (oracle: builtins.elem oracle.id oracleIds) normalSet.oracles;
      fixRows = builtins.filter (row: row.scope == "fix") prefix.rows;
      genericRows = builtins.filter (row: row.scope == "set") prefix.rows;
      coverageCount = lib.foldl' (total: oracle: total + builtins.length oracle.platforms) 0 oracles;
    in
    prefix.selectedSets == 1
    && prefix.sourceRevision == normalPlan.sourceRevision
    && prefix.system == system
    && set.id == "6.12.113.${toString n}"
    && set.tipRelease == set.id
    && set.members == members
    && prefix.releases == lib.take n normalReleases
    && map (member: member.releaseOrdinal) set.members == lib.range 1 n
    &&
      set.targetRequirements == {
        kernelVersion = "6.12.113";
        kernelBuildRevision = 1;
        mode = "additive";
        unameProtocol = "vpsadminos-additive-uname-v1";
      }
    && set.oracleIds == map (oracle: oracle.id) oracles
    && set.oracles == oracles
    && builtins.all (row: row.setId == set.id) prefix.rows
    && builtins.length genericRows == 8
    && builtins.length fixRows == coverageCount
    &&
      map (row: row.platform.id) (agedRows prefix) == [
        "amd"
        "intel"
      ]
    && builtins.all (
      row:
      row.aging == {
        checkpointSeconds = 60;
        developmentDwellSeconds = 300;
        releaseDwellSeconds = 1800;
        dwellSeconds = 1800;
        evidenceClass = "release";
      }
    ) (agedRows prefix)
    &&
      prefix.counts == {
        catalogReleases = n;
        normalizedReleases = n;
        plannedMembers = n;
        requiredProfilePlatformTuples = 8;
        activeOracles = builtins.length oracles;
        coverageTuples = coverageCount;
        plannedRows = 8 + coverageCount;
        matrixRows = 8 + coverageCount;
      }
    &&
      prefix.matrix.include == map (row: {
        inherit (row)
          expectedOutcome
          profileId
          rowId
          runnerClass
          setId
          timeoutClass
          ;
      }) prefix.rows;

  planOneFile = pkgs.writeText "livepatch-plan-one.json" (builtins.toJSON planOne);
  planTwoFile = pkgs.writeText "livepatch-plan-two.json" (builtins.toJSON planTwo);
  resultVerifier = pkgs.writeShellScript "verify-livepatch-result" ''
    exec ${pkgs.bash}/bin/bash ${root}/tools/livepatch/verify.sh "$@"
  '';
  genericValidator = pkgs.writeShellScript "validate-generic-livepatch-result" ''
    exec ${pkgs.bash}/bin/bash ${root}/tools/livepatch/validate-generic-result.sh "$@"
  '';
  genericWorkloadModule = import (root + "/tests/suite/kernel/livepatch-set/workload.nix") {
    inherit pkgs;
  };
  genericWorkload = builtins.head (builtins.head genericWorkloadModule.modules)
    .environment.systemPackages;
  genericProfileConfig = pkgs.writeText "generic-profile-fixture-config.json" (
    builtins.toJSON {
      name = "kernel-livepatch-set-generic-lifecycle-amd";
      labels = {
        "livepatch-profile" = "set/vendor-lifecycle";
        "livepatch-set" = "6.12.113.1";
      };
      tags = [ "amd-livepatch" ];
    }
  );
  stackManagerUnit = import (root + "/os/modules/services/livepatches/tests/default.nix") {
    inherit pkgs;
  };
  coverageReference = {
    schemaVersion = 1;
    sourceRevision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    flakeLockSha256 = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    kernelVersion = "6.12.113";
    automaticLoad = {
      enable = true;
      loadOnBoot = true;
    };
    targetId = "target-a";
    system = system;
    members = [
      {
        release = "6.12.113.1";
        targetId = "target-a";
        producer = "/nix/store/11111111111111111111111111111111-producer";
        module = "/nix/store/11111111111111111111111111111111-producer/livepatch.ko";
        moduleName = "livepatch_fixture";
      }
    ];
  };
  coverageSet = {
    id = "6.12.113.1";
    kernelVersion = "6.12.113";
    tipRelease = "6.12.113.1";
    members = [ { release = "6.12.113.1"; } ];
  };
  coveragePlan.sets = [ coverageSet ];
  coverageCapture = {
    sourceRevision = coverageReference.sourceRevision;
    flakeLockSha256 = coverageReference.flakeLockSha256;
    sets = [
      {
        id = coverageSet.id;
        members = map (member: {
          inherit (member) release;
          identity = builtins.removeAttrs member [ "release" ];
        }) coverageReference.members;
      }
    ];
  };
  evaluateCoverage =
    event: selectedCapture:
    import (root + "/tools/livepatch/ordinary-coverage.nix") {
      flake.inputs.nixpkgs.lib = lib;
      reference = coverageReference;
      plan = coveragePlan;
      affectedPlan = coveragePlan;
      capture = selectedCapture;
      inherit event;
    };
  mutateCoverageIdentity =
    name: value:
    let
      set = builtins.head coverageCapture.sets;
      member = builtins.head set.members;
    in
    evaluateCoverage "push" (
      coverageCapture
      // {
        sets = [
          (
            set
            // {
              members = [
                (
                  member
                  // {
                    identity = member.identity // builtins.listToAttrs [ { inherit name value; } ];
                  }
                )
              ];
            }
          )
        ];
      }
    );
  changedReleaseCoverage =
    let
      set = builtins.head coverageCapture.sets;
      member = builtins.head set.members;
    in
    evaluateCoverage "push" (
      coverageCapture
      // {
        sets = [ (set // { members = [ (member // { release = "6.12.113.2"; }) ]; }) ];
      }
    );
  changedSourceCoverage = evaluateCoverage "push" (
    coverageCapture // { sourceRevision = "cccccccccccccccccccccccccccccccccccccccc"; }
  );
  mixedCoverage = import (root + "/tools/livepatch/ordinary-coverage.nix") {
    flake.inputs.nixpkgs.lib = lib;
    reference = coverageReference;
    plan.sets = [
      coverageSet
      (coverageSet // { id = "unaffected-set"; })
    ];
    affectedPlan = coveragePlan;
    capture = coverageCapture;
    event = "workflow_dispatch";
  };
  emptyCoverage = import (root + "/tools/livepatch/ordinary-coverage.nix") {
    flake.inputs.nixpkgs.lib = lib;
    reference = coverageReference;
    plan = coveragePlan;
    affectedPlan.sets = [ ];
    capture = coverageCapture;
    event = "push";
  };
  changedLockCoverage = evaluateCoverage "push" (
    coverageCapture
    // {
      flakeLockSha256 = "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd";
    }
  );
in
assert (builtins.head planOne.sets).targetRequirements.kernelBuildRevision == 1;
assert
  builtins.attrNames testPrefixes == lib.sort builtins.lessThan (map testPrefixName testOrdinals);
assert builtins.all checkTestPrefix testOrdinals;
assert (builtins.head planTwo.sets).targetRequirements.kernelBuildRevision == 1;
assert planOne.counts.plannedMembers == 1;
assert planOne.counts.matrixRows == 10;
assert planOne.counts.coverageTuples == 2;
assert planTwo.counts.plannedMembers == 2;
assert planTwo.counts.matrixRows == 12;
assert planTwo.counts.coverageTuples == 4;
assert builtins.all (row: row.aging.evidenceClass == "development-short") (agedRows planOne);
assert builtins.all (row: row.aging.evidenceClass == "release") (agedRows releasePlan);
assert
  map (row: builtins.removeAttrs row [ "aging" ]) planOne.rows
  == map (row: builtins.removeAttrs row [ "aging" ]) releasePlan.rows;
assert map (row: row.setId) mixedCoverage.workloadMatrix.include == [ coverageSet.id ];
assert emptyCoverage.workloadMatrix.include == [ ];
assert (evaluateCoverage "push" coverageCapture).workloadMatrix.include == [ ];
assert
  builtins.length (evaluateCoverage "workflow_dispatch" coverageCapture).workloadMatrix.include == 1;
assert builtins.length (mutateCoverageIdentity "targetId" "target-b").workloadMatrix.include == 1;
assert
  builtins.length (mutateCoverageIdentity "producer" "/nix/store/22222222222222222222222222222222-producer")
  .workloadMatrix.include == 1;
assert builtins.length changedReleaseCoverage.workloadMatrix.include == 1;
assert
  builtins.length (mutateCoverageIdentity "module" "/nix/store/11111111111111111111111111111111-producer/other.ko")
  .workloadMatrix.include == 1;
assert
  builtins.length (mutateCoverageIdentity "moduleName" "other_module").workloadMatrix.include == 1;
assert builtins.length changedSourceCoverage.workloadMatrix.include == 1;
assert builtins.length changedLockCoverage.workloadMatrix.include == 1;
pkgs.runCommand "livepatch-qualification-check"
  {
    livepatchCiTools = livepatchCiTools.${system};
    inherit stackManagerUnit;
    nativeBuildInputs = [
      pkgs.bash
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.jq
      pkgs.nix
      pkgs.python3
      pkgs.ruby
    ];
  }
  ''
    set -euo pipefail

    test -e "$stackManagerUnit"
    jq -e '.selectedSets == 1 and .counts.plannedMembers == 1 and .counts.matrixRows == 10' \
      ${planOneFile} >/dev/null
    jq -e '.selectedSets == 1 and .counts.plannedMembers == 2 and .counts.matrixRows == 12' \
      ${planTwoFile} >/dev/null
    ${pkgs.bash}/bin/bash ${root}/tools/livepatch/tests/verify-capture.sh \
      ${pkgs.bash}/bin/bash \
      ${resultVerifier} \
      ${root}/tools/livepatch/capture.sh \
      ${root}/tools/livepatch/run-profile.sh \
      ${root}/tools/livepatch/ci-workspace.sh \
      ${root}/.github/workflows/livepatch.yml \
      > verify-capture.log

    ${pkgs.bash}/bin/bash ${root}/tools/livepatch/tests/ci-tool-closure.sh \
      ${root} "$livepatchCiTools" > ci-tool-closure.log

    ${pkgs.bash}/bin/bash ${root}/tools/livepatch/tests/generic-safety.sh \
      ${genericValidator} \
      ${resultVerifier} ${pkgs.ruby}/bin/ruby \
      ${root}/tests/suite/kernel/livepatch-set.nix ${pkgs.python3}/bin/python3 \
      ${root}/tests/suite/kernel/livepatch-set/workload.nix \
      ${genericWorkload}/bin/livepatch-generic-workload \
      ${root}/tools/livepatch/run-profile.sh ${genericProfileConfig} \
      ${root}/tools/livepatch/tests/profile-fixture.sh \
      ${root}/tools/livepatch/tests/reverse-fixture.sh \
      ${root}/tests/lib/livepatch-context.nix \
      ${root}/tools/livepatch/qualification-context.sh > generic-safety.log

    mkdir "$out"
    cp generic-safety.log "$out/generic-safety.log"
    cp verify-capture.log "$out/verify-capture.log"
    cp ci-tool-closure.log "$out/ci-tool-closure.log"
  ''
