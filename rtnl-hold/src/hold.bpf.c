// SPDX-License-Identifier: GPL-2.0
#include <linux/bpf.h>
#include <bpf/bpf_helpers.h>
#include <bpf/bpf_tracing.h>
#include "hold.h"

char LICENSE[] SEC("license") = "GPL";

struct {
  __uint(type, BPF_MAP_TYPE_HASH);
  __uint(max_entries, MAX_ROOTS);
  __type(key, __u64);
  __type(value, __u32);
} roots SEC(".maps");

const volatile struct inventory inventory = {};
volatile __u64 deadline;
__u64 writers;
struct capture result;

static __always_inline __u32 current_slot(void)
{
  if (bpf_get_current_ancestor_cgroup_id(1) != inventory.osctl)
    return HOST;

  for (int i = 0; i < MAX_DEPTHS; i++) {
    __u32 depth = inventory.depths[i];
    if (!depth)
      break;
    __u64 id = bpf_get_current_ancestor_cgroup_id(depth);
    __u32 *slot = bpf_map_lookup_elem(&roots, &id);
    if (slot)
      return *slot;
  }
  return UNMAPPED;
}

// All writers run inside the same global mutex, even across CPU migration.
static __always_inline void acquired(__u64 now)
{
  if (result.active.started_ns)
    result.overwritten++;
  result.active = (struct owner){
    .pid_tgid = bpf_get_current_pid_tgid(),
    .started_ns = now,
    .slot = current_slot(),
  };
}

static __always_inline void released(__u64 now)
{
  struct owner held = result.active;
  result.active.started_ns = 0;
  // A caller already blocked inside mutex_lock at attachment also misses
  // the fexit probe, even if it acquires RTNL during this window.
  if (!held.started_ns) {
    result.unmatched.missing_start++;
    return;
  }
  if (now < held.started_ns) {
    result.unmatched.invalid_timestamp++;
    return;
  }
  if (held.pid_tgid != bpf_get_current_pid_tgid()) {
    result.unmatched.owner_mismatch++;
    return;
  }
  if (held.slot >= FIRST_ROOT + MAX_ROOTS) {
    result.unmatched.invalid_slot++;
    return;
  }
  struct totals *row = &result.rows[held.slot];
  __u64 elapsed = now - held.started_ns;
  row->count++;
  if (!elapsed)
    row->zero_count++;
  row->total_ns += elapsed;
  // vpsAdminOS rounds timestamps down in non-initial user namespaces.
  // A short hold straddling a tick can appear to take a whole quantum.
  __u64 rounding = inventory.rounding_ns;
  if (elapsed > rounding)
    row->min_total_ns += elapsed - rounding;
  if (elapsed > row->max_ns)
    row->max_ns = elapsed;
}

// The compiler can inline rtnl_lock() in rtnl_dumpit and rtnetlink_rcv_msg.
// Filter at the actual mutex boundary, before any helper or shared write.
static __always_inline int observe(void *lock, int entering)
{
  if ((__u64)lock != inventory.mutex)
    return 0;

  // Detaching links need not wait for a preempted probe to finish. Publish
  // entry before reading the deadline so userspace can drain existing writers.
  __sync_fetch_and_add(&writers, 1);
  __u64 end = deadline;
  __u64 now = bpf_ktime_get_ns();
  if (now < end) {
    if (entering)
      acquired(now);
    else
      released(now);
  }
  __sync_fetch_and_sub(&writers, 1);
  return 0;
}

SEC("fexit/mutex_lock")
int BPF_PROG(locked, void *lock)
{
  return observe(lock, 1);
}

SEC("fexit/mutex_lock_killable")
int BPF_PROG(killable, void *lock, int ret)
{
  return ret == 0 ? observe(lock, 1) : 0;
}

SEC("fexit/mutex_trylock")
int BPF_PROG(tried, void *lock, int ret)
{
  return ret ? observe(lock, 1) : 0;
}

SEC("fentry/mutex_unlock")
int BPF_PROG(releasing, void *lock)
{
  return observe(lock, 0);
}
