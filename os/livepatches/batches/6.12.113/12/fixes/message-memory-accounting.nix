{
  id = "message-memory-accounting";
  patchIds = [ "ipc-account-message-allocation" ];
  provenance = {
    source = {
      repository = "stable/linux";
      commit = "9635007b7231d656f5e0b5a047a5575b64307864";
    };
    status = "stable";
    stable = "9635007b7231d656f5e0b5a047a5575b64307864";
    upstream = "c57fbbe42e907fa26c5ffada52d913d4ca5fa66e";
  };
  cves = [ "CVE-2026-100043" ];
  prerequisites = [ ];
  functions = [
    {
      object = "vmlinux";
      symbol = "load_msg";
      sympos = 0;
    }
  ];
  oracleIds = [ "message-operation-safety" ];
}
