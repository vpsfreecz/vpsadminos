{ batchLib }:

{
  batch = {
    release = "6.12.113.6";
    kernelVersion = "6.12.113";
    payloadRevision = 1;
    mode = "additive";
    build = {
      targets = [
        "vmlinux"
        "net/ipv6/netfilter/nf_defrag_ipv6.ko"
      ];
      expected = {
        callbacks = [ ];
        functions = [
          {
            object = "nf_defrag_ipv6";
            symbol = "nf_ct_frag6_gather";
            sympos = 0;
          }
        ];
        imports = [
          ".klp.sym.nf_defrag_ipv6.nf_frag_pernet_id,1"
          ".klp.sym.vmlinux.uts_proc_notify,0"
          ".klp.sym.vmlinux.uts_sem,0"
        ];
        relocations = [
          ".klp.rela.nf_defrag_ipv6..text"
          ".klp.rela.vmlinux..text"
        ];
        states = [ ];
      };
    };
    fixes = batchLib.discoverFixes ./fixes;
    patches = import ./series.nix;
    lineage = {
      predecessorBatch = {
        release = "6.12.113.5";
        payloadRevision = 1;
      };
      functions = [ ];
      states = [ ];
    };
    runtime = {
      prevention = "preserve the complete IPv6 next-header offset for newly processed fragments";
      removal = "remove and converge this IPv6 fragment tier before removing its predecessor";
      recovery = "does not repair fragment queues created before convergence or resulting conntrack state";
    };
  };
  qualification = import ./qualification;
  documentation = {
    page = "os/livepatches/6.12.113";
    anchor = "release-6-12-113-6";
  };
}
