# Canonical structure is checked in full before selecting any row or set.
def nonempty: type == "string" and length > 0;
def stable_id: nonempty and test("^[a-z0-9]([a-z0-9._:/-]*[a-z0-9])?$");
def sha: type == "string" and test("^[0-9a-f]{64}$");
def natural: type == "number" and floor == . and . >= 0;
def unique_values: length == (unique | length);
def compact_row: {expectedOutcome, profileId, rowId, runnerClass, setId, timeoutClass};
def checked($condition; $message): if $condition then . else error($message) end;

def validate_plan:
  . as $plan
  | checked(
      .schemaVersion == 1 and (.dormant | type == "boolean")
      and (.sourceRevision | nonempty) and (.system | nonempty)
      and (.selectedSets | natural) and (.sets | type == "array")
      and (.releases | type == "array") and (.rows | type == "array")
      and (.coverage | type == "array") and (.matrix.include | type == "array" and length <= 256)
      and (.counts | type == "object" and all(.[]; natural));
      "invalid canonical plan schema")
  | checked(
      .selectedSets == (.sets | length)
      and .dormant == (.selectedSets == 0)
      and .counts.catalogReleases == (.releases | length)
      and .counts.normalizedReleases == (.releases | length)
      and .counts.plannedMembers == ([.sets[].members[]] | length)
      and .counts.requiredProfilePlatformTuples == ([.rows[] | select(.scope == "set")] | length)
      and .counts.activeOracles == ([.sets[].oracleIds[]] | length)
      and .counts.activeOracles == ([.sets[].oracles[]] | length)
      and .counts.coverageTuples == (.coverage | length)
      and .counts.plannedRows == (.rows | length)
      and .counts.matrixRows == (.matrix.include | length)
      and .matrix.include == (.rows | map(compact_row))
      and ([.sets[].id] | unique_values)
      and ([.sets[].kernelVersion] | unique_values)
      and ([.rows[].rowId] | unique_values)
      and ([.matrix.include[].rowId] | unique_values)
      and ([.releases[].release] == [.sets[].members[].release])
      and ([.releases[].release] | unique_values)
      and (if .dormant then .releases == [] and .rows == [] and .coverage == [] else true end);
      "canonical plan counts or inventory disagree")
  | checked(all(.sets[];
      . as $set
      | (.id | stable_id) and (.kernelVersion | nonempty)
      and (.targetRequirements.kernelBuildRevision | type == "number" and floor == . and . > 0)
      and .targetRequirements == {
        kernelVersion: .kernelVersion,
        kernelBuildRevision: .targetRequirements.kernelBuildRevision,
        mode: "additive", unameProtocol: "vpsadminos-additive-uname-v1"
      }
      and .id == .tipRelease and .tipRelease == .members[-1].release
      and (.members | type == "array" and length > 0)
      and (.oracleIds | type == "array" and unique_values and all(.[]; stable_id))
      and (.oracles | type == "array") and .oracleIds == [.oracles[].id]
      and all(.members[];
        (.release | stable_id) and .kernelVersion == $set.kernelVersion
        and (.producerAttr | nonempty))
      and all(.oracles[];
        (.id | stable_id) and (.fixId | stable_id) and .scope == "fix"
        and (.role | nonempty) and (.testAdapter | nonempty) and (.validator | nonempty)
        and (.platforms | type == "array" and length > 0 and unique_values)
        and all(.platforms[]; . == "amd" or . == "intel")));
      "invalid canonical plan set")
  | checked(all(.rows[];
      . as $row
      | ([ $plan.sets[] | select(.id == $row.setId) ]) as $sets
      | (.rowId | stable_id) and (.setId | stable_id) and (.profileId | stable_id)
      and ($sets | length) == 1
      and (.runnerClass | nonempty) and (.timeoutClass | nonempty)
      and (.expectedOutcome | nonempty) and (.template | nonempty)
      and (.platform.id == "amd" or .platform.id == "intel")
      and .platform.runnerClass == .runnerClass and .platform.supported == .supported
      and (.supported | type == "boolean")
      and (if .scope == "set" then
        .oracleIds == [] and .oracleShard == "none"
        and .validator == "builtin/generic-livepatch-safety-v1"
        and (["aged-transition", "busy-transition", "failure-recovery", "lifecycle"] | index($row.role)) != null
        and .profileId == ("set/vendor-" + .role)
      elif .scope == "fix" then
        ([ $sets[0].oracles[] | select(.id == $row.id) ]) as $oracles
        | .platformId == .platform.id and .oracleIds == [.id] and .oracleShard == .id
        and ($oracles | length) == 1
        and .fixId == $oracles[0].fixId and .role == $oracles[0].role
        and .testAdapter == $oracles[0].testAdapter and .validator == $oracles[0].validator
        and .profileId == ("fix/" + .fixId + "/" + .id)
        and ($oracles[0].platforms | index($row.platformId)) != null
      else false end)); "invalid canonical row binding")
  | checked(
      all(.sets[]; .id as $setId
        | ([$plan.rows[] | select(.setId == $setId and .scope == "set") | .role] | unique | sort)
          == ["aged-transition", "busy-transition", "failure-recovery", "lifecycle"])
      and ([.rows[] | select(.scope == "set") | [.setId, .profileId, .platform.id]] | unique_values)
      and ([.rows[] | select(.scope == "fix") | [.setId, .id, .platformId]] | sort)
        == ([.sets[] | . as $set | .oracles[] | . as $oracle | .platforms[]
          | [$set.id, $oracle.id, .]] | sort)
      and .coverage == [.rows[] | select(.scope == "fix") | . as $row | .oracleIds[]
        | {oracleId: ., platformId: $row.platformId, profileId: $row.profileId,
           rowId: $row.rowId, setId: $row.setId}];
      "canonical oracle coverage disagrees");

