// SPDX-License-Identifier: GPL-2.0
#pragma once
#include <linux/types.h>

enum { HOST, UNMAPPED, FIRST_ROOT, MAX_ROOTS = 1024, MAX_DEPTHS = 16, SLICES = 6, WINDOWS = 3, RECENT = 16 };

struct inventory {
  __u64 mutex;
  __u64 osctl;
  __u64 rounding_ns;
  __u64 duration_ns;
  __u64 live_min_ns;
  __u32 depths[MAX_DEPTHS];
};

struct owner {
  __u64 pid_tgid;
  __u64 started_ns;
  __u64 slot;
};

struct completion_slice {
  __u64 count;
  __u64 min_total_ns;
  __u64 first_start_ns;
  __u64 last_end_ns;
};

struct totals {
  __u64 count;
  __u64 zero_count;
  __u64 total_ns;
  __u64 min_total_ns;
  __u64 max_ns;
  __u64 max_end_ns;
  struct completion_slice slices[WINDOWS * SLICES];
};

struct anomaly {
  __u64 count;
  __u64 first_ns;
  __u64 last_ns;
};

struct completion {
  __u64 acquisition_id;
  __u64 slot;
  __u64 started_ns;
  __u64 ended_ns;
};

struct capture {
  __u64 paired_count;
  struct completion recent[RECENT];
  struct owner active;
  struct anomaly missing_start;
  struct anomaly owner_mismatch;
  struct anomaly invalid_timestamp;
  struct anomaly invalid_slot;
  struct anomaly overwritten;
  struct totals rows[FIRST_ROOT + MAX_ROOTS];
};
