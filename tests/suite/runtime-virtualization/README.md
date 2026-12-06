# Runtime resource virtualization tests

These tests compare Linux resource views and runtime defaults inside vpsAdminOS
containers. They cover x86_64, Ubuntu's moving `lts` image, explicit Ubuntu 24.04,
and rolling Arch. Ubuntu 24.04 runs on cgroups v1 and v2; latest Ubuntu LTS and
Arch run on v2. These choices describe suite coverage.

## Selection and preparation

Run from the repository root:

```sh
./test-runner.sh ls -t runtime-virtualization
./test-runner.sh test --jobs 1 -t runtime-virtualization
./test-runner.sh test 'runtime-virtualization/cgroups-v2#arch-node'
./test-runner.sh test 'runtime-virtualization/native-image@arch-v2#arch-native-image'
```

Use a separate `--state-dir` for independent runs. The full selection has 34
script instances in six VMs. Each VM has four CPUs, 16 GiB RAM and a 32 GiB sparse
pool disk. The ordinary v1 and v2 registrations have 8 and 22 scripts,
respectively, and run two scripts concurrently. Four Native Image registrations
each run one script in a separate VM. `--jobs 1` runs the six
VMs sequentially. Leave stop-on-failure disabled when collecting the full matrix.

Each script creates its own container, DHCP identity, installation, compiler
outputs, limits and result directory. It refreshes package metadata and installs
its tools during setup. Controls reuse that same installation. Workload execution
does not download dependencies. The source receipt records the requested image
tag, resolved container identity, actual `/etc/os-release`, installed packages,
repositories, vendor metadata/checksums and tool versions. Moving repositories
can remove old packages; these receipts identify an execution without promising
byte-identical replay.

Script prefixes are `ubuntu-lts`, `ubuntu-24_04` and `arch`. Suffixes are
`interfaces`, `dotnet`, `hotspot`, `graal-jvm`, `native-image`, `go`, `node` and `beam`.
Only `ubuntu-24_04` also has `dotnet-regression`, for exact .NET 10.0.11 and 10.0.12.
Every script can be selected independently.

| Family | Installation and observations |
| --- | --- |
| .NET | Ubuntu .NET 10; Arch's current official default. Build a BCL-only probe using that script's SDK, without NuGet dependencies or an apphost. Exact runtimeconfigs disable roll-forward. Server GC, Workstation and ProcessorCount controls have separate examples. |
| HotSpot | Ubuntu JDK 21 and 25; Arch's current default JDK. Record actual processor, heap, GC and thread policy. Serial GC is valid. |
| Graal JVM / Native Image | Independently install current stable Graal CE for Java 25 in each script. Native Image compiles inside that distro with compatibility ISA; builder heap options do not set runtime heap policy. |
| Go | Explicit Ubuntu 24.04 uses Go 1.26; latest Ubuntu LTS and Arch use their current distro defaults. Record actual GOMAXPROCS, GC and memory policy. Unlimited and finite default GOMEMLIMIT policies remain visible; a separate 96 MiB control checks the explicit setting. |
| Node | Explicit Ubuntu 24.04 selects upstream Node 24 LTS with release-key/checksum verification. Latest Ubuntu LTS and Arch use distro defaults. Record V8/libuv identity, CPU and memory queries, heap limits and two explicit Workers. |
| Erlang / BEAM | Install current `erlang-base` on Ubuntu or `erlang-core` on Arch through the normal distro repositories. Record exact ERTS and separate OTP versions, online/created schedulers, logical CPU visibility, GC progress and process memory/heap words. Defaults and a named `+S 1:1` control have separate examples. `max_heap_size` is a per-process policy in words, not a VM-wide heap cap. |

BEAM covers Ubuntu 24.04 on cgroups v1/v2, latest Ubuntu LTS on v2 and Arch
on v2. Each fresh installation records its resolved versions. Local source
checks do not establish distro or kernel compatibility.

## Limits, controls and failures

The host must expose online CPUs 0-3 and possible CPUs 0-255. The test asserts
those values and records them explicitly; duplicate QEMU SMP options mean the
ordinary launch metadata omits topology fields. The stable kernel stays selected.

Setup uses a physical two-CPU cpuset, no finite CPU quota, 2 GiB RAM and no swap.
Native Image compilation runs only in its dedicated registration, with a verified
8 GiB container limit, zero swap and a 6 GiB compiler JVM heap. Each measurement
resets its own limits. The runner tears down that whole VM before releasing its
reservation, including when container cleanup fails; heavy builds never share a
VM with another script.

The principal measurement has 200% quota, physical cpuset 2-3, virtual CPUs 0-1,
1 GiB memory and zero swap. Heap-sensitive runtimes also run at 512 MiB. Unlimited
controls remove those limits; a process watchdog enforces a deadline and a 2 GiB
RSS safety threshold without changing the visible controller limit. Workloads
touch pages, check exact deterministic results and complete bounded concurrent
work. Task, memory, controller and kernel-log observations accompany each result.

Raw interfaces have separate cpuset-only and fractional-quota cases. The short
affinity-buffer example is a strict positive. The inspected stable kernel rejects
an 8-byte affinity buffer before considering the smaller virtual mask, so that
example and affected CoreCLR defaults may fail. Wide-buffer results and named
controls remain independent. Do not turn these failures into expected failures,
skip them, or add default CPU/heap overrides to make them pass.

Setup/install/build failures are reported before runtime qualification. A runtime
that exits before producing JSON remains a failed positive with its raw output.
Results and receipts are kept beneath the existing test state directory's
`runtime/CONTAINER_ID/`; stdout/stderr use ordinary `.log` files. Automatic failure
diagnostics also retain each named script's separate snapshot. A kernel BUG/Oops
can invalidate the shared VM and abort peers; ordinary example failures do not.
Owned cleanup runs even when setup or a context hook raises. If native container
cleanup cannot be verified, its identity and error remain visible, existing peers
finish their work, and later scripts allocate no new containers in that VM.

The suite has a dedicated `runtime-virtualization` tag. It has not been added
to existing automatic CI selections while strict baseline cases are known to
fail. Keep those assertions strict when reviewing future CI inclusion.

## Updating the suite

Maintain installation tracks in `install.sh` and `install/runtime_install.py`.
Review current distro/vendor availability and the runtime's resource-selection
behavior when changing a track. Keep the two historical .NET releases until an
intentional coverage decision retires them. Preserve upstream license notices
and package/vendor integrity checks when changing installation recipes. Probe sources and family assertions
belong in their family directories; shared setup/resource handling stays in
`common.rb`, with Nix registrations in `common.nix` and `cgroups-v*.nix`.

Run syntax/style, source compilation and focused helper checks before the VM
batch. Use the existing runner for real execution and inspect preparation before
realizing it. Unexpected local kernel builds require cache diagnosis. Report
actual installed versions and pass/fail/unrun results; package availability or a
local source check does not establish guest compatibility.
