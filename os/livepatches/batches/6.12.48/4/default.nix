{ batchLib }:

{
  batch = {
    release = "6.12.48.4";
    kernelVersion = "6.12.48";
    payloadRevision = 1;
    mode = "additive";
    build = {
      targets = [ "vmlinux" ];
      expected = {
        callbacks = [ ];
        functions = [
          {
            object = "vmlinux";
            symbol = "ipv4_sk_update_pmtu";
            sympos = 0;
          }
          {
            object = "vmlinux";
            symbol = "tcp_v4_err";
            sympos = 0;
          }
          {
            object = "vmlinux";
            symbol = "__udp4_lib_err";
            sympos = 0;
          }
        ];
        # Strict predictions for this build; emitted closure still requires review.
        imports = [
          ".klp.sym.vmlinux.__ip_rt_update_pmtu,1"
          ".klp.sym.vmlinux.__ipv4_sk_update_pmtu,1"
          ".klp.sym.vmlinux.ip4_min_ttl,0"
          ".klp.sym.vmlinux.tcp_ld_RTO_revert.part.0,1"
          ".klp.sym.vmlinux.uts_proc_notify,0"
          ".klp.sym.vmlinux.uts_sem,0"
        ];
        relocations = [
          ".klp.rela.vmlinux..text"
          ".klp.rela.vmlinux.__jump_table"
        ];
        states = [ ];
      };
    };
    fixes = batchLib.discoverFixes ./fixes;
    patches = import ./series.nix;
    lineage = {
      predecessorBatch = {
        release = "6.12.48.3";
        payloadRevision = 1;
      };
      functions = [ ];
      states = [ ];
    };
    runtime = {
      prevention = "after convergence, reject incompatible IPv4 ICMP socket handling and avoid treating a non-IPv4 cached destination as an IPv4 route";
      removal = "reverse only the active IPv4 tip; restore prior ICMP handling while retaining all predecessor protections";
      recovery = "does not repair invalid cache, socket or memory state created before convergence; removal withdraws this IPv4 prevention";
    };
  };

  qualification = import ./qualification;

  documentation = {
    page = "os/livepatches/6.12.48";
    anchor = "release-6-12-48-4";
  };
}
