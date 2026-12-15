---
name: update-kernel
description: Update a vpsAdminOS stable or unstable kernel selection, or add a selectable kernel version, while preserving the complete packaged downstream patch stack and Linux/ZFS pairing. Use for kernel version ports and catalog updates; numbered livepatch releases use manage-livepatch.
---

# Update a kernel

1. Read the repository [agent instructions](../../AGENTS.md), the
   [kernel update process](../../docs/os/kernel-updates.md) in full, and the
   [downstream patch-series policy](../../docs/os/patch-series-policy.md).
2. Establish the requested target, stable/unstable role and add-only or selector
   replacement intent. Derive the predecessor and complete downstream range from
   current package pins and upstream history on every run. Include patches
   without a product subject prefix and patches applied by the package builders.
3. Follow the process through semantic conflict resolution, complete old-to-new
   correspondence, final source publication, archive-byte hashing and catalog
   registration. Each numbered build owns its immutable nixpkgs tree pin and
   recipe, Linux/config/patch inputs and paired ZFS source. For every newly
   authored version or numbered build, copy the full revision and unpacked tree
   hash from the candidate OS `flake.lock` root system `nixpkgs` input. Use the
   [pin procedure](../../docs/os/kernel-updates.md#choose-the-nixpkgs-pin-for-a-new-build)
   for the lock lookup and independent prefetch. Compare the evaluated pin and
   resolved tree with the lock on the final head at review and after refreshing
   the integration base. Resolve drift in the still-unmerged change and repeat
   affected checks. Keep build 1 as the default. Retain existing catalog versions
   when moving a selector. Use original build definitions and pins for selector
   changes and restorations. Verify the selected revision and resolved Linux/ZFS
   identity for the requested role.
4. Use the selected kernel's package set for kernel/module/livepatch build
   inputs. OS runtime and ZFS userspace use current pkgs. Qualify ABI and both
   ZFS modes before delivery and verify the intended older-boot transition
   before rollout. Keep qualification tied to the exact tested construction.
   Retain old boot and livepatch-managing generations and their required cache
   inputs for recovery.
5. Keep this run's exact refs, generated patch inventory, resolutions and results
   in its existing Markdown tracker. Use native Git/Nix/build/test interfaces;
   do not add a fixed patch inventory or a separate tracking/helper framework.

Final Linux delivery is the reviewed and verified exact head on
`vpsadminos-<upstream-version>`, without a Linux default/series merge or automatic
downstream tags. Keep the OS pin at the full commit and archive-byte hash. Follow
the process for existing-branch checks and publication proof; OS integration and
machine deployment retain their separate authorization and review rules.
