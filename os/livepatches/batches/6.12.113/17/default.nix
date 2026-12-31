{ batchLib }:

{
  batch = {
    release = "6.12.113.17";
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
        release = "6.12.113.16";
        payloadRevision = 1;
      };
      functions = [
        {
          object = "nf_defrag_ipv6";
          symbol = "nf_ct_frag6_gather";
          sympos = 0;
          predecessorOwner = {
            release = "6.12.113.6";
            payloadRevision = 1;
          };
        }
      ];
      states = [ ];
    };
    runtime = {
      prevention = "reader bridge only; no CVE-2026-157642 protection until the transport stage fully converges";
      removal = "reverse and remove the transport stage completely before reversing this bridge; never force or skip a stage";
      recovery = "does not repair old metadata or damage; residual tagged heads on return to the old reader may wait, expire or be discarded under native accounting";
    };
  };
  qualification = import ./qualification;
  documentation = {
    page = "os/livepatches/6.12.113";
    anchor = "release-6-12-113-17";
  };
}
