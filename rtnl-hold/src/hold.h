// SPDX-License-Identifier: GPL-2.0
#pragma once
#include <linux/types.h>

enum { HOST, UNMAPPED, FIRST_ROOT, MAX_ROOTS = 1024, MAX_DEPTHS = 16 };

struct inventory {
  __u64 mutex;
  __u64 osctl;
  __u64 rounding_ns;
  __u32 depths[MAX_DEPTHS];
};

struct owner {
  __u64 pid_tgid;
  __u64 started_ns;
  __u32 slot;
};

struct totals {
  __u64 count;
  __u64 zero_count;
  __u64 total_ns;
  __u64 min_total_ns;
  __u64 max_ns;
};

struct unmatched_reasons {
  __u64 missing_start;
  __u64 owner_mismatch;
  __u64 invalid_timestamp;
  __u64 invalid_slot;
};

struct capture {
  struct owner active;
  struct unmatched_reasons unmatched;
  __u64 overwritten;
  struct totals rows[FIRST_ROOT + MAX_ROOTS];
};