def validate_capture($plan):
  . as $capture
  | checked(
      .schemaVersion == 1 and .rawBuildLogIdentity == "per-realization-only"
      and .sourceRevision == $plan.sourceRevision and (.sourceRevision | nonempty)
      and (.flakeLockSha256 | sha) and (.sets | type == "array")
      and (.selectedSets | natural) and .selectedSets == (.sets | length)
      and .selectedSets == $plan.selectedSets
      and ([.sets[].id] == [$plan.sets[].id])
      and (.counts.plannedMembers | natural) and (.counts.capturedMembers | natural)
      and .counts.plannedMembers == $plan.counts.plannedMembers
      and .counts.capturedMembers == ([.sets[].members[]] | length)
      and .counts.capturedMembers == .counts.plannedMembers
      and all(range(0; .sets | length); . as $index
        | ($capture.sets[$index].members | type == "array")
        and ([$capture.sets[$index].members[].release] == [$plan.sets[$index].members[].release]))
      and all(.sets[].members[];
        (keys | sort) == ["audit", "identity", "release"]
        and (.identity | type == "object")
        and (.identity | keys | sort) == [
          "closureSha256", "flakeLockSha256", "inputDigest", "inspectionSha256",
          "manifestSha256", "module", "moduleName", "moduleSha256", "producer",
          "sourceRevision", "targetId", "vermagic"]
        and all(.identity | .producer, .module, .moduleName, .targetId, .vermagic; nonempty)
        and all(.identity | .moduleSha256, .inputDigest, .manifestSha256,
          .inspectionSha256, .closureSha256; sha)
        and .identity.sourceRevision == $capture.sourceRevision
        and .identity.flakeLockSha256 == $capture.flakeLockSha256
        and (.audit.deriver | nonempty)
        and (.audit.requisites | type == "array" and length > 0 and all(.[]; nonempty))
        and .audit.buildLogIdentity == "per-realization-only"
        and (.audit.buildLogSha256 | sha)); "invalid canonical capture relation");

def qualification_context($capture; $rowId; $planSha256; $captureSha256):
  validate_plan as $plan
  | ($capture | validate_capture($plan)) as $validatedCapture
  | [.rows[] | select(.rowId == $rowId)] as $rows
  | checked(($rows | length) == 1; "row selection is not unique")
  | $rows[0] as $row
  | {row: $row,
     planSet: ([$plan.sets[] | select(.id == $row.setId)][0]),
     capturedSet: ([$validatedCapture.sets[] | select(.id == $row.setId)][0]),
     bindings: {planSha256: $planSha256, captureSha256: $captureSha256,
       sourceRevision: $plan.sourceRevision, flakeLockSha256: $validatedCapture.flakeLockSha256}};
