# OsGuard

OsGuard (`osguard`, formerly `osctl-oomd`) checks container memory, CPU and load
at a configurable interval, defaulting to five seconds. Either the host-load
gate or the optional RTNL gate
can activate the same restart policy. Candidates must use at least 95% of a
finite memory limit, use at least 90% of their CPU limit when one is set, and
fall within the top five load readings. These thresholds are configurable.
The synthetic host row participates in the ranking but cannot be targeted.

Restart evidence accumulates in qualified seconds, with a default budget of
90 seconds. Stop escalation has a separate 600-second budget and requires the
host-load gate. Changing the sampling interval does not change either budget.

## Names and retained interfaces

The rename to osguard does not change the protection policy or action order.
Use these names for the daemon and its configuration:

| Component | Name |
| --- | --- |
| Source directory, Ruby gem and executable | `osguard` |
| Ruby namespace | `OsGuard` |
| Nix options | `osguard.enable`, `osguard.settings` |
| Runit service | `osguard` |
| Service log | `/var/log/osguard/current` |

The former `osctl.oomd.enable` and `osctl.oomd.settings` options redirect to
the corresponding `osguard` options. Update configuration to use the canonical
names when switching the service.

The following interfaces keep their existing names so that vpsAdmin and other
consumers can continue to use them:

- Guarded commands: `osctl ct oomd-restart` and `osctl ct oomd-stop`.
- Daemon RPC commands: `ct_oomd_restart` and `ct_oomd_stop`.
- Action-success events: `osctl_oomd`, with the existing payload and retry
  semantics.
- Prometheus metric families: `osctl_oomd_*`, exported to
  `/run/metrics/osctl-oomd.prom`.
- Host-load history: `/run/osctl/oomd/host-load.yml`, in the existing version-2
  format.
- RTNL capture lock and cooldown state: `/run/osctl-oomd-rtnl-hold.lock`.

