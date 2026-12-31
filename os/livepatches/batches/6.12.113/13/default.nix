{ batchLib }:
{
  batch = {
    release = "6.12.113.13";
    kernelVersion = "6.12.113";
    payloadRevision = 1;
    mode = "additive";
    build = {
      targets = [ "vmlinux" ];
      expected = {
        callbacks = [ ];
        functions = [
          {
            object = "vmlinux";
            symbol = "ipv6_frag_rcv";
            sympos = 1;
          }
          {
            object = "vmlinux";
            symbol = "dev_gro_receive";
            sympos = 1;
          }
          {
            object = "vmlinux";
            symbol = "tcp_gro_receive";
            sympos = 0;
          }
          {
            object = "vmlinux";
            symbol = "skb_zerocopy_iter_stream";
            sympos = 0;
          }
        ];
        imports = [
          ".klp.sym.vmlinux.gro_pull_from_frag0,1"
          ".klp.sym.vmlinux.icmpv6_param_prob_reason,0"
          ".klp.sym.vmlinux.inet_gro_receive,0"
          ".klp.sym.vmlinux.ipv6_gro_receive,0"
          ".klp.sym.vmlinux.napi_gro_complete.constprop.0,1"
          ".klp.sym.vmlinux.skb_gro_receive,0"
          ".klp.sym.vmlinux.skb_gro_receive_list,0"
          ".klp.sym.vmlinux.uts_proc_notify,0"
          ".klp.sym.vmlinux.uts_sem,0"
        ];
        relocations = [ ".klp.rela.vmlinux..text" ];
        states = [ ];
      };
    };
    fixes = batchLib.discoverFixes ./fixes;
    patches = import ./series.nix;
    lineage = {
      predecessorBatch = {
        release = "6.12.113.12";
        payloadRevision = 1;
      };
      functions = [ ];
      states = [ ];
    };
    runtime = {
      prevention = "orphan queued IPv6 fragments, validate GRO GSO segment counts and payloads, and restore failed stream-append accounting after successful trim";
      removal = "converge and remove only the active whole tip above its intact predecessor; native socket, skb, queue, destructor and completion protocols remain valid without replay, reference reacquisition, second uncharge or cache flush";
      recovery = "does not repair earlier fragment, aggregation or socket-accounting damage, supply additional UDP route feedback fixes or establish a native-fixed recovery target";
    };
  };
  qualification = import ./qualification;
  documentation = {
    page = "os/livepatches/6.12.113";
    anchor = "release-6-12-113-13";
  };
}
