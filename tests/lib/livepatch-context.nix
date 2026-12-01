# Keep structural validation aligned with tools/livepatch/qualification-context.jq.
# This language-local boundary must not add evaluation-time process dependencies.
{
  planJson,
  captureJson,
  rowId,
}:
let
  inherit (builtins)
    all
    attrNames
    concatLists
    elem
    filter
    head
    isAttrs
    isBool
    isInt
    isList
    isString
    length
    map
    match
    ;
  plan = builtins.fromJSON planJson;
  capture = builtins.fromJSON captureJson;
  nonempty = value: isString value && value != "";
  stableId = value: nonempty value && match "[a-z0-9]([a-z0-9._:/-]*[a-z0-9])?" value != null;
  sha = value: isString value && match "[0-9a-f]{64}" value != null;
  natural =
    value: (isInt value || (builtins.isFloat value && builtins.floor value == value)) && value >= 0;
  unique =
    values:
    length (
      attrNames (
        builtins.listToAttrs (
          map (value: {
            name = builtins.toJSON value;
            value = true;
          }) values
        )
      )
    ) == length values;
  sorted = values: builtins.sort builtins.lessThan (map builtins.toJSON values);
  members = concatLists (map (set: set.members) plan.sets);
  capturedMembers = concatLists (map (set: set.members) capture.sets);
  genericRows = filter (row: row.scope == "set") plan.rows;
  fixRows = filter (row: row.scope == "fix") plan.rows;
  compact = row: {
    inherit (row)
      expectedOutcome
      profileId
      rowId
      runnerClass
      setId
      timeoutClass
      ;
  };
  planSchema =
    plan.schemaVersion == 1
    && isBool plan.dormant
    && nonempty plan.sourceRevision
    && nonempty plan.system
    && natural plan.selectedSets
    && isList plan.sets
    && isList plan.releases
    && isList plan.rows
    && isList plan.coverage
    && isList plan.matrix.include
    && length plan.matrix.include <= 256
    && isAttrs plan.counts
    && all natural (builtins.attrValues plan.counts);
  planInventory =
    plan.selectedSets == length plan.sets
    && plan.dormant == (plan.selectedSets == 0)
    && plan.counts.catalogReleases == length plan.releases
    && plan.counts.normalizedReleases == length plan.releases
    && plan.counts.plannedMembers == length members
    && plan.counts.requiredProfilePlatformTuples == length genericRows
    && plan.counts.activeOracles == length (concatLists (map (set: set.oracleIds) plan.sets))
    && plan.counts.activeOracles == length (concatLists (map (set: set.oracles) plan.sets))
    && plan.counts.coverageTuples == length plan.coverage
    && plan.counts.plannedRows == length plan.rows
    && plan.counts.matrixRows == length plan.matrix.include
    && plan.matrix.include == map compact plan.rows
    && unique (map (set: set.id) plan.sets)
    && unique (map (set: set.kernelVersion) plan.sets)
    && unique (map (row: row.rowId) plan.rows)
    && unique (map (row: row.rowId) plan.matrix.include)
    && map (release: release.release) plan.releases == map (member: member.release) members
    && unique (map (release: release.release) plan.releases)
    && (!plan.dormant || (plan.releases == [ ] && plan.rows == [ ] && plan.coverage == [ ]));
  validSet =
    set:
    stableId set.id
    && nonempty set.kernelVersion
    && isInt set.targetRequirements.kernelBuildRevision
    && set.targetRequirements.kernelBuildRevision > 0
    &&
      set.targetRequirements == {
        inherit (set) kernelVersion;
        inherit (set.targetRequirements) kernelBuildRevision;
        mode = "additive";
        unameProtocol = "vpsadminos-additive-uname-v1";
      }
    && isList set.members
    && length set.members > 0
    && set.id == set.tipRelease
    && set.tipRelease == (builtins.elemAt set.members (length set.members - 1)).release
    && isList set.oracleIds
    && unique set.oracleIds
    && all stableId set.oracleIds
    && isList set.oracles
    && set.oracleIds == map (oracle: oracle.id) set.oracles
    && all (
      member:
      stableId member.release && member.kernelVersion == set.kernelVersion && nonempty member.producerAttr
    ) set.members
    && all (
      oracle:
      stableId oracle.id
      && stableId oracle.fixId
      && oracle.scope == "fix"
      && nonempty oracle.role
      && nonempty oracle.testAdapter
      && nonempty oracle.validator
      && isList oracle.platforms
      && length oracle.platforms > 0
      && unique oracle.platforms
      && all (
        platform:
        elem platform [
          "amd"
          "intel"
        ]
      ) oracle.platforms
    ) set.oracles;
  validRow =
    row:
    let
      sets = filter (set: set.id == row.setId) plan.sets;
      oracles = filter (oracle: oracle.id == row.id) (head sets).oracles;
    in
    stableId row.rowId
    && stableId row.setId
    && stableId row.profileId
    && length sets == 1
    && nonempty row.runnerClass
    && nonempty row.timeoutClass
    && nonempty row.expectedOutcome
    && nonempty row.template
    && elem row.platform.id [
      "amd"
      "intel"
    ]
    && row.platform.runnerClass == row.runnerClass
    && row.platform.supported == row.supported
    && isBool row.supported
    && (
      if row.scope == "set" then
        row.oracleIds == [ ]
        && row.oracleShard == "none"
        && row.validator == "builtin/generic-livepatch-safety-v1"
        && elem row.role [
          "aged-transition"
          "busy-transition"
          "failure-recovery"
          "lifecycle"
        ]
        && row.profileId == "set/vendor-${row.role}"
      else if row.scope == "fix" then
        row.platformId == row.platform.id
        && row.oracleIds == [ row.id ]
        && row.oracleShard == row.id
        && length oracles == 1
        && row.fixId == (head oracles).fixId
        && row.role == (head oracles).role
        && row.testAdapter == (head oracles).testAdapter
        && row.validator == (head oracles).validator
        && row.profileId == "fix/${row.fixId}/${row.id}"
        && elem row.platformId (head oracles).platforms
      else
        false
    );
  genericRoles = [
    "aged-transition"
    "busy-transition"
    "failure-recovery"
    "lifecycle"
  ];
  genericCoverage = all (
    set:
    let
      roles = map (row: row.role) (filter (row: row.setId == set.id) genericRows);
    in
    all (role: elem role roles) genericRoles
  ) plan.sets;
  coverage =
    genericCoverage
    && unique (
      map (row: [
        row.setId
        row.profileId
        row.platform.id
      ]) genericRows
    )
    &&
      sorted (
        map (row: [
          row.setId
          row.id
          row.platformId
        ]) fixRows
      ) == sorted (
        concatLists (
          map (
            set:
            concatLists (
              map (
                oracle:
                map (platform: [
                  set.id
                  oracle.id
                  platform
                ]) oracle.platforms
              ) set.oracles
            )
          ) plan.sets
        )
      )
    &&
      plan.coverage == concatLists (
        map (
          row:
          map (oracleId: {
            inherit oracleId;
            inherit (row)
              platformId
              profileId
              rowId
              setId
              ;
          }) row.oracleIds
        ) fixRows
      );
  identityKeys = [
    "closureSha256"
    "flakeLockSha256"
    "inputDigest"
    "inspectionSha256"
    "manifestSha256"
    "module"
    "moduleName"
    "moduleSha256"
    "producer"
    "sourceRevision"
    "targetId"
    "vermagic"
  ];
  validCapturedMember =
    member:
    let
      identity = member.identity;
      audit = member.audit;
    in
    attrNames member == [
      "audit"
      "identity"
      "release"
    ]
    && isAttrs identity
    && attrNames identity == identityKeys
    && all (key: nonempty identity.${key}) [
      "producer"
      "module"
      "moduleName"
      "targetId"
      "vermagic"
    ]
    && all (key: sha identity.${key}) [
      "moduleSha256"
      "inputDigest"
      "manifestSha256"
      "inspectionSha256"
      "closureSha256"
    ]
    && identity.sourceRevision == capture.sourceRevision
    && identity.flakeLockSha256 == capture.flakeLockSha256
    && nonempty audit.deriver
    && isList audit.requisites
    && length audit.requisites > 0
    && all nonempty audit.requisites
    && audit.buildLogIdentity == "per-realization-only"
    && sha audit.buildLogSha256;
  captureRelation =
    capture.schemaVersion == 1
    && capture.rawBuildLogIdentity == "per-realization-only"
    && capture.sourceRevision == plan.sourceRevision
    && nonempty capture.sourceRevision
    && sha capture.flakeLockSha256
    && isList capture.sets
    && natural capture.selectedSets
    && capture.selectedSets == length capture.sets
    && capture.selectedSets == plan.selectedSets
    && map (set: set.id) capture.sets == map (set: set.id) plan.sets
    && natural capture.counts.plannedMembers
    && natural capture.counts.capturedMembers
    && capture.counts.plannedMembers == plan.counts.plannedMembers
    && capture.counts.capturedMembers == length capturedMembers
    && capture.counts.capturedMembers == capture.counts.plannedMembers
    && all (
      index:
      let
        captured = builtins.elemAt capture.sets index;
        planned = builtins.elemAt plan.sets index;
      in
      isList captured.members
      && map (member: member.release) captured.members == map (member: member.release) planned.members
    ) (builtins.genList (index: index) (length capture.sets))
    && all validCapturedMember capturedMembers;
  rows = filter (row: row.rowId == rowId) plan.rows;
  row = head rows;
  require =
    condition: message: if condition then true else throw "livepatch qualification context: ${message}";
  checks = [
    (require planSchema "invalid canonical plan schema")
    (require planInventory "canonical plan counts or inventory disagree")
    (require (all validSet plan.sets) "invalid canonical plan set")
    (require (all validRow plan.rows) "invalid canonical row binding")
    (require coverage "canonical oracle coverage disagrees")
    (require captureRelation "invalid canonical capture relation")
    (require (length rows == 1) "row selection is not unique")
  ];
in
builtins.deepSeq checks {
  inherit row;
  planSet = head (filter (set: set.id == row.setId) plan.sets);
  capturedSet = head (filter (set: set.id == row.setId) capture.sets);
  bindings = {
    planSha256 = builtins.hashString "sha256" planJson;
    captureSha256 = builtins.hashString "sha256" captureJson;
    inherit (plan) sourceRevision;
    inherit (capture) flakeLockSha256;
  };
}
