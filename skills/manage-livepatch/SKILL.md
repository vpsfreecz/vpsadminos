---
name: manage-livepatch
description: Route vpsAdminOS numbered kernel livepatch work to the repository-owned release process, target page, source interfaces and stable maintainer commands. Use when creating, updating, qualifying, operating or retiring a vpsAdminOS kernel livepatch release.
---

# Manage a kernel livepatch

This skill is a router. It does not replace the repository process or a target
page's release-specific safety instructions.

When the task is to discover or select security fixes from a stable release
range, first follow the
[security backport selection guide](../../docs/os/livepatches/security-backports.md)
and obtain approval for its exact fix groups. Then use this router for the
approved fixes. When the request already supplies an exact fix, use this
router directly unless the fix affects KVM. Route every KVM request, including
an exact supplied fix, through the guide's
[KVM default and opt-in policy](../../docs/os/livepatches/security-backports.md#kvm-default-delivery-and-opt-in-feasibility)
before the generic process.

1. Read the repository [agent instructions](../../AGENTS.md).
2. Read the [canonical livepatch process](../../docs/os/livepatches/process.md)
   and [downstream patch-series policy](../../docs/os/patch-series-policy.md).
3. Read the applicable page under `docs/os/livepatches/`. If no target page
   exists, start it from the [target-page template](../../docs/os/livepatches/template.md).
4. Inspect the [catalog/normalizer](../../os/livepatches/lib.nix),
   [target-bound producer](../../os/packages/livepatch-module/default.nix) and
   [runtime manager](../../os/modules/services/livepatches/default.nix) for the
   interfaces affected by the request.
5. Use the stable maintainer entry points below. Follow the canonical process
   for their prerequisites, evidence and stopping conditions.

Push normal feature branches to trigger applicable GitHub Actions on project
runners. The qualification workflow uploads captured closures to the signed
public cache before guest results exist; this is development cache use, not
release publication or proof that profiles passed. Do not wait for local vendor
hardware, a separate lab or extra approval solely for normal CI/cache use.
Respect explicit non-disclosure instructions, require the process's real-host
profile evidence, keep published batches immutable, and obtain integration and
activation approvals separately.

```sh
tools/livepatch/discover.sh --plan livepatch-plan.json --matrix livepatch-matrix.json
tools/livepatch/capture.sh --plan livepatch-plan.json --output livepatch-capture.json --evidence-dir livepatch-evidence
tools/livepatch/verify.sh --plan livepatch-plan.json --capture livepatch-capture.json
tools/livepatch/verify.sh --plan livepatch-plan.json --capture livepatch-capture.json --row-id ID --result result.json
tools/livepatch/run-profile.sh --plan livepatch-plan.json --capture livepatch-capture.json --row-id ID --state-dir DIR
```

Keep `livepatch-capture.json` beside `livepatch-evidence`. For any other
evidence location, pass the same exact `--evidence-dir` to direct verification
and profile execution. The [canonical process](../../docs/os/livepatches/process.md)
defines relocation and refusal behavior.

Generic test selectors are `kernel/livepatch-batch@<row-id>`,
`kernel/livepatch-set@<row-id>` and `kernel/livepatch-fix@<row-id>`.

Do not treat workflow job names, flake evaluation expressions, temporary
artifact paths, direct Nix store commands or internal JSON queries as public
interfaces.
