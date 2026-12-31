{
  id = "aio-poll-deferred-release";
  patchIds = [ "aio-defer-poll-release-with-eventfd" ];
  provenance = {
    source = {
      repository = "stable/linux";
      commit = "17dd102dcaab51ea9323ede174978ab6fe4a62eb";
    };
    status = "stable";
    stable = "17dd102dcaab51ea9323ede174978ab6fe4a62eb";
    upstream = "398e3fa789aa5ffddc8689d8cbc7b31e1824130c";
  };
  cves = [ "CVE-2026-142868" ];
  prerequisites = [ ];
  functions = [
    {
      object = "vmlinux";
      symbol = "aio_poll_wake";
      sympos = 1;
    }
  ];
  oracleIds = [ ];
}
