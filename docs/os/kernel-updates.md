# Updating a kernel

Use this process to add a selectable kernel version or update the stable or
unstable selection. It preserves the complete downstream behavior shipped by the
predecessor, including pristine backports and package-layer patches. The
[update-kernel skill](https://github.com/vpsfreecz/vpsadminos/tree/staging/skills/update-kernel)
routes agents here. Read the [downstream patch-series policy](patch-series-policy.md)
before changing the stack.

Keep exact revisions, generated inventories, conflict decisions and check results
in the existing Markdown release or session tracker. Derive the patch inventory
from the selected source range on every run.

## Immutable build revisions

Each `catalog/<version>.nix` records the version's original `dateAdded`, optional
`keepUntil` and numbered `builds`. Build `"1"` is required. Each build records the
Linux `rev` and archive `sha256`, paired `zfs` source and patches, immutable
`nixpkgs = { rev; narHash; }` pin, `recipe` selection, configuration and features.
Declare applicable kernel patches in `kernelPatches` and `postConfigPatches`.
These inputs belong to the build and must not change through a shared lookup.

`boot.kernelVersion` selects the version and `boot.kernelBuildRevision` selects
the complete build, defaulting to 1. Adding build 2 does not change build 1 or
its default. `lib.kernelVersions` still lists versions; `lib.kernelBuilds` lists
all `{ kernelVersion; kernelBuildRevision; }` pairs without fetching their pins.
Build revisions do not change `modDirVersion`, uname or the numbered livepatch
release format. They are not independent compiler or livepatch-target options.

Acquire a public nixpkgs commit's unpacked source-tree hash when authoring its
build pin. For example, with an authoritative full commit in `nixpkgs_rev`:

```sh
nix store prefetch-file --unpack --json \
  "https://github.com/NixOS/nixpkgs/archive/$nixpkgs_rev.tar.gz"
```

Use the returned tree hash as `nixpkgs.narHash`; Linux's `fetchurl` hash below
continues to identify archive bytes, without `--unpack`. The resolver imports
the selected fixed tree for the supported native platform with empty
configuration and overlays. An unavailable pin or required package API is a
blocker;
never substitute current pkgs or a moving channel. Current OS overlays do not
become implicit kernel build inputs.

The existing Linux/configuration helpers, local patches and kernel-side ZFS
recipe form recipe v1. Keep their referenced content and existing build entries
immutable. If later changes need different build behavior, preserve v1 and add
a deliberate recipe/build revision. The offline entry checker rejects an
in-place repin, changed configuration or changed referenced recipe/patch blob
for surviving builds; whole-version retirement and restoration remain supported.

Kernel, configuration, kernel-side ZFS, external modules and livepatch build
tools use the selected package set. OS module evaluation, runtime services,
inspection and ZFS userspace use current OS pkgs; ZFS userspace keeps the selected
paired ZFS source revision. eBPF kernel-facing generation/compilation uses the
selected set while its userspace loader remains current. Explicit development
source overrides carry the selected environment without claiming qualification.
Unsupported custom kernel bindings must fail instead of mixing package sets.

### Initial pinned baseline

The new pinned definitions for 6.12.117, 6.12.118, 6.12.119 and
6.18.49 use the OS lock's root nixpkgs input
`root.inputs.nixpkgs -> nixpkgs_2`: commit
`64ac961a07ffd23b52f06ae9f6e6fc84dad7906e`, tree hash
`sha256-ZFSdGT2a6iMRkmZY7tVc6Tuxuh2+udijk/COzwU+9Uo=`. Their introduction dates,
Linux/ZFS pins, configuration values and existing patch contents/order are
preserved. The former kernel-specific lookup has no payload directory in this
baseline, so these builds declare `kernelPatches = [ ];`.

The original complete build inputs are unproven for these entries. Each is a
new pinned baseline that requires qualification. Its pin
does not establish reproduction of an older deployed artifact. The isolated
package set excludes mutable OS overlays, including the minify util-linux policy
used by kernel-side ZFS. Built-in mode supplies plain
`baseFeatures // { zfsBuiltin = true; }` rather than the old 6.12 module-merge
marker. Qualify the resulting configuration and derivation changes in both ZFS
modes. Existing published release and tested older
OS/kernel-pair facts remain applicable only to those exact recorded builds.

Preserve actual old boot generations and the generation that manages any loaded
livepatch stack. Qualify new bootstrap/revision kernels against current userspace,
external modules, built-in/external ZFS, relevant ABI/configuration and the intended
older-boot/new-configuration path before rollout. Successful evaluation or
compilation alone does not establish those runtime results.

### Historical 6.12.48 build 1

Build 1 for 6.12.48 uses nixpkgs
`d2ed99647a4b195f0bcc440f76edfa10aeb3b743` and recipe `historical-9e13`,
whose immutable source is vpsAdminOS
`9e13be53e3dafd8dfa8ff251919b432bbd04608e`. The adapter preserves that recipe's
configuration requests, source preparation, compiler flags and development
output. Only its selected nixpkgs configuration-module lookup and guarded
current target metadata are adapted locally. The selected package set retains
the original minified util-linux policy used by ZFS mount/umount helpers.
The cache's existing build-input links also retain the historical recipe source.

For this recipe, `boot.zfsBuiltin = true` selects the original source integration
with **loadable in-tree ZFS**, CONFIG_ZFS=m, in the kernel output. It does not
select the CONFIG_ZFS=y mode of recipe v1 or a separate external provider.
System and enabled initrd module requests still include ZFS. The selected helper
closure is retained even when module compression hides its absolute paths.
`boot.zfsBuiltin = false` remains the separate external-module route.

The original and adapted constructor metadata must agree on kernel, configuration,
source, tool and helper identities. A matching evaluated output does not establish
available development bytes, generated configuration/image equality, producer
qualification or runtime kernel admission. Numbered livepatch artifacts remain
bound to their exact produced target; earlier qualification cannot be reassigned.

### Retained-39f build 2

Build 2 for 6.12.113 and 6.12.48 uses recipe `retained-39f`, nixpkgs
`3fdd4fc17f987c7eff63ee7f0bc376e8eb90e495` with tree hash
`sha256-xcFPCx9jwVrzyrPS6SuFmnaHUbNlw9C5qQWEfx/ksBg=`, and the frozen
vpsAdminOS constructor at `39fcd309b5c9889e0cb716477d42c764b84a8832`, NAR
`sha256-N4rheGpZ7E+a78ugnr+yDB0nBs6UWXa2dxzN5yWlh4E=`. These exact inputs
preserve the retained GCC16 construction, including its kernel preparation and
built-in ZFS patch paths. The selected package set comes from that frozen
constructor with the literal kernel pin, independently of the current host.
An attribute-only adapter attaches `kernelBuild` without changing the kernel's
derivation or output paths.

Public livepatch packages and qualification contexts select this revision.
Ordinary version aliases, default build selection and recovery fixtures remain
on build 1. Its definitions and shared builders stay immutable. The existing
retention mechanism keeps the frozen recipe source with the selected build's
inputs.

Release 6.12.113.7 is derived on the same revision-2 target as its predecessors.
It requires new artifact inspection, capture and complete-stack qualification;
its build-1 receipt and earlier releases' results do not transfer. All selected
modules still require final-source CI and the applicable runtime qualification.

## Establish the source and target

Record the requested upstream version, stable/unstable role, and whether the
request adds a version only or replaces that role's selection. For a replacement,
start from the role's current selector in `os/packages/linux/available-kernels.nix`.
For another kernel line or an add-only request, inspect the applicable catalog
entries and upstream ancestry to identify the latest applicable packaged
predecessor. Explain that choice; do not substitute the highest version across
unrelated lines, a branch tip, subject prefix or commit date. If the requested predecessor differs
from current packaging, resolve that difference before replaying.

Inspect these source interfaces together:

- `os/packages/linux/available-kernels.nix`: stable and unstable selectors.
- `os/packages/linux/catalog/<version>.nix`: per-version Linux revision and hash,
  features, configuration, package patches, ZFS pairing and retention dates.
- `os/packages/linux/packages.nix`, `default.nix`, `generic.nix`, and
  `os/modules/config/kernel.nix`: source fetching, common/version-conditional
  patches, configuration, built-in/external ZFS and module construction.
- `os/packages/zfs/`: paired ZFS source, package patches and build interfaces.
- `flake.nix` and `.github/workflows/kernels.yml`: available versions, generated
  CI closures and actual workflow triggers.

Record the predecessor's complete catalog entry and effective package layers.
Do not assume every catalog field reaches every builder; trace the actual
selected path. A patch outside the Linux Git range still needs an explicit
preservation or compatibility decision.

Use the packaged Linux revision as `old_head`. Resolve the matching upstream
release as `old_base` and the requested release as `new_base` from authoritative
upstream release history. Discover tag and peeled commit identities with
`git ls-remote` and fetch the exact required refs deliberately. Check each source
Makefile's version and ancestry. A stale downstream maintenance branch is not
authoritative when the package pins another head.

In a partial clone, keep lazy fetching disabled throughout inspection, replay
and continuation in the owned shell:

```sh
export GIT_NO_LAZY_FETCH=1
git cat-file -e "$old_head^{commit}"
```

Missing objects call for a deliberate fetch, not an accidental large promisor
download. Record the exact upstream tag objects and peeled commits after
acquisition.

In the Linux checkout, with the three verified commit IDs assigned:

```sh
git merge-base --is-ancestor "$old_base" "$old_head"
git log --reverse --format='%H %s' "$old_base..$old_head"
git rev-list --count "$old_base..$old_head"
git rev-list --merges "$old_base..$old_head"
```

Save the full generated inventory before replay. Inspect every commit in the
range, including generic fixes without `[vpsAdminOS]`. Investigate merges and
unexpected ancestry before choosing the replay shape. If reconstruction is
needed, prove that history-only step against the original before mixing in the
version port.

## Replay and resolve the whole stack

Preserve `old_head` in an exact dated local backup ref before rewriting. Retain
published refs and use an owned isolated topic branch/worktree starting at that
head. Follow the active repository/workspace branch and hook rules.

For a verified linear range, from that topic branch:

```sh
git -c rerere.enabled=false rebase --no-update-refs \
  --reapply-cherry-picks --empty=stop --onto "$new_base" "$old_base"
```

This keeps already-empty commits by default and stops when a replay becomes
empty. Inspect intentional empty commits and account for their disposition.
For a history containing merges, inspect dependencies and choose a replay that
preserves their meaning rather than blindly flattening it with this example.
Disable automatic rerere reuse, as above, or inspect every reused resolution.

If a replay stalls while classifying objects in a partial clone, distinguish
classification overhead from missing content. Stop and join only the owned
command, then reconcile HEAD, index and rebase done/todo against the saved
inventory before continuing: an interrupt can consume a todo entry before its
commit is created. Check that the required parent, old and current blobs are
available locally.
When that evidence identifies expensive promisor classification, use an owned
scratch repository without promisor configuration and an isolated checkout.
Keep the canonical object store as read-only alternates and retain
`GIT_NO_LAZY_FETCH=1`. In Git 2.54, command-local `remote.NAME.promisor=false`
does not remove remotes already registered by stored promisor/filter entries;
the [configuration callback](https://github.com/git/git/blob/v2.54.0/promisor-remote.c)
ignores false values and also registers remotes for `partialclonefilter`.
Do not treat those overrides as proof that classification is disabled or change
the shared repository's stored configuration.

After reconciling the interrupted replay, preserve the completed head in a backup
ref and resume only the remaining range in scratch. Keep missing-content errors
visible. Acquire missing objects deliberately in a fresh object-only repository
when the partial clone prevents acquisition; publication may need intermediate
upstream blobs beyond the final-tree inputs. Use native Git to import the result
only after complete correspondence, patch-equivalence and final-tree checks.
Verify imported head/tree equality and clean canonical topic, index and rebase
state before publication. Keep the backup refs and recovery evidence.

For each conflict, read the old logical patch, the upstream change, surrounding
callers and relevant ordering, locking and lifetime rules. Preserve both the
upstream fix and downstream behavior. Resolve every conflict semantically;
wholesale ours/theirs selection or skipping a patch to evade a conflict is not a
resolution. A clean application also needs semantic review.

Record the paths, colliding changes, chosen resolution and focused checks under
the old logical owner. Fold caused compatibility repairs into that owner. Follow
the patch-series policy for identity, truthful provenance, authorship, patch
versions and chronological development history. A substantive adaptation advances
the logical patch version; an unchanged transplant does not need an artificial
version bump. Preserve independent generic fixes as independent logical patches.

## Account for every old patch

After replay, capture `new_head` and compare the complete ranges:

```sh
git log --reverse --format='%H %s' "$new_base..$new_head"
git range-diff "$old_base..$old_head" "$new_base..$new_head"
git diff --check "$new_base..$new_head"
```

Maintain one Markdown row per old logical commit in the existing tracker:

| Old commit | New commit or exact upstream equivalent | Disposition | Rationale and evidence |
| --- | --- | --- | --- |

Use unchanged, adapted or upstreamed dispositions. Review the actual patches
and final tree as well as the range-diff. Use counts and patch IDs to find
discrepancies, then inspect the source to verify behavior. Investigate every omitted, extra, empty, changed or
rerere-resolved patch; account for new prerequisites too.

An upstreamed disposition requires the exact upstream equivalent, ancestry
showing it is included in the target, and source/effect evidence that it preserves
the old intent. Only then omit a redundant replay. Raise intentional behavior
removal as a scope decision instead of labelling it upstreamed. Reconcile the
package-layer patch/configuration/ZFS inventory as well as the Git range.

Finish logical ownership, dependency order, messages and provenance. Remove
fixup/WIP residue and search changed files for conflict markers. Capture direct
review and focused checks for adapted code. Diagnose and fix build failures while
preserving every carried patch and its behavior before declaring the update ready.

## Publish the final source and register it

A dated preparation branch may publish the candidate through the authorized
feature workflow so its immutable archive is available for review and product
checks. Keep that branch and the backup refs available for recovery. After the
patch-series policy's review and exact-head validation gates pass, publish the
verified Linux head on `vpsadminos-<upstream-version>`. Do not
merge the stack into Linux's default branch or a series branch, or update a
floating series alias such as `vpsadminos-6.12` without direction.

Before publication, inspect the exact version branch:

```sh
version_branch="vpsadminos-$target_version"
git ls-remote --heads origin "refs/heads/$version_branch"
```

If it already points to `new_head`, the version branch is already published.
If absent, publish with `git push origin "$new_head:refs/heads/$version_branch"` under the task's
source-publication authorization. Read the exact remote ref again and require
its full SHA to equal `new_head`. If it points elsewhere, preserve it and inspect
why; do not force-update or repoint it to finish the task. For an intentional
later downstream revision on the same upstream version, the existing `-2`, `-3`
branch convention may be used when needed after checking current refs.

Do not create downstream release tags automatically. Reading and verifying
upstream release tags remains part of source discovery. Record the canonical
remote, full version-branch ref, freshly verified remote SHA, final tested Linux
SHA and consuming OS catalog revision/hash in the existing tracker.

The Linux builder uses `fetchurl`, so hash the GitHub archive **bytes**, not an
unpacked NAR or source tree. For the published candidate or final `new_head`:

```sh
archive_url="https://github.com/vpsfreecz/linux/archive/$new_head.tar.gz"
nix store prefetch-file --json "$archive_url"
```

Use the returned hash for the new catalog entry and realize the actual package
source to confirm it. Do not use `--unpack`. A changed final source head requires
a new archive hash; keep a single final pin rather than intermediate repins.

Add a regular `os/packages/linux/catalog/<version>.nix` file. Use the exact
`X.Y.Z` version as the filename stem and return an attribute set from the
`{ lib }:` function. Carry forward the predecessor's compatible configuration,
features, package patches and ZFS revision, hash and patches in its new
`builds."1"` entry, together with the verified nixpkgs tree pin and recipe. Check
the version-conditional patches and all builder paths; a field that worked on the
predecessor may not apply to the new release.

For a new version, set `dateAdded` to the UTC date it first enters the OS
catalog (`YYYY-MM-DD`), not the upstream release date or the predecessor's
catalog date. Keep the original date when you add a build revision or move a
selector. Never repin a retained build entry in place. When reintroducing a
retired version, check the previous catalog
record in Git and restore its original `dateAdded`. The checker cannot verify
that date automatically if the version is absent from the base tree.

Set `keepUntil` if a version must stay selectable through a particular UTC date,
for example during a rollback window. A hold can extend the 30-day minimum but
cannot shorten it. A version added on November 1 first becomes eligible on
December 2. Pruning never removes the selected stable or unstable version. If
you need a kernel that is no longer running for a future boot or rollback, set
a hold or use an older OS revision.

For a role replacement, set `stableKernelVersion` or `unstableKernelVersion` in
`available-kernels.nix` and verify the selection below. For add-only work, leave
the selectors unchanged and evaluate an explicit selection of the new version.

### Check the staged catalog

Overcommit checks the full staged catalog, including companion files. With Git,
Nix and Python 3 available, run the same check directly from the repository root:

```sh
python3 tools/kernel-entry-check.py check --as-of "$(date -u +%F)" \
  --base "$(git rev-parse HEAD)" --index
```

The check evaluates the Nix catalog without building packages or querying the
fleet. It rejects missing or unknown fields, invalid dates, dangling selectors,
and changes to `dateAdded` for versions present in the base and candidate. It
also requires positive revision keys including build 1, fixed nixpkgs pins and
known recipes, and rejects changes to surviving build definitions or their
referenced source blobs/modes. A newly added build is not permission to change
an older sibling.

### Check kernel entries in GitHub Actions

On PRs targeting `staging`, GitHub starts `kernel-entry-correctness` when the PR
changes the catalog or another checker input. The job verifies the candidate
merge commit and its first parent, then evaluates the full catalog. The PR check
is advisory, not a required GitHub status. An unrelated PR normally has no run;
Overcommit still checks the full staged catalog locally. If you add a catalog
import or patch outside the listed paths, update `pull_request.paths` in
`.github/workflows/kernel-entry-check.yml` in the same change.

A manual dispatch of **Kernel entry check** always evaluates the catalog. It
uses the current `staging` tip as the base and rejects a candidate that no
longer descends from it. The weekly retention writer requires a successful
result from this workflow on the exact commit it intends to push. That safeguard
applies to the writer independently of the advisory PR check.

### Operate weekly kernel retention

The **Weekly kernel retention** workflow runs on `staging`. It uses the
vpsFree.cz public node status API and reports eligible kernels without changing
`staging` unless `KERNEL_RETENTION_WRITE` is `true`. It keeps the selected stable
and unstable versions, kernels reported in use, and entries within their
retention period. The fleet feed identifies a version (optionally with its
livepatch ordinal), so every retained version keeps every build revision and
both ZFS modes. Retirement does not select or remove individual old revisions.
Each retired version gets a commit titled `os: retire kernel <version>`.

When writes are enabled, preparation resolves the unique fixed nixpkgs pins
from the exact base catalogue before starting the transaction. This source-only
step has a ten-minute total limit within the existing workflow deadline. It
forces only the resolver's source paths, with import-from-derivation disabled,
substitution disabled, no remote builders and no lockfile writes. A source,
hash or timeout failure stops before mutation. The candidate contains a subset
of those pins; full snapshots remain offline and do not acquire them again.
Read-only retention planning remains data-only.

Each retirement commit also removes the version's registered tests and private
livepatch and packaging files. It removes a shared payload only when that
payload's last supported target retires. A dedicated recipe directory is
removed only when no surviving catalog version or build revision uses it.
Shared source files referenced by the recipe's policy remain in place. The
workflow verifies every commit and updates `staging` once, with a fast-forward
of the whole series.

Before enabling writes:

1. Run the workflow with writes disabled and review its report. The anonymous
   API defines the active node and storage population used for retention. An
   empty response or an unusable row, including a stale or offline report,
   blocks pruning. Machines absent from the response do not inform the plan.
   Use a `keepUntil` hold for a kernel you still need outside that population.
   The workflow does not need an API token or a separate inventory. Keep node
   identities and status snapshots out of Git, logs, and uploaded artifacts.
2. On an equivalent test target, prove the built-in GitHub Actions token may
   publish a disposable candidate ref, dispatch the read-only entry check, and
   make an ordinary fast-forward with success on that exact commit. Verify a
   missing check, moved tip, or newly in-use kernel stops the update. Do not
   grant an exemption or relax protections to enable this job.
3. Set `KERNEL_RETENTION_WRITE` to `true` only after those checks succeed. After
   GitHub checks the exact candidate, the writer fetches a newer status sample
   and replans on the original base. It stops if the eligible versions, number
   of returned rows, or branch tip changes. The run leaves its
   `kernel-retention-candidate-*` ref as exact-check evidence. It does not retry
   a stale attempt against a new base.

The old `KERNEL_RETENTION_FLEET_SHA256` setting is ignored. If writes are
already enabled, a missing digest no longer prevents a new run from pruning.
Disable writes before adopting this change if you want to review reports first.

Pruning removes selections from future OS revisions. It does not uninstall a
running kernel. Git cannot prevent a concurrent node boot. Before rolling out
or rolling back to an older kernel, or reverting a cleanup, disable new writes
by setting `KERNEL_RETENTION_WRITE` to `false`. Cancel or let previously queued
and running retention workflows finish: changing the variable does not stop a
publisher that already started. Confirm no publisher can still push, then
check the current `staging` tip before proceeding.

To restore one version, start by reverting its retirement commit. If a later
commit removed a shared payload or dedicated recipe that version needs, restore
those files too. Revert the affected commits newest first, including any commit
that removed a required payload or recipe, or restore the required files from
the original base in a reviewed recovery commit. To undo the whole series,
revert every retirement commit from newest to oldest.

Restore all numbered builds/pins and any shared recipe/patch inputs that the
restored version used, as well as its owned payloads. Inline pin metadata leaves
with its owning version; a shared recipe or source stays while another retained
build uses it. No transaction removes deployed generations or rollback cache
roots. Preserve these independently for old boots and active livepatch management.

Verify the restored catalog entries and original `dateAdded` values, tests,
livepatch target matches, and documentation navigation. Resolve any navigation
conflicts before resuming. Add a `keepUntil` hold or fix fleet coverage before
re-enabling writes. Older OS revisions remain selectable subject to binary
cache availability.

## Verify the selected product

Enter the repository's `nix develop` environment. Enumerate the catalog with
`nix eval --json .#lib.kernelBuilds`. Evaluate both role defaults and the actual
package sources; this example uses the normal QEMU configuration:

```sh
nix eval --json --impure --expr '
  let
    f = builtins.getFlake (toString ./.);
    inspect = unstable:
      let
        c = (f.lib.vpsadminosSystem {
          system = builtins.currentSystem;
          modules = [ ./os/configs/qemu.nix {
            system.vpsadminos.enableUnstable = unstable;
          } ];
        }).config;
      in {
        selected = c.boot.kernelVersion;
        buildRevision = c.boot.kernelBuildRevision;
        nixpkgsPin = c.boot.kernelBuild.definition.nixpkgs;
        linuxVersion = c.boot.kernelPackage.version;
        linuxSource = toString c.boot.kernelPackage.src;
        linuxDrv = c.boot.kernelPackage.drvPath;
        zfsUserSource = toString c.boot.zfsUserPackage.src;
        zfsBuiltinSource = toString c.boot.zfsBuiltinPkg.src;
      };
  in { stable = inspect false; unstable = inspect true; }
'
```

Compare the selected entry's revision/hash with the evaluated source derivation
and its URL/hash inputs. Check the requested role resolves to the target and the
other role and retained entries remain unchanged. For add-only or explicit-pin
checks, add `{ boot.kernelVersion = "TARGET"; boot.kernelBuildRevision = 1; }` to
the evaluated modules with the actual version/revision substituted. Evaluate
built-in and external ZFS paths where
affected, and inspect their actual package patches and source identities.

Realize only `c.boot.kernelPackage.src` from the same system expression with
`nix build --no-link --impure --expr` to verify the fixed-output archive without
starting compilation. Preserve the source path/derivation and relevant flake
inputs. Run Nix formatting and required hooks. For process changes, validate the
skill using skill-creator's `quick_validate.py`, inspect metadata, links and
examples, and run `make doc` in the declared environment.

Review all intended final commits, the complete Linux ranges/correspondence and
OS diff under the active independent-review rules before long product checks.
Include package-layer decisions, documentation placement, exact source pins and
history/migration provenance in that review.

The kernel workflow derives its matrix from every `lib.kernelBuilds` entry and
both built-in/external ZFS modes. Pushes to any branch trigger it when the changed
paths match the filters in `.github/workflows/kernels.yml`. Each job builds and
uploads a separate toplevel for its selected kernel build and ZFS mode. Evaluate
the generated target output, then build the exact pinned closure using the
existing entry point:

```sh
kernel_output_version=$(printf '%s' "$target_version" | tr '.-' '__')
kernel_build_revision=1
kernel_output="ci-toplevel-kernel-$kernel_output_version-r$kernel_build_revision"
nix eval --raw ".#$kernel_output.drvPath"
make OUTPUT="$kernel_output" toplevel
# External ZFS uses the same selected revision:
make OUTPUT="$kernel_output-external-zfs" toplevel
```

The version-only `ci-toplevel-kernel-X_Y_Z` name remains a build-1 built-in alias.
Canonical cache profiles include version, build revision and ZFS mode; this change
does not delete older unqualified profile generations.

The cache toplevel keeps its existing kernel-dev and builtins-config-dev links,
plus a finite `kernel-build-inputs/` set of native references: selected nixpkgs
tree, kernel/config/dev/source and paired ZFS builders/sources, actual stdenv and
compiler/binutils, direct native/build/module dependencies and local patches.
When livepatching is enabled in that selected configuration, it also roots the
selected kpatch builder, source and direct inputs. Ordinary closure copying then
carries those references through the existing signed cache/profile mechanism.

Each CI toplevel retains the build inputs for its selected kernel and ZFS mode.
Per-kernel CI systems disable the livepatch service, so caching these inputs does
not require livepatch modules to build successfully.

Inspect the exact root list and native plan/closure and verify required inputs
are available under normal signature/content rules. These finite direct roots
do not promise a full bootstrap rebuild or indefinite upstream URL availability;
cache publication/durability and selected rebuild plans still need release
verification. Retain required roots while their kernel version remains supported
and preserve old-boot/rollback roots independently of source retirement. Use
the binary cache and diagnose a miss before accepting
an unexpected local kernel build. Local compilation is expected when intentionally
changing kernel sources/configuration or when the responsible runner has not
published that derivation; record the reason. Monitor long checks under the
active environment's verification procedure and avoid redundant builds.

Select existing focused VM tests with `./test-runner.sh ls '<pattern>'`, then
run them with `./test-runner.sh test <pattern>`. Check their evaluated guest
kernel and assert actual booted release/source identity. Stable/unstable overrides
and explicit pins can make a green test irrelevant to this target. Choose
coverage for adapted behavior, boot/module loading, and affected built-in/external
ZFS modes using [testing](testing.md); do not silently retarget unrelated tests.
Record exact heads, inputs, outputs, results and checks that remain unrun.

## Compatibility and recovery

Assess each update's kernel/userspace interfaces, external modules, ZFS pairing,
persisted formats and mixed-version behavior. A version bump does not establish
compatibility by itself. Rebuild external modules against the new kernel; do not
reuse the old module directory or build identity. Existing livepatches remain
bound to their exact target identity and need their own qualification process.

In an interrupted replay, preserve uncertain edits before repair. `git rebase
--abort` in the owned worktree returns to the saved start; the backup ref remains
available. Do not reset shared or peer worktrees. Source/hash or product failures
must be diagnosed and corrected before claiming readiness.

Keep old catalog entries and OS generations for recovery. Deployment is a
separate authorized operation: prepare the exact paired closure, choose rollout
ordering and reboot requirements, and verify effects incrementally. Record when
mixed versions are supported or a coordinated update is necessary. Old generations
are a rollback path only while new persisted state and ZFS pool features remain
compatible; do not enable new pool features as part of a kernel-only update.

The reviewed and verified version branch completes Linux source publication. The
OS catalog continues to pin the full immutable Linux commit and archive-byte
hash, never the moving branch name. OS integration and other repositories retain
their own explicit approval, final-head review and check requirements. Deployment
is a separate action. Tune this process from demonstrated execution gaps and
keep individual run results in the tracker.
