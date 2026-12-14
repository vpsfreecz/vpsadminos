# Porting vpsAdminOS to a New Nixpkgs Release

This document describes how to move vpsAdminOS between NixOS/nixpkgs releases.

The main rule is to keep the port reviewable. Compatibility changes, release
version changes, and generated gem metadata belong in separate commits.

The main development branch of vpsAdminOS supports only the current stable
NixOS/nixpkgs release. A port replaces support for the previous release on
that branch. Use the current release's APIs
directly and remove version checks, option probes and fallback implementations
that exist only to support older releases.

A new nixpkgs release alone is not a reason to change `system.stateVersion` or
remove persisted-state upgrade tests. Preserve recovery records and supported
kernel and runtime ABI contracts.

## Preparation

1. Read the target NixOS and nixpkgs release notes, and the release announcement if
   available. Follow linked migration guidance that applies to the packages and
   services used by the port.
2. Confirm the current base branch and recent generated gem commit.
3. Before changing nixpkgs or applying porting changes, create and publish a
   branch named `vpsadminos-<outgoing-release>` from the last commit of the
   original release on the base branch. For example, when porting from 26.05
   to 26.11, preserve the 26.05 tip as `vpsadminos-26.05`. Use this branch for
   fixes and changes that need to be backported to the older release. If the
   branch already exists, preserve its history instead of recreating or
   resetting it.
4. Create a feature branch and worktree.
5. Enter the development shell before running repository tools:

```shell
nix develop
```

6. Install or sign hooks before committing:

```shell
overcommit --sign
overcommit --install
```

## Update Nixpkgs

Set `inputs.nixpkgs.url` in `flake.nix` to the branch selected for the port.
A released NixOS channel uses:

```nix
inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-<release>";
```

Then update the lock file:

```shell
nix flake lock --update-input nixpkgs
```

Verify that the locked snapshot reports the target release.

Keep unrelated inputs unchanged unless evaluation or build failures show that
they must move as part of the same port.

## Evaluate Before Broad Edits

During a Nixpkgs port, require a warning-free evaluation of the buildable
host, stable templates and any other affected outputs before building. Use
`abort-on-warn` to turn the first evaluation warning into a failure and
`eval-cache = false` to force a fresh evaluation. `--show-trace` helps locate
the caller.

```shell
(
  for attr in packages.x86_64-linux.toplevel \
    packages.x86_64-linux.template-stable \
    packages.x86_64-linux.template-impermanence-stable
  do
    nix eval --raw --option abort-on-warn true --option eval-cache false \
      --show-trace ".#$attr.drvPath" || exit $?
    printf '\n'
  done
)
```

When porting host defaults or modules, also run the bare host check with
warnings fatal.

```shell
nix eval --raw --option abort-on-warn true --option eval-cache false \
  --show-trace .#checks.x86_64-linux.os-eval.drvPath
```

The bare profile can fail on an existing firewall diagnostic. OpenSSH's
default `openFirewall` adds TCP port 22, and the stateless iptables firewall
ignores that allowance when conntrack is disabled. Compare the failure with
the outgoing release and record whether it was already present. An inherited
warning still leaves the bare check failed and can hide later warnings.
Investigate every new warning and resolve it before accepting the port.

Follow the trace to the option or package caller that needs updating. Make the
fix in the repository that owns the caller and rerun the affected evaluations.
Check these locations as appropriate.

- compatibility options in `os/modules/nixos-compat.nix`;
- imported or renamed NixOS module options;
- local overlays in `os/overlays/`;
- local packages in `os/packages/`.

Prefer source-level package fixes over weakening compiler or linker checks
globally.

## Preserve the Deployed Kernel and Livepatch Chain

The deployed `staging` build is the compatibility baseline for a userspace
port. Keep its immutable kernel construction, public livepatch producers and
module identities. Future fixes extend that target's existing contiguous
release chain. Do not introduce a build revision merely to preserve a feature
branch; a genuinely different kernel construction needs independent
qualification.

Verify the actual rolling path before rollout: boot matching staging userspace
and its kernel, load the existing stack, then switch to the port with
`services.live-patches.loadOnSwitch = false`. Confirm that the boot and loaded
modules are unchanged and recognized by the new manager. Explicitly load the
next patch, check convergence and workload health, then reverse only that patch
and verify the predecessor stack. Keep the generation that manages the loaded
stack for recovery. Do not force admission or unload an older patch below an
active successor. A fresh candidate boot does not prove this transition.

