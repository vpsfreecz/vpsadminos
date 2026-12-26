{
  schemaVersion = 1;
  fixId = "nfsd-v40-replay-cache-limit";
  oracles = [
    {
      id = "nfsd-v40-lock-operation-safety";
      scope = "fix";
      role = "operation-safety";
      applicablePlatforms = [ "amd" ];
      timeoutClass = "oracle";
      expectedOutcome = "success";
      testAdapter = "os/livepatches/batches/6.12.48/3/qualification/helpers/nfsd-v40-replay-cache-limit.nix";
      validator = "os/livepatches/batches/6.12.48/3/qualification/validators/nfsd-v40-replay-cache-limit.sh";
    }
  ];
}
