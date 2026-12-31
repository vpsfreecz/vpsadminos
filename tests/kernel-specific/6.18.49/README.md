# Tests owned by Linux 6.18.49

These registrations import shared test sources and force Linux 6.18.49. They
remain directly runnable without the `ci` tag, preserving the release contracts:

- full v1 CPU view and `kernel/cpu-view/cgroups-v2-6.18.49` keep the ordinary
  eight-possible-CPU matrix, including both above-host quota contexts; stable
  portable v1 and shared v2 omit only those contexts at definition time;
- both memory-view tests retain their full native/compat, host-swap and
  zero/finite/unlimited swap matrices, including newer zero-buffer/slab
  expectations that differ from stable;
- namespace and direct-start tests retain syslog/tracing namespace identity
  checks; the stable direct-start companion omits that loop pending independent
  namespace-join qualification, not because log isolation proves identity;
- tracing, instrumented container execution, selftests and systemd eBPF retain
  the tracing namespace, container BPF policy and kernfs visibility contracts;
- large-folio, UID/GID mapping and mapped-only file-capability tests retain the
  Linux/OpenZFS pair and their complete data/capability oracles; and
- the promoted-clone send test retains cyclic parent/clone refusal.

Ordinary default CI uses distinct `kernel/cpu-view/cgroups-v1-portable`,
`osctl/ct-exec-v1-portable`, `osctl/ct-exec-v2-portable` and
`osctld/direct-start-portable` IDs. The exec companions retain every helper
operation, including `cat`, protected mounts, restart confinement, output/status
and networking, excluding only trace setup and ensured teardown. Direct-start
retains lifecycle, socket-denial, victim/host protection and cleanup checks.
New portable parents use scheduling cost 10 until comparable successful
whole-parent evidence supports another band; existing parent costs are retained.
`kernel/loadavg` is already shared and inherits the ordinary profile, rather
than being owned here. Shared v2's wide native-affinity fixture and syslog
content/isolation fixture remain identity-checked stable/r1 tests.

Run an entry with `./test-runner.sh test TEST-ID` from the repository root,
without `-t ci`, for example `kernel/cpu-view/cgroups-v2-6.18.49#*`. Explicit
selectors do not inherit CI membership. Manual `ci-unstable` changes the global
inherited profile, not tags or these exact fixture overrides.

The promoted-clone test runs only `rsend_008_pos`, with a five-minute limit on
the test body. A hang, unexpected success, unrelated failure or skip does not
pass. When stable changes, migrate or retire each registration only after
checking its source contract and qualifying unchanged assertions. Do not move
these assumptions to a new kernel/OpenZFS pair automatically.