Use the [older-boot qualification procedure](docs/os/livepatches/process.md#verify-an-older-boot-with-newer-userspace).
Historical boot contracts remain separate and require their declared inputs;
one tested boot does not establish compatibility with every older build.

## Container Templates

For a stable NixOS release port, update the stable container surface:

1. Add `os/lib/nixos-container/stable/vpsadminos-<release>.nix`.
2. Keep `os/lib/nixos-container/stable/vpsadminos.nix` compatible with the
   current stable release.
3. Register the versioned module in `nix/flake/containers.nix`. Its release map
   supplies the grouped `nixosModules.containers` exports and underscore aliases.
   Stable guest templates use `nixpkgsContainerStable` independently of the
   host's primary input. Update this guest input's channel and lock for the
   release. Keep unstable on its own input.
4. Add image scripts under:
   - `image-scripts/images/nixos-<release>/`
   - `image-scripts/images/nixos-<release>-impermanence/`
5. Move `latest` and `stable` tags in `os/configs/image-repository.nix` only
   after the official release is confirmed and the corresponding templates build.

Build the templates:

```shell
nix build .#template-stable .#template-impermanence-stable --no-link
```

## Version Bump

Run the vpsAdminOS version bump only after the compatibility changes are
identified:

```shell
make version VERSION=<release>
```

This changes version constants, man page version strings, and related release
metadata. Keep these changes in their own commit. Do not mix them with Nix
module fixes, package fixes, or template logic.

## Gem Rebuilds

The Nix packages build vpsAdminOS gems from local source. When their versions
change, update the exact local gem requirements in `os/packages/*/Gemfile`, then
regenerate the package metadata:

```shell
make -B gems
```

This includes `osctl-env-exec`. Use `-B` because the `osctl-exportfs` and
`osctl-image` targets share their names with directories; Make can otherwise
consider them up to date.
The generator reads local gemspecs and the locked `netlinkrb` and `ruby-lxc`
sources, then restores each package's canonical Gemfile. The version target
does not update these Gemfile requirements.

This step does not create a build ID or upload gems. Review external dependency
changes and keep unrelated updates out of the port. If a native
dependency fails against the new toolchain, fix the owning dependency and update
its source pin separately before regenerating affected metadata.

Commit `os/packages/*/{Gemfile,Gemfile.lock,gemset.nix}` separately from source
version changes. Use this subject-only message:

```text
os: update packaged gem dependencies
```

## Validation

Repeat the applicable warning-failing evaluations on the final port. If a
configuration repository supplies its own Nixpkgs or enables additional
services, repeat the check on the affected systems with their actual pins
and follows. Build the templates and the host OS closure once their
evaluations pass.

```shell
nix build .#template-stable .#template-impermanence-stable --no-link
nix build .#toplevel --no-link
```

Read the build logs on success as well as failure. Fix port-related build
warnings and rerun the affected checks.

After regeneration, check the local gem versions in package Gemfiles, normalized
locks and gemsets against the source gemspecs. Look for stale local requirements
and unintended changes to third-party versions or hashes.

Run targeted tests according to the affected surface. For container template
ports, prefer image repository and NixOS container smoke tests first, then
broaden to the relevant `osctl/*` or CI subset if shared behavior changed.

## Commit Structure

Use this order:

1. Compatibility and porting code.
   - Nixpkgs input and lock update.
   - NixOS option/module compatibility.
   - Container module and image script updates.
   - Local overlay/package fixes.
   - Dependency version requirements such as native gem dependencies.
2. vpsAdminOS version bump from `make version`.
3. Generated packaged gem update from `make -B gems`.
4. Documentation or follow-up notes.

Each non-generated commit message must explain why the change is needed.
Generated gem commits use the subject-only style described above.

## Compatibility Notes

Before merging or deploying, check whether the port changes any of:

- osctld persisted state or on-disk formats;
- ZFS feature defaults or rollback behavior;
- vpsAdminOS module options consumed by configuration repositories;
- generated NixOS container modules or image metadata;
- APIs or protocols between vpsAdmin, osctld, osctl, and osctl-image.

A pure nixpkgs release port should normally avoid state format changes. If a
state or protocol change becomes necessary, document deployment ordering and
rollback implications in the commit or accompanying plan.
