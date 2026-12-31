{
  id = "cpu-nanosleep-timer-cleanup";
  patchIds = [ "posix-cpu-timers-cleanup-nanosleep" ];
  provenance = {
    source = {
      repository = "stable/linux";
      commit = "221d4fc53dc6403ace5487e6d18b757766131108";
    };
    status = "stable";
    stable = "221d4fc53dc6403ace5487e6d18b757766131108";
    upstream = "8ccd731b63a0183ca2b0e18f3ca15864b3f37eda";
  };
  cves = [ "CVE-2026-99942" ];
  prerequisites = [ ];
  functions = [
    {
      object = "vmlinux";
      symbol = "do_cpu_nanosleep";
      sympos = 1;
    }
  ];
  oracleIds = [ "cpu-nanosleep-operation-safety" ];
}
