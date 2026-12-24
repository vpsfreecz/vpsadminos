---
name: update-kernel
description: Update a vpsAdminOS stable or unstable kernel selection, or add a selectable kernel version, while preserving the complete packaged downstream patch stack and Linux/ZFS pairing. Use for kernel version ports and catalog updates; numbered livepatch releases use manage-livepatch.
---

# Update a kernel

1. Read the repository [agent instructions](../../AGENTS.md), the
   [kernel update process](../../docs/os/kernel-updates.md) in full, and the
   [downstream patch-series policy](../../docs/os/patch-series-policy.md).
2. Establish the target, role and replacement intent. Derive the entire
   downstream range from the selected pins, including package patches. Keep
   source fixes in Linux history and check that each fix is applied only once.
3. Follow the guide to verify the recipe's source pin, nixpkgs and paired
   ZFS inputs, then [build and validate locally](../../docs/os/kernel-updates.md#build-and-validate-locally).
   For `git-tar`, preserve the verified Git objects and keep the tree pin
   separate from the canonical tar's cache evidence. Keep released pins and
   rollback inputs. Change stable or unstable only
   when the update calls for it.
4. Record exact inputs, patch inventory, resolutions and checks in the existing
   tracker. Follow the guide's qualification, publication and recovery
   procedures before delivery. Verify the exact remote Linux version branch
   before OS integration. Activation and deployment need separate approval.
