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
`pwrite` avoids a buffered-write/cache-hit false positive. The helper reports the
actual operation and errno, then checks `fsync` and close on success. A shell
supervisor records its exit status independently. An external timeout exit is
never accepted as an NFS errno.

The isolated mounts alone use `timeo=10,retrans=2`. The test must observe real
bounded `pwrite` failures (`soft`: EIO/5; `softerr`: ETIMEDOUT/110), within a 90 s
ceiling. It then verifies that omitted/default and explicit hard workers are
still alive without a result after at least 15 s and beyond those observed soft
failures. `/proc/<same-pid>/syscall` must identify `pwrite`, using the helper's
reported syscall number rather than an architecture constant. A worker still
waiting on the local FIFO cannot satisfy this check. Unexpected operation/errno
translation is a failed oracle to investigate, not grounds to relax it.

During the blackout, another container must finish a flushed, server-visible
write. Neither namespace's terminal cancellation controls may become set.
Restoring connectivity must let the *same* hard workers finish successfully;
server-side `cmp` checks their backing export against the original local payload.
The scenario also rejects new fatal kernel diagnostics. It does not claim that
writes interrupted by terminal container cancellation are durable.

Firewall restoration is the first unconditional cleanup action, including
partial rule installation. Both directions are attempted with bounded iptables
lock/command waits. Cleanup then reaps workers and unmounts probe superblocks;
cleanup failures fail a successful body and are logged without replacing an
already-failed body. No lazy unmount hides leaked work.

## Existing terminal cases

The existing cancellation scenarios retain `timeo=300,retrans=2`, their forced
stop/init-exit/lock/mount-race/restart ordering, diagnostics and timing checks.
Their default mounts must be hard. The fixture retains scheduling cost 50;
there are 71 examples (20 for v3 and 17 for each v4 minor version).

Quick checks render and register the actual Ruby fixture, exercise parsing,
cleanup failure precedence and syscall-oracle helpers, and compile the C helper
with strict warnings. They do not prove guest behavior. Running the VM suite,
including the unchanged native legacy selector, requires the separately approved
build/test stage and the matching kernel/daemon packages.
