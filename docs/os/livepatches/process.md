# Kernel livepatch release process

This page is the maintainer process for vpsAdminOS kernel livepatches. It
describes how a numbered release is authored, built, qualified, published and
retired. The page for the target kernel records the release-specific facts,
eligibility and current qualification status. Start a target page from the
[release template](template.md).

The implementation authorities are the [catalog and normalizer][catalog-lib],
the [target-bound producer][producer] and the [runtime manager][manager]. This
process does not replace their validation.

[catalog-lib]: https://github.com/vpsfreecz/vpsadminos/blob/master/os/livepatches/lib.nix
[producer]: https://github.com/vpsfreecz/vpsadminos/blob/master/os/packages/livepatch-module/default.nix
[manager]: https://github.com/vpsfreecz/vpsadminos/blob/master/os/modules/services/livepatches/default.nix

## Release model

The unmodified target kernel is the native state. Public livepatch releases for
Linux 6.12.113 are numbered `6.12.113.1`, `6.12.113.2` and so on. A numbered
release is normally a batch of related fixes, not one release per fix. Each
release builds one immutable module with `replace=0`.

Load a release set as one exact, contiguous root-to-tip stack: native, `.1`,
`.2`, through the selected tip. A later module remains additive. It transitions
only the functions it contains and leaves functions owned solely by earlier
modules active. This reduces the affected-function and build surface of each
increment compared with a growing cumulative module, but it does not prove
that activation is faster or safer. Transition latency depends on live stacks,
tasks, callbacks and system state. Make a latency claim only after measuring an
additive candidate and the relevant cumulative baseline under the same load.

Two releases may patch the same function only through a declared successor.
The successor must:

- name the exact predecessor owner;
- implement the semantic union of the inherited and new fixes;
- list all inherited and new fix and oracle IDs for the function; and
- load above the predecessor while the predecessor remains enabled.

An undeclared overlap, skipped ordinal, branch or cross-target lineage is an
error. Roll back newest first. After removing the tip, retest every oracle
owned by the newly exposed predecessor set. Never disable or remove an older
owner while its successor remains loaded.

A reboot into an approved native-fixed kernel starts a new epoch and compacts
the stack. The target page records the maximum qualified stack depth for the
current epoch. There is no universal stack-depth limit.

Module names are derived, not chosen:

```text
lp_<base-no-dots>_<ordinal>_<inputDigest12>
```

For example, the base component of a 6.12.113 release is `612113`. The digest
binds the normalized semantic, target, builder and lineage inputs. Do not use a
derived module name as the release identity.

<a id="ordered-fix-stages"></a>
### Ordered fix stages

Use consecutive additive batches when a complete fix requires ordered
transitions. For example, an earlier batch can establish lifetime handling
before a later batch enables new lookup behavior. Require full normal
convergence of each batch before loading its successor. Keep predecessors
enabled until their descendants are removed, and reverse the stages newest
first.

Give each stage truthful source provenance and fix/oracle ownership. Document
which intermediate stages provide only part of the correction and which release
first completes it. Qualify every forward and reverse boundary, including
failure and recovery while an earlier stage remains active. Splitting a fix
across batches establishes order; every stage still requires a valid old/new
transition argument and artifact qualification.

## Repository unit

Group releases by kernel version, with one subdirectory per batch ordinal:

```text
os/livepatches/batches/<kernel-version>/<ordinal>/
├── default.nix
├── series.nix
├── fixes/
│   └── <fix-id>.nix
├── patches/
│   └── <patch-id>.patch
└── qualification/
    ├── default.nix
    ├── oracles/
    │   └── <fix-id>.nix
    ├── helpers/
    │   └── <fix-id>/        # only when several helper files justify it
    └── validators/
        └── <fix-id>/        # only when several validator files justify it
```

The public release ID is `<kernel-version>.<ordinal>`. For example,
`os/livepatches/batches/6.12.113/1/` contains release `6.12.113.1`. Kernel
directories use dotted numeric versions; ordinals are positive integers.
Version components and ordinals must have no leading zeroes. Discovery requires
the descriptor's `kernelVersion` and `release` to match the path and rejects
unexpected entries.

`default.nix` separates the producer batch, qualification and documentation
reference. Only the batch enters producer identity and module bytes.
Qualification code, helpers, validators and documentation links do not. A
change confined to those inputs must not rename or rebuild the module. Put
an optional release-only flake check in `qualification/check.nix`. The function
receives `{ pkgs, plan, ciTools }` and returns the derivation for
`livepatch-qualification-<release>` (with dots replaced by underscores). The plan
covers the kernel's stack through that ordinal. Keep reusable framework checks
outside the release directory.

`series.nix` is the sole authored patch-order authority. Patch filenames and
directory order never determine application order. The catalog discovery in
[`batches/default.nix`][catalog] imports numbered directories deterministically;
there is no handwritten release registry.

[catalog]: https://github.com/vpsfreecz/vpsadminos/blob/master/os/livepatches/batches/default.nix

Use stable fix and patch IDs. A flat `fixes/<fix-id>.nix` descriptor owns:

- the fix ID and provenance status;
- the canonical source repository and full commit;
- applicable CVEs;
- prerequisites;
- affected object/function pairs;
- its unordered set of patch IDs; and
- its oracle IDs.

`series.nix` maps each patch ID to one flat patch file and all owning fix IDs.
Normalization checks the descriptor-to-series relation in both directions,
requires every patch file exactly once and requires one oracle manifest for
each selected fix whose descriptor declares targeted oracle IDs. A descriptor
with an empty oracle-ID list must not have a manifest. Shared prerequisite
patches name every affected fix. A single helper or validator stays flat in
its manifest; add a fix-named support directory only when several files need
grouping.

Payload files must be unmodified, canonical `git format-patch` output. The Git
whitespace attribute applies only to patch files in numbered batch `patches/`
directories, where format-patch context bytes would otherwise look like source
whitespace errors. It does not relax whitespace checks for ordinary source or
for patch files elsewhere in the repository.

Before accepting a payload, compare it byte for byte with the reviewed
authority. Record and verify its SHA-256 checksum, Git blob ID and stable patch
ID, then apply it to the exact target source with zero fuzz. Also require the
producer's materialized patch input to match the repository file exactly.

Replacing a reviewed payload requires all of those checks again. The resulting
module identity and structured manifest, inspection and closure must remain
unchanged. If any check or identity changes, treat the replacement as a new
payload candidate and repeat the applicable build, review and qualification.
Whitespace normalization is not an editorial exception for payload files.

After publication, do not change a release's fixes, patch bytes, order,
framework or lineage. Publish the change as the next ordinal. Correct prose or
qualification without changing the producer batch.

### Retiring a kernel

When a kernel leaves the catalog, remove its entire numbered stack under
`os/livepatches/batches/<kernel-version>/`, its page at
`docs/os/livepatches/<kernel-version>.md`, and its `Linux <kernel-version>`
entry under **Kernel livepatches** in `mkdocs.yml`. Keep the process, template,
shared tests and framework. Packages, checks and qualification rows follow the
remaining registrations; an empty numbered catalog is valid. This removes
options from future configurations, not live patches from running machines.
Revert the whole retention change to restore a retired kernel and its files,
including every numbered build/pin and required shared recipe/patch inputs.
Retention stays version-based and keeps all build revisions and both ZFS modes
until the whole version retires. It never removes deployed boot generations or
cache roots needed to manage active modules or recover an older boot.

A deployable legacy or eBPF range payload owns its record and source in
`os/livepatches/legacy/<name>/` or `os/livepatches/ebpf/owned/<name>/`,
respectively. Keep private helpers and fixtures there, and leave independent
examples outside those roots. Maintenance uses the same version predicates as
deployment: keep a payload while another supported kernel still matches, and
remove it with its last matching kernel. It does not sweep disabled examples,
open-ended eBPF programs or payloads that already had no targets. See the
[kernel update process](../kernel-updates.md) for catalog and package data.

