{ batchLib }:

{
  batch = {
    release = "6.12.48.1";
    kernelVersion = "6.12.48";
    payloadRevision = 2;
    mode = "additive";
    build = {
      targets = [
        "vmlinux"
        "fs/nfsd/nfsd.ko"
        "net/sunrpc/auth_gss/auth_rpcgss.ko"
      ];
      expected = {
        callbacks = [ ];
        functions = [
          {
            object = "nfsd";
            symbol = "nfsd4_sequence";
            sympos = 0;
          }
          {
            object = "vmlinux";
            symbol = "sched_setaffinity";
            sympos = 0;
          }
        ];
        imports = [
          ".klp.sym.nfsd.__SCT__tp_func_nfsd_seq4_status,0"
          ".klp.sym.nfsd.__SCT__tp_func_nfsd_slot_seqid_sequence,0"
          ".klp.sym.nfsd.__tracepoint_nfsd_seq4_status,0"
          ".klp.sym.nfsd.__tracepoint_nfsd_slot_seqid_sequence,0"
          ".klp.sym.nfsd.find_in_sessionid_hashtbl,1"
          ".klp.sym.nfsd.nfsd4_conn_lost,1"
          ".klp.sym.nfsd.nfsd4_encode_operation,0"
          ".klp.sym.nfsd.nfsd4_max_reply,0"
          ".klp.sym.nfsd.nfsd4_put_session_locked,1"
          ".klp.sym.nfsd.nfsd_net_id,0"
          ".klp.sym.nfsd.same_creds,1"
          ".klp.sym.sunrpc.__xdr_commit_encode,0"
          ".klp.sym.sunrpc.nfsd_debug,0"
          ".klp.sym.sunrpc.svc_reserve,0"
          ".klp.sym.sunrpc.svc_xprt_put,0"
          ".klp.sym.sunrpc.xdr_encode_opaque_fixed,0"
          ".klp.sym.sunrpc.xdr_reserve_space,0"
          ".klp.sym.sunrpc.xdr_restrict_buflen,0"
          ".klp.sym.vmlinux.__sched_setaffinity,0"
          ".klp.sym.vmlinux.fake_online_cpumask,0"
          ".klp.sym.vmlinux.find_task_by_vpid,0"
          ".klp.sym.vmlinux.init_cgroup_ns,0"
          ".klp.sym.vmlinux.sched_setaffinity.cold,1"
          ".klp.sym.vmlinux.security_task_setscheduler,0"
          ".klp.sym.vmlinux.set_fake_affinity_cpumask,0"
          ".klp.sym.vmlinux.uts_proc_notify,0"
          ".klp.sym.vmlinux.uts_sem,0"
        ];
        relocations = [
          ".klp.rela.nfsd..text"
          ".klp.rela.vmlinux..text"
        ];
        states = [ ];
      };
    };
    fixes = batchLib.discoverFixes ./fixes;
    patches = import ./series.nix;
    lineage = {
      predecessorBatch = null;
      functions = [ ];
      states = [ ];
    };
    runtime = {
      prevention = "intersect container CPU-affinity requests with the visible mask and reject undersized NFSv4 SEQUENCE replies before accepting a slot";
      removal = "disable and remove only after the reverse transition converges";
      recovery = "restores strict container affinity-mask rejection and does not repair previously corrupted NFS session or reply-cache state";
    };
  };

  qualification = import ./qualification;

  documentation = {
    page = "os/livepatches/6.12.48";
    anchor = "release-6-12-48-1";
  };
}
