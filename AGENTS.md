# Repository Guidelines

## Project Structure & Module Organization
- `os/`: NixOS-based system definitions, package overlays, and QEMU runner; gem packaging lives under `os/packages/*`.
- `osctl`, `osctld`, `libosctl`, `osctl-*`, `osup`, `svctl`, `osvm`, `test-runner`: Ruby gems/CLIs that back container management.
- `image-scripts/`: install media helpers; `tools/`: maintenance scripts (e.g., gem updates); `docs/`: MkDocs sources; `tests/`: Nix VM test suites plus machines/configs.

## Relationship With vpsAdmin
- vpsAdminOS is an independent container host platform. vpsAdmin is its main
  consumer, but not the only intended consumer.
- When vpsAdmin needs new vpsAdminOS behavior, design the vpsAdminOS side as a
  general-purpose primitive or interface that makes sense without vpsAdmin on
  top of it.
- Avoid encoding vpsAdmin-specific concepts, database IDs, backup workflows, or
  naming assumptions in osctld/osctl APIs unless they belong in an explicit
  integration boundary. Keep vpsAdmin-specific orchestration in vpsAdmin or its
  node-facing integration layer.

## Development Environment
- Enter via `nix develop` to pull Ruby, Nix, mkdocs, and ccache.
- Keep ccache available for kernel builds; build/test commands create `result/` symlinks in the repo root.

## Build, Test, and Development Commands
- `make`: build the vpsAdminOS system derivation in `os/`.
- `make qemu`: boot the built system in QEMU with persistent `sda.img`/`sdb.img`.
- `make toplevel`: build the system closure without launching QEMU.
- `./test-runner.sh test`: run the full Nix VM test suite; add patterns (`./test-runner.sh test 'docker/*'`) to scope runs.
- `./test-runner.sh debug <name>`: interactive REPL for a single test; `./test-runner.sh ls '<pattern>'` lists discovered cases.
- `make doc` / `make doc_serve`: build or serve the MkDocs site.

## Coding Style & Naming Conventions
- `.editorconfig`: 2-space indent for Ruby/Nix/C/XML, tabs-size-4 for Go, LF endings, UTF-8.
- Ruby targets 3.4; run `bundle exec rubocop` where enabled; favor explicit predicates and concise methods (`Style/NumericPredicate` enforced).
- Format Nix with `nixfmt`/`nixpkgs-fmt`; keep attribute names snake_case and package derivations under `os/packages`.
- Tests/scripts: snake_case filenames; gem/module names match their directories (`osctl-oomd`, `libosctl`, etc.).

## Kernel Version Updates

