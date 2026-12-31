{
  id = "aio-exit-completion-wait";
  patchIds = [ "aio-wait-for-exit-completion" ];
  provenance = {
    source = {
      repository = "stable/linux";
      commit = "16bcb0f363328d80e03b0c93ffbda548a17a1fe1";
    };
    status = "stable";
    stable = "16bcb0f363328d80e03b0c93ffbda548a17a1fe1";
    upstream = "ac4b449b39e605123c12ea10042cafc9b6f39603";
  };
  cves = [ "CVE-2026-143173" ];
  prerequisites = [ "aio-poll-deferred-release" ];
  functions = [
    {
      object = "vmlinux";
      symbol = "exit_aio";
      sympos = 0;
    }
  ];
  oracleIds = [ ];
}
