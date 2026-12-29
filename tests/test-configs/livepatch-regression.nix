let
  capturePath = builtins.getEnv "VPSADMINOS_LIVEPATCH_CAPTURE";
  setId = builtins.getEnv "VPSADMINOS_LIVEPATCH_SET_ID";
  capture = builtins.fromJSON (builtins.readFile capturePath);
  selectedSets = builtins.filter (
    set: builtins.isAttrs set && (set.id or null) == setId
  ) capture.sets;
  splitControls =
    capturePath != ""
    && setId != ""
    && builtins.isAttrs capture
    && (capture.schemaVersion or null) == 1
    && builtins.isList (capture.sets or null)
    && builtins.length selectedSets == 1
    && builtins.isList ((builtins.head selectedSets).members or null)
    && (builtins.head selectedSets).members != [ ]
    && builtins.all (
      member:
      builtins.isAttrs member
      && builtins.isAttrs (member.identity or null)
      && (member.identity.targetId or null) == "configured-6-12-48-6847b258af51"
    ) (builtins.head selectedSets).members;
in
(import ./ci.nix)
// {
  livepatchAutoloadReadiness.enable = false;
  livepatchRegression = {
    enable = true;
    inherit splitControls;
  };
}
