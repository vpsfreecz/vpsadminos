# Testing

vpsAdminOS has a framework for writing and running tests. It is similar to tests
on [NixOS](https://nixos.org/nixos/manual/index.html#sec-nixos-tests), but it is
a different implementation.

Tests are run on one or more virtual machines running vpsAdminOS. These machines
are managed by the test framework. All tests can be found in the
[vpsAdminOS repository](https://github.com/vpsfreecz/vpsadminos/tree/staging/tests).

## Writing a test
A test has a name, one or more virtual machines, and a Ruby script that
runs on the host and interacts with those machines. Put reusable definitions
in `tests/suite/` and register them in `tests/all-tests.nix`.

vpsAdminOS test VMs boot the stable kernel by default. If your test needs to
check a guest release or module ABI, select the catalog's `stableKernelVersion`
and take the expected identity from that selector and the selected package.
Compare it with what the guest actually runs; do not pin the expectation or
use the guest's `uname` as the expected value. See
[Stable-kernel NFS cancellation CI](#stable-kernel-nfs-cancellation-ci).

Pin an exact kernel only if the stable kernel cannot exercise a livepatch or
a release-specific regression. Name the target and explain why stable is
insufficient beside the registration. For tests not already owned by a numbered
livepatch batch, use `tests/kernel-specific/<kernelVersion>/default.nix` as
that release's registration. Its optional `runnerTests` list uses the same
registration format as `tests/all-tests.nix`, resolving definitions from the
owner's `suite/` directory. An optional `checks` function takes `{ pkgs, ... }`
and returns named flake checks. Keep private boot configuration, assertions,
fixtures and helpers inside the same release directory. Tests already owned by
a numbered livepatch batch stay in that batch, without a second registration.
Removing a kernel retires its private tests with it.

```nix
import ../make-test.nix ({ pkgs }: {
  name = "my-test";

  description = ''
    It's a great test indeed
  '';

  machine = import ../machines/empty.nix pkgs;

  testScript = ''
    machine.start
    machine.succeeds("shell command that must succeed...")
  '';
})
```

Different machines may be needed for various storage, configuration or clustering
tests. If only one machine is needed, it is simply called `machine` and declared
as such. More machines can be defined as:

```nix
import ../make-test.nix ({ pkgs }: {
  name = "my-test";

  description = ''
    It's a great test indeed
  '';

  machines = {
    first = import ../machines/empty.nix pkgs;
    second = import ../machines/empty.nix pkgs;
  };

  testScript = ''
    first.start
    second.start
  '';
})
```

## Disk lifecycle

Managed file-backed disks preserve their contents on VM startup by default.
This includes NixOS root disks. A stop/start within a test reuses those disks;
set `preserve = false` on a disk to recreate it on each start.

vpsAdminOS VMs booted from squashfs still have a temporary root filesystem.
Files in that root disappear on reboot, while data on attached disks, including
ZFS pools and containers, remains. Firmware-booted installations keep their
installed root on the attached disk.

| Command | Initial reset | Cleanup on exit |
| --- | --- | --- |
| `test` | None | Delete managed disks |
| `test --fresh` | All managed disks, once per attempt | Delete managed disks |
| `test --no-destructive` | None | Keep disks |
| `test --no-destructive --fresh` | All managed disks, once per attempt | Keep disks |
| `debug` | None | Keep disks |
| `debug --fresh` | All managed disks, before the REPL opens | Keep disks |

The initial reset from `-f, --fresh` applies regardless of `preserve`. It does
not reset disks again between examples or VM restarts. A disk with
`preserve = false` is recreated when the VM starts, even in debug mode.
`machine.destroy_disks` explicitly removes managed disks regardless of their
preservation setting. Block devices and files with `create = false` are
externally managed and are never created, replaced, or deleted by these actions.
They cannot use `preserve = false`.

Test and debug use the same state directory for a given test path and
`--state-dir`. For example, retain a failed run and inspect it with:

```sh
./test-runner.sh test --no-destructive --fresh driver/nixos
./test-runner.sh debug driver/nixos
```

Each test has a lock held through VM cleanup and result publication. A second
command targeting the same state fails while that lock is held. Scripts of the
same test share its state. Use separate `--state-dir` values for independent
runs, including tests from different repositories.

Retaining a disk does not resize it or copy a newer source image into it.
NixOS direct boot requires the selected system closure to exist on its root
filesystem. After changing a test's NixOS configuration, use `--fresh` to start
from its new image, or copy and activate the closure in the running VM before
restarting it.

A managed disk can use `image = /path/to/source.img` instead of `size`. OSVM
copies the image when creating the disk. Preparation uses a temporary file next
to the destination; a failed copy or resize leaves the previous disk intact.

For a NixOS machine, `rootDisk` overrides the generated root disk descriptor:

```nix
machine = {
  spin = "nixos";
  rootDisk.preserve = false;
  config.system.stateVersion = "26.05";
};
```

The generated root uses `{machine}-root.img` and is attached before additional
disks. Root and additional disks use the same `device`, `type`, `create`,
`preserve`, `image`, and `size` fields. JSON configurations using `diskImage`
remain readable; they cannot also specify `rootDisk`.

Disks can be added as:

```nix
import ../make-test.nix ({ pkgs }: {
  name = "my-test";

  description = ''
    It's a great test indeed
  '';

  machine = {
    # List of disk devices
    disks = [
      # 10 GB file sda.img will be created in the test's state directory
      # and added to the virtual machine
      { type = "file"; device = "sda.img"; size = "10G"; }
      # This scratch disk is blank on every VM start
      { type = "file"; device = "scratch.img"; size = "1G"; preserve = false; }
    ];

    # Machine configuration
    config = {
      imports = [ ../configs/base.nix ];

      boot.zfs.pools.tank = {
        layout = [
          { devices = [ "sda" ]; }
        ];
        doCreate = true;
        install = true;
      };
    };
  };

  testScript = ''
    machine.start
    machine.wait_for_zpool("tank")
  '';
})
```

See template machine configs in `tests/machines/`. vpsAdminOS configurations
used by machines for testing can be found in `tests/configs` and the tests
themselves in `tests/suite/`.

The runner discovers shared tests from `tests/all-tests.nix` and loads the
release-specific registrations described above.

### Machine spins (vpsAdminOS vs NixOS)
Machines default to vpsAdminOS. To boot NixOS instead, set `spin = "nixos"` on
the machine definition and provide the NixOS config you want to test. You can
mix vpsAdminOS and NixOS machines within a single test.

Minimal NixOS example:

```nix
import ../make-test.nix ({ pkgs }: {
  name = "nixos-example";
  description = "NixOS machine example";

  machine = {
    spin = "nixos";
    config = {
      networking.hostName = "nixos";
      virtualisation.memorySize = 2048;
      virtualisation.cores = 2;
    };
    # optional extra modules
    # modules = [ ./extra-module.nix ];
  };

  testScript = ''
    machine.start
    machine.wait_for_boot
    machine.wait_for_service("test-shell")
    machine.succeeds("echo hello")
  '';
})
```

## Running tests

To run the entire test suite, use:

```
./test-runner.sh test
```

Selected tests can be pattern-matched, e.g.:

```
./test-runner.sh test 'docker/*'
```

Tests can also be selected by tags, labels and metadata expressions. Tags are
listed in the test definition using `tags = [ ... ];`; labels are listed using
`labels = { ... };`. Test scripts inherit test-level tags and labels, and can
add or override their own metadata.

Existing tag and label filters are simple AND filters:

```
./test-runner.sh test -t ci
./test-runner.sh test -t ci -t docker
./test-runner.sh test -t ^manual
./test-runner.sh test -l runtime=long
./test-runner.sh test -l runtime!=long
```

For more advanced selection, use `--filter` with a metadata expression. The
virtual label `tag` matches tags; other names match labels. Expressions use
`&&` for AND, `||` for OR and parentheses for grouping:

```
./test-runner.sh ls --filter 'tag=ci && tag!=manual'
./test-runner.sh ls --filter 'tag=ci && runtime!=long'
./test-runner.sh test -t ci --filter 'tag=vps || tag=storage'
./test-runner.sh test --filter 'tag=ci && (tag=docker || tag=podman)'
./test-runner.sh test -t ci --filter 'runtime!=long && (tag=docker || tag=podman)'
```

Shell quoting is required for expressions containing `&&`, `||` or parentheses.

While developing a test, it is possible to start it with an interactive Ruby REPL:

```
./test-runner.sh debug my-test
```

The REPL can be used to issue the same commands as in the test script. The test
script itself can be run by calling method `test_script`. You can call method
`breakpoint` from inside the test to open the REPL from any point of execution.

### Host module compatibility

The focused host checks evaluate actual modules and generated scripts without
booting a VM:

```sh
env -u VPSADMINOS_CONFIG nix eval --impure --json --expr \
  'import ./tests/host-nixpkgs-2611-eval.nix {}'
env -u VPSADMINOS_CONFIG nix build --impure --no-link --expr \
  '(import ./tests/host-nixpkgs-2611-eval.nix {includeSmoke=true;}).smoke'
```

The smoke check builds the initrd tools and hwdb database and checks the
generated SSH/console fragments and upstream pre-switch scripts. It does not
build a kernel or boot image.

The existing `system/switch-to-configuration` VM case covers a rejected
pre-switch check, scripted initrd SSH startup/cleanup, and nftables
reload/stop/start. Run it through the ordinary runner when runtime validation
is needed:

```sh
env -u VPSADMINOS_CONFIG ./test-runner.sh test --fresh --prebuild --jobs 1 \
  system/switch-to-configuration
```

### NixOS container persistence

The focused persistence check evaluates the activation assertions for
25.11, 26.05 and unstable, then tests the generated mount scripts with shell
fixtures. It does not boot a VM or build a kernel:

```sh
nix build .#checks.x86_64-linux.nixos-container-persistence --no-link
```

In `nix-checks.yml`, this job uses the existing general self-hosted NixOS pool
only for non-deletion branch pushes by `User`-type senders in the canonical
repository (matched by name and numeric ID). This trusts the repository's writer
and review boundary; the sender type alone does not prove a human. All PRs,
forks, tags, Bot-type pushes and manual dispatches remain on GitHub-hosted Ubuntu.
Only the latter runs the Nix installer; self-hosted jobs use the existing Nix
and cache configuration. The other Nix check jobs remain on Ubuntu.

The job reports elapsed time and, when GNU time is already available, peak Nix
client RSS, plus available host memory, store space and readable cgroup memory
limits/events before and after the command. These are diagnostic context, not
complete daemon or machine resource accounting; missing counters are not zero.
Failures retain the actual Nix exit status.
A substituted result is not fresh fixture execution, and a lost runner without
a normal exit and cleanup is not a passing check. The job has a 60-minute limit;
queueing does not prove runner capacity or current eligibility.

### Explicit ZFS full suite

OpenZFS full-suite execution is available as an explicit `test-runner` tag and is
not part of default `-t ci` runs. It uses the stable kernel and its paired
OpenZFS, with ZFS built into the kernel by default. Set
`VPSADMINOS_ZFS_FULL_USE_BUILTIN=0` to debug with modular ZFS. To exercise
local artifacts, set `VPSADMINOS_CONFIG` to the absolute path of
`os/configs/local-dev-qemu.nix` and use modular mode with matching kernel, ZFS
module, and ZFS userspace stages. See
[Using stages](kernel-zfs-development.md#using-stages). Set
`VPSADMINOS_ZFS_FULL_USER_SOURCE` instead to test a userspace-only source
change against the selected kernel and its pinned ZFS code.

Run these commands from the repository root.

```bash
# Full profile (long run)
./run-zfs-full-suite.sh

# Quicker profiles
PROFILE=sanity ./run-zfs-full-suite.sh
PROFILE=smoke ./run-zfs-full-suite.sh

# Start multiple runs in parallel by using unique state dirs/run ids
RUN_ID=zfs-full-a ./run-zfs-full-suite.sh
RUN_ID=zfs-full-b ./run-zfs-full-suite.sh
```

The wrapper derives its default state directory from `RUN_ID`. Give each
parallel run a unique `RUN_ID` and do not reuse a `STATE_DIR` override.

The stable suite keeps upstream's skip for the promoted-clone replication
cycle (`rsend_008_pos`). Checks that need a specific kernel and OpenZFS pair
belong in `tests/kernel-specific/`, not in the stable suite.

## Userspace upgrade-test lifecycle

Name each top-level case or template
`upgrade/<behavior>-from-<12charSHA>`, with ordinary instance suffixes such as
`@v1` and `@v2`. Use a kernel name only when the kernel identifies the
transition being tested. Pin each baseline to its full immutable revision;
never silently repin an existing case.

Add a comment header to each top-level case or template with these labels:

- `Baseline`: full revision, profile and any intermediate upgrade hops.
- `Purpose`: the supported transition and data boundary the test protects.
- `Target`: the checkout being tested and its explicit profile.
- `Removal condition`: the support boundary or replacement coverage that
  permits retirement.
- `Retirement evidence`: confirmation references, or an explicit statement
  that the evidence is not established.

Exercise the actual transition and assert that expected state and data survive.
A fresh target boot does not establish upgrade coverage. Retire a case only
after its support boundary explicitly ends or verified replacement coverage
preserves its guarantees. Remove its registration, exclusive helpers/specs and
obsolete documentation together. Age, flaky failures and missing caches are
not retirement grounds.
Record the evidence confirming retirement in the removal commit.

Keep focused writer, import, refusal, race and GC unit regressions while their
behavior is supported. They do not replace a supported real transition test.

## Numbered livepatch qualification

Numbered kernel livepatch releases use the catalog-driven process in
[Kernel livepatch release process](livepatches/process.md). Maintainers discover
one versioned plan, capture the selected target-bound producer once and verify
that same capture in every consumer. The plan, capture and result contracts
carry the detailed identity and coverage data; workflow job names and temporary
artifact paths are not maintainer interfaces.

The stable entry points are `tools/livepatch/discover.sh`,
`tools/livepatch/capture.sh`, `tools/livepatch/verify.sh` and
`tools/livepatch/run-profile.sh`. Generic test selection uses
`kernel/livepatch-batch@<row-id>`, `kernel/livepatch-set@<row-id>` and
`kernel/livepatch-fix@<row-id>`. The canonical process defines the exact
commands, required AMD and Intel/KVM profiles, every-fix oracle coverage and
whole-stack forward/reverse qualification.

In `kernel/livepatch-set`, each normal insertion, disable and removal
command has a 180-second timeout. The kernel can wait for a transition
inside the command. Once the command succeeds, the test allows a separate
180 seconds for the expected state to appear.

In the busy and aged profiles, a command still pending after 30 seconds
prompts the observer to try to collect a diagnostic snapshot. The observer
records missed or skipped attempts. The validator checks each line of the
decoded snapshot for kernel faults. A snapshot alone says nothing about
whether the command succeeded.

## Stable-kernel NFS cancellation CI

The `osctl/nfs-cancellation` test is part of the ordinary `ci` selector. It
resolves `stableKernelVersion` through
`os/packages/linux/available-kernels.nix`, takes the source revision from that
version's catalog entry, and boots build revision 1 through the normal
vpsAdminOS stable-kernel package path. It has no separate kernel revision,
archive hash, ZFS pin or version-specific test registration. Updating the stable
kernel moves this regression to the new stable kernel automatically.

The retry-policy oracle requires the normal hard-default policy provided by
vpsAdminOS 6.12.124, not the forced-soft policy retained in 6.12.123. For NFSv3
and NFSv4.0, 4.1 and 4.2, it checks negotiated host and container mount options
on separate superblocks. During a selective outage, explicit `soft` must fail
with EIO and `softerr` with ETIMEDOUT while default and explicit `hard` writes
remain pending beyond those observed failures. After connectivity returns, the
same hard writers must complete and flush; a server-side comparison verifies
their data. The helper details and cleanup rules are documented in
`tests/suite/osctl/nfs-cancellation/README.md`. These checks do not promise
durability for writes interrupted by terminal cancellation.

Before running examples, the guest verifies the actual kernel release and source
revision. The suite covers NFSv3 and NFSv4 cancellation, per-server callback
lifetime, namespace-wide terminal cancellation, NLM shutdown, sibling-client
isolation, processless descendants, restart and admission behavior, and 25
forced stop/restart cycles. The teardown regression creates a private sysfs view
and opens the shutdown control with initial-user-namespace authority. Its helper
verifies and enters the user namespace that owns the container mount namespace,
clones the mount tree without cross-owner locks, drops the NFS mount in the
private slave clone, and re-enters the held original mount namespace for the
final unmount.

The test uses the existing machines and per-example deadlines. It does not run
in the livepatch qualification selectors.

One NFSv3 case holds a process in a killable seccomp notification wait.
The guest checks that the payload stays unfrozen despite a freeze request.
It then runs a forced stop, reads `shutdown_tree` in the old network
namespace and verifies a write after restarting the container. This catches
the case where waiting for a full freeze could leave the original container
running with NFS permanently disabled.

The separate `osctl/nfs-cancellation-legacy` CI test boots the retained
6.12.113 kernel with cgroup v1, its native forced-soft policy and livepatch
loading disabled. This kernel exposes only per-filesystem NFS cancellation.
The test holds the original NFSv3 mount open across
`osctl ct stop --kill` so it can check that the filesystem's `shutdown` flag
changed from zero to one. It then starts the container, mounts the export
again and verifies a write on the server.

## Livepatch CPU hotplug diagnostics

Qualification checks kernel health after each hotplug and workload-progress
check, using the example's original dmesg baseline. A warning before the
transition fails that phase even when CPU online/offline and progress checks
succeed. The ordinary workload, aging, ABI, quarantine and recovery requirements
still apply.

## Livepatch qualification shutdown diagnostics

Livepatch qualification guests retain a shutdown-only RSS diagnostic.
After workload cleanup, a return probe mirrors `__mmdrop` completion during
poweroff to the kernel console, with the return caller, task name and
online/dying CPU masks. Console tracing is allocated at boot but remains off
through the workload. Console verbosity is raised only after cleanup so the
records reach the serial console rather than only the dmesg ring. They help
investigate late accounting BUGs; they do not suppress faults or establish
that a particular BUG is harmless.
The counter-sum helper itself is not traceable on the pinned boot kernel;
the diagnostic respects that restriction and observes mm teardown instead.

If qualification already failed, its after-example hook reports unavailable
diagnostics or cleanup without replacing the original example failure. A
wedged cgroup migration can also prevent the guest from forking the commands
needed to collect diagnostics. No successful cleanup or snapshot is inferred
from this fallback. Cleanup exceptions after completed qualification still
propagate and fail the test.

## Guest kernel failures

Unexpected guest kernel failures remain fatal and are not retried. During
cleanup, the runner continues collecting the console so that a panic's later
stack traces and per-CPU tracing dumps can reach `<machine>-console.log`.
Collection stops at console EOF, after 30 seconds without new console bytes,
or 600 seconds after the first failure was detected, whichever comes first.
The runner then terminates the guest. New output, including repeated failure
messages, cannot extend that hard collection deadline.

This wait only affects failure cleanup: it does not suppress kernel-failure
detection, permit further guest commands, or turn a failing test into a pass.
A dump can still be incomplete if a collection limit is reached.

Console detection includes bad-RSS accounting BUGs reported during final
shutdown. A successful script body and zero QEMU exit status do not clear a
recorded kernel failure; the runner checks again after final console collection.

## NFS cancellation lock diagnostics

The NFS cancellation test's remote-lock example enables a dedicated trace
instance while the FIFO-held lock and competing client are exercised. Its
`nfs4`, `nfsd`, `sunrpc`, and `filelock` event rings are bounded to 1 MiB per
virtual CPU. On failure, tracing is stopped and per-CPU loss statistics and
the retained events are collected before the holder is released, alongside
lock, mount, process, firewall and server-state snapshots. A wrapped ring is
not a complete operation history; use the recorded loss statistics.

The trace instance and enabled events are removed after the example. Capture
and cleanup do not turn a failed lock assertion into a pass. Server diagnostics
enter the server's mount, network and PID namespaces so its private proc mount
can resolve the diagnostic process's network statistics.

Failure snapshots also retain each live `flock` process's descriptors and
`fdinfo`, plus device/inode/link-count observations for those descriptors and
the server/client lock paths. This distinguishes a live lock holder from a
stale or different path without changing the remote contention assertion.
These are post-failure observations: the short-lived contender has already
closed its descriptor, and path metadata can require fresh NFS requests.
Use the retained trace and its loss statistics to establish operation-time
filehandle identity; a matching pathname alone is not proof.

A separate transport ring starts before each protocol's first client mounts.
It records `inet_sock_set_state`, `tcp_send_reset`, and `tcp_receive_reset`,
with 1 MiB per virtual CPU. State changes and received resets are filtered
to source or destination port 2049. Sent resets have packed socket addresses
rather than scalar port fields, so they are retained without a port filter. A
callback connection can predate the lock example, so this history is not
cleared when the operation-time NFS trace starts. Lock failure collects both
rings and their loss statistics, plus server/client TCP socket snapshots.
The transport instance is removed after the protocol group. Socket snapshots
are post-failure observations, and an overwritten ring cannot establish that
an earlier disconnect or reset was absent. No lock or cancellation assertion
depends on a particular transport topology or on the diagnostic contents.

## Preparing images before running tests

`./test-runner.sh test --prebuild --jobs auto -t ci` builds the configurations
and image closures for the selected tests before starting any selected VM.
Patterns, script selectors, tags, labels and metadata expressions keep their
usual meaning. Several selected scripts from one test share one prepared
configuration. The prepared JSON and its closure stay GC-rooted through all
attempts and VM cleanup; runtime loads those exact configurations without
invoking Nix. A test script or extension that explicitly starts a separate host
build is outside this boundary.

Prebuild is opt-in. `--no-prebuild` keeps per-test image preparation. Both modes
use the same test squashfs cache default and runtime resource scheduling.
`debug` continues to prepare one test when it starts. CI enables prebuild for
native tests; the manual `prebuild` boolean can disable it.

Preparation processes consecutive slices of the selected configurations. Before
both instantiation and realization, it samples current host/cgroup headroom,
bounded by assigned capacity and `--max-memory-mib`, and subtracts
`--memory-reserve-mib` (default 8192). Runtime overcommit is not applied, and
these fresh samples do not change the runtime pool's startup or monotonic
capacity. Assigned limits are refreshed again before starting VMs.

Each evaluator has a hard slice width of usable MiB divided by 2048, rounded
down. If all remaining configurations fit within that width plus one quarter
of the width (rounded down), the runner takes them as a final slice to avoid a
small extra evaluation. Otherwise it takes the hard width. The log records
both the hard width and actual count. Widths of one, two or three cannot spill;
unknown-memory singleton slices never spill. This internal sizing budget is
independent of `--jobs` and the local builder estimate. The bounded final tail
uses at least 1638.4 MiB per configuration. These are conservative heuristics,
not measured per-test maxima or hard RSS limits. The evaluator exits after instantiating one rooted
manifest derivation; only then does Nix realize that exact derivation. Its
manifest and image closure remain rooted while the next slice runs and through
all runtime cleanup. Full selection/manifest validation finishes before any
selected VM or `--fresh` disk reset starts.

Local Nix build jobs are chosen separately for each stage: usable memory divided
by `--prebuild-memory-per-job-mib` (default 8192), rounded down and capped at
inherited local Nix `max-jobs`. The estimate must be positive. Unknown headroom
requires an explicit usable maximum for local builds. Known capacity below
2048 MiB cannot admit an evaluator; capacity below the build-job estimate
cannot admit a local builder. Inherited `max-jobs=0` keeps remote-only or
substitution behavior: known local headroom still sizes evaluation, while
unknown headroom permits only one configuration per slice. Remote builders'
memory is not sized locally. Nix `cores`, kernel/compression CPU parallelism,
runtime `--jobs`, selection order and configured attempts are unchanged.

Both estimates are admission heuristics. A heavy configuration, an IFD build,
substitution/daemon overhead or unrelated work can still exhaust memory. There
is no automatic split, retry or fallback after a failed slice. CI sizing assumes
one worker job per runner container without a competing test or build workload.

Preparation errors are infrastructure/build failures, with selected identities,
numbered slice/stage capacity and width, full build log, and exit code or signal.
They start zero selected VMs and do not fabricate script assertion results.
Cancellation reaps the owned direct Nix client before releasing its roots;
shared daemon work is not killed. An explicit rerun reuses valid cached outputs.

### Squashfs cache

vpsAdminOS test images default to `system.squashfsMemoryMiB = 2048`, passed to
both `sqfstar` and `mksquashfs`. This bounds the compressor cache, not total
build memory. Metadata, dictionaries, compression contexts and other processes
use additional memory. The setting preserves CPU parallelism, compression
settings (zstd level 10 by default) and image metadata. Override it when needed;
`null` restores the tool default. Production defaults to `null`. Historical
pinned OS sources and unrelated Nixpkgs image builders do not inherit this
setting.

### Runtime resource scheduling

Parents are queued in descending `schedulingCost` groups, with uniform random
order within each equal-cost group. The order is chosen once per invocation;
resource waits and retries do not reshuffle it. Scripts within a parent and
their examples retain their own random ordering. Use
`./test-runner.sh test --test-order random` to restore uniform parent ordering.

The scheduler budgets RAM, `/dev/shm` and CPUs across concurrent tests. If no
pending test fits and no test is running, it warns and runs one test alone,
even when that test exceeds a budget. Guest memory, CPU counts and shared-memory
requests are unchanged. The test may exhaust the host or fail from OOM.

The scheduler starts the first pending parent that fits. A lower-cost parent
can therefore start while a higher-cost parent waits for resources; a cost
group is not a barrier. Image preparation and its memory admission are unchanged.

#### Maintaining scheduling costs

Set `schedulingCost` on the parent test definition when its usual execution is
shorter or longer than the default. It must be a positive integer and defaults
to `10`, including for metadata from older frameworks. It is an ordinal rank;
ratios have no meaning and the value does not change resources or timeouts.

| Cost | Typical successful whole-parent execution |
| ---: | --- |
| 1 | At most 2 minutes |
| 5 | Over 2 through 5 minutes |
| 10 (default) | Over 5 through 15 minutes, or not yet measured |
| 20 | Over 15 through 30 minutes |
| 50 | Over 30 minutes |

These bands guide manual classification, not pass/fail duration limits. Keep
substantial equal-cost groups so tests of comparable length retain random
order. A focused script selection keeps the parent's rank; do not multiply it
by scripts, examples, protocol variants, cycles or retry attempts.

Review the cost when adding a test or changing its fixture, setup, scripts,
repetitions or other runtime-relevant behavior. Use existing completed CI
parent results, excluding queue and image-preparation time. Prefer several
comparable successful full-parent runs and a typical value; do not sum concurrent
script times. A cheap focused subset does not establish a cheap full parent.
Fixture changes and different runner capacities can invalidate older timings.

Record the run/attempt, source revision, full-parent coverage, observed execution
range and classification reason in normal change-review evidence. Unknown tests
remain at `10`; do not launch an expensive run solely to assign a rank when
existing evidence suffices. Do not alter VM resources, deadlines or assertions
to reach a preferred rank. No runtime-duration registry or automatic updater is
needed.

### Kernel diagnostic selectors

Ordinary CI uses `kernel/vpsadminos` for `misc-attrs`, `misc-mknod`, `misc-nice`,
`misc-oom-kill`, `misc-proc`, `tmpfs-cgroups-v1`, `tmpfs-cgroups-v2` and `uptime`.
The duplicate split tests remain available as direct diagnostics without the
`ci` tag, for example `./test-runner.sh test 'kernel/misc#*'`. In a workflow
dispatch that applies `-t ci`, select the umbrella script instead, such as
`kernel/vpsadminos#misc-attrs`; the split selector does not match that tag.
With the default profile, the umbrella guests inherit the stable kernel.
`kernel/syslogns` uses one identity-checked stable/r1 guest. Shared
`kernel/cpu-view/cgroups-v2` checks ordinary quotas on eight possible CPUs and
raw native/compat affinity on a separate stable guest with eight online and 128
possible CPUs. Its ordinary matrix omits only the two above-host quota cases;
the exact-release matrix retains them.

Ordinary CI also includes `kernel/cpu-view/cgroups-v1-portable`,
`osctl/ct-exec-v1-portable`, `osctl/ct-exec-v2-portable` and
`osctld/direct-start-portable`. They reuse the original scripts, without the
above-host CPU quota contexts, downstream-only tracing instrumentation or the
unqualified namespace-identity loop, respectively. Helper operations, protected
mounts, output/status, networking and lifecycle/security assertions remain.
These new whole parents default to scheduling cost 10 pending comparable
successful full-parent evidence; existing parent costs are unchanged.

The original unsuffixed v1 CPU, memory, namespace, tracing, exec, direct-start,
selftest, systemd eBPF and ZFS release contracts stay discoverable without `ci`.
The native-only `osctl/ct-chown-filecaps#native` remains in CI; the mapped-only
release fixture does not. Run release-owned IDs directly without `-t ci`, for
example `./test-runner.sh test 'kernel/cpu-view/cgroups-v2-6.18.49#*'`. See the
release ownership notes in `tests/kernel-specific/6.18.49/README.md`.
`kernel/loadavg` already inherits the shared profile.

Manual `ci-unstable` changes inherited configuration only, on any ref. It does
not change tags, add release-owned tests to CI or override exact fixture pins.
Pushes and pull requests do not select unstable from a branch name.

## Expected failure
A test can be expected to fail. The failure is shown, but it does not result
in error exit status. If a test succeeds and we expected it to fail, it is
considered as an error.

```nix
import ../make-test.nix ({ pkgs }: {
  name = "my-failed-test";

  description = ''
    It's a great test indeed
  '';

  expectFailure = true;

  machine = import ../machines/empty.nix pkgs;

  testScript = ''
    machine.start
    machine.succeeds("shell command that fails...")
  '';
})
```

## Multiple test scripts
Each test can contain multiple test scripts. Test scripts are a part of
test name and be run selectively.

```nix
import ../make-test.nix ({ pkgs }: {
  name = "my-test";

  description = ''
    It's a great test indeed
  '';

  expectFailure = true;

  machine = import ../machines/empty.nix pkgs;

  testScripts = {
    script1 = {
      # Each script be expected to fail
      # expectFailure = false;

      # The test itself
      script = ''
        machine.start
        machine.succeeds("uptime")
      '';
    };

    script2 = {
      script = ''
        machine.succeeds("ps aux")
      '';
    };
  };
})
```

`./test-runner.sh ls 'my-test#*'` would show these tests as:

```
my-test#script1
my-test#script2
```

Script name is separated from test name by a hash (`#`). Test scripts of
one test are run in the same environment and share the same virtual machines.
By default, they run one after the other in random order.

Use `whenKernel` on an individual script when it only applies to certain
guest kernels. The function receives an attribute set keyed by the names of
direct-boot vpsAdminOS machines. Its values are the configured base kernel
versions, without live patch suffixes. For example, in a test with a direct-boot
machine named `machine`, this condition selects versions from 6.12 up to, but
not including, 6.13:

```nix
whenKernel = { machine, ... }:
  pkgs.lib.versionAtLeast machine "6.12" && pkgs.lib.versionOlder machine "6.13";
```

The loadavg script applies to base kernels starting at 6.12.113, inclusive.
On 6.12.113 the test needs the live patch that makes `sysinfo()` return
container load averages. Meeting the version requirement selects the script;
it does not prove that the fix is present.

Returning `false` omits only that script. If all scripts are omitted, the
parent remains in the test registry with no scripts. Script listings show no
entries for it, and requesting the parent or one of its scripts by exact path
reports that no scripts are available for this configuration without starting
a VM.

Tests can opt into parallel test script execution with `testScriptJobs`:

```nix
{
  testScriptJobs = 2;

  testScripts = {
    script1.script = ''
      machine.succeeds("uptime")
    '';

    script2.script = ''
      machine.succeeds("ps aux")
    '';
  };
}
```

Parallel scripts share the same VM state, so they must avoid conflicting
changes to the machine. Each running script gets its own test shell.

Machines can declare named extra shells for commands that should be able to
run without blocking the script's default shell:

```nix
{
  machine = {
    shells = [ "first" "second" ];
  };

  testScript = ''
    machine.shells['first'].succeeds("sleep 10")
    machine.succeeds("uptime", shell: "second")
  '';
}
```

Named shells share the same VM state as the default shell. Shell names can be
looked up as strings or symbols, e.g. `machine.shells[:first]`.

Generated direct-boot test guests use flow-controlled `virtserialport` devices
for command traffic, separate from the serial console used for boot and kernel
diagnostics. Unlike `virtconsole`, these ports do not discard shell replies
when the host socket is temporarily full. Each guest service opens its named
`/dev/virtio-ports/org.osvm.shellN` device once and shares that descriptor for
stdin, stdout and stderr; it is not a TTY and does not use `stty`.

The machine JSON records `testShellTransport`, which can be `virtserialport`
or `virtconsole`. Old JSON without this field keeps the legacy `/dev/hvcN`
transport. Firmware-boot machines also default to `virtconsole`, because their
guest image is supplied separately. A machine can explicitly set
`testShellTransport` when its image needs a different transport; the guest
service and host port must agree. For separately built vpsAdminOS images, the
matching guest option is `osctl.test-shell.transport`.

## Test templates
Templates can be used to create multiple instances of a test. The difference between
templates and multiple test scripts is that tests created by templates are isolated,
have their own virtual machines and can run in parallel.

```nix
import ../make-template.nix ({ distribution, version }: rec {
  instance = "${distribution}-${version}";

  test = { pkgs }: {
    name = "my-template@${instance}";

    description = ''
      Test something on ${distribution}-${version}
    '';

    machine = import ../machines/tank.nix pkgs;

    testScript = ''
      machine.wait_for_osctl_pool("tank")
      machine.wait_until_online
      machine.succeeds("osctl ct new --distribution ${distribution} --version ${version} testct")
    '';
  };
})
```

Within `all-tests.nix`, the template would be listed as:

```nix
{ template = "my-template"; instances = distributions.all; }
```

`./test-runner.sh ls 'my-template@*'` would show these tests as:

```
my-template@debian-stable
my-template@ubuntu-24.04
...
```

## RSpec expectations
Test scripts can use RSpec expectations and optionally also example groups similar
to RSpec. We reuse [rspec-expectations](https://rspec.info/features/3-13/rspec-expectations/)
and provide our own implementation of [rspec-core](https://rspec.info/features/3-13/rspec-core/).
We aim to be compatible with RSpec when possible.

The following test demostrates available RSpec features.

```nix
import ../make-test.nix ({ pkgs }: {
  name = "my-test";

  description = ''
    Test with RSpec expectations
  '';

  machine = import ../machines/tank.nix pkgs;

  testScript = ''
    # Optional global configuration for example groups / examples
    configure_examples do |config|
      # `:defined`, `:rand`, instance of `Random` or `Integer` used as a seed
      # Defaults to `:rand` if not set
      config.default_order = :defined
    end

    before(:suite) do
      puts 'block executed before all examples'
    end

    # Create an example group
    describe 'machine' do
      before(:context) do
        puts 'block executed before examples in this group'
      end

      after(:context) do
        puts 'block executed after examples in this group'
      end

      before(:example) do
        puts 'block executed before each example'
      end

      after(:example) do
        puts 'block executed after each example'
      end

      it 'can execute commands' do
        _, output = machine.succeeds('echo hello')
        expect(output.strip).to eq('hello')
      end

      example 'without a block is skipped'

      skip 'examples created by skip are also skipped' do
        puts 'this will not run'
      end

      example 'can be skipped from the code block' do
        skip
        skip('with a reason')
      end

      pending 'examples are expected to fail' do
        # This example will fail if expectations will be met
        expect(0).to eq(1)
      end

      example 'can be marked as pending from the code block' do
        pending
        pending('this is expected to fail')
        expect(0).to eq(1)
      end

      context 'nested example group with custom order of evaluation', order: :rand do
        example '#1'
        example '#2'
      end
    end

    after(:suite) do
      puts 'block executed after all examples'
    end
  '';
})
```

Groups and examples are evaluated in random order unless configured otherwise.

## Temporary config changes
Create `os/configs/tests.nix` to apply a local diagnostic change to test
VMs, for example to inspect a test with more memory. Do not commit local
kernel overrides as part of a reusable suite.

```nix
{ ... }:
{
  boot.qemu.memory = 4096;
}
```

## Ruby source package isolation

First-party gems keep their complete repository subtrees and the root
`.ruby-version` file. `os/packages/ruby-source-gem-config.nix` filters each
source with a constant name, retaining the relative layout required by gemspecs,
including `tools/osctl-env-exec`. Callers can declare additional shared files
through `sharedFiles` or per-gem `extraFiles`; missing files and paths outside
the repository are rejected. Independent repositories using `gemDir = "."`
retain their complete sources.

The OS overlay also isolates each `os/packages/<name>` definition directory,
including its Gemfile, lockfile and gemset. The exporter additionally needs its
`config.ru`. These paths are inputs to generated Bundler environments, so
filtering only the gem's `src` would still allow unrelated OS source changes to
change package identities. Root `.version` remains the explicit gem version
input. Real gem, shared-file, package-definition and dependency changes continue
to rebuild affected packages.

Run `nix build .#checks.x86_64-linux.ruby-source-gem-isolation` for source
manifests, gemspecs, package/service identity comparisons and the production
switch restart classifier. The check compares a real unrelated configuration
change and an unrelated source-file removal. Its classifier fixture resolves
materialized service run symlinks in a temporary directory; it never switches
configurations or controls host services.

For full content-change controls, first run
`ruby tests/ruby-source-gem-isolation/prepare_variants.rb SOURCE EMPTY_PACKET NETLINKRB_SOURCE`
with the locked netlinkrb source. It copies tracked files into a disposable
packet before Nix evaluation, then changes one real gem file, the shared Ruby
version file's bytes, and the normal netlinkrb dependency source independently.
Pass its `variants.json` to the check expression's `variantSources` argument and
its baseline directory as `source`, keeping the original locked `inputs` and
`testFramework`. Inspect the dry build graph before realizing the focused check;
it must require only userspace/check outputs, without kernel or livepatch builds.
No import from derivation is needed.

The first switch from whole-repository sources to isolated sources can change
package paths and legitimately restart services. Rolling back can do the same.
Identity stability applies to subsequent unrelated changes using the same
isolation mechanism; service restart policies and triggers remain authoritative.
