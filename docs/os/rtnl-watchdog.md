# RTNL responsiveness watchdog

`rtnl-watchdog` measures responsiveness of a small request through the
global RTNL path. It runs independently of oomd and does not identify a lock
holder, select containers or take container actions. See the
[oomd reference](oomd.md) for the optional consumer policy and guarded actions.

The service is disabled by default. Enable its standalone diagnostics with:

```nix
{
  services.rtnl-watchdog.enable = true;
}
```

The root-owned service uses one observer, one persistent private probe helper
and one bounded output worker. The helper performs a non-dump `RTM_GETLINK`
request with no interface selector or attributes. On the supported kernel this
path takes global RTNL and returns the deliberately expected `EINVAL` before
device lookup and response filling. Only a kernel response matching the
request sequence, type and expected error is a valid completion. A successful
send alone is insufficient.

Both binaries are written in Rust, with Linux syscall bindings isolated in a
small module. Before starting worker threads, the observer marks descriptors
3 and above close-on-exec. Startup fails if it cannot establish that policy.
Rust ownership does not guarantee progress in a kernel call.

The private helper receives duplex IPC on stdin (FD 0) and the inherited
lifetime lock on stdout (FD 1). It never writes or logs to stdout; stderr goes
to `/dev/null`. Closing a local descriptor, receiving EOF or losing the
observer does not cancel a pending request.

The helper must share the host init network namespace and cannot switch
namespaces. The module runs in the ordinary host service context; standalone
use also requires that context. Generic socket, acknowledgement, scheduling
and unlock work are included in the duration. This measures request
responsiveness rather than exact mutex sleep time. Kernel support must be
verified with the selected kernel; an unexpected response is an error. The
expected error alone does not prove global-lock coverage on an unexamined
kernel version.

## Settings

All options below are under `services.rtnl-watchdog.settings`:

| Option | Default | Supported range |
| --- | --- | --- |
| `intervalMs` | 1000 | 100 to 60000 ms |
| `thresholdMs` | 1000 | 100 to 60000 ms; at least `tickMs` |
| `latencyThresholdMs` | 1000 | 1 to 60000 ms; cutoff for the consumer's slow-response summary |
| `tickMs` | 250 | 50 to 1000 ms |
| `errorBackoffMs` | 5000 | 100 to 3600000 ms |
| `metricsFile` | `/run/metrics/rtnl-watchdog.prom` | Absolute file path |

The observer admits no backlog or overlapping request. The next probe waits
at least `intervalMs` after completion; completed errors wait the larger of
that interval and `errorBackoffMs`. While an announced request remains pending,
its age crossing `thresholdMs` produces distress. The first probe can become
distressed before any successful response. A missing start acknowledgement
remains unknown, regardless of dispatch age. A matched valid completion clears
the current distress immediately and retains its full duration.

The CLI mirrors these settings with `--interval-ms`, `--threshold-ms`,
`--latency-threshold-ms`, `--tick-ms`, `--error-backoff-ms` and `--metrics-file`.
Standalone fixtures can also set `--state-file` and `--lock-file`; the module
fixes those paths below.
Paths must be absolute and normalized, with distinct state, metrics and lock
files in trusted root-owned directories. `--help` and `--version` do not probe.
`services.rtnl-watchdog.package` selects a package containing the observer and its
private helper; the helper is resolved from that package, never from PATH or a
configurable backend.

## State and freshness

The authoritative consumer file is `/run/rtnl-watchdog.json`, atomically
replaced with root ownership and mode `0600`, limited to 4096 bytes. Schema 1
fields are `schema`, `boot_id`, `epoch`, `sequence`, `observed_monotonic_ns`,
`probe_sequence`, `state`, `dispatch_monotonic_ns`, `started_monotonic_ns`,
`completed_monotonic_ns`, `last_duration_ns`, `expected_errno` and `error_code`.
Unset timestamps/durations are null. Historical last valid duration remains
available while a subsequent request is pending. `expected_errno` is 22.
`error_code` is 0 for none, 1 for namespace, 2 for socket, 3 for send, 4 for
receive, 5 for reply, 6 for IPC and 7 for helper failure. Status logs include
observer/helper PIDs, epoch and reason.

