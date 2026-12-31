# This binds an independent test request, not permission inferred from a plan.
# It must stay independent of configured modules and manager outputs.
{
  tip,
  planJson,
  captureJson,
  rowId ? null,
  setId ? null,
  sourceRevision,
  sourceDirty,
  flakeLockSha256,
}:
let
  plan = builtins.fromJSON planJson;
  capture = builtins.fromJSON captureJson;
  allowed = [
    "6.12.113.6"
    "6.12.113.7"
    "6.12.113.8"
    "6.12.113.9"
    "6.12.113.10"
    "6.12.113.11"
    "6.12.113.12"
    "6.12.113.13"
    "6.12.113.14"
    "6.12.113.15"
  ];
  # Ordinary selection remains the explicit set ID. The first row is used only
  # to force the unchanged complete-document validator, never to choose a set.
  context = import ../../lib/livepatch-context.nix {
    inherit planJson captureJson;
    rowId = if rowId == null then (builtins.head plan.rows).rowId else rowId;
  };
  sets = builtins.filter (set: set.id == tip) plan.sets;
  capturedSets = builtins.filter (set: set.id == tip) capture.sets;
  set = builtins.head sets;
  captured = builtins.head capturedSets;
  ordinals = builtins.genList (index: index + 1) (builtins.length set.members);
  releases = map (ordinal: "6.12.113.${toString ordinal}") ordinals;
in
assert builtins.elem tip allowed;
assert (rowId == null) != (setId == null);
assert builtins.deepSeq context true;
assert builtins.length sets == 1 && builtins.length capturedSets == 1;
assert if rowId == null then setId == tip else context.row.setId == tip;
assert plan.system == "x86_64-linux";
assert !sourceDirty && sourceRevision != null && sourceRevision != "";
assert plan.sourceRevision == sourceRevision && capture.sourceRevision == sourceRevision;
assert capture.flakeLockSha256 == flakeLockSha256;
assert set.tipRelease == tip && set.kernelVersion == "6.12.113";
assert
  set.targetRequirements == {
    kernelVersion = "6.12.113";
    kernelBuildRevision = 1;
    mode = "additive";
    unameProtocol = "vpsadminos-additive-uname-v1";
  };
assert map (member: member.release) set.members == releases;
assert map (member: member.releaseOrdinal) set.members == ordinals;
assert builtins.elemAt releases (builtins.length releases - 1) == tip;
assert map (member: member.release) captured.members == releases;
assert builtins.all (
  member: member.identity.targetId == "configured-6-12-113-94a59bbed3e8"
) captured.members;
tip
