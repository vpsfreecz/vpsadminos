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
__u64 capture_start;
__u64 sequence;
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
static __always_inline void record(volatile struct anomaly *event, __u64 now)
{
  if (!event->count++)
    event->first_ns = now;
  event->last_ns = now;
}

static __always_inline void acquired(__u64 now)
{
  if (result.active.started_ns)
    record(&result.overwritten, now);
  // Single aligned stores for the live reader, ordered by sequence.
  volatile struct owner *active = &result.active;
  active->pid_tgid = bpf_get_current_pid_tgid();
  active->started_ns = now;
  active->slot = current_slot();
}

static __always_inline void released(__u64 now)
{
  struct owner held = result.active;
  ((volatile struct owner *)&result.active)->started_ns = 0;
  // A caller already blocked inside mutex_lock at attachment also misses
  // the fexit probe, even if it acquires RTNL during this window.
  if (!held.started_ns) {
    record(&result.missing_start, now);
    return;
  }
  if (now < held.started_ns) {
    record(&result.invalid_timestamp, now);
    return;
  }
  if (held.pid_tgid != bpf_get_current_pid_tgid()) {
    record(&result.owner_mismatch, now);
    return;
  }
  if (held.slot >= FIRST_ROOT + MAX_ROOTS) {
    record(&result.invalid_slot, now);
    return;
  }
  struct totals *row = &result.rows[held.slot];
  __u64 elapsed = now - held.started_ns;
  row->count++;
  if (!elapsed)
    row->zero_count++;
  row->total_ns += elapsed;
  if (row->count == 1 || elapsed > row->max_ns) {
    row->max_ns = elapsed;
    row->max_end_ns = now;
  }
  // Count a crossing hold only on release. The first rounded timestamp
  // can precede the userspace start by up to one clock quantum.
  __u64 duration = inventory.duration_ns;
  __u64 start = capture_start;
  __u64 index = now > start ? (now - start) * SLICES / duration : 0;
  if (index >= WINDOWS * SLICES)
    return;
  struct completion_slice *slice = &row->slices[index];
  slice->count++;
  // vpsAdminOS rounds timestamps down in non-initial user namespaces.
  // A short hold straddling a tick can appear to take a whole quantum.
  __u64 rounding = inventory.rounding_ns;
  if (elapsed > rounding) {
    if (!slice->min_total_ns)
      slice->first_start_ns = held.started_ns;
    slice->last_end_ns = now;
    slice->min_total_ns += elapsed - rounding;
    row->min_total_ns += elapsed - rounding;

    // Only copy significant paired holds for the bounded live reader.
    // A matched release is the next probe after the acquisition. This
    // writer's odd sequence follows the even ID sampled while held.
    __u64 minimum = inventory.live_min_ns;
    if (minimum && elapsed - rounding >= minimum) {
      volatile struct capture *live = &result;
      __u64 n = live->paired_count;
      volatile struct completion *item = &live->recent[n % RECENT];
      item->acquisition_id = sequence - 1;
      item->slot = held.slot;
      item->started_ns = held.started_ns;
      item->ended_ns = now;
      live->paired_count = n + 1;
    }
  }
}

// The compiler can inline rtnl_lock() in rtnl_dumpit and rtnetlink_rcv_msg.
// Filter at the actual mutex boundary, before any helper or shared write.
static __always_inline int observe(void *lock, int entering)
{
  if ((__u64)lock != inventory.mutex)
    return 0;

  // Matching probes are serialized by RTNL. Odd means a writer, even
  // means stable. These full barriers also let disarm drain a preempted
  // writer that saw the old deadline, without detaching the links first.
  __sync_fetch_and_add(&sequence, 1);
  __u64 end = deadline;
  __u64 now = bpf_ktime_get_ns();
  // A preempted probe can straddle a renewal. Only recheck an armed
  // deadline, so a call from before attachment cannot enter the capture.
  if (end && now >= end)
    end = deadline;
  if (now < end) {
    if (entering)
      acquired(now);
    else
      released(now);
  }
  __sync_fetch_and_add(&sequence, 1);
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
