{ batchLib }:

{
  batch = {
    release = "6.12.48.3";
    kernelVersion = "6.12.48";
    payloadRevision = 1;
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
            symbol = "nfsd4_decode_nl4_server";
            sympos = 1;
          }
          {
            object = "nfsd";
            symbol = "nfsd4_decode_secinfo_no_name";
            sympos = 1;
          }
          {
            object = "nfsd";
            symbol = "nfsd4_encode_operation";
            sympos = 0;
          }
        ];
        imports = [
          ".klp.sym.nfsd.__SCT__tp_func_nfsd_compound_encode_err,0"
          ".klp.sym.nfsd.__tracepoint_nfsd_compound_encode_err,0"
          ".klp.sym.nfsd.nfsd4_check_resp_size,0"
          ".klp.sym.nfsd.nfsd4_enc_ops,1"
          ".klp.sym.nfsd.warn_on_nonidempotent_op,0"
          ".klp.sym.sunrpc.__xdr_commit_encode,0"
          ".klp.sym.sunrpc.read_bytes_from_xdr_buf,0"
          ".klp.sym.sunrpc.write_bytes_to_xdr_buf,0"
          ".klp.sym.sunrpc.xdr_inline_decode,0"
          ".klp.sym.sunrpc.xdr_reserve_space,0"
          ".klp.sym.sunrpc.xdr_truncate_encode,0"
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
      predecessorBatch = {
        release = "6.12.48.2";
        payloadRevision = 1;
      };
      functions = [ ];
      states = [ ];
    };
    runtime = {
      prevention = "bound NFSv4.0 replay copies and initialize SECINFO_NO_NAME cleanup state before decoding";
      removal = "disable and remove only the active tip after reverse convergence";
      recovery = "restores native replay and decoder behavior and does not repair earlier corruption";
    };
  };

  qualification = import ./qualification;

  documentation = {
    page = "os/livepatches/6.12.48";
    anchor = "release-6-12-48-3";
  };
}
