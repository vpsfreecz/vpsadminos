{
  schemaVersion = 1;
  fixId = "mqueue-notification-final-release";
  oracles = [
    {
      id = "mqueue-operation-safety";
      scope = "fix";
      role = "operation-safety";
      applicablePlatforms = [ "amd" ];
      timeoutClass = "oracle";
      expectedOutcome = "success";
      testAdapter = "os/livepatches/batches/6.12.113/12/qualification/helpers/mqueue-notification-final-release/default.nix";
      validator = "os/livepatches/batches/6.12.113/12/qualification/validators/mqueue-notification-final-release.sh";
    }
  ];
}
