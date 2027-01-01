# Using osctl ct top

`osctl ct top` monitors container CPU, memory, process counts, load, network and
ZFS usage. Run it on the container host:

```sh
osctl ct top
```

The [container administration overview](../../containers/administration.md#container-resource-monitor)
includes a screenshot. The `ct top` section of `osctl(8)` also provides syntax,
options and controls without requiring access to this site.

## Reading the display

Real-time mode shows CPU usage as a percentage and counter changes per second.
Memory and process counts are current values. The default refresh interval is
one second; `--rate n` changes it to a positive number of seconds. On a busy
host, acquiring measurements can take longer. The delay from the current time
appears in square brackets.

Press `m` to switch to cumulative mode. Cumulative counters start at the first
usable reading of the current container run. A counter reset or a change to its
source resets that counter's total. Memory and process counts remain
current values. A daemon connection loss alone does not reset rate windows or
cumulative totals.

Container rows show CPU usage or accumulated CPU time, memory, process counts,
load averages, network traffic and ZFS I/O. The `[host]` row represents node usage
minus container usage, not all node usage. Independently measured node totals
remain available even when some container measurements are missing.

One missing reading does not hide other containers or their measurements:

| Display | Meaning |
| --- | --- |
| `-` | The reading is unavailable. For example, a new run needs two compatible CPU readings before it has a CPU rate. It does not mean zero usage. |
| `~` before a total | The value is a measured subtotal with missing contributors. It does not estimate their usage. |
| `Containers:~` or `~` on host-minus-container values during inventory recovery | The container roster is unconfirmed, so counts and residual values are approximate. |

Container IDs keep their usual form during reconnect and inventory recovery.
Connection status appears in the footer, not as a prefix on IDs. `?` opens help.

### Options

All collectors are enabled by default. Disabling an optional collector does not
invalidate otherwise coherent CPU and memory data.

| Option | Effect |
| --- | --- |
| `-r n`, `--rate n` | Set the refresh interval in seconds; default: `1`. The value must be positive and finite. |
| `--no-processes` | Skip walking all of `/proc` to count process states in the TUI. JSON does not contain those process-state counts. |
| `--no-iostat` | Skip host I/O statistics from `zpool iostat`. ZFS objset and ARC collection remain enabled. |
| `--no-netif` | Skip network interface inventory, events and statistics. |
| `--no-zfs` | Skip ZFS objset, ARC and iostat collection. This overrides `--iostat`. |

The TUI omits columns, sorts and totals for disabled collectors. Disabling ZFS
also hides ARC panels. Disabled or unavailable optional JSON values are `null`.

For example, to monitor CPU and memory at five-second intervals without network
or ZFS collection:

```sh
osctl ct top --rate 5 --no-netif --no-zfs
```

## Inspecting a container

Use the arrow keys to select a container, then press Enter or `t` for *top*, or
`h` for *htop*. The monitor uses the host's tool with the selected container's
process view. Quit that tool to return to the same monitor.

You can inspect a container while osctld is disconnected or its pool is
pending rediscovery. The displayed row, current sample and current local state
must still identify the same running instance. Pausing the display does not
allow a stale row to target a replacement instance.

If the run has stopped or changed, its identity cannot be verified, or the tool
cannot be set up safely, the monitor refuses inspection. It does not fall
back to showing host processes or enter another run with the same container ID.
Wait for a verified current row before trying again. This local inspection does
not make other daemon-dependent commands available during an outage.

| Key | Action |
| --- | --- |
| `q` | Quit the monitor. |
| Left, right, `<`, `>` | Change the sort column. |
| `r`, `R` | Reverse the sort order. |
| Up, down | Select a container. |
| Space | Highlight the selected container. |
| Enter, `t` | Open *top* for the selected container. |
| `h` | Open *htop* for the selected container. |
| Page Up, Page Down | Scroll through containers. The bottom-right corner shows the page position. |
| Home, End | Scroll to the beginning or end. |
| `m` | Switch real-time/cumulative mode. |
| `p` | Pause or resume the displayed measurements. |
| `/` | Filter by container ID; Enter confirms the filter, Escape cancels it. |
| `?` | Show help. |

## When osctld restarts

The interactive view retains the last known containers and reconnects
automatically. Containers from missing or inactive pools are not removed merely
because osctld restarted. Local CPU, memory, process, load, network and ZFS
readings continue when the running instance and the relevant local sources can
still be verified. A missing reading, changed source or reset counter affects
only the dependent measurements; rates need two compatible readings.

The last-line footer distinguishes a lost connection, the delay before retrying,
a connected daemon refreshing its inventory, pending pools and unconfirmed
containers. It updates even when the display is paused or the refresh interval
is long. Node load averages continue updating unless the display is paused.

While the roster is unconfirmed, retained state counts and host-minus-container
values are approximate. An unverifiable retained running instance counts as
unknown, not stopped. Independently measured node totals remain available.
The normal footer returns once the container inventory is confirmed.

If the footer reports reconnection or pending pools, wait for the connection and
pool imports to finish. If it reports unknown daemon or pool readiness, the
daemon may be too old to report that status. Verify that the expected pools have
imported, then relaunch `osctl ct top`.

These recovery rules apply to the interactive view. JSON output stops on lost
event coverage, as described below.

## JSON output

Use the global `-j` or `--json` option to write one JSON record per sample to
standard output instead of opening the TUI:

```sh
osctl -j ct top --rate 5
```

Send `SIGUSR1` to request an additional sample. JSON reports real-time readings;
TUI mode changes and redraws do not acquire more samples.

### Schema and fields

Each record uses `top_schema: 2`. Before switching from schema 1, stop readers
that expect it, including local scripts. Update those readers for schema 2
before restarting them.

This abbreviated example shows selected record fields, not a complete sample:

```json
{
  "top_schema": 2,
  "epoch": "example-sampler",
  "sequence": 2,
  "collectors": {"netif": true, "zfs": true, "iostat": true},
  "complete": true,
  "invalid_reason": null,
  "inventory_complete": true,
  "state_counts": {"running": 1}
}
```

| Field | Meaning |
| --- | --- |
| `epoch`, `sequence` | Identify the sampler process and acquisition. Sequence increases for each acquisition. A relaunched command has a new epoch. |
| `collectors` | Whether `netif`, `zfs` and `iostat` collection is enabled. |
| `complete`, `invalid_reason` | Whether the full sample is coherent and has a compatible baseline; otherwise the reason it is incomplete. |
| `inventory_complete` | Whether the running container list was verified. |
| `state_counts` | Container counts by state, or `null` when the inventory is unavailable. |
| `cpu`, `memory`, `loadavg`, `zfs` | Node CPU, memory, load and ZFS readings. |
| `containers` | Container rows followed by the synthetic `[host]` row. `[host]` participates in load ranking but has no container run identity. |

Container rows identify a run with `pool`, `id`, `group_path`, `init_pid` and
`init_start_time_ticks`. `run_verified: false` means there is no verified process
identity or attributed measurements. `group_path` is always present; it can be
`null` only for an unverified run.

Readings include `cpu_usage`, `memory`, `nproc`, `loadavg`, `tx`, `rx` and `zfsio`.
Memory is in bytes. CPU usage follows the percentage-of-one-CPU convention.
`cpu_limit_state` and `memory_limit_state` distinguish `limited`, `unlimited` and
`unknown`; the corresponding limit is `null` unless its state is `limited`.
Unavailable measurements are `null`, with reasons by field in `errors`.

### Timing and partial samples

`sample_started_monotonic_ns` and `sample_completed_monotonic_ns` enclose
acquisition and projection. `measurement_window_started_monotonic_ns` starts at
the preceding coherent same-run raw sweep, and
`measurement_window_completed_monotonic_ns` is the current completion. These
host-monotonic timestamps bracket CPU reads; they do not timestamp each read.

`cpu_baseline_sequence` and `cpu_window_started_monotonic_ns` identify a row's
CPU baseline when CPU usage is available. They refer to the previous acquisition,
whose start is `previous_sample_started_monotonic_ns`. Serialization, redraw and
mode changes do not refresh timestamps or advance the sequence. Consumers must
choose their own freshness and CPU-window limits.

A coherent initial or new-run sample seeds the next delta and remains incomplete
until a compatible baseline exists. Missing or inconsistent required input can
invalidate the full sample without discarding verified readings for other
containers. An incomplete sample has `complete: false`, an `invalid_reason` and
a `null` full measurement-window start. Individual rows may still have usable
readings and CPU windows. Disabled optional collectors do not invalidate coherent
core data; missing or disabled values are not zero usage.

### EOF and recovery

Failure to subscribe to osctld events prevents the JSON stream from starting.
Losing event coverage after subscribing ends the stream. Both cases report an
error on standard error and exit with status `1`, without a final JSON error
record. Ordinary partial samples still appear in the stream and do not close it.

Readers that need to continue must handle EOF and relaunch the command. Treat
the new epoch as a new stream with a new baseline, rather than joining deltas
across the restart. JSON output does not use interactive reconnect behavior.
