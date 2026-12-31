{
  schemaVersion = 1;
  fixId = "signalfd-immutable-signal-exclusion";
  oracles = [
    {
      id = "signalfd-operation-safety";
      scope = "fix";
      role = "operation-safety";
      applicablePlatforms = [ "amd" ];
      timeoutClass = "oracle";
      expectedOutcome = "success";
      testAdapter = "os/livepatches/batches/6.12.113/11/qualification/helpers/signalfd-immutable-signal-exclusion/default.nix";
      validator = "os/livepatches/batches/6.12.113/11/qualification/validators/signalfd-immutable-signal-exclusion.sh";
    }
  ];
}
