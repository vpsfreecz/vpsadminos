{ lib }:
let
  kernelVersion = "6.12.113";
  setId = builtins.getEnv "VPSADMINOS_LIVEPATCH_SET_ID";
  prefix = builtins.getEnv "VPSADMINOS_LIVEPATCH_QUALIFICATION_PREFIX";
  ordinary =
    builtins.getEnv "VPSADMINOS_CONFIG" == toString ../../configs/vpsadminos/livepatch-regression.nix;
  requested = ordinary && builtins.match "6\\.12\\.113\\..*" setId != null;
  ordinals = (lib.range 6 15) ++ [ 18 ];
  tips = map (n: "${kernelVersion}.${toString n}") ordinals;
  ordinal = lib.findFirst (n: setId == "${kernelVersion}.${toString n}") null ordinals;
  releases = map (n: "${kernelVersion}.${toString n}") (lib.range 1 ordinal);
  plan = builtins.fromJSON (builtins.readFile (builtins.getEnv "VPSADMINOS_LIVEPATCH_PLAN"));
  capture = builtins.fromJSON (builtins.readFile (builtins.getEnv "VPSADMINOS_LIVEPATCH_CAPTURE"));
  plannedSets = builtins.filter (s: s.id == setId) plan.sets;
  capturedSets = builtins.filter (s: s.id == setId) capture.sets;
  planned = builtins.head plannedSets;
  captured = builtins.head capturedSets;
in
if !requested then
  null
else
  # Independent expected prefix: never infer the baseline from guest results or
  # the presence of admission.json (also installed on configuration bypasses).
  # B validates F, the configured target and exact captured module identities.
  assert builtins.elem setId tips;
  assert if ordinal == 18 then prefix == "" else prefix == setId;
  assert builtins.length plannedSets == 1 && builtins.length capturedSets == 1;
  assert planned.kernelVersion == kernelVersion && planned.tipRelease == setId;
  assert plan.system == "x86_64-linux";
  assert plan.sourceRevision != "" && capture.sourceRevision == plan.sourceRevision;
  assert map (m: m.release) planned.members == releases;
  assert map (m: m.releaseOrdinal) planned.members == lib.range 1 ordinal;
  assert map (m: m.release) captured.members == releases;
  {
    schemaVersion = 1;
    inherit setId kernelVersion;
    inherit (plan) sourceRevision system;
    tipRelease = setId;
    plan = {
      id = planned.id;
      members = planned.members;
    };
    captured = {
      id = captured.id;
      members = captured.members;
    };
  }
