{ batchLib }:
{
  batch = {
    release = "6.12.113.12";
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
            symbol = "load_msg";
            sympos = 0;
          }
          {
            object = "vmlinux";
            symbol = "mqueue_evict_inode";
            sympos = 1;
          }
          {
            object = "vmlinux";
            symbol = "madvise_cold_or_pageout_pte_range";
            sympos = 1;
          }
        ];
        imports = [
          ".klp.sym.vmlinux.__SCK__cond_resched,0"
          ".klp.sym.vmlinux.__SCK__might_resched,0"
          ".klp.sym.vmlinux.__pmd_trans_huge_lock,0"
          ".klp.sym.vmlinux.__pte_offset_map_lock,0"
          ".klp.sym.vmlinux.dec_rlimit_ucounts,0"
          ".klp.sym.vmlinux.flush_tlb_batched_pending,0"
          ".klp.sym.vmlinux.folio_deactivate,0"
          ".klp.sym.vmlinux.folio_isolate_lru,0"
          ".klp.sym.vmlinux.folio_putback_lru,0"
          ".klp.sym.vmlinux.free_msg,0"
          ".klp.sym.vmlinux.huge_zero_pfn,0"
          ".klp.sym.vmlinux.mq_lock,0"
          ".klp.sym.vmlinux.pmdp_test_and_clear_young,0"
          ".klp.sym.vmlinux.ptep_test_and_clear_young,0"
          ".klp.sym.vmlinux.put_ipc_ns,0"
          ".klp.sym.vmlinux.put_ucounts,0"
          ".klp.sym.vmlinux.reclaim_pages,0"
          ".klp.sym.vmlinux.remove_notification,1"
          ".klp.sym.vmlinux.security_msg_msg_alloc,0"
          ".klp.sym.vmlinux.security_msg_msg_free,0"
          ".klp.sym.vmlinux.split_folio_to_list,0"
          ".klp.sym.vmlinux.uts_proc_notify,0"
          ".klp.sym.vmlinux.uts_sem,0"
          ".klp.sym.vmlinux.vm_normal_folio,0"
        ];
        relocations = [
          ".klp.rela.vmlinux..static_call_sites"
          ".klp.rela.vmlinux..text"
        ];
        states = [ ];
      };
    };
    fixes = batchLib.discoverFixes ./fixes;
    patches = import ./series.nix;
    lineage = {
      predecessorBatch = {
        release = "6.12.113.11";
        payloadRevision = 1;
      };
      functions = [ ];
      states = [ ];
    };
    runtime = {
      prevention = "account message-head allocations, release final queue notification resources and preserve huge-PMD accessed-bit semantics during cold advice";
      removal = "converge and remove only the active whole tip above its intact predecessor; native allocation provenance, references, locks and walkers remain valid without replay or resetting age bits";
      recovery = "does not repair earlier accounting, notification or memory-state damage or establish a native-fixed recovery target";
    };
  };
  qualification = import ./qualification;
  documentation = {
    page = "os/livepatches/6.12.113";
    anchor = "release-6-12-113-12";
  };
}