Do not rename or remove the history or helper lock during the switch. Follow
the [switch and rollback procedure](#switch-from-osctl-oomd) before starting
the renamed service.

## Configure sampling and the load gate

Settings are under `osguard.settings`:

| Setting | Effective default | Meaning |
| --- | --- | --- |
| `interval` | `5` | Seconds between container observations |
| `load_enable` | `true` | Enable activation by host load |
| `load_multiplier` | `2.0` | Compare current load1 with this multiple of its historical median |
| `restart_after_seconds` | `90` | Shared qualified-time budget for a restart |
| `stop_after_seconds` | `600` | Qualified-time budget for a load-gated stop |
| `restart_unknown_expiry_seconds` | `30` | Clear restart evidence after this long without usable target and gate evidence |

The load gate opens when current load1 is at least the configured multiple of
its historical median. This threshold is relative to load history, not CPU
count. Both activation gates can be disabled independently; with both disabled,
osguard takes no action.

Durations are positive integers. Restart expiry must exceed the sampling
interval plus `rtnl_watchdog.observation_max_age_seconds`, whose default is five
seconds. The default expiry supports five- or fifteen-second sampling. For
thirty-second sampling, set a larger expiry explicitly, for example forty
seconds. Invalid combinations are rejected; no time budget scales silently.

The CLI provides `--interval`, `--load-enable true|false`, `--load-multiplier`,
`--restart-after-seconds`, `--stop-after-seconds` and
`--restart-unknown-expiry-seconds`.

## Capture RTNL holds automatically

Enable diagnostics to have osguard run [rtnl-hold](rtnl-watchdog.md#find-which-containers-hold-rtnl)
when local watchdog probes slow down. The following configuration keeps RTNL
activation of the restart policy disabled. The existing host-load policy
continues to operate.

```nix
{
  osguard = {
    enable = true;
    settings = {
      rtnl_watchdog.enable = false;
      rtnl_diagnostics.enable = true;
    };
  };
}
```

The module enables the watchdog service and supplies the absolute path to
the collector. Outside the module, set `rtnl_diagnostics.program` to the
absolute path of the matching `rtnl-hold` binary in the osguard config file.

OsGuard checks the local watchdog independently of Top, even during a stalled
container sweep. It starts a capture when either condition holds.

- Three consecutive valid responses each took **more than one second**.
  The cutoff is shared with `rtnl_watchdog.latency_threshold_ms`. A faster
  response or one exactly at the cutoff clears the streak.
- One probe has remained pending for **at least five seconds** since its
  acknowledged start or the beginning of continuous coverage, whichever
  came later. A dispatch without a start acknowledgement does not qualify.

These defaults apply under `osguard.settings.rtnl_diagnostics`.

| Setting | Default | Meaning |
| --- | --- | --- |
| `enable` | `false` | Run automatic captures |
| `consecutive_slow_probes` | `3` | Number of successive slow completions |
| `pending_seconds` | `5` | Minimum observed pending age |
| `capture_seconds` | `30` | Capture length, from 1 to 300 seconds |
| `live_interval_ms` | `250` | Sample the open acquisition every `250` or `500` ms during capture. Set to `null` for the final report alone. |
| `max_holders` | `null` | Log all containers with completed holds, or set a limit from 1 to 1024 per capture |
| `cooldown_seconds` | `300` | Minimum interval between attempts, including failures |

OsGuard uses the same freshness, epoch and coverage checks as the watchdog gate.
It skips triggers while a capture runs and during cooldown. It never queues
them or repeats a capture for the same pending probe. New qualifying probes
can trigger another capture after cooldown. The cooldown must exceed the
capture duration by more than five seconds. The boot-local lock at
`/run/osctl-oomd-rtnl-hold.lock` preserves the last attempt across osguard
restarts. Leave this file in place, even if an old child appears stuck.

The worker allows 30 seconds for startup. Once the collector confirms
attachment, it has the configured capture duration plus 30 seconds to
send its report. The extra time lets a busy host finish reporting without
extending the measurement. OsGuard queues the validated report immediately
and allows another 30 seconds for cleanup.

On timeout, the worker queues the timeout record before sending TERM
and, if necessary, KILL to the collector. A kernel wait can delay exit.
The inherited lock prevents another automatic capture while that child
still holds it.
To disable automatic capture, turn off `rtnl_diagnostics.enable`
and restart osguard. No capture result affects scores, action workers or
container notifications.

### Read the capture log

In `/var/log/osguard/current`, match `rtnl_capture_started` and
`rtnl_capture_result` by `capture_id`. OsGuard emits the start record once the
collector confirms attachment. Both records identify the trigger, boot,
watchdog epoch and probe number. Check `active` for an acquisition with
no recorded release at the end. When the collector supplies them, osguard
logs [timing and probe diagnostics](rtnl-watchdog.md#locate-holds-and-gaps-within-a-capture)
alongside the original counters. Missing fields mean the data is unavailable.
The result reports host and unmapped work separately. A `capture startup
timeout` means the worker received no attachment confirmation. A `capture
report timeout` means the collector attached but the worker received no
complete report in time. If the collector fails or times out after the
report, look for `rtnl_capture_cleanup_failed` with the same `capture_id`.
The original result remains valid.

The `holders` array lists containers by decreasing conservative hold time
(`min_total_ns`), with the higher acquisition count first on ties. Each
row identifies the pool, container and base cgroup. To log only the top
ten, set `osguard.settings.rtnl_diagnostics.max_holders = 10;`.
The limit applies only to completed container holds. `omitted` counts
containers excluded by the limit.

Only results with a `holders` array include `page`, `pages` and
`holder_count`. The result itself is page 1. If `pages` exceeds one, collect the
`rtnl_capture_holders` records with the same `capture_id` and append their
`holders` arrays in `page` order. Check that every page is present once and
the combined row count matches `holder_count`. A missing page leaves a
gap even when `result` says `observed`. Check `rounding_ns` and `zero_count`
before interpreting brief holds. The clock can round several short holds
to zero. See [how the collector maps containers](rtnl-watchdog.md#find-which-containers-hold-rtnl)
for the effect of starts and restarts during a capture.

The original holder and callers already waiting when tracing starts
can all release RTNL without a recorded acquisition. Check `unmatched`
and its [breakdown by reason](rtnl-watchdog.md#find-which-containers-hold-rtnl).
A later holder may have had nothing to do with the original delay. A long
hold can also include time spent waiting for other kernel work.

| `result` | Meaning |
| --- | --- |
| `observed` | The collector recorded at least one completed or open hold. Missing starts are the only pairing gaps allowed. |
| `empty` | The collector saw no lock activity. |
| `incomplete` | The collector saw only unmatched releases, overwrote a holder or reported a pairing error other than a missing start. |
| `failed` | OsGuard could not collect a valid report. |

If an older collector omits `unmatched_reasons`, any unmatched release
makes the result `incomplete`.

A failure before attachment has no start record. Lock contention,
cooldown after restart or shutdown can also produce a result of `busy`,
`suppressed` or `shutdown` without a start record. The logger has two
slots for diagnostics and room for one extra cleanup warning. A start
uses one slot and all pages of a result share one slot.
OsGuard queues the entire result together. If the
queue is full or a line exceeds 3072 bytes, it drops the batch and
reports the cumulative `diagnostic_drops` count on the next diagnostic record.
Missing records cannot establish that the node was healthy.

### See an open acquisition during capture

When automatic diagnostics are enabled, osguard logs up to four observations
per second during each capture by default. The first tick is scheduled for
250 ms after `start_ns`. A 30-second capture has 119 ticks before the cutoff.
Set `osguard.settings.rtnl_diagnostics.live_interval_ms` to `500` for
two observations per second or to `null` to keep only the final report.
The watchdog trigger, cooldown and final report keep their usual timing.

Match `rtnl_capture_sample` records to the start and result by
`process_epoch` and `capture_id`. Read `observation` first.

- `open` means the collector observed an acquisition and has yet to
  observe its release. The `active` object gives the owner, host PID and
  TID, `acquisition_id`, `started_ns` and `age_ns`. A container owner
  includes `pool`, `id` and `cgroup_id` at acquisition.
- `unobserved` means there is no recorded open acquisition. RTNL may
  still be held by a caller the probes missed.
- `unavailable` means the collector could not read a consistent owner.

Repeated observations with one acquisition ID describe the same recorded
hold. Never add their ages or count them as separate acquisitions.
A missed unlock can leave a stale owner. A long observation alone cannot
establish who caused a stall. Short holds between ticks still count in
the final report when the collector sees both ends.

`tick` counts scheduled intervals since `start_ns`. Compare
`scheduled_ns`, `sampled_ns` and `received_ns` on the host monotonic
clock to separate sampling delay from delivery delay. Check
[`rounding_ns` and ownership limits](rtnl-watchdog.md#find-which-containers-hold-rtnl).
`epoch` and `probe` identify the trigger. The optional `watchdog`
object describes the latest validated frame from the same epoch within
one second of receipt. It can describe a different probe.

Live observations are best effort. The final result's `live.status` is
`reported` with a supported collector, `unsupported` with an older one,
`unavailable` if the socket could not be opened, or `invalid` for
inconsistent progress counters. With `reported`, check the following
counts before interpreting gaps.

- The collector reports `sent`, `skipped` ticks and `dropped` sends.
- OsGuard counts `received` datagrams, `rejected` observations (including
  stale or malformed data) and `log_drops` when the evidence queue cannot
  accept a sample. Pending datagrams can be lost when the final report
  arrives. A local enqueue does not guarantee delivery to a remote logger.

### Compare holders during slow requests

Several containers can take turns holding RTNL. Others can acquire it
frequently while the queue drains. To compare them, collect the capture
pages and [ordered watchdog events](rtnl-watchdog.md#ordered-probe-evidence)
from one node. Include the start of the triggering probe and a completed
probe at or after the end of the capture. Keep watchdog events in order.
From the vpsAdminOS source tree, run the offline analysis with Python 3.

```sh
cat watchdog.log osguard.log | python3 tools/rtnl_attribution.py
```

The script accepts one JSON record per line, optionally preceded by a
log timestamp or syslog prefix. Use a bounded excerpt. It writes one JSON
object per capture. Include both `probe_evidence` and `probe_evidence_batch`
lines. Allow time for the last batch to reach the logger after the capture
ends. Use a reader that understands batches before updating the watchdog.
Older readers see gaps where they skip a batch.

Check `uncertainty` first. Missing or duplicate pages and omitted holders
prevent a comparison. Older captures without timing
data and gaps in watchdog coverage still allow a whole-window comparison.
The `diagnostic_drops` counter is cumulative. A previous drop need not
affect the current report.

Compare `window` with each entry in `slow_probes`. The latter covers only
the overlap between tracing and a request that took more than
`--slow-ms` (default 1000). A probe already pending at attachment can have
very little overlap. The original holder remains unknown. A null list
means the comparison was unavailable. An empty list means no slow
request overlapped the window.

`slow_runs` groups consecutive slow probes. Each run compares all holders
over the union of those requests within the capture. It excludes the gaps
between requests. A fast response ends the run. A coverage gap leaves
both comparisons unavailable. Compare a run with its individual probes
to see which holders took turns. One long hold can span several probes
and still provide just one observation.

For each [completion slice](rtnl-watchdog.md#locate-holds-and-gaps-within-a-capture),
the script excludes time that could fall outside the probe. It also checks
the longest hold directly and uses the larger estimate, counting that
hold only once. The result can miss short holds. Compare completion rates
in slices entirely inside slow requests (`slow`) with those outside
(`other`). The script reports `mixed` slices separately.

`contributors` lists all container cgroup IDs with at least `--min-ms`
(default 100) and `--min-share` (default 0.1) of the conservative time
measured in that comparison. These exploratory filters apply only to the
offline report. The denominator includes host and unmapped work and
excludes open holds. `group_share` gives the combined share. An empty
group can mean diffuse activity or insufficient evidence.

Check `timing_uncertain` when a slice also covers recovery. For example,
a container may hold RTNL during a slow request and then hold it longer
after the request ends. The report can locate the longest hold precisely
but may be unable to place the shorter one. Each row gives the lower
and upper bounds on overlap of recorded conservative time in
`min_total_ns` and `possible_ns`. A container appears in `timing_uncertain`
if only its upper bound meets both filters with other holders at their
lower bounds. It stays outside `contributors`. Never sum these upper
bounds. Several containers can compete for the same part of a slice.

Each row shows what remains after removing its longest recorded hold
from the window. For a slow request, only the overlap with that hold
is removed. `sensitive_to_one_hold` means a single hold as large as the
recorded maximum could change the conclusion. `retained` means the row
would still qualify. Look for repeated contributions on the same boot,
pool and cgroup across separate stalls. Neither classification proves
abuse or changes osguard actions.

## Enable the RTNL watchdog gate

The watchdog is a separate service. It can export Prometheus metrics without
activating osguard. See the [RTNL watchdog guide](rtnl-watchdog.md) for the probe,
metrics and lifetime-lock recovery rules.

To enable the additional RTNL activation gate:

```nix
{
  osguard = {
    enable = true;
    settings.rtnl_watchdog = {
      enable = true;
      latency_threshold_ms = 1000;
      sustain_seconds = 30;
      pending_seconds = 30;
    };
  };
}
```

`osguard.settings.rtnl_watchdog.enable` defaults to `false`. With osguard enabled,
this option also enables `services.rtnl-watchdog`. OsGuard uses JSON `ct top`
with network, ZFS, iostat and process collection disabled. A blocked
required read can still prevent a fresh sample. OsGuard reads the local watchdog
state; its reaction does not depend on a Prometheus scrape or network request.
The RTNL gate does not identify a responsible container. It uses the same
resource, ranking and current-run checks as load activation.

The gate opens on either of these conditions:

- Consecutive valid responses take strictly more than `latency_threshold_ms`,
  and their span from the first request's start to the latest completion is at
  least `sustain_seconds`. Only completed responses advance this span. Normal
  inter-probe scheduling gaps count while observer coverage remains continuous.
- The same announced probe remains pending for at least `pending_seconds` of
  continuous observer coverage. After an observer gap, it needs that much new
  coverage before it can activate the gate again.

A response at or below the cutoff clears the slow run, including a fast response
between osguard reads. Errors, helper changes and observation gaps also break the
proof. A retained last-duration value cannot establish sustained latency.
Missing or incompatible evidence disables RTNL activation with a diagnostic;
independently valid load protection continues.

The module matches the producer cutoff to the consumer setting. It requires
producer `intervalMs <= 1000` and `tickMs <= 250`; a conflicting cutoff or
unsupported cadence is rejected. Existing watchdog distress and overdue metrics
keep their separate `thresholdMs` setting.

Settings under `osguard.settings.rtnl_watchdog`:

| Setting | Default | Meaning |
| --- | --- | --- |
| `enable` | `false` | Enable the additional activation gate |
| `state_file` | `/run/rtnl-watchdog.json` | Root-owned schema 1 state file |
| `max_age_seconds` | `1` | Maximum watchdog frame age |
| `latency_threshold_ms` | `1000` | Strict cutoff for consecutive slow responses |
| `sustain_seconds` | `30` | Required completed slow-run span |
| `pending_seconds` | `30` | Required continuously observed pending age |
| `observation_max_age_seconds` | `5` | Maximum sweep duration and sample age at dispatch |
| `action_workers` | `2` | Physical action slots, restricted to one or two |

CLI forms are `--rtnl-enable true|false`, `--rtnl-latency-threshold-ms`,
`--rtnl-sustain-seconds` and `--rtnl-pending-seconds`.

## Eligibility samples from ct top

```sh
osctl -j ct top --rate 5 --no-netif --no-zfs --no-iostat --no-processes
```

Ordinary `ct top` defaults to a one-second interval. OsGuard supplies its configured
observation interval, normally five seconds. Top enables network and ZFS
collection by default. `--no-netif` skips interface inventory, events and
statistics. `--no-zfs` skips objset, ARC and iostat reads. Disabled collectors
provide no readings.

Top collects cgroup v1/v2 CPU and memory counters and limits, host
CPU/memory/load, and per-container load. It validates running inventory and init
PID/start identity around acquisition. Memory values are bytes; CPU usage keeps
Top's percentage-of-one-CPU convention and existing limit units. Unlimited
limits are null. The synthetic `[host]` row has a null pool and run identity and
participates in the full load ranking; it is never a container action target.

OsGuard reads one bounded JSON stream. Each record must have `top_schema: 2` at
the root and `collectors: {netif: false, zfs: false, iostat: false}`. This
changes the output format of `osctl -j ct top`. OsGuard rejects schema 1, wrapped
records, malformed records and unexpected collector settings. Ordinary
`ct top` still supports its own collector settings.

Each record identifies the acquisition by `epoch` and `sequence` and carries
verified container runs and individual CPU measurement windows. After a missed
or invalid record within a sampler run, osguard waits for a fresh compatible pair
before acting again.

`sample_started_monotonic_ns` and `sample_completed_monotonic_ns` enclose the
current acquisition and projection. `measurement_window_started_monotonic_ns`
is the preceding coherent same-run raw sweep's start;
`measurement_window_completed_monotonic_ns` is the current sweep's completion.
These host-monotonic timestamps enclose the CPU reads rather than timestamping
each counter read exactly. Serialization and redraw do not advance the sequence
or refresh the sample's age.

OsGuard checks current-sweep duration and age since completion separately. Each is
limited by `observation_max_age_seconds`, which defaults to five seconds. The
CPU envelope may span the observation interval, but must fit within that
interval plus the freshness limit: ten seconds with both defaults. Consecutive
complete frames must link their CPU window to the preceding sweep. A stretched or inconsistent window is rejected even
when its latest completion is recent.

Missing or inconsistent core input makes a snapshot incomplete. A failed sweep
discards its baseline. A coherent raw sweep without a compatible baseline seeds
the next delta and remains incomplete; counter resets and run changes also
require a fresh baseline. Setup takes an unpublished seed, so the first visible
complete frame can use that seed. Disabled optional collectors do not invalidate
coherent core data, and unavailable optional values are null.

With network and ZFS collection disabled, JSON Top allows one outstanding
container inventory request. If osctld is slow to answer, Top uses the last
list to find known containers and marks the inventory incomplete. It reads
their current counters and checks their init processes at both ends of each
sweep. It can discover new containers once osctld answers. A blocked local
counter read can still delay publication beyond the freshness limit.

The optional `inventory_observation` field describes this request pipeline.
Version 1 reports the current request as `pending` or `completed_unconsumed`,
the last consumed completion, and the last successful reply used as cached
inventory. Request IDs and monotonic start/completion times distinguish slow
RPCs from delays in consuming replies. Completion time comes from the worker;
the observation time may follow sample completion. These diagnostics do not
make cached inventory fresh or prove an atomic inventory snapshot. The wait
remains 250 ms, with at most one outstanding request.

## Qualified-time scoring

One restart score belongs to each verified container run. Its first usable
observation seeds the score without adding time. Linked fresh observations can
then add their covered monotonic elapsed time, capped at the configured
sampling interval. Both the activation gate and target eligibility must support
that interval. Watchdog heartbeats, repeated Top frames and missed samples add
no time, and a delayed collector cannot grant accumulated wall-clock backlog.

A decisive eligibility miss or confirmed gate inactivity subtracts covered time
at the same rate, with a floor of zero. Unknown input breaks the observation
link without granting credit or treating uncertainty as healthy decay. The next
usable observation seeds a new link. Without usable target and gate evidence for
`restart_unknown_expiry_seconds`, the restart score expires.

A fresh target sample alone does not refresh expiry when gate activation remains
unknown. Valid load activation remains usable when RTNL is unknown. When both
gates are known inactive, observations support bounded decay; a disabled gate
counts as inactive. RTNL activation with unknown load can support a restart but
cannot update the load-only stop score.

Switching between load and RTNL activation, or between probes, neither resets
nor accelerates the shared score. An interval without continuous gate proof is
omitted. Observer epoch changes invalidate RTNL proof but do not erase evidence
independently supported by load. From zero with load inactive, the default RTNL
gate first needs 30 seconds of qualifying latency or pending coverage, followed
by 90 qualified seconds of target evidence. Activation grants no retroactive
credit and does not guarantee an action at a wall-clock deadline.

Run replacement or disappearance, dispatch and terminal action completion clear
restart evidence. Dispatch always rechecks current eligibility, gate freshness
and run identity. Each new watchdog epoch needs two ordered fresh frames before
it can support activation.

Stop evidence remains separate. While the load gate is active, qualifying
observations add covered time and decisive misses subtract it. Inactive or
unknown load freezes the stop score. RTNL-only activation does not alter it.
The score survives a successful restart, clears after a successful stop, and
takes priority when both action budgets are met. Restart expiry does not apply
to stop history.

## Eligibility with partial samples

OsGuard ranks the verified containers it can see alongside the synthetic host row.
It leaves a container out of the ranking while its restart or stop is pending,
even if osctld still lists the container as running. Other containers can earn
qualified time and use a free worker throughout that time.

On a partial sample, each target needs fresh memory and limit readings and a
CPU measurement from two adjacent sweeps of the same run. If a load reading is
missing from the ranking, osguard scores a target only when that reading cannot
change whether it falls inside the configured top group.

When the ordinary host-load gate is open, partial observations update both
restart and stop scores. A stop takes priority when both thresholds are met.
RTNL activation alone can grant a restart. A stop always requires the
host-load gate.

Each fresh, accepted observation with a valid host load advances host-load
history, including partial samples with unrelated inventory or container errors.
Scoring, logged thresholds and action admission use the same median, with the
current reading included once. The logged `history_count` describes that
prospective history, not the number of readings already saved to disk.

OsGuard commits history only after reserving space for the sample evidence and
eventual score expiry. Stale, duplicate, malformed or rejected samples add
nothing, and missing intervals are not filled in. Accepting a host reading does
not grant time credit to an unlinked container observation.

Without retained history, the first partial reading is a temporary seed. A
second accepted reading in the same sampler epoch establishes the median and
commits both points once. A sampler restart discards an unpromoted seed; a
coherent full startup can establish history directly. The history keeps its
existing sample cap, save cadence and version-2 YAML format.

## Guarded actions

One controller owns scores and action reservations. Two command slots allow
another eligible container to proceed while one action blocks. A busy slot does
not accumulate authorized commands. A subsequent fresh observation must pass
the host gate, eligibility, age and run checks again. Each container has at most
one action in flight. A successful restart retains its stop history. Completion
or rejection requires new raw evidence before another action.

`osctl ct oomd-restart` and `osctl ct oomd-stop` require both
`--expected-init-pid` and `--expected-init-start-time`. The latter uses raw
process start ticks. The daemon checks them under the container manipulation
lock before entering the existing force-kill lifecycle. A request that waits for
the lock checks the run after acquiring it. Ordinary stop and restart commands
are unchanged. Daemons without these guarded commands reject requests; there
is no fallback to an ordinary command.

After validation the daemon emits `OOMd expected run accepted pid=… start=…`.
OsGuard sends the same guarded daemon requests through the existing client API.
Only a definitive terminal daemon response establishes completion. EOF,
transport errors and protocol uncertainty leave the outcome unknown. Guard acceptance, payload EXIT and
command completion are separate events.

For a forced stop or restart, *osctld* can proceed directly to LXC once the
kernel confirms [NFS cancellation for the entire namespace tree](../containers/administration.md#nfs-during-container-shutdown).
Shared kernel or NFS locks can block both slots indefinitely. A deadline does
not free a slot or establish cancellation. An unknown command outcome keeps its
slot and reservation held and does not trigger automatic retries. Shutdown
stops new actions and waits for outstanding work.

## Continuous decision evidence

OsGuard writes structured JSON records to its service log at the configured sampling
interval, including when both gates are closed or disabled. Each accepted sample
has `sample_begin`, a host record, selected container records and `sample_end`.
The boundary records give expected and emitted line counts. The host record
reports an empty selection explicitly; absence of container records alone does
not establish that no VPS qualified.

Host records include acquisition times, observation age and completeness,
container counts, load, historical median and threshold, and the ratio to that
threshold. They also include policy settings and the watchdog's observed state,
pending/slow-run evidence, freshness and diagnostic status. Configured gate
enables and observed RTNL signals are separate fields. OsGuard reads watchdog
diagnostics even when RTNL activation is disabled; this does not enable actions.
A missing producer remains unknown.

Container selection happens before applying the host gates. Records cover
resource/rank qualifiers, containers with accumulated restart credit, score
changes and expiry. They retain raw CPU/memory readings and limits, rank and
run identity, eligibility, covered time, before/after scores and the reason an
action has not been admitted. Unchanged idle ineligible containers produce no
individual record, including with `verbose = true`. The verbose option remains
accepted; it does not restore an all-container sample dump. Unknown readings
and excluded population counts remain explicit. Qualifier, unknown and known
ineligible counts partition the current population; selected/excluded counts
describe which rows appear individually. An empty selection can still contain
unknown eligibility, so it does not establish that every VPS was ineligible.

Within a sampler epoch, osguard may emit an `unknown_targets` page every 30 seconds
of accepted sample time, starting with the first eligible sample. Each page
considers at most four currently unknown targets and fits within 2048 bytes.
Selection rotates through the current unknown population. Entries give exact
pool/container IDs, run verification, limit states and compact reasons for
uncertainty. At most two failing fields are summarized, alongside `errors_total`;
the page is not a complete error or resource dump and does not contain raw
quota values.

An entry that cannot fit carries `unrepresented: entry_exceeds_page_budget`,
the pool/ID byte lengths and a zero-based `row_reference` into that sample's
Top container array. The reference is valid only within that sample; the full
identity remains unavailable in this entry. The `unknown_diagnostic` fields in
`sample_begin` and `sample_end` report the observed unknown population,
considered/reported/unrepresentable counts, rotation wrap
and whether detail was emitted, not due or deferred. Optional pages use spare
batch capacity. Deferral leaves the rotation position and due time unchanged;
only an admitted batch advances them. Mandatory qualifier and score-change
records keep their existing selection. Churn or pressure can leave targets
unreported, so these pages do not certify complete inventory coverage.

The host's `inventory_observation` reports `available`, `missing`, `unsupported`
or `malformed`. If its detail cannot fit the host line, it moves to the optional
page or remains explicitly deferred in the sample boundaries. Older producers
may omit it; optional diagnostic defects do not reject otherwise valid control
data. The timing and unknown-target fields explain sampling limits without
changing eligibility or granting time credit.

Admission, dispatch, progress and outcomes use an action ID. Human-readable
messages accompany structured decision/action fields. Each emitter has its own
process epoch and ordered event sequence; sample and probe identities join
related records. Do not infer a global order between producer and osguard logs.
Application lines are at most 3072 bytes, below the service's 4000-character
forwarding boundary. Long records use numbered Base64 JSON fragments; action
progress uses numbered Base64 byte fragments. Byte lengths and part counts
permit reconstruction without truncating the payload. Missing fragments,
sequence gaps or an unfinished sample batch mean incomplete evidence.

These samples support comparing host-gate settings at the observed intervals.
The watchdog's [ordered probe evidence](rtnl-watchdog.md#ordered-probe-evidence)
supports comparing RTNL latency and sustain thresholds over complete covered
sequences. Neither stream proves exact counterfactual action timing. Omitted
ineligible VPSes cannot support evaluating different CPU/memory/rank thresholds.

### Backpressure and action results

The policy portion of the stdout queue holds at most 512 records and 2 MiB of payload, including
staged, writer-owned and reserved records. A sample batch is limited to 256
records and 1 MiB. OsGuard reserves capacity before committing its scores or
admitting actions. An oversized batch pauses processing instead of trimming
its container selection. Output retries retain the record and partial-write
offset; queue pressure does not deliberately discard accepted records.

When capacity is unavailable, osguard pauses new sample/scoring/action admission.
It continues reconciling already-received action outcomes, expiring restart
credit through reserved records and retaining unknown-action reservations.
Pause/resume records describe the omitted observation span. Sampler mailbox
coalescing also produces an explicit gap; raw acquisitions are not a lossless
archive. A gap breaks scoring linkage, and recovery requires fresh linked
observations before credit resumes. It never credits the missing interval.

Event broadcasting has a separate worker and space for two pending success
events, including delivery in progress. A blocked broadcast does not stop the
stdout drain. Failed delivery retries the same event ID; an uncertain earlier
delivery can cause duplicates. Receivers are not assumed to deduplicate, and
broadcast retries never execute a container action again.

Action progress can backpressure its individual reader when logging is blocked.
A terminal response behind unread progress then remains unobserved. This does
not cancel the daemon command or establish completion. Already-received
outcomes have reserved evidence capacity. Definitive completion releases the
physical slot, but new action admission still requires delivery capacity.
Unknown outcomes retain their slots and VPS reservations.

Shutdown stops admissions and drains accepted evidence, broadcasts and actions.
A blocked sink, blocked progress/broadcast or unknown action can keep shutdown
pending. No timeout discards records or implies that a command has completed.
The existing exporter reports evidence occupancy, pause state and failures,
notification failures and unknown actions. The legacy
`osctl_oomd_notification_drops` counter remains zero for this implementation;
it is not a guarantee against process or storage failure.

### Delivery and retention limits

Acceptance means a complete write to the local stdout sink. It does not mean
fsync, durable retention or central acknowledgment. The runit service keeps
local files under `/var/log/osguard` and forwards to `127.0.0.1:514` over UDP.
UDP loss cannot be recovered by a later TCP forwarding stage. Process crashes,
forced termination, disk failure and log rotation remain limits; no durable
spool is maintained. Missing logs cannot authorize an action or establish that
no action occurred.

Inherited runit defaults rotate at 1000000 bytes and retain ten old files plus
the current file. There is no age-driven rotation by default. This is roughly
10 MB of rotated logs per service, not a guaranteed time span. For an
unfragmented sample with Q selected containers every I seconds, ordinary sample
volume is approximately `(3 + Q) / I` records per second, plus optional diagnostic
pages and action/gap records. Fragmentation increases that count. The watchdog
has its own log and retention. Preserve the relevant intervals before rotation when investigating
incidents or comparing gate settings.

## Settings and metric migration

These rules apply to earlier policy releases. The osctl-oomd to osguard rename
does not change settings, metric families or their units.

Legacy `restart_hits` and `stop_hits` settings are accepted with a warning.
They convert to seconds by multiplying by an explicitly supplied interval, or
by the historical fifteen-second interval when none was supplied. For example,
`restart_hits = 4` without `interval` becomes a 60-second restart budget.
Sampling still defaults to five seconds. This preserves the nominal budget,
not the exact timing of the former first hit. Supplying both a legacy setting
and its corresponding seconds setting is an error.

The former `rtnl_watchdog.restart_hits` setting has no accelerated replacement.
When RTNL is disabled, an explicit legacy value produces a warning and is
ignored. When RTNL is enabled, remove that setting and configure the shared
seconds budget before starting osguard.

The exporter uses explicit seconds metrics:

| Former metric | Replacement |
| --- | --- |
| `osctl_oomd_restart_hits` | `osctl_oomd_restart_after_seconds` |
| `osctl_oomd_stop_hits` | `osctl_oomd_stop_after_seconds` |
| `osctl_oomd_container_restart_hits` | `osctl_oomd_container_restart_qualified_seconds` |
| `osctl_oomd_container_stop_hits` | `osctl_oomd_container_stop_qualified_seconds` |

Update dashboards and alerts when moving from hit-based to seconds-based
metrics. Those policy versions expose different metric families during a
rolling update; seconds are never exported under hit names. The daemon rename
does not require another metric migration.

## Compatibility and rollback

### Switch from osctl-oomd

Keep the previous OS generation and its configuration available for rollback.
Switch the daemon together with its matching Top, osctl and osctld components.

1. Stop the old `osctl-oomd` service through its supervisor and stop any other
   Top JSON readers. Prevent supervision from starting the old reader again
   during the switch.
2. Let accepted logs, broadcasts and actions drain. Verify terminal action
   results and reconcile any unknown outcomes. If an action remains blocked
   or its outcome is unknown, stop the switch and investigate. Replacing
   binaries, killing a reader or waiting for a deadline does not cancel a
   daemon command or establish completion.
3. Switch the matching binaries and configuration. Use `osguard.enable` and
   `osguard.settings` for the renamed service. Preserve the history and RTNL
   helper lock at the paths listed above, including a lock held by a surviving
   collector.
4. Confirm that the old reader and its supervision are stopped before starting
   `osguard`. Check the new service log at `/var/log/osguard/current` and the
   retained metric and event interfaces. Never run both readers together,
   including a dry-run reader.

To reverse the rename, stop `osguard` and prevent its supervisor from
restarting it. Drain or reconcile its accepted work under the same rules,
then restore the previous matching OS generation and configuration. Use the
old `osctl.oomd` option spelling for that generation and start `osctl-oomd`
only after the renamed reader is stopped. Keep the same history and helper
lock paths. Unknown outcomes block rollback just as they block the forward
switch.

### Other component compatibility

Use schema-2 Top and osguard from the same release, with an osctld that supports
the guarded commands. Do not connect an older reader that lacks schema-2 support
to schema-2 Top. An older daemon without the guarded commands rejects requests;
osguard does not retry them as ordinary actions. OsGuard and the watchdog remain
off unless enabled.

Stop osguard and the other Top JSON readers before switching binaries. Verify
that outstanding actions have finished and reconcile any unknown outcomes
before starting the new osguard. Replacing the sampler does not cancel a blocked
command.

Use `--dry-run` to check what osguard would restart or stop. In either gate mode,
it logs simulated decisions without sending action commands or broadcasting
action-success events. Sampling, scoring, metrics and host-load history still
run. Stop the ordinary reader first; dry-run is not a safe concurrent shadow.

To roll back, stop the readers again and drain or reconcile any outstanding
actions. Restore the previous matching Top and readers together before starting
them. Check the older reader's safeguards: older ordinary osctl-oomd did not use
the run guard. The host-load history format is unchanged. No migration is required.

Update the watchdog producer before activating the new RTNL consumer policy.
An older consumer ignores the additive schema-1 latency summary. A new consumer
with an older producer keeps load protection available and disables RTNL
activation with a diagnostic. Nodes can be updated independently; no shared
score state requires a coordinated fleet switch.

For rollback, disable RTNL activation first or restore matching OS binaries and
configuration together. An older osctl-oomd that predates seconds-based settings
needs its old settings rather than the seconds keys. Scores are held in memory,
so no on-disk score conversion is needed. Dry-run suppresses actions from both
gates; it cannot shadow RTNL while
leaving ordinary protection active.
