{
  schemaVersion = 1;
  fixId = "conntrack-ipv6-nexthdr-offset";
  oracles = [
    {
      id = "conntrack-ipv6-fragment-operation-safety";
      scope = "fix";
      role = "operation-safety";
      applicablePlatforms = [
        "amd"
      ];
      timeoutClass = "oracle";
      expectedOutcome = "success";
      testAdapter = "os/livepatches/batches/6.12.113/6/qualification/helpers/conntrack-ipv6-nexthdr-offset.nix";
      validator = "os/livepatches/batches/6.12.113/6/qualification/validators/conntrack-ipv6-nexthdr-offset.sh";
    }
  ];
}
