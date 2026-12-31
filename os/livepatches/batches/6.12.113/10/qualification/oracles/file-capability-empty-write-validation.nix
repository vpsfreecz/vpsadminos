{
  schemaVersion = 1;
  fixId = "file-capability-empty-write-validation";
  oracles = [
    {
      id = "file-capability-operation-safety";
      scope = "fix";
      role = "operation-safety";
      applicablePlatforms = [ "amd" ];
      timeoutClass = "oracle";
      expectedOutcome = "success";
      testAdapter = "os/livepatches/batches/6.12.113/10/qualification/helpers/file-capability-empty-write-validation/default.nix";
      validator = "os/livepatches/batches/6.12.113/10/qualification/validators/file-capability-empty-write-validation.sh";
    }
  ];
}
