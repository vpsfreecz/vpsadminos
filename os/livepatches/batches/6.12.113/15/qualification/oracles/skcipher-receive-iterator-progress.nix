{
  schemaVersion = 1;
  fixId = "skcipher-receive-iterator-progress";
  oracles = [
    {
      id = "skcipher-operation-safety";
      scope = "fix";
      role = "operation-safety";
      applicablePlatforms = [ "amd" ];
      timeoutClass = "oracle";
      expectedOutcome = "success";
      testAdapter = "os/livepatches/batches/6.12.113/15/qualification/helpers/skcipher-receive-iterator-progress/default.nix";
      validator = "os/livepatches/batches/6.12.113/15/qualification/validators/skcipher-receive-iterator-progress.sh";
    }
  ];
}
