{ batchLib }:

{
  batch = {
    release = "6.12.113.16";
    kernelVersion = "6.12.113";
    payloadRevision = 1;
    mode = "additive";
    build = {
      targets = [ "vmlinux" ];
      # Configured native/provider predictions; exact emitted closure must verify them.
      expected = {
        callbacks = [ ];
        functions = [
          {
            object = "vmlinux";
            symbol = "__udp4_lib_err";
            sympos = 0;
          }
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
        ];
        imports = [
          ".klp.sym.vmlinux.__ip_rt_update_pmtu,1"
          ".klp.sym.vmlinux.__ipv4_sk_update_pmtu,1"
          ".klp.sym.vmlinux.ip4_min_ttl,0"
          ".klp.sym.vmlinux.tcp_done_with_error,0"
          ".klp.sym.vmlinux.tcp_ld_RTO_revert.part.0,1"
          ".klp.sym.vmlinux.tcp_req_err,0"
          ".klp.sym.vmlinux.tcp_v4_mtu_reduced,0"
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
        release = "6.12.113.15";
        payloadRevision = 1;
      };
      functions = [ ];
      states = [ ];
    };
    runtime = {
      prevention = "reject inapplicable IPv4 ICMP errors for IPv6-only sockets and avoid treating a foreign cached destination as IPv4";
      removal = "remove and converge only this tip before removing its predecessor, preserving ongoing socket and route work";
      recovery = "does not repair damage from earlier ICMP error handling; removal loses prevention for future calls";
    };
  };
  qualification = import ./qualification;
  documentation = {
    page = "os/livepatches/6.12.113";
    anchor = "release-6-12-113-16";
  };
}
