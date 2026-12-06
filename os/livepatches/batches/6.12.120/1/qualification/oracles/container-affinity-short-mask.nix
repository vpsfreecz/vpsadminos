{
  schemaVersion = 1;
  fixId = "container-affinity-short-mask";
  oracles = [
    {
      id = "container-affinity-operation-safety";
      scope = "fix";
      role = "operation-safety";
      applicablePlatforms = [
        "amd"
      ];
      timeoutClass = "oracle";
      expectedOutcome = "success";
      testAdapter = "os/livepatches/batches/6.12.120/1/qualification/helpers/container-affinity-short-mask.nix";
      validator = "os/livepatches/batches/6.12.120/1/qualification/validators/container-affinity-short-mask.sh";
    }
  ];
}