- Use the repository-owned `update-kernel` skill for kernel version ports and
  stable/unstable catalog selection changes. Read the
  [kernel update process](docs/os/kernel-updates.md) and
  [downstream patch-series policy](docs/os/patch-series-policy.md) before replaying
  a stack or changing its package pin. Follow the
  [source publication procedure](docs/os/kernel-updates.md#publish-the-final-source-and-register-it)
  to choose the first or a later version branch, retain published refs and
  publish the reviewed and verified exact head. Do not merge Linux into its
  default or series branches or create downstream tags automatically. The OS
  keeps its full commit/hash pin. Numbered livepatch releases use
  `manage-livepatch` and its release process.

## Userspace Ports and Running Kernels

- Treat the deployed `staging` kernel construction and public livepatch chain as
  the compatibility baseline for a userspace port. Preserve their kernel,
  producer and module identities; do not freeze a feature branch as a separate
  kernel lineage. A new build revision is for a genuinely different immutable
  kernel construction and needs its own qualification.
- Verify the rolling path on that staging boot: retain its loaded stack, switch
  userspace with automatic loading disabled, load the next contiguous patch
  through the production manager, then reverse only that patch and check the
  predecessor stack. A fresh boot into the candidate is not this proof. Follow
  [the older-boot procedure](docs/os/livepatches/process.md#verify-an-older-boot-with-newer-userspace)
  and keep the original generation available for recovery.

## Testing Guidelines
- Before adding or changing a numbered kernel livepatch, read the
  [canonical release process](docs/os/livepatches/process.md), start target
  documentation from its [template](docs/os/livepatches/template.md), and
  follow the [downstream patch-series policy](docs/os/patch-series-policy.md).
- Before adding, changing or retiring a userspace upgrade test, read the
  [userspace upgrade-test lifecycle policy](docs/os/testing.md#userspace-upgrade-test-lifecycle).
- Add reusable tests in `tests/suite/` and register them in `tests/all-tests.nix`;
  reuse machines from `tests/machines/` and configs from `tests/configs/`.
  vpsAdminOS VM tests use the stable kernel by default. Derive any expected
  release or module ABI from the stable selector and selected kernel package,
  not a version literal or the guest's `uname`. See
  [Stable-kernel NFS cancellation CI](docs/os/testing.md#stable-kernel-nfs-cancellation-ci).
- Review the whole-parent `schedulingCost` when adding tests or changing their
  runtime behavior. Use the shared bands and completed CI evidence described in
  [Maintaining scheduling costs](docs/os/testing.md#maintaining-scheduling-costs);
  unknown tests default to `10`. Preserve equal-cost random groups and test
  resources, assertions and timeouts.
- Pin only when stable cannot exercise an exact-target livepatch or a
  release-specific regression. Explain the target and why stable is insufficient
  in the owning registration. Keep private test files together in
  `tests/kernel-specific/<kernelVersion>/` or the owning numbered livepatch
  batch, not both. They retire with the kernel. Keep temporary diagnostic kernel
  overrides out of committed reusable suites.
- Use `my-test#script` for multi-script cases; set `expectFailure = true` when capturing known failures.
- Tests that transfer, copy, move, send, receive, back up, or restore
  containers or datasets must verify data integrity when the operation is
  expected to preserve data. Create a file at a known path with known contents,
  or an equivalent payload checksum, before the operation and assert that it
  survives intact on the destination or restored dataset.
- While developing, run `./test-runner.sh ls '<pattern>'` to explore cases and `./test-runner.sh debug <name>` for stepwise checks; per-test state lives under `result/`.

### Test runner tips
- When there are **no local changes** in `osvm` or `test-runner`, prefer the prebuilt gems: run from repo root with `./test-runner.sh …`.
- After modifying `osvm` or `test-runner`, run under `nix develop` to pick up local code: `nix develop .#test-runner --command bundle exec ./test-runner/bin/test-runner <args>` (cwd must be repo root so `$PWD/tests` is found).

### Overcommit hooks
- Do not bypass overcommit hooks. Commits must be created with the pre-commit hooks enabled (nixfmt, RuboCop, etc.) or run `nix develop --command overcommit --run` from repository root to ensure they pass before committing.

## Commit & Pull Request Guidelines
- Follow existing history: `<area>: <change>` (e.g., `os: ...`, `tests/distributions: ...`); present tense, scoped subjects.
- Each commit message must explain what the change does and why the change is necessary.
- Follow the permanent
  [downstream patch-series policy](docs/os/patch-series-policy.md) for OS
  integration history and the Linux, OpenZFS, and LXC downstream stacks. In
  particular, fold caused fixes into their logical owner, advance the owner's
  patch version, and never ship fixup/WIP residue as final history.
- `make gems` refreshes packaged Ruby gem metadata from local sources and flake
  inputs. It does not create build IDs or upload gems to a remote repository.
- Gem metadata commits created with `make commit-gems` or `make amend-gems`
  must contain only the subject line.
- Limit all commit message lines to 80 characters or fewer.
- Always write the commit message to a temporary file and commit with `git commit -F <tempfile>` instead of `git commit -m`.
- Keep commits focused and update docs/man pages when behavior changes.
- PRs should describe problem and solution, list commands/tests executed, link related issues, and attach logs/screenshots for user-visible changes.
- Note any NIX_PATH/binary cache expectations reviewers need to reproduce builds.

## Image-Scripts Release Bumps
- Use the `update-redhat-family-image-releases` skill for Rocky, AlmaLinux, Fedora, or full Red Hat-family image release updates. The versioned skill lives in `skills/update-redhat-family-image-releases/` and covers upstream HTTP repo lookups, the exact `build.sh` edits, required `./test-runner.sh test image-scripts/test@<image-name>` verification, and commit split guidance.
