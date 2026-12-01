{
  config,
  lib,
  livepatchQualificationExact ? false,
  ...
}:

let
  planPath = builtins.getEnv "VPSADMINOS_LIVEPATCH_PLAN";
  capturePath = builtins.getEnv "VPSADMINOS_LIVEPATCH_CAPTURE";
  rowId = builtins.getEnv "VPSADMINOS_LIVEPATCH_ROW_ID";
  qualification = import ../../lib/livepatch-context.nix {
    planJson = builtins.readFile planPath;
    captureJson = builtins.readFile capturePath;
    inherit rowId;
  };
  set = qualification.planSet;
  configuredModules = config.system.build.livePatchModules;
  capturedMembers = qualification.capturedSet.members;
  capturedTargets = lib.unique (map (member: member.identity.targetId) capturedMembers);
  releaseNames = members: lib.sort builtins.lessThan (map (member: member.release) members);
  exactIdentity =
    builtins.attrNames configuredModules == releaseNames set.members
    && builtins.attrNames configuredModules == releaseNames capturedMembers
    && builtins.length capturedTargets == 1
    && builtins.isString (builtins.head capturedTargets)
    && builtins.head capturedTargets != ""
    && qualification.bindings.sourceRevision == config.system.vpsadminos.revision
    && builtins.all (
      member:
      let
        module = configuredModules.${member.release};
        identity = member.identity;
      in
      module.kernelTarget.id == identity.targetId
      && toString module == identity.producer
      && "${module}/${module.batch.installPath}" == identity.module
      && module.batch.moduleName == identity.moduleName
    ) capturedMembers;
in
lib.mkMerge [
  { _module.args.livepatchQualificationExact = lib.mkDefault false; }
  (
    if planPath == "" then
      {
        services.live-patches = {
          enable = true;
          loadOnBoot = false;
          loadOnSwitch = false;
        };
      }
    else
      assert capturePath != "";
      assert rowId != "";
      {
        boot.kernelVersion = lib.mkForce set.kernelVersion;
        services.live-patches = {
          enable = true;
          loadOnBoot = false;
          loadOnSwitch = false;
        };

        # Qualification owns activation order; boot autoload would hide the native
        # baseline and make failure/recovery rows ambiguous.
        environment.etc = {
          "livepatch-qualification/plan.json".source = builtins.path {
            path = planPath;
            name = "livepatch-qualification-plan.json";
          };
          "livepatch-qualification/capture.json".source = builtins.path {
            path = capturePath;
            name = "livepatch-qualification-capture.json";
          };
        };
      }
  )
  (lib.mkIf livepatchQualificationExact {
    boot.kernelBuildRevision = lib.mkForce set.targetRequirements.kernelBuildRevision;
    assertions = [
      {
        assertion = planPath != "" && capturePath != "" && rowId != "";
        message = "Exact livepatch qualification requires its canonical plan, capture and row";
      }
      {
        assertion = exactIdentity;
        message = "Configured livepatch qualification modules do not equal the captured target and identities";
      }
    ];
  })
]
