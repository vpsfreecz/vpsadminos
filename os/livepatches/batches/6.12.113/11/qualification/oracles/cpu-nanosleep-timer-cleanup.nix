{
  schemaVersion = 1;
  fixId = "cpu-nanosleep-timer-cleanup";
  oracles = [
    {
      id = "cpu-nanosleep-operation-safety";
      scope = "fix";
      role = "operation-safety";
      applicablePlatforms = [ "amd" ];
      timeoutClass = "oracle";
      expectedOutcome = "success";
      testAdapter = "os/livepatches/batches/6.12.113/11/qualification/helpers/cpu-nanosleep-timer-cleanup/default.nix";
      validator = "os/livepatches/batches/6.12.113/11/qualification/validators/cpu-nanosleep-timer-cleanup.sh";
    }
  ];
}