States are `starting`, `pending`, `distressed`, `healthy` and `error`.
`distressed` requires a received start acknowledgement and an overdue pending
request; the acknowledgement does not prove the syscall has reached RTNL.
`healthy` requires the matched expected response. Namespace/protocol/helper
errors remain unknown. Consumers validate root ownership/mode, framing,
boot/epoch/ordered sequence and monotonic freshness. Oomd requires two ordered
fresh frames to bind a new epoch and expires evidence after one second. Old,
future or missing state cannot authorize its watchdog override.

Schema 1 also contains an additive `latency_run` object for sustained-latency
consumers. Its `version` is 1. The fixed-size fields are `cutoff_ns`,
`interval_ns`, `tick_ns`, `coverage_started_ns`, `valid`, `first_probe`,
`last_probe`, `first_started_ns`, `last_completed_ns` and `slow_count`.
An empty run has null probe identities and timestamps and a zero count.
`valid` describes continuous observer coverage, including normal scheduling
gaps; it starts false.

Every matched completion updates this summary before output coalescing. A
successful response strictly above `latencyThresholdMs` starts or extends the
consecutive slow run. A response at or below the cutoff clears it, even when
no consumer reads the intervening frame. The span ends at the latest slow
completion and cannot grow from a retained duration or a pending probe alone.
This cutoff is independent of `thresholdMs` and changes no histogram or
overdue-counter semantics.

Errors, helper changes and observer discontinuities clear the summary.
Before processing queued IPC, the observer resets coverage after a loop gap
over one second, a dispatch more than one second past its scheduled deadline,
or a missing start acknowledgement past its one-second grace. A completion
whose start predates the new coverage boundary cannot seed a slow run.
An already announced pending probe can regain coverage after queued messages
are processed, but its consumer age starts at the later of its original start
and the new coverage boundary. This does not cancel or replace the helper.

Oomd validates the summary version, configured cutoff, supported cadence and
freshness. Its control path requires `intervalMs <= 1000` and `tickMs <= 250`.
A missing or mismatched summary disables RTNL activation while independently
valid load protection remains available. Older consumers ignore the added
fields. See the [oomd reference](oomd.md) for activation durations and rollout
compatibility.

## Ordered probe evidence

The watchdog records dispatch, start and completion for every probe. It
keeps the events in order even when the output worker combines state
updates. Healthy probes normally share one JSON line. The watchdog still
updates the state file and Prometheus metrics at the configured cadence.

A `probe_evidence_batch` line holds up to 20 consecutive healthy probes
from one helper and one continuous period of coverage. The watchdog queues
the batch for writing when it fills or at the first event or state update
at least 20 seconds after the first dispatch. It also flushes the batch
before reporting distress, a slow response, an error, a change in coverage
or helper state, and on graceful shutdown. These events and any interrupted
probe use individual `probe_evidence` lines. A stalled probe can therefore
appear in the log while the helper is still waiting for a response.

Use the monotonic timestamps in the JSON to compare probes with lock holds.
The syslog timestamp reflects when the batch reached the logger. In
`evidence_schema` 1, each row of `times_ns` contains five integers in order.

1. The observer dispatched the request.
2. The helper started the probe.
3. The observer received the start acknowledgement.
4. The helper completed the probe.
5. The observer received the completion.

