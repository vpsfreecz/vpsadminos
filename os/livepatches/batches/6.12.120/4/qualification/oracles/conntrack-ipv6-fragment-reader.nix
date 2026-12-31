{
  schemaVersion = 1;
  fixId = "conntrack-ipv6-fragment-reader";
  oracles = [
    {
      id = "conntrack-ipv6-transport-operation-safety";
      scope = "fix";
      role = "operation-safety";
      applicablePlatforms = [ "amd" ];
      timeoutClass = "oracle";
      expectedOutcome = "success";
      testAdapter = "os/livepatches/batches/6.12.120/4/qualification/helpers/conntrack-ipv6-fragment-reader.nix";
      validator = "os/livepatches/batches/6.12.120/4/qualification/validators/conntrack-ipv6-fragment-reader.sh";
    }
  ];
}
