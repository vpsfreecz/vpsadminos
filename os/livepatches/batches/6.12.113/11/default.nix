{ batchLib }:

{
  batch = {
    release = "6.12.113.11";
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
            symbol = "signalfd_poll";
            sympos = 1;
          }
          {
            object = "vmlinux";
            symbol = "signalfd_read_iter";
            sympos = 1;
          }
          {
            object = "vmlinux";
            symbol = "aio_poll_wake";
            sympos = 1;
          }
          {
            object = "vmlinux";
            symbol = "exit_aio";
            sympos = 0;
          }
          {
            object = "vmlinux";
            symbol = "do_cpu_nanosleep";
            sympos = 1;
          }
        ];
        imports = [
          ".klp.sym.vmlinux.aio_complete,1"
          ".klp.sym.vmlinux.aio_poll_put_work,1"
          ".klp.sym.vmlinux.kill_ioctx,1"
          ".klp.sym.vmlinux.kiocb_cachep,1"
          ".klp.sym.vmlinux.nanosleep_copyout,0"
          ".klp.sym.vmlinux.next_signal,0"
          ".klp.sym.vmlinux.posix_cpu_timer_create,1"
          ".klp.sym.vmlinux.posix_cpu_timer_del,1"
          ".klp.sym.vmlinux.posix_cpu_timer_set,1"
          ".klp.sym.vmlinux.posix_cpu_timer_wait_running,1"
          ".klp.sym.vmlinux.signalfd_copyinfo,1"
          ".klp.sym.vmlinux.uts_proc_notify,0"
          ".klp.sym.vmlinux.uts_sem,0"
          ".klp.sym.vmlinux.zero_it.0,1"
        ];
        relocations = [ ".klp.rela.vmlinux..text" ];
        states = [ ];
      };
    };
    fixes = batchLib.discoverFixes ./fixes;
    patches = import ./series.nix;
    lineage = {
      predecessorBatch = {
        release = "6.12.113.10";
        payloadRevision = 1;
      };
      functions = [ ];
      states = [ ];
    };
    runtime = {
      prevention = "keep immutable signal delivery outside signalfd reads, defer AIO poll final release, finish exit completions and clean up CPU-time sleep timers";
      removal = "converge and remove only the active whole tip above its intact predecessor; old frames finish their native protocol without resetting signals, requests or timers";
      recovery = "does not repair earlier signal, AIO or timer damage or replay completed operations; preserve uncertain state and follow the approved recovery procedure";
    };
  };
  qualification = import ./qualification;
  documentation = {
    page = "os/livepatches/6.12.113";
    anchor = "release-6-12-113-11";
  };
}
