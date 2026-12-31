{
  schemaVersion = 1;
  fixId = "gro-gso-payload-validation";
  oracles = [
    {
      id = "gro-operation-safety";
      scope = "fix";
      role = "operation-safety";
      applicablePlatforms = [ "amd" ];
      timeoutClass = "oracle";
      expectedOutcome = "success";
      testAdapter = "os/livepatches/batches/6.12.113/13/qualification/helpers/gro-gso-payload-validation/default.nix";
      validator = "os/livepatches/batches/6.12.113/13/qualification/validators/gro-gso-payload-validation.sh";
    }
  ];
}
