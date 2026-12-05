# Kernel livepatch target-page template

Use this template for `docs/os/livepatches/<kernel-version>.md`. Keep one target
page per native kernel line and add one section per numbered release. Updating
that page must not require another MkDocs navigation entry.

The target page contains durable release facts, operator eligibility and
qualification status. Do not record current store paths, derived module names,
target IDs, profile counts, or module/evidence checksums. Those values belong in
the captured realization and release evidence.

## Source layout checklist

Group releases by kernel version and place each batch in its ordinal directory:

```text
os/livepatches/batches/<kernel-version>/<ordinal>/
├── default.nix
├── series.nix
├── fixes/<fix-id>.nix
├── patches/<patch-id>.patch
└── qualification/
    ├── default.nix
    ├── oracles/<fix-id>.nix
    ├── helpers/<fix-id>/       # only for several helper files
    └── validators/<fix-id>/    # only for several validator files
```

Check the following before adding the target-page section:

- The public release ID is `<kernel-version>.<ordinal>`. The descriptor's
  `kernelVersion` and `release` match the directory components, which contain
  no leading zeroes; the ordinal is positive.
- `default.nix` returns separate `batch`, `qualification` and `documentation`
  values.
- `series.nix` is the only patch-order authority.
- Every fix ID matches its flat descriptor filename.
- Every descriptor records provenance, CVEs, prerequisites, affected functions,
  patch IDs and oracle IDs.
- Every series entry records its patch ID, flat patch path and all owning fix
  IDs.
- Every payload is unmodified, canonical `git format-patch` output. Its reviewed
  authority, byte comparison, SHA-256 checksum, Git blob ID, stable patch ID
  and zero-fuzz application are recorded in release evidence.
- The producer's materialized patch input is byte-identical to the repository
  file.
- A replacement repeats every payload check and leaves the module identity and
  structured manifest, inspection and closure unchanged. Otherwise it is a new
  payload candidate that needs the applicable build, review and qualification.
- Every fix with nonempty `oracleIds` has exactly one matching
  `qualification/oracles/<fix-id>.nix` manifest. A fix with `oracleIds = [ ]`
  has no manifest.
- A fix-named helper or validator directory exists only when several support
  files justify it.
- Qualification and documentation values are excluded from producer identity.
- The target-page coverage index and release section identify the same
  immutable fix, source and payload mapping as the descriptors and ordered
  series. A verified later CVE association may enrich a published page without
  rewriting its original producer CVE metadata.

