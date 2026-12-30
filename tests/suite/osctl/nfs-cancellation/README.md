# Ordinary NFS retry and cancellation probes

These helpers belong to `osctl/nfs-cancellation`, not to healthy livepatch
qualification. The wrapper selects the stable kernel from the catalog and checks
both the configured release and kernel source revision in the guest. The native
6.12.113 legacy selector is separate and does not import these helpers.

## Retry-policy oracle

For each of NFS 3, 4.0, 4.1 and 4.2, `retry_policy.rb` checks host and container
mounts with omitted retry mode, `hard`, `soft` and `softerr`. It checks the
negotiated version and mutually exclusive effective flags from `/proc/mounts`.
Every mode uses a separate `nosharecache` superblock; otherwise Linux can reuse an
earlier mount's options and invalidate the comparison. The host control uses a
separate export. Container probes use distinct files for every protocol/mode.

`retry-write.c` loads a known 64 KiB local payload and opens its target while the
server is reachable. A local FIFO releases the write only after the test blocks
traffic between the first client and server. An aligned `O_DIRECT|O_SYNC`
`pwrite64` syscall avoids a buffered-write/cache-hit false positive. The helper
invokes `SYS_pwrite64` directly, the same identifier it reports for the proc
predicate: libc `pwrite` can choose a different syscall. It reports the actual
operation and errno, then checks `fsync` and close on success. A shell
supervisor directly backgrounds the helper, saves that child's PID in a local
`.pid` file, waits for that exact child and records its status in `.exit`, also
on failure. Shell expansion belongs to that supervisor, not the VM launcher.
Launch success alone is not readiness: the existing 30 s ready poll requires one
decimal PID greater than one, agreement between `.pid` and `ready pid=...`, a
live child and no `.exit` file. All four helpers must be ready before either
outage rule or FIFO release. An external timeout exit is never accepted as an
NFS errno.

The retry outage keeps silent bidirectional DROP for v3. For v4.0/4.1/4.2 it
instead resets and refuses only the first client's TCP NFS transport to the
server: destination port 2049 outbound and source port 2049 inbound. A connected
v4 RPC can remain pending beyond the mount's `timeo`/`retrans` bounds under
silent loss; the retry oracle therefore tests a broken transport, not a v4
silent-loss deadline. `nosharecache` separates superblocks, not sockets: this
outage can also affect the client's baseline mount and the shared v4.1+
backchannel. The separate v4.0 callback port, other client, host mounts and
unrelated TCP traffic are not reset targets. All other fixture outages retain
their existing silent DROP rules.

The isolated mounts alone use `timeo=10,retrans=2`. The test must observe real
bounded `pwrite` failures (`soft`: EIO/5; `softerr`: ETIMEDOUT/110), within a 90 s
ceiling. It then verifies that omitted/default and explicit hard workers are
still alive without a result after at least 15 s and beyond those observed soft
failures. `/proc/<same-pid>/syscall` must identify `pwrite`, using the helper's
reported syscall number rather than an architecture constant. A worker still
waiting on the local FIFO cannot satisfy this check. `writing` is printed before
the call, not proof that the worker is still there. An error result can precede
process teardown, implicit close and publication of the supervised exit status;
successful writes still require the helper's explicit `fsync` and close checks.
Unexpected operation/errno translation is a failed oracle to investigate, not
grounds to relax it.

Failed ready, joint soft-exit and hard-syscall polls emit labelled, timestamped
observations in that same shell command before network restoration. Each mode's
local PID, bounded log, missing/empty/value exit status, process state, wait
channel and syscall sample or read error remain distinct. The hard predicate
compares the same first syscall field that it prints on mismatch; `running`, an
unavailable read, FIFO wait or another syscall cannot pass. These observations
read only local files and proc, never the FIFO or NFS target. The runner retains
completed attempts; a final driver timeout may have no complete final sample.
Correlate the last complete samples with the server's startup/grace timestamps,
without inferring a kernel or timing cause from an absent sample.

During the outage, another container must finish a flushed, server-visible
write. Neither namespace's terminal cancellation controls may become set.
Restoring connectivity must let the *same* hard workers finish successfully;
server-side `cmp` checks their backing export against the original local payload.
The scenario also rejects new fatal kernel diagnostics. It does not claim that
writes interrupted by terminal container cancellation are durable.

Firewall restoration is the first unconditional cleanup action, including
partial rule installation. The same scenario-local rule pair is used for
installation, normal restoration and failure cleanup. Both directions are
attempted with bounded iptables lock/command waits. Probe paths and exact helper
arguments are tracked before
dispatch, including when opening the target blocks before `ready`. After network
restore, cleanup recovers the local `.pid` even without readiness. Before TERM,
it requires a valid PID greater than one, agreement with any captured ready PID,
no exit file, a live process and an exact `/proc/<pid>/cmdline` match for the
helper, target, payload and FIFO arguments. It never signals a supervisor,
process group or uncertain PID. Identity uncertainty is a cleanup failure, but
does not skip the remaining cleanup attempts. Exit/disappearance waits remain
60/10 s, followed by reverse-order ordinary unmounts. Cleanup failures fail a
successful body and are logged without replacing an already-failed body. No lazy
unmount hides leaked work.

## Existing terminal cases

The existing cancellation scenarios retain `timeo=300,retrans=2`, their forced
stop/init-exit/lock/mount-race/restart ordering, diagnostics and timing checks.
Their default mounts must be hard. The fixture retains scheduling cost 50;
there are 71 examples (20 for v3 and 17 for each v4 minor version).

Quick checks render and register the actual Ruby fixture, exercise parsing,
cleanup failure precedence and syscall-oracle helpers, compile the C helper
with strict warnings, and execute narrow emitted-shell checks for child status,
nested quoting, pre-ready cleanup and failed-predicate observations. They do not
prove guest behavior or establish the cause of an earlier runtime failure.
Running the VM suite,
including the unchanged native legacy selector, requires the separately approved
build/test stage and the matching kernel/daemon packages.
