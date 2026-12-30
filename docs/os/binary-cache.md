# Binary cache
vpsAdminOS has its own binary cache which contains builds of vpsAdminOS
with the current NixOS stable branch. Using it can save a lot of time building
the kernel.

```nix
{ config, ... }:
{
  nix.settings = {
    substituters = [ "https://cache.vpsadminos.org" ];
    trusted-public-keys = [ "cache.vpsadminos.org:wpIJlNZQIhS+0gFf1U3MC9sLZdLW3sh5qakOWGDoDrE=" ];

    # Enable fallback in case the binary cache is unreachable
    fallback = true;
    connect-timeout = 15;
  };
}
```

## Kernel source archives

Nix checks its substituters for the exact kernel archive. For `git-tar`, a
cache hit skips both the Git fetch and the pack. If the archive is unavailable
but the pinned tree is cached, Nix repacks the tree. If neither is cached,
restore and verify the tree from retained Git objects or let the canonical
builder fetch the pinned revision over Git. This recipe does not use
GitHub-generated archives. Retained `fetchurl` recipes still download and
hash-check their pinned archive on a miss. An archive hit does not prove that the kernel or
its modules are built.

On approved builders, check `extra-substituters` and `extra-trusted-public-keys`
on the daemon or remote builder that will realize the archive. Settings in
the calling shell alone do not prove the builder uses them. Use the public URL
and key shown above. Consumers do not need publisher access. Keep signature
and content checks enabled; do not change trust or pins to get past a mismatch.

