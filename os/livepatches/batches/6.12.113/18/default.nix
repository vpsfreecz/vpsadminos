{ batchLib }:

{
  batch = {
    release = "6.12.113.18";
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
        release = "6.12.113.17";
        payloadRevision = 1;
      };
      functions = [
        {
          object = "nf_defrag_ipv6";
          symbol = "nf_ct_frag6_gather";
          sympos = 0;
          predecessorOwner = {
            release = "6.12.113.17";
            payloadRevision = 1;
          };
        }
      ];
      states = [ ];
    };
    runtime = {
      prevention = "preserve incoming transport metadata for newly accepted heads after full normal convergence above the retained reader bridge";
      removal = "reverse and remove this transport stage completely to the fully converged bridge before any older reader executes; never force or skip";
      recovery = "does not repair pre-convergence heads or damage; full return through the bridge can leave a finite residual tagged queue set with ordinary expiry, loss and resource cost";
    };
  };
  qualification = import ./qualification;
  documentation = {
    page = "os/livepatches/6.12.113";
    anchor = "release-6-12-113-18";
  };
}