See the [canonical process](process.md) for normalization, build, qualification
and rollout requirements. Use its [fast checks before a campaign](process.md#fast-checks-before-a-campaign)
to verify changed interfaces with the existing test infrastructure. Record
development-short and release-duration results separately; qualify the entire
active set and every declared targeted fix profile for each new batch.

## Configured-kernel checklist

Follow the [configured-kernel requirements](process.md#configured-kernel-and-running-boot):

- Build from the final system's `boot.kernelPackage`, including the caller's
  Nixpkgs, kernel settings and built-in modules. Record the producer's source,
  development tree, config, toolchain, `vmlinux` and `Module.symvers` inputs.
- Compare the affected code and ABI when the configured build differs from
  the running build. Store paths and whole-image or notes hashes are not
  runtime admission checks.
- Qualify the [older-boot/newer-userspace path](process.md#verify-an-older-boot-with-newer-userspace)
  before claiming that the update preserves livepatch support. Keep this result
  distinct from qualification performed after booting a newer kernel.

## Target-page skeleton

Copy the following Markdown into the target page and replace every angle-bracket
placeholder. Remove comments that do not apply; do not remove required safety
sections.

````markdown
# Linux <kernel-version> livepatch releases

This page covers livepatches built from the final system configuration's Linux
<kernel-version> package. It records supported running builds and compatibility
qualification for deployment across kernel builds.

## Eligibility

- **Configured kernel:** <supported final kernel configuration and producer
  inputs; point to release evidence instead of pasting a store path or hash>
- **Eligible running kernels:** <base release and code/ABI compatibility scope,
  including older builds tested with the newer configuration>
- **Native-fixed recovery coverage:** <approved reboot target when known, or
  `not yet established`; this is not a universal direct-reproducer gate>
- **Supported mixed versions:** <native, numbered releases and native-fixed
  combinations that may coexist>
- **Current configured numbered depth:** <numbered batches selected by the
  current configuration>
- **Current complete-stack qualified numbered depth:** <exact tested depth, or
  `not yet established`>
- **Projected tip ordinal and total numbered depth:** <planning values for the
  proposed release set; do not present them as qualification>
- **Maximum qualified stack depth:** <maximum exact complete-stack depth
  accepted for this kernel epoch; never substitute the projected depth>
- **Boot loading:** `services.live-patches.loadOnBoot`, default `true`
- **Live deployment loading:** `services.live-patches.loadOnSwitch`, default
  `false`

Do not activate a preventive livepatch on a boot that has already hit the
target failure, has an unexplained Oops, or is otherwise unreliable. Follow the
recovery section instead.

## Stack-depth and consolidation plan

- **Proposed new batches and modules:** <count and planned ordinals>
- **Native-fixed reboot epoch:** <whether an approved native-fixed reboot
  starts a new epoch instead of extending this stack>
- **Evidence that will settle maximum qualified depth:** <complete root-to-tip
  load, tip-to-root reversal and full-cumulative-workload transition evidence>
- **Cumulative cost assessment:** <resident module code/data and manager/sysfs
  inventory; serialized load/reversal; full-stack transition latency;
  declared-successor coupling; generation retention/recovery; and per-batch
  producer, inspection, focused-oracle, cumulative-smoke and rollback burden>
- **Consolidation rationale:** <compatibility of linkage domains, correction
  order, state/transition models, rollback boundaries and shared qualification
  envelopes; grouped blast radius and rollback coupling; reasons for deliberate
  separation>

There is no universal module-count or stack-depth limit. Do not combine fixes
only to reduce the module count. Use measured cost values when available, and
do not invent numeric memory or latency estimates. Record an unavailable
measurement and the later evidence that will obtain it.

## Addressed issue coverage

This index is a quick lookup over the authoritative release sections and fix
descriptors. It does not establish per-node activation.

| Issue / CVE | Correction and scope | First correcting livepatch | Fix IDs and source | Qualification / operator status |
| --- | --- | --- | --- | --- |
| <stable issue or fix ID; all CVEs, or `none assigned`> | <concise defect, affected subsystem and correction scope> | [<first complete effective release>](#release-<kernel-version-with-dashes>-<ordinal>) | <fix IDs; canonical repository and full commits; first stable release or truthful provenance> | <authored but unqualified/blocked, qualified for recorded scope, available for approved rollout, or retired; link details> |

Keep the first complete, effective correcting release when additive successors
continue to provide the fix. An ineffective earlier attempt is not the first
correction. Do not list skipped or merely proposed work as addressed. Describe
an authored but unqualified batch as blocked or unqualified, never delivered or
available. Source inclusion, qualification, operator availability and per-node
activation are separate facts.

Before readiness, compare each row and release section with the final fix
descriptors and ordered payload ownership. They must identify the same immutable
fix, source and payload mapping. A CVE assigned after publication may be added
as an explicitly verified later association to that same mapping while the
original producer CVE metadata remains unchanged. Preserve the first correcting
release and do not imply a new payload, qualification or deployment. For an
unpublished candidate, update its descriptor and repeat the required identity
and build checks. Keep captures, store paths and checksums in release evidence.

## Release set

| State | Predecessor | Fixes | Qualification | Operator status |
| --- | --- | --- | --- | --- |
| Native `<kernel-version>` | none | none | <native evidence status> | <native eligibility or restrictions> |
| `<kernel-version>.1` | native | <fix IDs> | <status and durable evidence reference> | <blocked, qualified or retired> |
| `<kernel-version>.2` | `<kernel-version>.1` | <fix IDs> | <status and durable evidence reference> | <blocked, qualified or retired> |

Remove unused future rows. Never use a skipped ordinal. Qualify the complete
set before releasing a new batch. Deploy compatible monitor readers before
rolling out the plural writer to nodes.

<a id="release-<kernel-version-with-dashes>-<ordinal>"></a>
## Release `<kernel-version>.<ordinal>`

### Identity and provenance

- **Release:** `<kernel-version>.<ordinal>`
- **Payload revision:** <positive authored revision>
- **Predecessor:** <native or exact prior numbered release>
- **Mode:** additive, `replace=0`
- **Source commits:** <canonical repository and full commits>
- **CVEs:** <IDs, or `none assigned`>
- **Prerequisites:** <fix/patch IDs or `none`>

Do not paste the derived module name, current store path or checksum here.

### Backport selection and provenance

- **Selected source:** <canonical repository and full commit>
- **Source release and status:** <upstream, stable or downstream release and
  provenance status>
- **Prerequisites:** <required source changes, or `none`>
- **Source-review conclusion:** <what the selected change does and which
  adjacent changes are intentionally excluded>
- **Target-applicability conclusion:** <why the change applies to this exact
  target>
- **Expected emitted semantic closure:** <object, function and symbol-position
  inventory>
- **Accepted selection evidence:** <optional durable reference; keep volatile
  run IDs, paths and receipts outside this page>

Backport selection is an input review, not a livepatch qualification profile.
Do not add vulnerable or corrected reproduction, bug-specific failure injection,
or native-fixed comparison fields to the livepatch matrix.

### Fixes and emitted closure

| Fix ID | Prevention or correction | Patch IDs | Affected object/functions | Oracle IDs |
| --- | --- | --- | --- | --- |
| `<fix-id>` | <exact behavior> | `<patch-id>` | `<object>:<function>` | `<oracle-id>`, or `none` |

For an overlapped function, name the exact predecessor owner and describe how
the successor implements the inherited and new semantics. List every inherited
and new oracle.

### Mixed-version data compatibility

Summarize the [source assessment](process.md#mixed-version-data-compatibility)
with the existing fix review. Use a short rationale for fixes whose shared-data
and lifetime contracts are unchanged; a grouped rationale must name every
fix it covers. For changed or uncertain contracts, describe the affected
old/new interactions and why they are safe. Link compiled evidence when the
argument depends on layout or generated accesses. Include these conclusions in
the existing independent batch review, without a separate per-fix report.
Record any explicit user exception with its fix IDs, approved scope and accepted
risks or missing evidence; do not describe the exception as proof of safety.

### Livepatch-safety qualification

- **Catalog and producer inspection:** <status/evidence>
- **AMD lifecycle, busy operation and failure/recovery:** <status/evidence>
- **Intel/KVM lifecycle, busy operation and failure/recovery:** <status/evidence>
- **Aging duration and status on each required platform:** <evidence class,
  configured and observed duration, status and durable evidence reference>
- **Held-frame proof:** <required by this release policy and evidence, or `not
  required`; record the availability of a safe hold point>
- **Every declared targeted operation-safety profile:**
  <status/evidence>
- **Older boot with newer userspace:** <older running build and newer final
  configuration, unchanged state with automatic loading disabled, explicit
  load/convergence/operation, reverse and cleanup status; do not substitute a
  fresh-kernel boot result>
- **Exact complete-stack depth qualified:** <numbered depth and exact tip>
- **Whole-stack forward/reverse:** <root-to-tip and tip-to-root status/evidence
  for that exact depth>
- **Measured full-stack transitions:** <forward/reverse results under the full
  cumulative workload, including comparable latency evidence when claimed>
- **Fatal kernel-noise and workload-health gate:** <status/evidence>
- **Unsupported or blocked rows:** <reason/evidence, or `none`>

Readiness requires the exact complete-stack depth actually qualified and the
measured transition results for that stack. A successful build, producer
inspection or isolated module load is not sufficient. Keep the projected depth
separate from the measured and qualified maximum. Do not claim that an additive
module is faster or safer without a comparable measurement under the same
representative load.

### Activation

Describe the host policy and any release-specific eligibility restrictions.
With `services.live-patches.enable = true`, boot loading defaults to on and
live deployment loading defaults to off. Both options are independent; link to
the [automatic-loading policy](process.md#automatic-loading) for the four
combinations. Set both to `false` when loading must remain manual. Rollout
approval applies to automatic and manual activation.

Boot and live `test`/`switch` hooks each make at most one manager attempt when
enabled. A logged failure does not abort boot/switch or trigger a retry.
Service creation or restart does not load or unload a patch. State how to
verify the resulting kernel state before returning the node to service.

List the exact starting release, health and workload prerequisites, monitoring,
quiescence requirements, manual command, expected `enabled`, `transition`,
`replace` and published-release state, active oracle checks, and stop
conditions. Use `live-patches load <ordinal>` to load this batch only after
its predecessors are applied. Explain that bare `live-patches load` loads all
batches shipped by the configuration and waits for each transition before
advancing. Keep the documented maximum depth tied to actual qualification.

### Rollback

State whether reversal is supported. Describe newest-first disable/removal,
the expected predecessor release, the predecessor oracles that must be rerun,
and the boundary where forced removal is forbidden. Use
`live-patches unload <ordinal>` for one active tip; bare `live-patches unload`
removes every loaded configured batch newest first. The manager waits for each
reverse transition and module removal before proceeding.

Disabling a loading option does not unload an active patch. Configuration
rollback does not restore live kernel state. Describe how `status` exposes
loaded modules absent from the current configuration, and require restoring a
generation that configures the loaded stack before managed removal. Include
the approved reboot alternative. Older generations retain their own activation
policy and manager capabilities.

### Recovery

Describe failover/fencing, the approved native-fixed reboot target, uncertain
operation reconciliation and post-reboot checks. Make clear that a livepatch is
preventive and is not recovery for a boot that already hit the failure.
````

## Review checklist

- The release table is contiguous from native to the selected tip.
- Every section matches one catalog unit and its documentation anchor.
- Every addressed issue, including an issue without a CVE, has one coverage
  row linked to its first complete, effective correcting release. Skipped or
  merely proposed work is not presented as addressed.
- The coverage index, release section, descriptors and ordered series identify
  the same immutable fix, source and payload mapping. A later CVE association
  is explicit and verified when published producer CVE metadata is unchanged.
- Coverage status distinguishes source inclusion, qualification, operator
  availability and per-node activation, and copies no volatile evidence.
- Provenance and function/patch/oracle IDs agree with the descriptors and
  `series.nix`.
- Same-function overlap has an explicit semantic-union successor.
- The page distinguishes current configured and qualified depth, proposed
  additions, projected tip and total depth, the native-fixed epoch decision,
  and the evidence that will settle the maximum qualified depth.
- The cumulative cost assessment covers resident module/code/data and
  manager/sysfs inventory, serialized load and reversal, full-stack transition
  latency, successor coupling, generation retention/recovery, and every
  per-batch verification and rollback burden. Numeric memory and latency values
  come from measurement rather than estimation.
- Consolidation is justified by compatible linkage, correction order,
  state/transition, rollback and qualification boundaries, not module count;
  grouped blast radius and rollback coupling and deliberate separation are
  explicit.
- Backport provenance, source review, target applicability and expected emitted
  closure are separate from livepatch-safety qualification.
- Every included fix has a source-grounded compatibility conclusion assessed
  in the existing batch review. Detail follows the identified risk; compiled
  evidence is required when the argument depends on layout or generated
  accesses. An empty `oracleIds` list does not waive source assessment.
- Unsafe or unproved fixes are excluded by default with a user warning
  explaining the missing protection. Any explicit user exception records its
  fix IDs, scope and accepted limitations; dependent fixes are reassessed.
- Livepatch safety covers the four generic profiles on AMD and Intel/KVM,
  including representative busy operation, release-selected aging,
  activation/convergence and failure handling without fatal kernel noise. It
  also covers every declared targeted operation-safety profile and whole-stack
  forward/reverse behavior. Generic rows do not run fix adapters. A fix with
  no targeted profile has no affected-path exercise claim.
- A missing safe hold point is recorded without a synthetic replacement. It
  blocks the release only when the target release policy requires held-frame
  proof.
- The producer uses the final configuration's kernel package. Qualification
  covers loading its livepatch on the intended older running build, followed
  by operation checks and reversal without a reboot.
- Readiness records the exact complete-stack depth actually qualified and
  measured full-stack transition results; a successful build alone is not
  sufficient.
- Operator steps preserve module integrity, kernel compatibility and state
  checks and never use force.
- Boot and live deployment loading have independent options, with defaults
  `true` and `false`; failure handling and manual operation remain explicit.
- Rollback is newest first and retests the exposed predecessor.
- Already-hit and unexplained-Oops boots are recovery-only.
- Current producer paths, module names and checksums are absent.