Kernel CI can upload the source with the other build inputs after a successful
toplevel build. For `git-tar` this retains the canonical archive linked by
`kernel-build-inputs/`, not its build-only tree or local Git backup. It does
not prewarm the first concurrent builders. For a new `git-tar` kernel source,
verify signed readback and cold substitution before triggering the first CI
run for that source. An ordinary
[kernel update](kernel-updates.md#scope-of-an-ordinary-update) includes prewarming
its exact verified source and candidate retention profile through the
established approved cache route. It needs no additional step approval. Use the
development machine's ordinary SSH push access. A branch push by itself does
not grant cache-write access or authorize a new endpoint, broader
ACL, trust change or production promotion. Honor explicit holds and narrower
requests; stop and report actual operation failures rather than bypassing them.
This release gate does not change ordinary miss handling.

### Warm and retain the exact source

Before uploading any source cache artifact, ensure its exact Linux commit is
available on the canonical Linux `origin` and read back the full remote SHA.
Require equality with the recorded Linux commit. Follow the
[source publication procedure](kernel-updates.md#publish-the-final-source-and-register-it):
use a dated preparation branch if the final version branch is not yet qualified.
Final version-branch publication still requires review and exact-head validation.

Use the [evaluated and locally rooted `kernel.src`](kernel-updates.md#verify-the-selected-product).
It must be one regular, non-executable archive with no store references.
Record the exact OS and Linux commits, recipe and source pin, source
archive derivation and output path, and the archive's flat SHA-256, NAR hash
and NAR size. Use the flat SHA-256 to compare archive bytes during readback;
only `fetchurl` recipes pin that hash in the catalog. For `git-tar`, the
catalog SRI pins the recursive checkout. The archive's NAR hash covers its
Nix store serialization, not just its bytes. Do not publish the build-only
Git tree, a differently named prefetch, or the kernel closure in place of
`kernel.src` when prewarming the source.

Assume the development machine already has ordinary SSH access to copy to the
cache and create a retention profile. Attempt the documented commands without
requiring a separate publisher, static SSH identity inspection or another
approval first. If SSH fails, preserve and report the command's actual failure;
do not infer an access blocker without trying it or obtain new credentials to
bypass a failure. Use the established operator-approved profile and GC procedure;
verify that it keeps a disposable regular-file path alive. The existing verified
procedure does not need fresh approval for each kernel update. If
that procedure is unknown or has changed, resolve it with the cache operator
before writing. Arrange the copy and profile update outside the cache GC
window. Check that the selected profile is absent or already holds this exact
source and has valid roots. Stop on a conflicting, dangling or unverified link.
Keep the local root throughout.

Set `name` to `candidate-kernel-source-<version>-r<build>-<fullsha>`, with
`fullsha` the Linux commit. Use `staging-kernel-source-<version>-r<build>-<fullsha>`
only for approved staging publication. Set `cache_known_hosts` to the
site-approved pinned host-key file (use an absolute path without spaces). Use
the development machine's ordinary SSH identity, not CI credentials. The existing
cache route is:

```sh
export NIX_SSHOPTS="-o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=$cache_known_hosts -o GlobalKnownHostsFile=/dev/null"
nix-copy-closure --to push@cache.int.vpsadminos.org "$src" &&
    ssh -o BatchMode=yes -o StrictHostKeyChecking=yes \
        -o "UserKnownHostsFile=$cache_known_hosts" -o GlobalKnownHostsFile=/dev/null \
        push@cache.int.vpsadminos.org sudo -n push-ci-generation "$name" "$src"
```

Verify that `/nix/var/nix/profiles/ci-$name-profile` resolves through its
recorded generation to `src` and that the generation is a GC root. The
candidate and staging profile defaults are 90 and 365 days respectively.
Verify the profile age, expiry and renewal owner under the established cache
procedure; resolve unknowns with the cache operator. Copying or reading an object
does not renew retention; setting an unchanged target can leave the original
profile timestamp in place. Confirm renewal rather than relying on a rerun.

### Verify public readback and a cold hit

Set `cache_key` to the public key shown above and use a fresh client without
cached positive or negative lookups for the path.

```sh
nix path-info --json --json-format 1 "$src"
nix path-info --store https://cache.vpsadminos.org --json --json-format 1 "$src"
nix store verify --store https://cache.vpsadminos.org --sigs-needed 1 \
    --option trusted-public-keys "$cache_key" "$src"
```

Compare the exact path, `narHash`, `narSize` and empty `references`. Check the
published signature against the named public cache key and path fingerprint.
The ordinary `git-tar` output needs the trusted cache signature. A retained
content-addressed `fetchurl` output can satisfy Nix trust without a signature;
do not treat that as signed readback.

Copy the public object into a separate empty test store and compare its flat
SHA-256 with the verified local archive. Then use an independent disposable
store to realize the exact selected `kernel.src` with normal substitution.
Preload only the evaluation prerequisites, never the source archive. These
disposable stores test cold substitution; they are not required for the
canonical archive build on the approved developer daemon. The source must start
absent, and the public cache must be the only substituter. Keep signature checks
enabled, set `fallback = false`, leave `builders` empty and set `max-jobs = 0`
in the probe store. Do not use `--offline`. Require logs showing a copy from that
cache, not a Git fetch, archive download or pack. Compare its NAR and flat archive hashes with the
verified local output. An already warm store does not show a cold hit.

### Recover a missing source

If the cache should have had the path, check the actual builder's cache
settings, exact store path and negative lookup cache. Ask the cache operator
to reconcile the file, profile target, root and expiry before another write.
After interruption or expiry, restore only the verified original output at
the same store path; repeat readback and cold substitution checks.

If both `git-tar` outputs are missing, recover the full Git commit from a
complete retained clone or independent backup. Use the exact OS recipe and
lock to repeat the verified seed and canonical pack. Compare the tree path
and SRI, tar derivation and output, flat hash and NAR hash with the recorded
identity. For retained `fetchurl` recipes, recover a copy with the original
archive-byte hash if the upstream URL no longer provides those bytes. Stop
if identity cannot be verified. Do not replace a conflicting profile or
change a shipped pin to restore availability.

For an observed signature, path or content mismatch, stop the affected
operation and preserve the evidence; this is not an ordinary cache miss. Keep
a verified archive and its exact pins for supported generations and rebuilds.
Source retention does not replace the roots for old boot and livepatch
generations. Keep those independently for rollback.
