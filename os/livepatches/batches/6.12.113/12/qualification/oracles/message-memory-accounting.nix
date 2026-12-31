{
  schemaVersion = 1;
  fixId = "message-memory-accounting";
  oracles = [
    {
      id = "message-operation-safety";
      scope = "fix";
      role = "operation-safety";
      applicablePlatforms = [ "amd" ];
      timeoutClass = "oracle";
      expectedOutcome = "success";
      testAdapter = "os/livepatches/batches/6.12.113/12/qualification/helpers/message-memory-accounting/default.nix";
      validator = "os/livepatches/batches/6.12.113/12/qualification/validators/message-memory-accounting.sh";
    }
  ];
}