## Authored and derived identity

Reviewers must be able to tell which values a maintainer chose and which values
the build derived.

Authored identity includes the release and stable fix/patch/oracle IDs,
provenance commits and status, CVEs, prerequisites, affected functions, ordered
series, expected closure, predecessor declarations and payload revision.

Derived identity includes the normalized input digest, module name, patch and
module hashes, exact configured-kernel target, store paths, deriver,
requisites, inspection and closure evidence. Generate these values from the
current candidate. Do not paste them into descriptors or maintain current
producer paths, module names, target IDs, profile counts, or module/evidence
checksums as source goldens.

The producer emits the module together with its normalized manifest,
structured inspection, closure evidence, generated release header and raw
build evidence. Treat `livepatch-evidence/build.log` as a per-realization audit
record. Its raw bytes are not cross-run identity and must not be compared with
an earlier tracked hash.

## Backport selection and livepatch safety

When the task is to discover and select security fixes from a stable release
range, first use the [security backport selection guide](security-backports.md)
and obtain approval for its exact fix groups. Use this process to create and
qualify a batch from the approved fixes. An already selected exact fix enters
this process directly unless it affects KVM. Every KVM request, including an
exact supplied fix, follows the selection guide's
[KVM default and opt-in policy](security-backports.md#kvm-default-delivery-and-opt-in-feasibility)
first. Do not add a KVM fix to a batch without the explicit user opt-in and
completed feasibility receipt required there.

Every authored batch records its addressed issues on the existing target page
using the [target-page template](template.md). The coverage index summarizes
source coverage and the recorded qualification and operator status, with the
linked release sections and fix descriptors as authorities. Per-node activation
requires separate runtime evidence. Link the first complete, effective
correcting release. An additive successor does not replace that first release,
and an ineffective earlier attempt does not qualify as the correction.

Source provenance and newer-kernel evidence select the backport. Record the
source repository and full commit, prerequisites, affected functions, source
review, target applicability and expected emitted closure. This input review is
not a livepatch qualification profile.

Livepatch qualification tests the exact target-bound artifact and its livepatch
mechanics. It covers artifact, target and closure admission, platform admission,
safe load and convergence, representative busy progress, truthful failure and
recovery behavior, supported rollback, and fatal-noise refusal. It does not add
vulnerable or corrected bug reproduction, bug-specific failure injection, or a
native-fixed comparison. A separate kernel-fix investigation may provide
selection evidence, but it does not silently become a livepatch release gate.

vpsAdminOS does not control the workloads users run in containers, including
KVM VMs. Livepatch qualification must demonstrate clean forward and supported
reverse transitions, continued ordinary workload progress, and system stability
while those workloads keep running. Normal livepatching must not depend on
stopping, resetting, restarting or recreating user workloads, denying their
device access, or proving that no earlier bad state exists.

A preventive livepatch protects future execution; it does not repair damage
from earlier failures. Keep known failures under the existing recovery
procedure. If source or artifact analysis shows that a correction cannot
transition safely without controlling user-owned workloads, treat it as
unsupported for livepatching under that operating contract.

A fix declares a qualification manifest only when its targeted operation is
deterministic, self-contained, directly relevant to an affected path, useful
through the complete forward and reverse stack, and unlikely to fail because
of an unrelated fixture. An empty `oracleIds` list is explicit and must have no
manifest. A nonempty list requires exactly one manifest with the same IDs.

Targeted profiles run on AMD by default. Add Intel only for a proved
architecture- or vendor-specific operation contract. A targeted profile
exercises ordinary affected-subsystem operation and must not reproduce the
defect, inject vulnerable state or compare vulnerable and native-fixed
behavior. Exact artifact inspection proves selected functions and module
closure. The eight generic rows prove livepatch mechanics and ordinary system
progress on AMD and Intel. Targeted rows add affected-path evidence where the
criteria above are met, while ordinary CI remains the broad regression gate.
A fix without a targeted profile has no affected-path runtime claim.

### Mixed-version data compatibility

Linux livepatch transitions tasks separately; replacing a producer and its
consumer in the same module does not switch them atomically. Objects created
before a transition can remain reachable after convergence.

Fold this assessment into the existing source and batch review:

1. For each fix, inspect the diff and relevant surrounding code for changes to
   shared-object layout, initialization, field meaning, ownership, references,
   locking or lifetime. Include deferred consumers and stack objects passed to
   another task or callback. Patch size and keyword searches do not establish
   compatibility.
2. When source review shows those contracts are unchanged, record a short
   rationale with the fix ID. A local arithmetic or bounds correction can take
   this path when its surrounding code supports that conclusion. Group fixes
   only when the same rationale applies to each named fix. Do not create a
   separate report or an inventory of inapplicable categories.
3. For a changed or uncertain contract, trace the affected producers, consumers
   and surviving objects. Explain reachable old/new combinations during
   activation, supported removal and cancellation for the intended running
   builds and predecessors, including unpatched users. Identify why each is
   safe or cannot occur. Inspect DWARF/BTF layouts or disassembly when that
   argument depends on compiled layout or generated accesses. Reuse the existing
   exact-target artifacts and inspection; this does not require another build
   per fix. Normal artifact and emitted-closure checks still apply to all fixes.

The existing independent batch review checks these conclusions and examines
flagged compatibility questions in detail. Keep the rationale beside the fix's
existing source review and link evidence where needed. This gate alone adds no
separate reviewer pass, custom test infrastructure or longer qualification
campaign. Existing ordinary workload profiles support the analysis; they do not
replace it. Successful compilation, function coverage, normal convergence or a
clean soak cannot settle an unresolved compatibility question. An empty
`oracleIds` list does not waive source assessment.

By default, exclude a fix with a clear source-level incompatibility before
building. Bound deeper work to the identified compatibility question. If it is
unsafe or remains
unresolved after source and relevant artifact review, warn the user and exclude
the fix from the candidate by default. Name the fix, the limitation or missing
evidence and the protection left out. Reassess dependent fixes before including
them. Do not automatically start an open-ended investigation or adaptation,
prescribe a native kernel update or reboot, or expand the task into that work.

The user may explicitly grant an exception for a named fix or fix group,
authorizing further work or inclusion despite the stated limitations. Record
the approval, its scope and the accepted risks or missing evidence in the
existing release evidence. Keep the compatibility assessment truthful: an
exception does not establish safety, bypass artifact or kernel admission checks,
or authorize rollout. Without that exception, unresolved compatibility prevents
inclusion even when runtime qualification passes.

<a id="preserve-a-supported-boot-target"></a>
## Configured kernel and running boot

The final system configuration selects `config.boot.kernelPackage`. The
livepatch producer uses that package's source, development output, kernel
configuration, `vmlinux`, `Module.symvers`, compiler and built-in module inputs.
`boot.kernelVersion` and `boot.kernelBuildRevision` (default 1) select its complete
immutable build definition. The kernel's pinned nixpkgs supplies its producer
stdenv, native helpers and kpatch builder; current OS pkgs continue to provide the
runtime manager, services and inspection tools. There is no separate livepatch
compiler, nixpkgs or target option. OS-only nixpkgs updates must preserve the same
selected kernel build inputs. This applies to vpsAdminOS alone and to
configurations that supply their own Nixpkgs or kernel settings. A custom kernel
must carry a valid selected-build binding. A prebuilt staged image without its
original build binding cannot be assigned a catalogue toolchain; preparing its
sources with current tools does not establish how the image was built. Local
source snapshots compiled through the selected pinned set may carry that
environment binding, but still require qualification.

The build obtains these inputs through Nix; operators do not supply development
artifacts from running nodes.

A running kernel can remain in use while the system switches to a newer
configuration. Build the livepatch against the kernel selected by that new
configuration and qualify it on the older running build. Store paths, whole
kernel-image bytes and ELF notes can change without changing the code or ABI
needed by the livepatch. The manager does not compare those values for
admission.

Compatibility still depends on the patched code and its dependencies. The
kernel enforces module architecture/release checks, configured symbol-version
checks, symbol and relocation resolution, and livepatch loading and
transitions. These checks do not establish semantic compatibility by
themselves. Review the affected code and ABI, then verify load, operation and
reversal on the intended older boot. Never force a module load or transition
to bypass a refusal. Follow the
[older-boot qualification procedure](#verify-an-older-boot-with-newer-userspace).

Each generation carries modules derived from its configured kernel. A changed
build can produce a different module identity for the same authored release.
Retain a generation that can manage any previously loaded module. A newer
generation reports and refuses an unknown module without adopting or unloading
it; follow the [configuration rollback procedure](#status-and-configuration-rollback).
Numbered release links continue to use the actual booted generation's module
tree.

A published compatibility variant applies only to its recorded canonical target
ID. The catalogue validates every declaration before selecting matching targets,
so malformed declarations fail even when they name a different target. Matching
targets retain exact checks of canonical module, input and manifest identities
and retained artifacts. A different configured target gets its own canonical
module without inheriting the older pair's equivalence claim. Keep the old
generation to manage modules already loaded from it. The new manager reports and
refuses an unknown identity without adopting it or changing its state. Evaluating
a new target does not qualify its artifacts or its transition from an older boot.

## Prepare a candidate

1. Select the supported kernel version and build revision through the final
   vpsAdminOS configuration. Its actual `boot.kernelPackage` supplies the
   producer inputs described above. Include the build's immutable nixpkgs pin,
   recipe, kernel settings and built-in module choices when evaluating the
   candidate; record current userspace separately.
2. Confirm that the target release page covers the selected kernel and intended
   running builds. For an older boot with a newer configuration, review the
   affected code/ABI and include that upgrade path in qualification. Matching
   version strings alone do not prove compatibility.
3. Record authoritative provenance, prerequisites and affected functions in
   each fix descriptor. Review the complete source change and its transitive
   emitted-function closure; do not infer the livepatch closure from the source
   function named in a commit message. Include the proportional
   [shared-data assessment](#mixed-version-data-compatibility) in that review.
4. Put every payload in `patches/` and declare the one application order in
   `series.nix`. Check descriptor/series ownership and patch IDs in both
   directions.
5. For each fix with targeted oracle IDs, add one fix-local qualification
   manifest. The profile must satisfy the targeted-operation criteria and
   exercise ordinary real-subsystem operation through the applicable safety
   boundaries. Keep `oracleIds = [ ]` and omit the manifest when those criteria
   are not met. Keep backport-selection evidence on the target page or in
   reviewed release evidence, not in the executable manifest.
6. Normalize and build the release against the current configured target. The
   producer must use non-replace mode and must produce the expected target-bound
   module and structured evidence.
7. Compare the manifest, inspection and closure. Review every emitted
   replacement, symbol position, livepatch relocation, import, callback,
   changed object and generated release-level function. Missing, extra or
   ambiguous entries fail the candidate. Resolve any shared-data question that
   depends on compiled layout or accesses using the same artifact inspection.
8. Before batch readiness, compare the target page's coverage index and release
   section with the final fix descriptors and ordered payload ownership. They
   must identify the same immutable fix, source and payload mapping. An
   explicitly verified later CVE association may enrich a published page while
   its original producer CVE metadata remains unchanged.

The [downstream patch-series policy](../patch-series-policy.md) applies to the
payload and repository history. Fold development repairs into their logical
owner, remove obsolete WIP/fixup history and preserve truthful provenance.
Run the repository's mandatory independent review after the intended history is
consolidated and quick checks pass.

## Dependency and rebuild decisions

Derive the candidate from the final configuration after dependency changes.
Compare its producer inputs and emitted artifact with the accepted candidate.
When the configured kernel build changes, include the older running build in
compatibility qualification before deploying the livepatch to it. Adding a
revision does not rewrite revision 1 or create a new uname/livepatch ordinal.
Keep the complete earlier definition and its required cache inputs while it
remains supported. A newly pinned bootstrap baseline with unknown historical
provenance requires new qualification and does not establish an old artifact's
identity.

| Change | Required response |
| --- | --- |
| Documentation, qualification profile, oracle, helper or validator only | Keep producer identity and module bytes unchanged. Re-run the affected qualification or documentation checks. |
| Payload bytes, patch order, affected-function declaration, payload revision or semantic-union lineage | This is a semantic payload change. Before publication, rebuild and qualify it as a changed candidate. After publication, use a new ordinal. |
| Livepatch release framework or kpatch builder | Derive a new current candidate and inspect the complete emitted closure. Any changed module or closure needs fresh qualification. |
| Selected kernel nixpkgs pin, build revision/recipe, compiler, binutils, kernel package/configuration, built-in module input or another target-build dependency | Evaluate the final configured producer. If its inputs or artifact change, capture and qualify the new realization, including the intended older-boot/newer-configuration path. |
| Module already loaded from an earlier generation | Retain that generation for managed removal. A new generation must not adopt a different module identity. |

Record the candidate's source/input graph, deriver and requisites and compare
the normalized semantics. Reuse artifact checks only for an unchanged producer
and realization. Successful loading on another compatible kernel does not
change the module's captured build identity or transfer another artifact's
qualification results.

## Capture and qualification

Capture one successful build realization, then verify every consumer against
that capture. The capture contains the ordered release set and, for each member,
the module bytes, manifest, inspection, closure, exact target, deriver and
requisites. A workflow row must rehash and validate the capture before it uses
the module. It must not independently discover or rebuild a different current
producer and call the result equivalent.

The capture artifact carries identity and verification evidence. CI transfers
Nix store objects separately. After local verification, the capture job checks
the producer count and complete recursive requisite set against the capture,
copies those exact closures to the signed vpsAdminOS binary cache, and retains
each producer in the branch's `-livepatch` profile generations. Before other
jobs can use the capture, it verifies public availability and signatures for
the whole closure and compares each producer's NAR contents, hash, size,
references and deriver with the local object.

Consumer jobs realise the exact captured producer paths with fallback disabled,
then verify the module and evidence. Cache availability does not permit an
equivalent rebuild, a different producer or weaker capture checks.

Full canonical plan and capture files remain the provenance authority. Generic
qualification code validates all sets, members, rows, counts and coverage
relations before deriving an in-memory context. The context contains the unique
row, its plan set and captured set, hashes of the exact plan and capture bytes,
and source and lock identities. Helpers and host validators use it for local
assertions. The canonical documents remain unchanged. Profile execution verifies
all captured artifacts before the workload and after its result, and rejects
canonical byte changes during execution. Standalone synthetic selectors and
validators check structure, bindings and oracle evidence; they do not prove
store realization or production admission. Final aggregation requires every
canonical matrix row.

The stable maintainer entry points are:

```sh
tools/livepatch/discover.sh --plan livepatch-plan.json --matrix livepatch-matrix.json
tools/livepatch/capture.sh --plan livepatch-plan.json --output livepatch-capture.json --evidence-dir livepatch-evidence
tools/livepatch/verify.sh --plan livepatch-plan.json --capture livepatch-capture.json
tools/livepatch/verify.sh --plan livepatch-plan.json --capture livepatch-capture.json --row-id ID --result result.json
tools/livepatch/run-profile.sh --plan livepatch-plan.json --capture livepatch-capture.json --row-id ID --state-dir DIR
```

These commands use the canonical layout: `livepatch-capture.json` and the
`livepatch-evidence` directory are siblings. Direct verification and profile
execution check only that directory; they do not search for another evidence
location. If the evidence directory has another name or location, pass its
exact path with `--evidence-dir` to both `verify.sh` and `run-profile.sh`.
When relocating canonical evidence, move the capture file and evidence
directory together under their canonical names or use the explicit option.

Schema-1 qualification plans require a positive integer
`targetRequirements.kernelBuildRevision` on every set. The schema version is
unchanged, but older schema-1 plans can lack this required field. Preserve
historical documents unchanged and read them with the tools from their producing
immutable source revision. Do not insert a revision or rewrite a capture to make
old evidence pass a newer consumer.

For new qualification, use the same clean committed checkout and lock for
discovery, capture and execution. The plan and capture source revisions must
match that checkout. Before constructing a dedicated `kernel/livepatch-set` or
`kernel/livepatch-fix` machine, the consumer checks the captured release order
against the plan, selects its exact kernel build revision and requires the
configured module membership to match. For every member, the configured target,
producer, module store path and `moduleName` must equal the capture. A mismatch
stops evaluation before a VM starts.

Use `kernel/livepatch-batch@<row-id>`, `kernel/livepatch-set@<row-id>` and
`kernel/livepatch-fix@<row-id>` as the generic test selectors. The versioned
plan, capture and result contracts are public maintainer interfaces. Flake
evaluation expressions, workflow job/output names, temporary artifact paths
and internal JSON queries are implementation details.

Qualification covers these layers:

1. Static catalog checks: schema, stable IDs, provenance, patch ordering,
   function lineage, overlap declarations and oracle closure.
2. Producer checks: exact configured target, `replace=0`, module identity,
   vermagic/signature, functions, sympos, relocations, imports, callbacks,
   changed objects and structured closure agreement.
3. Generic lifecycle: admission refusals, load, convergence, idempotence,
   partial/timeout truth, module-tree ownership and supported reversal.
4. Every declared targeted fix-local profile, including predecessor profiles
   exposed at each rollback level.
5. Whole-stack loading root-to-tip and reversal tip-to-root.

### Regression tests on the livepatch target

By default, normal CI builds the latest stable configuration and runs the
complete requested ordinary test suite. Each direct-boot vpsAdminOS test
machine that selects modules for automatic loading checks its livepatch state
after the production manager runs. The complete configured stack must be
present, active and converged, and `uname -r` must report the configured tip.
The check creates a fresh `/run` marker only after it passes. On failure, it
records the reason and forces the no-reboot test VM to terminate before runit
can start a test shell. Every real reboot repeats the check. Configurations
without selected modules, configurations with automatic loading disabled, and
intentional livepatch-state fixtures keep their existing behavior.

The standalone Livepatch qualification workflow calls `livepatch.yml` to
discover and capture the selected releases. It evaluates one canonical plan,
then captures and verifies each selected producer once. On a push, changes
below `os/livepatches/batches/<kernel>/<ordinal>/` or to that kernel's
`os/packages/linux/catalog/<kernel>.nix` select its latest complete set,
including every contiguous predecessor. Multiple target changes select their
union. A catalog entry without a numbered batch selects no qualification set.
A change confined to the literal stable and/or unstable selector values also
selects none; discovery compares both Git sources and preserves all other
content when proving that exemption.

Changes confined to `nix/flake/containers.nix` select no livepatch qualification
sets. That file supplies guest module exports and template packages. Shared
bindings expose them under the fixed `container_` and `template-` names and the
existing generic template aliases. Guest checks and image tests keep their normal
selection.

Every change to `flake.nix`, `flake.lock` or shared flake bindings selects the
full retained campaign, including guest-only input additions and updates.
Discovery makes no exceptions based on the contents of these files.

Selection does not transfer previous qualification receipts. Selected and manual
campaigns still bind the entire current lock hash and source revision.

Shared kernel, ZFS, livepatch, builder and test inputs select the full retained
qualification campaign. This takes precedence when a push also changes specific
targets, while extra ordinary-test rows remain limited to those specific
targets. A push with no relevant changes produces an empty plan and skips
capture, ordinary workloads, qualification and result aggregation. Discovery
reports the reason in its output.

A manual dispatch may select exact kernel versions and their ordinary rows; an
empty manual selection runs the full dedicated campaign without an extra
ordinary row. Unknown explicit targets remain errors. Discovery uses the push's
actual before/head trees, or the default-branch merge-base for a new branch,
and checks that the checkout and plan match the event head. Inaccessible
ranges, missing source and evaluation errors fail the workflow. Moves account
for both paths. A retired target is skipped only when both trees prove its
complete batch removal; inconsistent removals fail validation.

After capture, the workflow compares each affected set with the normal CI
generation from the same source revision. Reuse requires matching source and
lock identities, automatic-load policy, target ID, ordered releases, producer
and module store paths, and module names. On a push, an exact match records
that normal CI covers that ordinary workload row. Any missing or unequal value
runs the affected-target row instead. A manual exact-target dispatch always
runs its ordinary row. This comparison selects coverage; it does not establish
that normal CI has passed.

GitHub Actions schedules ordinary regression rows as matching runners become
available, without a fixed per-matrix cap. A failed row fails the workflow
but does not cancel the other rows in that matrix.
Each row uses separate test state so a later row cannot overwrite retained
logs whose upload failed.

An affected-target row downloads the existing plan and capture, verifies them
again after transfer, and runs the eligible ordinary `ci` scripts with the
complete captured stack. Its inventory accounts for every ordinary `ci`
script as eligible or excluded and records each exclusion reason. Before a
test shell becomes ready, the boot gate checks the native target, captured
module bytes, full manager inventory, livepatch state and tip release. Every
reboot repeats the gate. Tests use the captured modules directly.

The target-compatibility registry at
`tests/test-configs/livepatch-regression-target-compatibility.json` records
ordinary-test exclusions for an exact configured target ID. For each
prerequisite exclusion, identify the exact target and script and cite source
evidence that the target lacks the prerequisite. The affected row applies the
entry only after capture verification, retains the excluded scripts in its
count-closed inventory and proves that TestRunner selected exactly the
remaining eligible paths before starting a VM. A valid target without an entry
keeps its evaluated inventory unchanged.

This registry is not a kernel-version skip list or an xfail facility. Do not
use it to hide a product failure, relax a test, or infer compatibility from a
version string. Adding the prerequisite to a future target leaves the ordinary
test eligible there.

The separately reviewed [6.12.48 ordinary scope
reduction](6.12.48.md#reviewed-ordinary-scope-reduction) applies only to its
named target and scripts. Its `target-scope:` reasons record reduced coverage,
not missing-prerequisite proof or passing tests. That decision preserves two
mandatory controls and documents the behavior left unqualified; it is not a
reusable waiver or authority for any other exclusion.

The ordinary regression overlay loads each distinct non-`vmlinux` target module
named by the selected releases before it starts the automatic livepatch loader.
This must happen in `boot.postBootCommands`, because runit loads
`boot.kernelModules` later in the boot. If a target module cannot be loaded, the
overlay records its name under `/run/livepatch-regression/`, removes the
verification marker and forces a reboot. Loading the target modules does not
qualify the stack; the complete captured-state boot gate must still pass.

Ordinary workload regression and dedicated livepatch qualification must both
pass at the final source revision. Dedicated qualification covers native and
intermediate stages, transitions, failure recovery, rollback and fix-oracle
evidence. Normal CI or the affected-target row covers ordinary workloads.
These results do not authorize integration, deployment, production activation
or rollout.

### Fast checks before a campaign

A new batch normally adds its descriptors, canonical patches, ordered series,
targeted oracle declarations where justified, and target-page facts. Reuse the
four generic profiles on both AMD and Intel/KVM, for eight rows. Add a targeted
adapter only when it meets the selection criteria above; run it on AMD unless
its reviewed operation contract is vendor-specific. Keep the shared producer,
workflow and result validators as the common implementation for every release.

Check changed interfaces in their existing owners before starting a campaign:

| Changed boundary | Existing check owner |
| --- | --- |
| Catalog, target, lineage or producer inputs | `os/packages/livepatch-module/tests/eval.nix`, followed by exact configured-target artifact inspection |
| Manager CLI, state, ordering or activation policy | Generated-manager unit in `os/modules/services/livepatches/tests/default.nix`; production-manager VM after review |
| Plan, topology, locked tools, capture/verification, profile handoff or result validation | `checks.x86_64-linux.livepatch-qualification` and the applicable batch's named check, if present |
| TestRunner fork/redirection or output ordering | `test-runner/spec/test_runner/executor_spec.rb` |

The focused qualification check exercises the actual profile command handoff,
separate controller and semantic logs, result ownership and count-closure
refusals. It includes the generated-manager unit and private VM render, but
runs no VM and excludes TestRunner. Keep the large-output and stream-ordering
regression with the executor; do not copy it into another fixture or rebuild
the runner for an unrelated release change.

Inspect the dry dependency graph before realizing a focused check. Unexpected
kernel, kpatch or livepatch producer builds stop that check for diagnosis.
Build and capture the intended target-bound module once, then verify every
consumer against that capture. Reuse passing checks only when their relevant
inputs are unchanged; retain exact derivation and input evidence for reused
Nix results.

Commit the intended source, tests and documentation, pass quick checks and
complete independent review before long integration tests or campaigns.
Diagnose a failure at its first failing interface and check the correction
there before repeating the campaign. Retain the failed attempt and its cause;
do not relax result validation to accept it.

Every later batch qualifies the whole active set, including declared targeted
profiles exposed during newest-first removal. New payload, target, builder,
lineage or emitted closure requires fresh artifact inspection and full
qualification. Evidence for native to `.1` alone does not establish production
multi-batch manager behavior. Preserve earlier receipts at their original
source revision; path or harness changes need their affected checks and new
receipts even when the module identity is unchanged.

### Verify an older boot with newer userspace

Qualification must cover the upgrade path used by running nodes. For a
userspace port, construct the deployed `staging` userspace, kernel and public
livepatch stack from their immutable inputs. Boot that system and load its
existing contiguous stack; an earlier feature branch is not the deployed
target. Then switch to the newer userspace and final configuration with
`loadOnSwitch=false`. The new generation selects its own kernel package
and the livepatch built from it. Verify that the switch leaves livepatch state
unchanged and that release links still use the booted generation's module tree.
Verify that the new manager recognizes the unchanged loaded stack. Explicitly
load the next contiguous patch, wait for convergence, run the applicable
operation and health checks, then reverse only the new patch and verify the
healthy predecessor stack. Retain the old generation for recovery. A separate
native-to-stack test may reverse the whole set to native state.

Use the [manual commands](#manual-commands) for these transitions and follow
[status and configuration rollback](#status-and-configuration-rollback) before
changing generations. Pending operations also require the
[blocker and recovery procedure](#persistent-blockers-consent-and-recovery).

Retain refusal coverage for wrong native releases, invalid module artifacts,
unknown modules left by another generation, and kernel loading failures.
A successful fresh boot into the newer configured kernel does not cover this
upgrade path. Record which older boot and newer configuration were tested;
do not infer that result from matching versions or a successful build.

### Develop aging and delay tests

Use the development aging class when a shorter campaign is useful for developing
or diagnosing the harness. It must still complete setup and admission, workload
progress, forward and reverse transitions, module removal, cleanup, health checks
and count closure. Diagnose any failure and check the correction at the failing
interface before repeating the campaign.

For final qualification, select the release aging class, run the affected quick
checks and review the final committed selection. A preliminary development
campaign is optional. Run a fresh complete campaign on that exact head, one row
at a time. A row failure does not cancel the remaining independent rows, and the
campaign still requires accepted count closure. Applicable final-head CI must
also pass before merge consideration. Activation and rollout approval remain
separate from qualification.

Choose a bounded final duration that exercises the intended condition. Record
the configured and observed durations with the results, and distinguish
development evidence from final qualification. A short run establishes no
longer-duration coverage. Keep real state checks and their failure deadlines
intact: a job timeout limits a failure; it does not provide an aging dwell.

### Test guest eligibility for 6.12.48

On x86_64 kernel 6.12.48 build 1, captured ordinary regression guests run
the check after loading the native target modules and before automatic
livepatch loading. Exact dedicated guests keep automatic loading disabled
at boot and on switch. They run the same check before starting the test shell,
and the generic and fix suites require the protected receipt for the current
boot before attempting any workload or livepatch load. This includes the
failure/recovery profile. A restart needs its own receipt.

The check binds the booted image, kernel notes and configuration, and native
module files to the approved build. It checks the ordered modules and their
bytes against the exact captured plan and set. It uses the CPU-root modalias
to check that call-depth tracking is inactive, and rejects unsupported boot
arguments or conflicting CPU and vulnerability status. Vendor, vulnerability
status, and a quiet log are not proof on their own. A wrong build, unknown
mode, failed check, or pre-existing stack stops the guest before it can
continue. Do not retry by changing mitigations or removing patches.

For refusal diagnostics, find `ACTION: livepatch-eligibility` in the machine
log. Its `RECEIPT_BASE64` field carries a bounded, encoded record that can be
matched to the boot ID, UTC time, launch, plan and capture. The machine log
retains these tagged records across starts even though the console log is
replaced. Neither the console nor the machine log can authorize a load.
Withhold credit if the receipt is missing, stale, duplicated, truncated, or
inconsistent with the launch or test steps. A positive receipt does not
replace the ordinary inventory checks, dedicated oracles, or complete campaign
evidence.

This is a test-only check for the specified image and paths. It does not
qualify a different native build, original-boot upgrades, arbitrary debug or
manual paths, or production loads. It does not establish that the check or
the full campaign has passed on real AMD or Intel/KVM guests.

### Required profiles

Run the generic lifecycle, representative busy-transition, aged-transition and
failure/recovery profiles on real AMD and real Intel/KVM hosts. These eight rows
have no fix oracle IDs and never import or run a fix adapter. Each guest first
proves its x86_64 CPU vendor, hypervisor flag and KVM identity. The lifecycle
profile loads root to tip and reverses newest first. The busy profile keeps
independent CPU, scheduler, fork/exec, cgroup-v2 migration, loopback network,
and fsync/rename/checksum counters progressing through every normal forward and
reverse convergence, then proves bounded cleanup of its own resources. The aged
profile checks the same workload during the release-selected pre-transition
dwell and records its configured and observed duration before normal forward
and reverse convergence. The failure profile requires real duplicate insertion
and enabled-tip removal to fail without changing the active tip, then follows
the normal rollback path.

Every successful generic row emits one structured
`VPSADMINOS_LIVEPATCH_GENERIC_RESULT` marker. The generic host validator binds
that marker to the planned row, set, profile, role, platform, members, forward
and reverse observations, plus the applicable busy, aging or failure facts. A zero
test-runner status without this semantic result is not accepted.

Targeted fix-oracle rows run the declared ordinary operation-safety adapters.
The planner requires exactly one targeted row for each declared oracle and
applicable platform. AMD is the default targeted platform; Intel is added only
for a proved vendor-specific operation contract. These rows never reproduce a
defect or inject vulnerable state. The complete campaign keeps the generic and
targeted code paths separate. A fix with no targeted profile relies on source
review, exact artifact inspection, generic transition and stability evidence,
and ordinary CI; it has no affected-path exercise claim.

Add held-frame proof when the target release policy requires it and a reviewed
safe hold point exists. Record a missing safe hold point and do not replace it
with sleeps, repeated attempts, synthetic calls, probes that manufacture the
state, or memory manipulation. The absence of a safe hold point does not by
itself block normal-convergence safety qualification unless the release policy
explicitly makes held-frame proof an acceptance gate. Truthful synthetic
partial and timeout coverage may remain in manager unit tests; it is not a
substitute for a release-specific natural hold.

CI schedules every qualification row as an independent matrix job. GitHub runs
one job at a time on each self-hosted runner agent, and vpsAdminOS registers at
most one runner agent per physical host. Rows may therefore run concurrently on
distinct hosts, including hosts with the same runner label. If two jobs are
ever observed on one physical host, stop the run and correct the runner
registration before retrying.

A row failure does not cancel the remaining independent rows. A failure remains
final for that row. Final acceptance requires one successful receipt for every
planned row. Failed, cancelled, missing, duplicate or identity-mismatched
results prevent the aggregate from closing. GitHub Actions does not guarantee
matrix include order, so scheduling and acceptance do not depend on row start
order.

While the overall workflow run is queued or in progress, inspect the individual
job states. Report a terminal job failure immediately and link its artifact and
summary; do not describe the run only by its overall status. Ordinary CI and
dedicated qualification remain independent, so reporting a job failure does
not cancel or gate the remaining qualification jobs.

Before deploying plural monitor metadata to nodes, deploy and verify readers
that accept the schema-2 module list and the legacy scalar format. Test the
complete release set in both directions, including out-of-order refusal,
predecessor protection, restart behavior, idempotence and every declared
targeted fix profile. Qualification of native to `.1` does not qualify `.2` or
any deeper stack.

Schema-3 compatibility metadata and its reader must be deployed together. The
exporter keeps the current generation's complete stack and selects exact
observed variants before checking boot evidence. A release-local accepted boot
may authorize monitoring only when its resolved image path, image SHA-256,
running kernel-notes SHA-256 and required healthy legacy module all match one
record. It does not authorize loading or removal, and a matching kernel version
alone is insufficient. The target documentation records the exact
compatibility conditions for that release.

## Publish and operate

The target page is the operator authority for eligibility, supported mixed
versions, commands, expected release levels, maximum stack depth and current
qualification status. Do not infer rollout permission from a successful build.

### Manual commands

Each numbered batch is one module. The manager selects batches from the current
system configuration for its exact configured kernel. `N` is a positive decimal
batch ordinal such as `1`, `2` or `3`; do not pass a kernel version, full release
ID or module name. Leading zeroes and extra arguments are rejected. Inspect
`status` before changing state and follow the target page's workload and
recovery requirements.

These commands use the configured module records. They do not consume or upgrade
qualification plans. For captured qualification work, first verify the plan and
capture with their matching checkout as described under
[capture and qualification](#capture-and-qualification).

| Command | Behavior |
| --- | --- |
| `live-patches load` | Load the configured batches in ascending order, skipping the already applied and verified prefix. |
| `live-patches load N` | Load batch N only when every predecessor is applied; revalidate an already applied N without inserting it again. |
| `live-patches unload` | Remove all loaded configured batches, newest first. |
| `live-patches unload N` | Remove N only when it is the active tip or a recognized partial tip awaiting removal. An already completed removal succeeds only if the remaining stack is exactly the prefix through N-1. |
| `live-patches cancel N [--yes]` | Reverse one in-progress transition at the unique configured tip toward its recorded cancellation goal. |
| `live-patches blockers N` | Read bounded thread-level blocker evidence without taking the mutation lock or signaling tasks. |
| `live-patches status` | Report configured and observed livepatch modules and their states. |
| `live-patches list` | Show the same inventory as `status`. |

Each mutation holds one global lock. Loading waits for the kernel transition to
complete and verifies the exact module, `enabled=1`, `transition=0`, `replace=0`
and the expected published release before advancing to the next batch. Unloading
waits for reverse convergence and the predecessor release, then removes the
module before proceeding to its predecessor. A successful insertion or disable
request alone is not a completed operation.

A failed step stops the command. Earlier successful steps remain in effect.
After a rejected insertion, the manager removes that attempt's release link
and load intent only if it can verify ownership and confirm that no module,
livepatch entry or applied marker remains. The command still returns the
insertion error. Interrupted attempts, partial kernel state and incomplete
cleanup retain the remaining evidence. The manager does
not undo earlier steps, force a transition or force module removal. Inspect
`status` and follow the target page's recovery procedure before continuing.
Unknown modules, gaps, wrong identities and unsupported partial states prevent
mutation.

### Persistent blockers, consent and recovery

The numbered manager uses immutable, versioned JSON generated by Nix. It does
not evaluate Nix at runtime. See `live-patches(8)` for the complete CLI, timing,
receipt and failure contract. Positive decimal ordinals keep their existing
meaning. Mutating commands accept `--yes` once after the verb, before or after
the ordinal; `blockers`, `status` and `list` do not accept it. Mutations also
accept `--batch-size N` once, with a positive decimal process count. The default
is 64 distinct TGIDs per assistance batch. Smaller positive sizes are valid;
missing, duplicate, non-integer, zero and negative values are usage errors.
The flag is invocation-local and is not accepted by read-only commands.

A persistent blocker may require briefly pausing and resuming its entire process,
including sibling threads and container workloads. Pauses can affect deadlines,
leases and throughput. `SIGCONT` can also run application signal handlers. After
the ordinary 60-poll convergence window, the manager prints a current overview
and a bounded preview count; further blockers may exist. One approval covers refreshed persistent
blockers for the requested command and its configured stack, including processes
that arrive later. On a TTY, only `y` or `yes` approves; other input or EOF
declines. The prompt has no timeout. Without a TTY, assistance requires explicit
`--yes`. Approval bypasses no identity, collection, ordering or cleanup check and
expires when the command exits.

The overview is not the action list. Its handles are closed before confirmation.
After approval, one live proc traversal fills a batch with up to the selected
number of distinct processes. Each retains one blocking-thread witness and exact
TGID/TID/start identities. A process with many blocking threads consumes one
slot. The manager waits at least 15 seconds after collection, then rechecks the
same held witnesses. Forward blockers have `patch_state=0`; reverse blockers
have `patch_state=1`. If a witness expires, remaining threads can supply one
replacement that must survive a fresh 15-second interval. Recurring witness
churn defers that process after one corrective interval per batch.

Discovery resumes its retained traversal after the batch and reaches sweep EOF
before revisiting persistent early processes. At the default size, 150 stable
eligible TGIDs form batches 64/64/22, with at least 45 seconds of observation
delays plus collection and serial actions, unless the transition completes
earlier. This is a timing policy, not measured downtime. New identities behind
the traversal are considered in a later sweep. There is no total host/blocker
ceiling, fixed round limit or global assistance timeout. Eventual coverage
requires a finite or stabilizing population; endless churn and unsafe groups
provide no convergence guarantee.

Descriptor preflight reserves the larger of the selected action batch (four
descriptors per process) and the bounded preview (64 descriptors), plus the
measured baseline and 32 working descriptors:
`baseline + max(4*N, 64) + 32`. It raises a low
soft `RLIMIT_NOFILE` only within the existing hard limit, or refuses with the
selected size and required capacity. It never silently shrinks a batch.
Per-process observation retains its existing 262,144-observation limit and a
one-second admission deadline. A local failure before STOP defers that process
and continues to later groups; an unsafe partial check never authorizes action.
Global boot/root/variant/direction changes refuse the invocation. Consent covers
later pages and sweeps of the approved operation. A sequential load or unload
shares approval across its requested members; cancellation still uses `cancel N`.

Signals use held process pidfds. The manager refuses critical, kernel, ptraced,
already stopped or traced groups and uncertain identity evidence. It acts on
one TGID at a time, at most once per sweep. After the controller commits an
action, the guardian revalidates it and sends both STOP and the mandatory CONT.
Expiry or controller exit before commitment sends no signals. The two-second
stop/progress observation budget begins when the guardian acts; scheduling can
extend the wall-clock pause. Before another group is handled or the lock is
released, the guardian must be joined. Cleanup must then prove that the original
pidfd reported exit, or that a bounded current-sibling worklist found no stopped
or traced thread and no tracer. New siblings receive their own reads and proved
exits are removed; unknown live identities never count as resumed. Mixed
stopped/running siblings do not count as resumed. If an acknowledgement is lost, the controller may fall back to CONT
only after joining the guardian, followed by the same complete cleanup check.
Host failure, simultaneous uncatchable controller and guardian termination, or
lost signaling authority can defeat cleanup. Unconfirmed cleanup requires
immediate operator investigation; concurrent job control can also cause refusal.

Use Ctrl-C to stop waiting. The manager starts no further actions, waits until
the process it currently owns has resumed or exited, releases the lock and exits
nonzero (130 for SIGINT). It defers repeated Ctrl-C signals during this cleanup.
The kernel transition continues, and its operation receipt remains resumable.
Wait for the current manager invocation to terminate with cleanup evidence
before replacing or rolling back its userspace. An older CLI may refuse more
conservatively, but an older guardian must never replace one that owns a pause.
Interrupt the current owner before starting another manager or cancellation
command; a second command does not preempt the lock. A watchdog must allow this
SIGINT cleanup instead of treating a hard kill as normal teardown.

If the terminal acknowledgement is lost, the controller first joins the child.
When fallback cleanup then independently confirms complete resume or exit,
SIGINT returns 130 and reports both the protocol failure and the cleanup proof.
The same protocol failure without SIGINT returns 1. Unconfirmed cleanup is an
urgent exit 1 even after Ctrl-C. It names the interrupt and unresolved process
identity instead of claiming successful interrupt cleanup.

`live-patches blockers N` is read-only and available while a mutation holds the
lock. It reports an aligned process/thread table, full boot/start identities,
wchan, cgroup/namespace context and bounded stack without reading command lines
or environments. Diagnostic discovery streams one finite process/thread pass.
It does not chase births or require an atomic whole-host census. The preview
limits remain 65,536 processes, 262,144 thread observations, 32 pending-thread
records, 32 stack lines per record, 32 diagnostics and 64 KiB structured output.
A traversal, record or output limit makes that preview partial, with exit 2.
These presentation limits do not discard action witnesses or cap assistance.

An exit is skipped only with positive evidence from the original held proc
descriptor; a reused numeric name cannot stand in for that identity. Missing
fields in a live task, permission errors and malformed data remain visible.
Human output says `Discovery: finished` or `Discovery: partial`. This describes
the finite observation pass, not an atomic inventory or permission to signal.
Exit 0 means a finished valid observation, 2 means partial collection, and 1
means invocation or identity refusal. With no active transition it scans no
tasks. New identities can enter a later sweep with fresh persistence evidence.

Action admission is separate. The manager binds the original TGID with a pidfd,
reselects the same exact livepatch variant and rechecks global identity, the
owned link and surviving persistent blockers before GO and again before STOP.
An exited blocker is discarded without adopting its numeric replacement; an
already-qualified persistent witness must remain. The controller, its ancestors,
live owned helpers and guardian, and the current signaling actor are protected
at selection and both final action boundaries. Whole-process
consent includes new siblings of that TGID. A bounded current-membership
worklist inspects them serially and refuses stopped, traced, kernel or
uninspectable siblings. The local worklist has a 262,144-observation limit.
The existing two-second STOP/progress and one-second resume-observation bounds
remain. Concurrent debugger or job-control interference is unsupported;
inspection and signal delivery cannot be atomic against another actor.

Numbered `status` and `list` default to the same aligned, borderless inventory;
`blockers` defaults to the detailed human table. Machine callers must explicitly
request `status --json`, `list --json` or `blockers N --json`. The flag may appear
once after the verb, before or after a blockers ordinal; it is refused for
mutations and cannot be combined with `--yes`. No TTY-based format inference or
old-text fallback is provided. Scalar managers retain their original interface.
Migrate scripts that parsed the former key=value rows before updating callers.

Human output uses basic ANSI emphasis only on the particular TTY stream, with a
nonempty `TERM` other than `dumb` and no `NO_COLOR` variable. Even an empty
`NO_COLOR` disables color. JSON disables it for the entire invocation, including
diagnostics; redirected streams remain plain. Color adds no lines or meaning,
and stripping its trusted SGR spans gives the same escaped, aligned text.

Each JSON result is one object with `schemaVersion: 1` and `kind: "status"` or
`"blockers"`. Status contains collection `complete`, nullable `currentRelease`
and `expectedRelease`, ordered `modules` and `errors`. Each module has nullable
`ordinal`, `release` and `module`, boolean `configured`/`present`, exact
`enabled`/`transition`/`replace` values (0, 1, "missing" or "unreadable"), `state`,
nullable `canonicalModule` and `acceptedVariant`. Blockers includes exact module,
ordinal, nullable boot/direction/pending state, before/after global states,
`complete`, `truncated`, ordered `processes`, `skippedExits` and `errors`.
Processes contain `tgid`, `startTime` and `threads`; each thread contains `tid`,
`startTime`, `patchState`, `comm`, `state`, `wchan`, `cgroup`, nullable
`namespacePids` and `stack`. Start times are kernel ticks since the named boot.
No descriptor or pidfd is serialized. Consumers must check exit status, schema,
completeness and all expected identities; a readable inconsistent stack can
still have a complete inventory. Partial collection emits valid JSON, not a
truncated JSON byte stream. An unobservable row is omitted with an error and
`complete=false`, while earlier rows remain in the result. `expectedRelease` is
null when an omitted row prevents the manager from proving the active prefix.
Blocker `complete` means the finite pass finished without genuine read errors
or a hard limit and with consistent global observations. It is not the action
admission flag. `skippedExits` counts positively proved exits only.
Blocker `before` and `after` are independent observations; `after` stays null
until its read succeeds. Fatal usage or configuration errors may emit stderr
only.

Interactive progress uses stderr TTY detection independently of the consent
prompt, so it remains visible with `--yes` or redirected stdout. The full blocker
report appears once before confirmation. Each `Round N` summary is followed by
numbered messages for each process being paused and then resumed or found to
have exited. The round ends with `transition completed` or `transition pending;
rescanning`. A process found in a later round is named when its pause is
attempted. Completion during collection is reported explicitly. There are no
timers, countdowns, spinners or poll lines. Low-level UTC/monotonic action
records are omitted from the interactive terminal. Noninteractive stderr keeps
the existing consent/refusal and action audit evidence. On
interruption, the manager names any currently owned pause and reports its actual
resume/exit acknowledgement before the final pending/completed/unreadable kernel
state and retained-receipt guidance.

Mutating commands also send structured JSON diagnostics through Python's
standard syslog interface, tagged `live-patches` with facility `user` and the
controller PID. Schema version 1 records share an `invocation_id` and an
increasing `seq`, including all members of an aggregate command. UTC and
monotonic timestamps identify observations. Events cover command and operation
boundaries, kernel
action intent and result, changed convergence samples, consent and assistance
rounds, pause cleanup, metadata changes, refusals and interruptions. A resumed
command has a new invocation ID and reports the verified receipt's existing
identity and goal. Read-only commands do not produce successful inventory audit
traffic, and their `--json` interface is unchanged.

Each syslog message is at most 4096 bytes of single-line ASCII-escaped JSON.
Free-form details are limited to 256 characters, task names to 64 and blocking
TID lists to 32 entries with total counts and truncation fields. Logs exclude
command lines, environments, configuration bodies, cgroups and kernel stacks.
Unknown before/after observations are null; retained observations carry their
own sequence and time. `LOG_INFO` identifies observations; `LOG_NOTICE`
identifies command, operation, consent and successful recovery or pause
boundaries; `LOG_WARNING` covers pending deadlines, refusals and cleaned
interruptions; `LOG_ERR` covers exceptions; and `LOG_CRIT` identifies an
unconfirmed owned-process resume. A successful subprocess does not prove
convergence or marker publication.

Logging is best-effort: local or forwarded records may be lost, and a syslog
call does not prove central delivery. Logging errors do not change operation
status, receipt retention or signal cleanup. The controller logs only before
guardian commitment or after its cleanup acknowledgement and join. The guardian
and signal handlers never log. After cleanup and guardian join, the controller
may emit `LOG_CRIT` when process resumption remains unconfirmed. Preserve the
failed invocation's `live-patches` log records and `invocation_id` alongside
`live-patches status --json` and its operation receipt. Logs do not authorize a
recovery action. Wait for any owning guardian to finish before switching manager
generations.

A transition that completes between polling reads proceeds to full verification
and marker publication. A genuine pending poll-window expiry enters assistance;
an invalid tuple instead refuses with its target and observed state. For a
completed but unmarked operation, use the supported same-direction `load N`
recovery and retain its receipt evidence. Never create a marker manually.

The manager writes a root-owned schema-1 `<module>.operation.json` receipt before
insertion, disable or reversal. It binds the boot, exact artifact/manifest,
ordinal, predecessor, owned link, original marker and terminal goal. Receipts
are distinct from applied markers and do not replace any admission check.
Interrupted operations retain them. Same-direction commands resume the exact
intent; a forward intent permits verified late completion during bare or
selective loading. Without an intent, only explicit `load N` may adopt an exact
verified markerless completed tip. Finalizing completion publishes a timestamp
at verification time without reinserting or mutating the kernel module. An
accepted retained predecessor still requires its original timestamp marker.

`cancel N` reverses an in-progress load toward absence and the verified
predecessor, or reverses an in-progress unload toward its original active state.
It records that goal before the direction-changing write. Repeating `cancel N`
resumes the same goal without toggling direction again. Forward completion can
race with cancellation. Disabling then reverses the now-completed patch safely.
Reverse cancellation can lose the race if unpatching finishes before re-enable.
That failure retains module, marker and evidence; explicit `unload N` may verify
the completed reverse state and finish cleanup. It never reinserts the module
to pretend restoration succeeded. Normal load/unload do not implicitly cancel
another operation. Timeout or declined assistance leaves the transition pending.
Never force a transition or module removal.

Complete pending receipts before rolling configuration back to a manager that
does not understand schema 1. Keep a generation that configures the whole loaded
stack and understands its unfinished operation. This volatile receipt contract
does not migrate existing applied markers or change published module identities.

### Status and configuration rollback

Status combines all configured batches, registered kernel livepatch entries,
and existing manager-owned module records whose exact names are still present
in `/sys/module`. It shows batches that are configured but not loaded, active
or transitioning modules, and modules that are present but no longer configured.
A module loaded by the manager remains visible after reverse convergence until
removal, even if its `/sys/kernel/livepatch` entry has disappeared. Status does
not take the mutation lock, so it can report a transition while a load or unload
command waits.

Each row contains `ordinal`, `release`, `module`, `configured`, `present`,
`enabled`, `transition`, `replace` and `state`. Configured batches retain their
release and ordinal. Runtime modules outside the configuration report those
fields as `unavailable`; an exact module name does not establish their release.
States distinguish `configured-not-loaded`, `active`, `transitioning`,
`partial/inconsistent`, `disabled-present`, `cleanup-pending`,
`loaded-not-configured` and `metadata-unavailable`. Missing metadata and
inconsistent state remain visible. The manager does not infer a release or
ownership from a module-name prefix, and it does not classify arbitrary
`/sys/module` entries as livepatches. A collection error produces an explicit error and a nonzero exit;
a reported inconsistency is not itself permission to mutate the module.

Rolling back the system configuration does not unload modules already in the
kernel. A configuration that knows only batch 1 can therefore encounter a loaded
batch 2. The plural manager reports it as loaded but not configured and refuses
mutation. Restore a generation that configures the complete loaded stack before
managed removal, or follow the target page's approved reboot procedure. This
also applies when the unknown batch has completed reverse convergence but its
module remains present.

Previously built scalar-manager generations retain their original behavior and
cannot manage a plural stack. Remove newer batches with the plural manager
before switching to such a generation, or reboot into an approved native state.

Keep historical qualification plans, captures and their producing source and lock
identities together during recovery. Use that immutable source's tools to read
the evidence; a current schema-1 consumer requires the explicit kernel build
revision and exact admission described under
[capture and qualification](#capture-and-qualification). Historical evidence does
not replace a same-source capture for the current checkout or establish that a
different generation can manage the loaded stack.

### Automatic loading

When `services.live-patches.enable` is true, two independent options control
automatic loading of the configured livepatch set:

```nix
services.live-patches.loadOnBoot = true;
services.live-patches.loadOnSwitch = false;
services.live-patches.autoApproveTaskPause = false;
```

These are the defaults. They apply to numbered releases and legacy opt-in
modules. Loading policy belongs to the host configuration and does not change
the module's identity or bytes.

| `loadOnBoot` | `loadOnSwitch` | At boot | During live activation |
| --- | --- | --- | --- |
| `false` | `false` | No automatic load | No automatic load |
| `true` | `false` | One load attempt | No automatic load |
| `false` | `true` | No automatic load | One load attempt |
| `true` | `true` | One load attempt | One load attempt |

Boot loading runs after the booted generation is recorded and before runit
starts. Live loading runs during `switch-to-configuration test` or `switch`,
including activation of the same generation or a switch back to the booted
generation. The `boot` action only updates the bootloader; `dry-activate` does
not load patches. Creating or restarting the `live-patches` service does not
load or unload a patch.

Each enabled hook calls its generation's `live-patches load` once. Only explicit
`services.live-patches.autoApproveTaskPause = true` adds `--yes` for automatic
loading; its default is false. This setting does not approve manual commands.
The manager verifies the active prefix and loads the remaining configured
batches in order. A failed attempt is logged, does not abort boot or switch,
and is not retried automatically. Every batch retains its target, integrity,
state and convergence checks. Check `live-patches status` and monitoring after
activation. Successful system activation or a running service does not establish
that the patch is applied.

With the defaults, deploying to a running node does not load the patch; booting
that generation does. Before booting a generation containing a release, obtain
rollout approval and check its eligibility requirements. Set both options to
`false` to keep loading manual. Explicit manager commands remain available
under every policy combination. Qualification guests select both options as
`false` so tests control insertion and removal themselves.

Disabling either option never unloads an active patch. A configuration rollback
does not restore the kernel's earlier livepatch state; follow the release's
explicit unload or reboot procedure. Previously built generations retain their
own activation behavior, so check that policy before switching to an older
generation.

### Rollout checks

Before loading each node:

1. Confirm the node is healthy and its running base kernel is covered by the
   release's compatibility qualification.
2. Confirm the captured module and all structured evidence match the approved
   realization.
3. Confirm the current native or predecessor release is exactly the state
   required by the target page.
4. Establish monitoring and keep user-owned workloads running. Quiesce or bound
   only operator-owned work when the release requires it; this must not
   substitute for proving safe transitions with user-owned workloads.
5. Load only the next contiguous release. Wait for `enabled=1`, `transition=0`,
   `replace=0` and the expected published release before continuing.
6. Run every declared targeted fix oracle and the required health/workload
   checks. Preserve the receipt before proceeding to another node.

Mixed native, patched and native-fixed nodes may coexist only where the target
page says so. Stop on a kernel module rejection, malformed capture, unexpected
livepatch state, transition timeout, failed oracle, monitoring gap, unexplained
Oops or workload regression. Never force a transition, unload a subsystem to
make it converge or toggle the patch repeatedly.

A boot that has already hit the target failure, an unexplained Oops or an
unreliable state is not eligible for preventive activation. Fail over or fence
as the service procedure requires, reboot into approved native-fixed code and
reconcile uncertain operations. Loading the livepatch is not recovery.

Rollback is newest first. Disable and remove only the tip when its target page
declares reversal supported. Wait for reverse convergence and the predecessor's
published release, then rerun every oracle that the exposed stack still owns.
A non-reversible release stops at its documented recovery boundary; recover by
the target page's reboot/failover procedure instead of forcing removal.