Subtract the second timestamp from the fourth for the response duration.
The helper can finish before the observer reads its start acknowledgement.
For row `i` counting from zero, the probe number is `first_probe + i`.
The dispatch event sequence is `first_event_sequence + 3 * i`. The start
and completion use the next two numbers. The batch shares the boot ID,
process and helper epochs, PIDs and coverage start across all rows.
[The attribution tool](oomd.md#compare-holders-during-slow-requests)
reads both formats. Keep fast probes when extracting a time range. A fast
response ends a run of slow probes, which a latency histogram alone cannot
show.

The state file also has an additive `log_evidence` object with `version: 1` and
`state` equal to `ready`, `backpressured` or `draining`. It reports support and
pipeline state only. `ready` does not prove that a record was written, retained
or received centrally. Missing, unsupported or malformed markers leave ordered
log support unverified. The existing latency summary alone does not establish
support. Oomd reports this diagnostic independently of RTNL policy enable;
marker absence does not invalidate otherwise valid existing control evidence.
Older consumers ignore the added object.

The evidence FIFO holds at most 256 records and 1 MiB of payload, including
writer-owned records and reservations. It reserves four records before admitting
a probe and keeps eight lifecycle records available. When capacity is
unavailable, the observer pauses new probe admission and invalidates control
coverage. It continues handling an already-announced probe through reserved
capacity; logging pressure never cancels or replaces the helper. Pause and
resume records delimit a gap. Recovery starts new coverage and cannot grant
retroactive sustained-latency credit.

The existing output worker retains the FIFO head and its partial-write offset
on blocked or failed stdout writes. Nonblocking retries leave it available for
current state/metrics output. Application records are at most 3072 bytes. A
complete local write releases evidence capacity; it does not establish disk
durability or remote receipt. Graceful shutdown stops admissions and drains
accepted evidence. A blocked sink can keep shutdown pending; forced termination
or a crash can lose in-memory records.

The service logs to `/var/log/rtnl-watchdog` and forwards to `127.0.0.1:514` over
UDP. Its inherited runit defaults rotate at 1000000 bytes and keep ten old files
plus the current file, without age-driven rotation. This gives roughly 10 MB
of rotated logs, not a fixed retention period. At the default interval,
a healthy node usually writes one batch about every 20 seconds. Frequent
stalls and lifecycle events increase the log volume. Buffered events count
against the FIFO limits until the watchdog packs them into a single record.
A crash can lose buffered events. Losing a batch in transit can leave a
gap of up to 20 probes. Disk failure, rotation and UDP loss can cause
further gaps. The service has no durable spool or central acknowledgement.

Compare alternate RTNL latency/sustain thresholds only where the retained stream
has complete sequence and coverage. Missing records, pauses and observer gaps
leave that interval unknown. See [oomd decision evidence](oomd.md#continuous-decision-evidence)
for the independently sampled host signals and candidate VPSes.

## Prometheus output

Use the existing node-exporter textfile collector for the configured directory.
The watchdog opens no HTTP listener. Metrics use `rtnl_watchdog_`:
`available`, `distress`, `pending_age_seconds`, `last_probe_duration_seconds`,
`last_success_timestamp_seconds`, `snapshot_timestamp_seconds`, `errors_total`
and `output_errors_total`. Unknown distress is omitted; last duration/success
are omitted until a valid completion. Check freshness and availability before
interpreting them.

`output_errors_total` counts failures to render or write state, metrics or
status output, including output rejected by a size limit. Replacing an older
queued state/metrics snapshot with the newest one does not increment it.
The counter resets when the observer restarts. Alert on new failures and stale
`snapshot_timestamp_seconds` values rather than a positive lifetime total:
a past error can remain visible after publication has recovered. A failed
metrics write can only be reported through a later successful publication.

Older implementations also count queued-output replacements as output errors.
During a mixed-version rollout, interpret this counter per node with that
difference in mind.

`response_duration_seconds` is a histogram of valid completed responses. Its
fixed bucket limits are 0.001, 0.01, 0.1, 0.25, 0.5, 0.75, 1, 2, 3, 4, 5,
6, 7, 8, 9, 10, 15, 20, 25, 30, 40, 50, 60, 90, 120, 300, 600 and +Inf
seconds, with count and sum series. Buckets are cumulative: each `le` bucket
counts responses less than or equal to its limit. It records only
matched expected-EINVAL completions. `overdue_probes_total` counts each announced
probe once at an observed pending threshold crossing or a late completion,
including timed errors; missing-start dispatches are excluded. These aggregates
retain short stalls between scrapes even when the last-duration gauge is later
overwritten. They persist across helper recreation and reset with the observer
process, as ordinary Prometheus process counters do. A restart before a scrape
can lose measurements not yet collected. Only histogram `le` labels
are used; detailed bounded error reasons belong in logs.

When aggregating histograms across nodes, use matching bucket boundaries.
During a rollout with different bucket sets, query each node separately or
restrict aggregation to the boundaries shared by all selected nodes.

State/metric output uses a fixed latest-frame handoff. Coalesced frames retain
observer-owned histogram/counters; ordered probe evidence uses the separate FIFO
described above. A blocked filesystem writer can leave both files stale and
prevent the same worker draining evidence. Once evidence capacity fills, new
probes pause while outstanding helper work remains accounted for. No unlimited
worker pool replaces the writer. Host scheduler or memory stalls can also delay
observation. There is no guaranteed alarm deadline during a global stall.

## Stop and recovery

An exclusive lock at `/run/rtnl-watchdog.lock` is inherited by the helper
across exec. The module uses runit's process-only stop mode. If the observer
dies while a helper is blocked, that helper retains the lock and a replacement
observer fails visibly instead of launching another probe. The lock file is
never unlinked or recreated as a deadline or shutdown mechanism.

Normal shutdown stops admissions and closes IPC; the helper exits after its
outstanding call returns and detects the closed connection. No cancellation is
claimed. After a known reaped helper failure, recreation waits the error backoff
and starts a new epoch. A child with uncertain effects is never replaced.
Clean observer shutdown removes only its own state/metrics after the writer
exits. A crash or stalled writer can leave stale output; consumers must enforce
freshness. Do not delete the lifetime lock or force a second probe during
recovery. Disabling the service changes no persistent schema or container
lifecycle, and oomd consumer policy remains separately controlled.

## Find which containers hold RTNL

Run the separate `rtnl-hold` tool on the host or configure
[automatic capture in oomd](oomd.md#capture-rtnl-holds-automatically). A container with many blocked tasks may simply be waiting for
another task to release RTNL.

Build the tool with `nix build .#rtnl-hold` or include `pkgs.rtnl-hold` in
`environment.systemPackages`. Run it as root in the host cgroup namespace.
For a ten-second capture, run the following command from the build directory.

```sh
./result/bin/rtnl-hold 10
```

Choose a window of 1 to 300 seconds. The command attaches eBPF probes,
stops counting at the kernel deadline and writes one JSON line before
detaching. The report is complete as soon as the line ends, even if the
kernel takes time to release the probes. Discard any partial line if the
command stops early. Installing the tool starts no service and leaves
the watchdog and oomd settings unchanged.

For [live observations in oomd](oomd.md#see-an-open-acquisition-during-capture),
the supervisor can pass a connected Unix datagram socket in
`RTNL_HOLD_FD` and a sampling interval of `250` or `500` in
`RTNL_HOLD_INTERVAL_MS`. The collector sends a version 1 JSON datagram
of at most 2,048 bytes per tick on this separate socket. It reads the
open acquisition, pairing counters and recent matched releases under
the same sequence check. A ring holds the last 16 releases of at least
50 ms after clock correction. If the records exceed the datagram limit,
the newest entries take priority. The collector skips missed ticks
and drops a message if the socket would block.

By default the duration is fixed. With `RTNL_HOLD_PERIODS` set to 2 or 3,
the supervisor can request another equal period by sending the current
`deadline_ns` back as an unsigned 64-bit big-endian datagram. The
collector must receive the request before that deadline. The maximum
total must fit within 300 seconds. A renewal preserves open acquisitions
and the final report divides the actual duration into six equal slices.
The ordinary command needs no environment variables. Its stdout still
contains one final JSON line.

Check `active` first. If the collector saw an acquisition without a release
at the end of the window, this object gives the task's host PID and TID,
owner and observed age in nanoseconds. The task may have released RTNL
since then, or the collector may have missed its release.
A hold that began before capture is invisible, even if it lasted the entire
window. Repeat the capture if the watchdog still reports delays.

Each row in `completed` gives the number of completed holds (`count`), their
combined duration (`total_ns`) and the longest hold (`max_ns`). The totals
exclude the open hold. Times use the host's monotonic clock.

Check `rounding_ns` before comparing containers. vpsAdminOS rounds BPF
timestamps down for tasks in container user namespaces, by default to
5 ms. A brief hold can therefore measure zero or a full 5 ms if it crosses
a clock tick. `zero_count` counts holds that measured zero. Rounding also
affects the age of an open hold and events near the capture boundary.

For long stalls, compare `min_total_ns` with the window length
(`end_ns - start_ns`). This conservative estimate subtracts one clock
tick from every observed hold, down to a minimum of zero, even for host
tasks. It can miss a series of short holds. Use `count` to identify
frequent acquisitions and avoid ranking short holds by `total_ns` alone.
The command reads `kernel.sysctl_unprivileged_bpf_time_adjust_nsec`
without changing it. It rejects the sample if the setting differs at
the end of capture.

- `container` identifies the pool, container ID and base cgroup ID at acquisition.
  The tool takes one inventory of the standard osctl hierarchy before capture.
  It stops at each `ct.*` root and includes its descendants in the same row.
  `roots` gives the inventory size. The limit is 1024 roots across 16 distinct
  cgroup depths.
- `host` covers tasks outside the osctl hierarchy, including kernel workers
  that may be acting on behalf of a container.
- `unmapped` covers tasks under osctl without a matching root in the inventory,
  including containers created during capture.

The inventory stays fixed for the capture. A stopped container keeps
its recorded totals. If a restart recreates its base cgroup, the new
root has a different ID. Its holds count as `unmapped` until the next
capture, even when the pool and container name stay the same. If the
base cgroup survives, holds from both runs share a row. Moving a task
while it holds RTNL leaves that hold with the owner at acquisition.

`unmatched` counts releases the collector could not pair with an acquisition.
These releases contribute no hold time. The counters in `unmatched_reasons`
add up to `unmatched`.

- `missing_start` means the collector had no acquisition on record. This
  can happen for the current holder and every caller already waiting when
  the probes attach. The kernel sets up the return probe when a caller
  enters the mutex function, so it can miss an acquisition even after
  capture starts. The counter alone cannot confirm why a start is missing.
- `owner_mismatch` means a different task released the lock.
- `invalid_timestamp` means the release timestamp preceded the acquisition.
- `invalid_slot` means the recorded owner index was out of bounds.

`overwritten` counts acquisitions that replaced a recorded holder before
the collector saw its release. Check this counter separately. Even a single
missed hold can account for much of the delay.

### Locate holds and gaps within a capture

Offsets are signed nanoseconds relative to `start_ns`. A rounded timestamp
near attachment can have a negative offset.

- `max_offsets_ns` gives the start and end of the first longest completed
  hold in each row.
- `slices` divides the capture into six equal intervals. Each entry contains
  `[count, min_total_ns, first_start_offset, last_end_offset]`. A hold
  counts once in the interval where it ended, even if it started earlier.
  The offsets span the holds that contributed positive conservative time
  to that entry. Both are `null` if none did. Gaps within the span may
  include other holders or idle time.
- `error_offsets_ns` gives the first and last occurrence of each nonzero
  pairing error, including `overwritten`. An early cluster of missing starts
  can reflect callers already waiting when the collector attached. Later
  gaps deserve separate investigation. Clock rounding can reverse the
  apparent order of closely spaced events.

`recursion_misses` reports how often the kernel skipped each BPF program
between reads before arming and after disarming. A delayed collector
can include skips well past the end of the capture. The keys `locked`,
`killable`, `tried` and `releasing` correspond to the four mutex probes.
An unavailable counter is `null`. If a task preempts another task running
the same probe on the same CPU, the kernel can skip the probe before it
checks the mutex address. These counts include unrelated mutexes.

If the collector misses a release and the next acquisition by the same
thread, it can count the idle time between the two holds. The pair can
look valid even in an `observed` report. The clock correction in
`min_total_ns` cannot remove this error.

### Collector requirements

The tool requires a vpsAdminOS x86-64 kernel with the clock setting above,
BTF, tracing support and access to the
`rtnl_mutex` symbol in `/proc/kallsyms`. It reads the cgroup v2 hierarchy
on both [unified and hybrid hosts](cgroups.md). Pure cgroup v1 hosts lack
this hierarchy. The command fails if it cannot attach all four probes.
After disabling updates, it waits up to one second for a probe still
writing to finish. If an update remains in progress, it discards the
sample. A process alarm limits the collector to the capture duration
plus 60 seconds from attachment. Kernel waits can delay exit.

The kernel can inline the RTNL wrappers in netlink handlers. To include
these calls, the probes match the global mutex address at successful return
from `mutex_lock`, `mutex_lock_killable` or `mutex_trylock` and at entry to
`mutex_unlock`. This approximates the time between acquisition and release.
Paths that bypass these functions can escape observation.

Keep captures short. While attached, the probes also run a pointer check
on unrelated calls to these mutex functions across the host. Matching calls
do additional work under RTNL that depends on the number of distinct
container depths. There is no process scan. Elapsed time includes preemption
and waits inside the critical section.
Check for host scheduling delays and secondary stalls before drawing
conclusions about a container. A long hold alone is insufficient grounds
to freeze or restart it.
