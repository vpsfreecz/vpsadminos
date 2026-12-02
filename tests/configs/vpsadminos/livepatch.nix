{
  lib,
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
in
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
