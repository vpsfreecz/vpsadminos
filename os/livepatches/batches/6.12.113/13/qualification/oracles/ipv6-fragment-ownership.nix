{
  schemaVersion = 1;
  fixId = "ipv6-fragment-ownership";
  oracles = [
    {
      id = "ipv6-fragment-operation-safety";
      scope = "fix";
      role = "operation-safety";
      applicablePlatforms = [ "amd" ];
      timeoutClass = "oracle";
      expectedOutcome = "success";
      testAdapter = "os/livepatches/batches/6.12.113/13/qualification/helpers/ipv6-fragment-ownership/default.nix";
      validator = "os/livepatches/batches/6.12.113/13/qualification/validators/ipv6-fragment-ownership.sh";
    }
  ];
}
