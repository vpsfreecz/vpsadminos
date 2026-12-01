# Ruby namespace support

`namespace-support.patch` provides the timer controls and Linux PID-namespace
fork operations used by libosctl.

The four timer exports let libosctl stop and join Ruby's internal timer thread
around namespace operations that restrict threads or shared filesystem state,
including user- and mount-namespace entry. This addresses the extra internal
thread introduced in Ruby 3.3, described in
[Ruby issue 20237](https://bugs.ruby-lang.org/issues/20237). The controls stop
only the timer; other Ruby, ractor or native threads can still prevent a
restricted operation. The legacy non-PID wrappers retain this behavior.

PID namespaces need a combined namespace transition and fork. The Linux-only
`rb_fork_pid_namespace(void)` entry creates a new PID namespace through
`OsCtl::Lib::Sys#fork_pid_namespace`. The separately probed
`rb_fork_in_pid_namespace(int fd)` enters an existing PID namespace through
`OsCtl::Lib::Sys#fork_in_pid_namespace`. Both share Ruby's ordinary fork
implementation, hooks and block completion.

Both `unshare(CLONE_NEWPID)` and PID `setns` change the namespace for future
children without moving the calling process into it. Restarting Ruby's timer
while that namespace differs from the caller's active PID namespace fails with
`EINVAL`. Ruby retains the already-joined timer handle after that failure, and
the next timer stop tries to join it again. The reduced unpatched runtime
reproduced this sequence with `unshare` and blocked in the join at its next
fork.

The glibc change explains how this invalid thread use can become a hang. In
glibc 2.42-103, successful join leaves a negative thread ID in the cached
descriptor; after reuse and failed creation, a later join can reject it with
`ESRCH`. In glibc 2.44-57, creation initializes a separate `joinstate` before
attempting to create the thread. Failed creation leaves that state joinable,
and a later join can wait for a thread that never started. This comparison
describes the libc source paths; it does not establish a regression for valid
pthread callers or a measured result on an older deployment.

Checking the failed restart alone cannot complete namespace setup: raising the
error aborts the operation, while continuing leaves Ruby without its timer.
The compound entries select the PID namespace only after Ruby has stopped its
timer and joined exiting threads. The parent restores its saved namespace for
children before normal Ruby parent hooks restart the timer. The child runs
normal Ruby child hooks in the selected namespace after the parent's release.

Both entries deliberately bypass overrides of `Process._fork`; ordinary Ruby
fork dispatch is unchanged.

Use the named operations in disposable helpers whose active and pending PID
namespaces initially match. Use the corresponding compound fork for PID
transitions instead of a separate PID `setns` or `unshare`. These entries
cannot repair a Ruby process already affected by a failed timer restart.

The existing-namespace entry duplicates the caller's IO descriptor with CLOEXEC
before suspending Ruby and leaves the original IO owned by its caller. Both
entries save the parent's namespace while its original proc mount is
accessible. Each namespace fork attempt uses one private CLOEXEC socketpair:
before core child hooks, the child waits using syscalls for a one-byte release
from the parent after successful namespace restoration. EOF, an invalid byte
or a read error other than `EINTR` exits the unreleased child without running
core child hooks or the payload. Reads and sends retry `EINTR`. The parent
sends with `MSG_NOSIGNAL`; a failed send prints a diagnostic and leaves child
status to the caller's normal wait.

Open, duplicate, channel and namespace-selection errors raise with their
syscall errno after any required Ruby restoration. Fork errors restore the
parent's pending namespace before ordinary Ruby error handling and retry.
Failure to restore that namespace is fatal: the disposable caller prints the
syscall/errno and exits, closing the release socket so the child exits before
its payload. The operation never kills an existing server or container cgroup.
After a successful release, normal caller waits and process ownership apply;
arbitrary later external SIGKILL is outside this handoff. Libc atfork callbacks
retain their ordinary behavior.

Saved, duplicated and channel descriptors close in both branches before the
Ruby block. The target and saved parent namespace descriptors remain pinned
across restored fork retries; only the release socketpair is recreated. The
create entry yields child PID 1; entry into a live existing
namespace normally yields a PID greater than 1. Both return the child's
parent-visible PID to the parent. Invalid descriptors, wrong namespace types,
permission refusal and a namespace whose init has died remain errors.

Exportfs Exec opens all five namespace handles in its first helper, enters PID
through the compound operation, then enters MNT, NET, UTS and IPC inside the
payload in that order. Its intermediate waiter stays outside those namespaces.
Container top/htop retains the pinned PID handle and process-identity recheck,
enters PID through the compound fork, then unshares the mount namespace, mounts
proc and execs the selected program in the payload. Both keep their original
waits, statuses and terminal/process-group behavior; host top/htop is
unchanged.

The native extension probes creation and existing-namespace entry separately
and registers each operation only when available. Create-only Ruby does not
satisfy the entry capability. Spawn, Exec and container top refuse missing
support before their first process/namespace/cgroup effects; unrelated
consumers retain their existing Ruby requirements. There is no raw-fork or
legacy PID fallback. Production uses the same capability-bearing
`ruby_vpsadminos` for native build and runtime. Roll back the complete
package/generation together; matching upstream Ruby versions alone do not
make an extension usable with old Ruby. The named exporter development shell
keys its gem directory by that Ruby output and uses it explicitly for Bundler.

After building the candidate Ruby and extension, the opt-in RSpec batch is:

```sh
cd libosctl
LIBOSCTL_PID_NAMESPACE_TESTS=1 bundle exec rspec spec/libosctl/pid_namespace_fork_spec.rb
```

Run it in a disposable Linux process with the required PID, mount, user and
network namespace privileges, such as a suitably configured user namespace. The
batch covers new and existing PID namespaces, parent restoration, caller IO
ownership, descriptor closure, blocks/exceptions/status, thread creation and
later ordinary forks. It also checks legacy non-PID transitions in disposable
descendants. Each example establishes process-group ownership before starting
its workload and reaps owned children. A separate opt-in top helper case runs
a finite command with a private proc view; it does not certify
interactive-terminal behavior. Fork, restoration and release-channel failure
paths retain structural coverage unless explicitly exercised; source and mock
checks are not kernel/runtime proof.

The separate `osctl-exportfs/mount` VM case must still complete all five
original examples, including running-server add/remove; source or compiled
regression success is not that acceptance. Results from older create-only
producers do not certify the changed shared transaction.
