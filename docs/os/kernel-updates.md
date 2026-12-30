# Updating a kernel

Use this process to add a selectable kernel version or build revision, or update
the stable or unstable selection. It preserves the complete downstream behavior
shipped by the predecessor, including pristine backports and package-layer
patches. For agent instructions, use the
[update-kernel skill](https://github.com/vpsfreecz/vpsadminos/tree/staging/skills/update-kernel)
and read the [downstream patch-series policy](patch-series-policy.md) before
changing the stack.

Keep exact revisions, generated inventories, conflict decisions and check results
in the existing Markdown release or session tracker. Derive the patch inventory
from the selected source range on every run.

## Scope of an ordinary update

A request such as "update the vpsAdminOS stable kernel to X" covers preparation
through merge readiness: replaying the downstream Linux stack, verifying and
pinning its source, building the canonical source archive, prewarming the
approved candidate cache, local checks and independent review, publishing
candidate refs and running their CI. Continue between these steps without
asking for approval again. Publish the exact Linux version ref only after its
review and validation gates pass, as described below.

Use the approved developer daemon, the development machine's ordinary SSH
cache access and the established candidate-cache route. Assume that access is
available and attempt the documented operation; do not require a separate
publisher or another access approval. This scope does not grant credentials or
wider ACLs, authorize a new cache or builder, change trust settings, or override
an explicit hold or a narrower request. Stop at the first actual constraint,
preserve the work and report what is needed to continue. Do not turn normal
evaluation metadata or an expected step of this procedure into a new approval
gate.

Merge into `staging`, production cache promotion, activation and production
deployment remain separate authorized operations. A ready candidate is not a
merged or deployed release.

## Build and validate locally

Start with a clean candidate checkout and the normal development Nix daemon.
Record the OS and Linux commits, target version, build revision and ZFS mode.
Create a new directory outside the checkout and set `roots` to its absolute
path for the source and build outputs. Run each step in order:

1. Verify and preserve the exact Linux commit. Use a complete local Git clone
   to [pin and seed the source tree](#pin-the-linux-source) for `git-tar`.
   Before uploading any source cache artifact, ensure that commit is available
   on the canonical Linux `origin` and read back its full remote SHA. Require
   equality with the recorded Linux commit. Use an
   [authorized dated preparation branch](#publish-the-final-source-and-register-it)
   if the final version branch is not yet qualified. For an unchanged build,
   keep its recipe and pins.
2. [Evaluate the selected product](#verify-the-selected-product), then realize
   and root only the selected `kernel.src` before compiling. For `git-tar`,
   build the canonical archive from the rooted tree. Verify the archive and
   record its hashes separately from the tree pin. For a new `git-tar` kernel
   source, [verify signed readback and cold substitution](binary-cache.md#kernel-source-archives)
   before triggering its first CI run. Prewarming that exact source and its
   candidate retention profile on the approved cache is part of the ordinary
   update; report an actual SSH failure or missing retention checks rather than
   assuming cache access is unavailable.
3. Set `target_version` and `kernel_build_revision` to the requested values;
   set `zfs_mode` to `builtin` or `external` as evaluated in step 2.

        kernel_output_version=$(printf '%s' "$target_version" | tr '.-' '__')
        attr="ci-toplevel-kernel-$kernel_output_version-r$kernel_build_revision"
        if [ "$zfs_mode" = external ]; then
            attr="$attr-external-zfs"
        fi

    For a numbered livepatch alone, set `attr` to its producer instead, such as
    `livepatch-release-6_12_122_1`. Plan and build the same output using the
    machine's normal build budget:

        nix build --dry-run ".#$attr"

    If the plan matches the request:

        nix build --out-link "$roots/$attr" ".#$attr" &&
        out=$(readlink -f "$roots/$attr")

4. For a toplevel, check the kernel, initrd and module directory and match the
   recorded Linux and ZFS inputs to the evaluated selection. For a direct
   livepatch producer, check its manifest, module hash, livepatch flag,
   vermagic and closure evidence for the requested release and target. Keep
   the roots and record the results. These checks do not prove boot or a
   livepatch transition.
5. For runtime smoke, run an [existing focused VM test](testing.md#running-tests)
   in isolation. Check that the guest boots the intended artifact before
   interpreting the result. Follow the [product verification](#verify-the-selected-product)
   and older-boot procedures for qualification before delivery or rollout.

Stop if the selected input is wrong, a required check fails, or the plan adds
unexplained build work. Expected local compilation or module packaging is
normal. If you see an unrelated failure, reproduce it on the unchanged base
with the same inputs and run the affected assertions separately; do not report
that broader check as passing.

When `services.live-patches.enable` is on, compatible configured batches load
at boot by default. `services.live-patches.loadOnSwitch` defaults to off. Follow
[the automatic loading policy](livepatches/process.md#automatic-loading). A
local build alone is not publication or rollout approval. Candidate publication
follows the scope and checks above; integration, activation and production
deployment still require their own authorization.
Keep the [rollback inputs and generations](#compatibility-and-recovery).

## Immutable build revisions

Each `catalog/<version>.nix` records the version's original `dateAdded`, optional
`keepUntil` and numbered `builds`. Build `"1"` is required. Each build records the
Linux `rev` and recipe-specific `sha256`, paired `zfs` source and patches,
immutable `nixpkgs = { rev; narHash; }` pin, `recipe` selection, configuration
and features. For `git-tar`, the Linux hash pins the recursive checkout, not
an archive; retained `fetchurl` recipes still pin archive bytes.
Declare applicable kernel patches in `kernelPatches` and `postConfigPatches`.
These inputs belong to the build and must not change through a shared lookup.

`boot.kernelVersion` selects the version and `boot.kernelBuildRevision` selects
the complete build, defaulting to 1. Adding build 2 does not change build 1 or
its default. `lib.kernelVersions` still lists versions; `lib.kernelBuilds` lists
all `{ kernelVersion; kernelBuildRevision; }` pairs without fetching their pins.
Build revisions do not change `modDirVersion`, uname or the numbered livepatch
release format. They are not independent compiler or livepatch-target options.

The existing Linux/configuration helpers, local patches and kernel-side ZFS
recipe form recipe v1. Keep their referenced content and existing build entries
immutable. If later changes need different build behavior, preserve v1 and add
a deliberate recipe/build revision. The offline entry checker rejects an
in-place repin, changed configuration or changed referenced recipe/patch blob
for surviving builds. Keep each recorded pin when moving a selector or updating
only the OS lock. Restore a retired version with its original build definitions,
dates and referenced inputs as described under [kernel retention](#operate-weekly-kernel-retention).

With explicit approval, an unused, unreleased build can be replaced without
adding another revision. First verify that no consumer or rollback generation
needs it. Check the role, version-only and explicit selectors, artifact
identities and retained pins. Follow the specific transition allowed by the
entry checker; do not bypass the checker or repin a shipped build. Keep
published Linux version refs intact.

The fixed resolver imports the selected tree for the native platform with empty
configuration and overlays. Kernel, configuration, kernel-side ZFS, external
modules and livepatch build tools use the selected package set. OS module
evaluation, runtime services, inspection and ZFS userspace use current OS pkgs;
ZFS userspace keeps the selected paired ZFS source revision. eBPF kernel-facing
generation/compilation uses the selected set while its userspace loader remains
current. Explicit development source overrides carry the selected environment
without claiming qualification. Unsupported custom kernel bindings must fail
instead of mixing package sets.

### Choose the nixpkgs pin for a new build

For every newly authored kernel version or numbered build, take `rev` and
`narHash` from the root system `nixpkgs` input in the candidate OS `flake.lock`.
From the repository root, follow the root node's `inputs.nixpkgs` edge to the
locked GitHub `NixOS/nixpkgs` input. For a direct edge, run the following command
to check the source, full commit and unpacked SRI hash and print the catalog pair.

```sh
jq -e '
  .nodes[.root].inputs.nixpkgs as $input
  | select($input | type == "string")
  | .nodes[$input].locked
  | select(.type == "github" and .owner == "NixOS" and .repo == "nixpkgs")
  | select(.rev | test("^[0-9a-f]{40}$"))
  | select(.narHash | test("^sha256-[A-Za-z0-9+/]{43}=$"))
  | {rev, narHash}
' flake.lock
```

If the lock uses a different edge shape or the checks fail, resolve the actual
root system input and confirm its source and both locked values before proceeding.
Set `nixpkgs_rev` to that `rev` and independently prefetch the unpacked tree.

```sh
nix store prefetch-file --unpack --json \
  "https://github.com/NixOS/nixpkgs/archive/$nixpkgs_rev.tar.gz"
```

Require the returned `hash` to equal the lock's `narHash`. Copy the lock's pair
literally into the build's `nixpkgs` attribute. An unavailable source blocks the
update. If the locked package set lacks a required API, select and verify an
existing compatible immutable recipe with the new build, adding and qualifying a
new recipe version only if needed. This nixpkgs tree hash is independent of
both the [Linux source pin](#pin-the-linux-source) and the Linux archive hashes.

### Initial pinned baseline

When their pinned definitions were introduced, 6.12.117, 6.12.118, 6.12.119 and
6.18.49 took the then-current OS lock's root nixpkgs commit
`64ac961a07ffd23b52f06ae9f6e6fc84dad7906e` and tree hash
`sha256-ZFSdGT2a6iMRkmZY7tVc6Tuxuh2+udijk/COzwU+9Uo=`. These entries preserve
their introduction dates, Linux/ZFS pins, configuration values and existing
patch contents and order. The former kernel-specific lookup had no payload
directory in this baseline, so these builds declare `kernelPatches = [ ];`.

The complete inputs for the builds that preceded these entries are unproven.
Qualify each pinned baseline as its own construction and require separate proof
of reproduction for older deployed artifacts. The isolated package set excludes
mutable OS overlays, including the minify util-linux policy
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

Record the predecessor's complete catalog entry and trace the effective patch
order for configuration generation and kernel builds in both ZFS modes. Include
`kernelPatches`, `postConfigPatches` and patches added by the selected recipe or
builder.

Put Linux source fixes in the downstream Linux Git history, including upstream
backports and fixes for compatibility with the selected toolchain. Use OS
package patches for construction needs such as supplying a fixed seed for
reproducible builds. Check each patch's provenance and inspect the pinned and
candidate Linux trees before deciding which layer carries it.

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

When a Linux commit carries a fix previously applied by the OS package, record
the commit that supplies it and drop the duplicate patch from the candidate
build's effective patch list. Compare the resulting source trees with their
respective package patches applied in order. A move alone must preserve file
contents and modes. Explain any intended differences when also porting the
source. Keep patch files that retained builds still reference.

Finish logical ownership, dependency order, messages and provenance. Remove
fixup/WIP residue and search changed files for conflict markers. Capture direct
review and focused checks for adapted code. Diagnose and fix build failures while
preserving every carried patch and its behavior before declaring the update ready.

## Publish the final source and register it

Before uploading any source cache artifact, the exact Linux commit must be
available on the canonical Linux `origin`. If it is not, publish it on a dated
preparation branch through the authorized feature workflow. Read that branch
back with `git ls-remote --heads origin "refs/heads/$prep_branch"`; for an
already published version, read its exact version ref instead. Require the
full remote SHA to match `new_head` before the upload. A complete local clone
can seed and build `git-tar` locally, but does not replace this pre-upload
origin check. Keep the preparation branch and backup refs for recovery. After the
patch-series policy's review and exact-head validation gates pass, publish the
verified Linux head on the selected version branch. Use
`vpsadminos-<upstream-version>` for the first publication. Do not merge the stack
into Linux's default branch or a series branch, or update a floating series
alias such as `vpsadminos-6.12` without direction.

If a Linux source fix is needed after version-branch publication, keep the
original branch at its published head and prepare the fix in Linux history.
Inspect the existing refs and use the next version branch for that upstream
release, such as `vpsadminos-<upstream-version>-2` or `-3`. Make the candidate
available on the dated preparation branch and verify its exact remote SHA.
Pin that commit and its [recipe-specific source hash](#pin-the-linux-source)
in the candidate OS build and remove the duplicate package patch if present. Review and qualify the exact Linux and
OS inputs, then publish the verified Linux head on the new version branch.
Confirm its remote SHA before integrating the OS change into `staging`. Follow
the [product verification procedure](#verify-the-selected-product).

Before final publication, inspect the chosen version branch. This example uses
the first release's branch name.

```sh
version_branch="vpsadminos-$target_version"
git ls-remote --heads origin "refs/heads/$version_branch"
```

If it already points to `new_head`, the version branch is already published.
If absent, publish with `git push origin "$new_head:refs/heads/$version_branch"` under the task's
source-publication authorization. Read the exact remote ref again and require
its full SHA to equal `new_head`. If it points elsewhere, preserve it and inspect
why; do not force-update or repoint it to finish the task.

Do not create downstream release tags automatically. Reading and verifying
upstream release tags remains part of source discovery. Record the canonical
remote, full version-branch ref, freshly verified remote SHA, final tested Linux
SHA and consuming OS catalog revision/hash in the existing tracker.

### Pin the Linux source

Use the full, reviewed commit as `new_head`. With `git-tar`, use a complete,
verified local clone with the commit under a durable ref and an independent
backup. Do not use a partial clone for an offline seed. Set `git_dir` to the
absolute path of the complete bare clone, and `nixpkgs_source` to the verified
unpacked tree for the build's selected [nixpkgs pin](#choose-the-nixpkgs-pin-for-a-new-build).
Set `git_bin` to the `bin` directory of Git from that package set. Run its
stock `fetchgit` checkout script in an isolated environment with no network
access and no host Git configuration. This recipe does not use submodules,
Git LFS or checkout transforms. Use a new directory under `roots` and the
same output name as the canonical fetcher:

```sh
(
    set -eu
    mkdir "$roots/seed" "$roots/seed/home"
    resolved=$("$git_bin/git" --git-dir="$git_dir" rev-parse --verify "$new_head^{commit}")
    test "$resolved" = "$new_head"
    env -i HOME="$roots/seed/home" PATH="$git_bin:$PATH" LC_ALL=C \
        GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_NO_LAZY_FETCH=1 \
        bash "$nixpkgs_source/pkgs/build-support/fetchgit/nix-prefetch-git" \
        --builder --url "file://$git_dir" --out "$roots/seed/source" \
        --rev "$new_head" --name source
    nix hash path --sri --type sha256 "$roots/seed/source"
)
```

Verify the checked-out tracked paths, executable bits, symlinks and source
changes against `new_head`. Check that the checkout has no `.git` directory or unsupported
checkout features. Do not substitute a worktree copy or a GitHub archive.
Record the recursive SRI as the catalog's Linux `sha256`, not the archive's
flat SHA-256. Preserve the Git backup, commit, OS revision and lock.

After [evaluating the selected build](#verify-the-selected-product), set
`tree` to its canonical `linuxTree` and `tree_hash` to the reviewed catalog SRI.
Import the verified directory named `source` in the store used by the build
and root the exact output:

```sh
(
    set -eu
    test "$(nix hash path --sri --type sha256 "$roots/seed/source")" = "$tree_hash"
    imported=$(nix-store --add-fixed --recursive sha256 "$roots/seed/source")
    test "$imported" = "$tree"
    nix-store --realise "$tree" --add-root "$roots/linux-tree" --indirect
    test "$(readlink -f "$roots/linux-tree")" = "$tree"
)
```

The local checkout seeds the canonical fixed-output tree. Do not rewrite the
canonical fetcher's URL or pack a separate archive from the local checkout.
Keep both the rooted tree and its Git backup for recovery.

#### Retained `fetchurl` recipes

For a build whose recipe uses `fetchurl`, the Linux hash still covers the
GitHub archive **bytes**, not an unpacked NAR or source tree:

```sh
archive_url="https://github.com/vpsfreecz/linux/archive/$new_head.tar.gz"
nix store prefetch-file --json "$archive_url"
```

Pin the full `new_head` and returned SRI `hash` in the candidate catalog build.
Do not use `--unpack`. [Realize the selected source](#verify-the-selected-product)
to confirm the pin. If the Linux commit changes during preparation, recompute
the hash for its recipe. Keep a single final pin rather than intermediate
repins; never change a retained pin to get past a fetch failure.

Add a regular `os/packages/linux/catalog/<version>.nix` file. Use the exact
`X.Y.Z` version as the filename stem and return an attribute set from the
`{ lib }:` function. Carry forward the predecessor's compatible configuration,
features, package patches and ZFS revision, hash and patches in its new
`builds."1"` entry, together with the verified nixpkgs tree pin and recipe. Check
the version-conditional patches and all builder paths; a field that worked on the
predecessor may not apply to the new release. For a new numbered build of an
existing version, add the next revision with the
[root system nixpkgs pin](#choose-the-nixpkgs-pin-for-a-new-build).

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
        src = c.boot.kernelPackage.src;
      in {
        selected = c.boot.kernelVersion;
        buildRevision = c.boot.kernelBuildRevision;
        nixpkgsPin = c.boot.kernelBuild.definition.nixpkgs;
        nixpkgsSource = toString c.boot.kernelBuild.nixpkgsSource;
        linuxVersion = c.boot.kernelPackage.version;
        linuxSource = toString src;
        linuxSourceDrv = src.drvPath;
        linuxTree = if src ? sourceTree then toString src.sourceTree else null;
        linuxTreeDrv = if src ? sourceTree then src.sourceTree.drvPath else null;
        linuxGit = if src ? sourceTree then {
          inherit (src.sourceTree) url rev outputHash outputHashMode;
        } else null;
        linuxDrv = c.boot.kernelPackage.drvPath;
        zfsUserSource = toString c.boot.zfsUserPackage.src;
        zfsBuiltinSource = toString c.boot.zfsBuiltinPkg.src;
      };
  in { stable = inspect false; unstable = inspect true; }
'
```

Compare the selected entry's Linux revision and source hash with the inputs to
the evaluated source derivation. For `git-tar`, `linuxGit` must show the
canonical Git URL, exact revision and catalog SRI with `outputHashMode` set to
`recursive`. The tree and archive have different derivations. For `fetchurl`,
compare the URL and fixed-output archive-byte hash. Check that the requested
role resolves to the target, and confirm the other role and retained entries
against the base. For
add-only or explicit-pin checks, add
`{ boot.kernelVersion = "TARGET"; boot.kernelBuildRevision = 1; }` to the
evaluated modules with the actual version and revision substituted. Evaluate
affected built-in and external ZFS paths and inspect their actual package
patches and source identities.

For each new build, compare the evaluated `nixpkgsPin` with the pair from the
candidate OS lock. Run `nix hash path` on `nixpkgsSource` and require that hash,
the independent unpacked prefetch hash and the locked `narHash` to agree. Check
these values at authoring, at review on the final committed head, and again
after refreshing the integration base. If the pair drifts, resolve it in the
still-unmerged change and repeat affected source, recipe and product checks.

Set `src` and `src_drv` to the intended selection's `linuxSource` and
`linuxSourceDrv`. Use the same daemon for evaluation, realization and product
builds. Set `roots` as in the [local build procedure](#build-and-validate-locally).
For `git-tar`, verify the canonical tree path against the rooted offline seed
before running this source-only build. Use the normal approved developer daemon
with the verified tree rooted and the selected recipe's pack-tool inputs already
available under valid existing retention. Reuse that retention; fresh per-tool
roots are not required. Do not create a separate store, replace the daemon or
disable its normal sandbox, signature or content checks to pack an archive.
Do not pack the local fetcher directly: the shared kernel and livepatch consumers
must use the exact archive from the canonical derivation.

Use the same effective store, substitution, builder and network policy for the
plan and realization below, including any explicit command options. For an
explicitly offline run, disable acquisition for evaluation, planning and
realization: no source fetching, substitution or remote builders. Missing local
prerequisites stop the run; do not acquire them as an implicit fallback.

Inspect the exact source-only plan first:

```sh
nix-store --realise --dry-run "$src_drv"
```

Only the selected archive may need to be built or, if policy permits, substituted
at this stage.
Stop if the plan includes a source fetch, missing tool inputs, kernel,
configuration or module compilation, or other unexplained realization work.
Resolve the missing prerequisite or wrong selection before continuing.
Evaluation can write ordinary derivations and evaluator metadata; that is not
extra build work and needs no advance inventory of metadata paths. Check the
realization plan and resulting artifact, not a bespoke isolation harness.

```sh
(
    set -eu
    nix-store --realise "$src_drv" --add-root "$roots/linux-source" --indirect
    test "$(readlink -f "$roots/linux-source")" = "$src"
    test -f "$src"
    test ! -L "$src"
    test ! -x "$src"
    nix hash file --sri --type sha256 "$src"
    nix path-info --json --json-format 1 "$src"
    refs=$(nix-store --query --references "$src")
    test -z "$refs"
)
```

Stop on failure. With `git-tar`, verify the gzip stream with `gzip -t "$src"`.
Before extracting, inspect `tar -tvzf "$src"` for a single `linux-<rev>/` root
and only files, directories and symlinks within it. Reject duplicate paths,
absolute paths and links that escape the root. Then extract as an
unprivileged user and compare the extracted tree with the catalog pin:

```sh
(
    set -eu
    unpacked=$(mktemp -d "$roots/unpacked.XXXXXX")
    tar -xzf "$src" -C "$unpacked"
    extracted_hash=$(nix hash path --sri --type sha256 "$unpacked/linux-$new_head")
    test "$extracted_hash" = "$tree_hash"
)
```

When establishing or changing the recipe, verify that two independent builds
from the same verified tree produce identical archive bytes; another
realization of an existing output is not a rebuild. The tar is
an ordinary derivation, not a second fixed-output pin. Record its derivation,
output, size, flat hash, NAR hash and references. For `fetchurl`, require the
flat hash to match the catalog pin. For cache seeding, publish only the exact
verified archive through the [binary cache procedure](binary-cache.md#kernel-source-archives).

Run Nix formatting and required hooks. For process changes, validate the
skill using skill-creator's `quick_validate.py`, inspect metadata, links and
examples, and run `make doc` in the declared environment.

Review all intended final commits, the complete Linux ranges/correspondence and
OS diff under the active independent-review rules before long product checks.
Include package-layer decisions, documentation placement, exact source pins and
history/migration provenance in that review.

The kernel workflow derives its matrix from every `lib.kernelBuilds` entry and
both built-in/external ZFS modes. Pushes to any branch trigger it when the changed
paths match the filters in `.github/workflows/kernels.yml`. Each job builds and
uploads a separate toplevel for its selected kernel build and ZFS mode. Use the
[local build procedure](#build-and-validate-locally) to evaluate the plan and
root the exact output before testing.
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
For `git-tar`, the source link keeps the canonical tar, not the build-only
Git tree. Root the tree separately and retain its Git provenance and backup.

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
Qualify a new build's kernel and module ABI and both ZFS modes before delivery.
Before rollout, verify the intended older-boot transition to the final
configuration, including any running livepatch stack. Follow the [older-boot
qualification procedure](livepatches/process.md#verify-an-older-boot-with-newer-userspace)
when livepatching applies.
Record exact heads, inputs, outputs, results and checks that remain unrun.

## Publish the OS candidate and finish verification

Run the required quick checks, including the staged catalog check, and commit
the intended catalog, selector, test and documentation changes with the normal
hooks enabled. Verify the committed head, then complete independent review of
the final Linux stack and complete OS base-to-head series. Include source and
cache identities, patch correspondence, package-layer decisions, history
consolidation and migration provenance, including "no migrations" when
applicable. Fix findings under their logical owners and repeat affected checks
and review.

After the source archive has passed signed public readback and cold
substitution, publish the OS candidate branch through the authorized feature
workflow. Check the remote ref before pushing and read it back afterward;
require exact equality with the reviewed OS head. Use ordinary pushes, never a
force push. If a candidate ref conflicts or a history refresh cannot
fast-forward it, preserve it and use a new dated candidate ref rather than
overwriting published history. Do not push candidate content to `staging`.

Inspect the actual workflow filters and triggers for that head. Record each
required candidate CI run and attempt, its full SHA, selected kernel build and
ZFS modes, and result. If no required run starts, use the workflow's supported
candidate-ref trigger; a push without a run is not passing CI. Diagnose failed
jobs before a rerun. Keep useful existing results tied to their tested inputs,
avoid duplicate costly builds and do not infer coverage from an unrelated green
run. Continue through CI results without asking for another step approval.

Before reporting merge readiness, refresh the intended integration base and
resolve relevant drift. Recheck the new build's nixpkgs pair against the
candidate lock, final Linux revision and recipe-specific source pin, selectors,
and affected quick checks. Renew review and product/CI evidence where the
changed inputs require it. Confirm the exact reviewed and validated Linux head
is published on its prescribed version ref before OS integration.

Report the final OS base/head and Linux refs/heads, source and retention/readback
evidence, local checks, independent review, candidate CI and any remaining
limits. Required checks that failed or were not run block readiness; name the
first actual constraint instead of claiming success. When these gates pass,
leave the candidate ready for merge. Do not merge or deploy unless that separate
operation has been authorized.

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
OS catalog continues to pin the full immutable Linux commit and the hash for
its selected recipe, never the moving branch name. For `git-tar`, keep the
reviewed Git objects and exact OS recipe and lock so the same archive can be
rebuilt. Recover the original build rather than repinning a retained slot. OS integration and other repositories retain
their own explicit approval, final-head review and check requirements. Deployment
is a separate action. Tune this process from demonstrated execution gaps and
keep individual run results in the tracker.
