{
  schemaVersion = 1;
  fixId = "tun-napi-deletion-serialization";
  oracles = [
    {
      id = "tun-napi-operation-safety";
      scope = "fix";
      role = "operation-safety";
      applicablePlatforms = [ "amd" ];
      timeoutClass = "oracle";
      expectedOutcome = "success";
      testAdapter = "os/livepatches/batches/6.12.113/14/qualification/helpers/tun-napi-deletion-serialization/default.nix";
      validator = "os/livepatches/batches/6.12.113/14/qualification/validators/tun-napi-deletion-serialization.sh";
    }
  ];
}
