{
  schemaVersion = 1;
  fixId = "skb-zerocopy-stream-accounting";
  oracles = [
    {
      id = "skb-zerocopy-stream-operation-safety";
      scope = "fix";
      role = "operation-safety";
      applicablePlatforms = [ "amd" ];
      timeoutClass = "oracle";
      expectedOutcome = "success";
      testAdapter = "os/livepatches/batches/6.12.113/13/qualification/helpers/skb-zerocopy-stream-accounting/default.nix";
      validator = "os/livepatches/batches/6.12.113/13/qualification/validators/skb-zerocopy-stream-accounting.sh";
    }
  ];
}
