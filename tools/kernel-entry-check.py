"""Offline validation of a Git snapshot's available-kernels.nix."""

import argparse
import base64
import shutil
import datetime as dt
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile


CATALOG = "os/packages/linux/available-kernels.nix"
# The exact pre-backfill catalog blob at b86287c105b7. Only the base may
# lack dates, and only when its catalog is this known migration input.
LEGACY_BLOB = "b8947c21a64a3c33d12d3f5b79b7ad069351aeca"
GCC16_PATCH_DIRECTORY = "os/packages/linux/kernel-specific/6.12.122"
GCC16_PATCH = f"{GCC16_PATCH_DIRECTORY}/gcc-plugins-gcc16.patch"

RECIPE_V1 = tuple("os/packages/linux/" + name for name in (
    "default.nix", "generic.nix", "manual-config.nix", "common-config.nix",
    "generate-config.pl", "randstruct-provide-seed.patch",
    "randstruct-provide-seed-5.19.patch",
)) + ("os/packages/zfs/default.nix",)

# These are the lib.kernel values used by the catalog. Keep evaluation
# independent of flake inputs and package instantiation.
CATALOG_EXPR = f'''
  let
    root = toString <catalog-root>;
    plain = value:
      if builtins.isPath value then
        let path = toString value; prefix = root + "/";
        in if builtins.substring 0 (builtins.stringLength prefix) path != prefix then
          throw "patch path is outside the Git snapshot"
        else builtins.substring (builtins.stringLength prefix) (-1) path
      else if builtins.isAttrs value then builtins.mapAttrs (_: plain) value
      else if builtins.isList value then map plain value
      else value;
  in plain (import (<catalog-root> + "/{CATALOG}") {{
    lib.kernel = rec {{
      yes = {{ tristate = "y"; optional = false; }};
      no = {{ tristate = "n"; optional = false; }};
      module = {{ tristate = "m"; optional = false; }};
      unset = {{ tristate = null; optional = false; }};
      freeform = value: {{ freeform = value; optional = false; }};
      option = x: x // {{ optional = true; }};
    }};
  }})
'''


GIT_ENV = {**os.environ, "GIT_NO_LAZY_FETCH": "1", "GIT_NO_REPLACE_OBJECTS": "1"}


def git(*args):
    return subprocess.check_output(["git", *args], env=GIT_ENV).decode().rstrip("\n")


def unpack_tree(tree, root):
    # Read raw blobs: checkout filters and archive export rules must not change
    # what is checked. Use one cat-file process for all companion files.
    entries = subprocess.check_output(["git", "ls-tree", "-rz", tree], env=GIT_ENV)
    with subprocess.Popen(["git", "cat-file", "--batch"], env=GIT_ENV,
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE) as blobs:
        for row in entries.split(b"\0")[:-1]:
            spec, path = row.split(b"\t", 1)
            mode, kind, oid = spec.split()
            if kind != b"blob":  # submodule contents are not part of this tree
                continue
            name = Path(os.fsdecode(path))
            if name.is_absolute() or ".." in name.parts:
                raise ValueError(f"unsafe Git tree path: {name!r}")
            dest = root / name
            dest.parent.mkdir(parents=True, exist_ok=True)
            blobs.stdin.write(oid + b"\n")
            blobs.stdin.flush()
            header = blobs.stdout.readline().split()
            if len(header) != 3 or header[:2] != [oid, b"blob"]:
                raise ValueError(f"unreadable Git blob for {name!r}")
            size = int(header[2])
            data = blobs.stdout.read(size)
            if len(data) != size or blobs.stdout.read(1) != b"\n":
                raise ValueError(f"truncated Git blob for {name!r}")
            if mode == b"120000":
                dest.symlink_to(os.fsdecode(data))
            else:
                dest.write_bytes(data)
        blobs.stdin.close()
        if blobs.wait():
            raise ValueError("git cat-file failed")


def evaluate(tree):
    with tempfile.TemporaryDirectory(prefix="kernel-entry-") as directory:
        root = Path(directory)
        unpack_tree(tree, root)
        catalog = root / CATALOG
        if catalog.is_symlink() or not catalog.is_file():
            raise ValueError(f"{CATALOG} must be a tracked regular file")

        # A recipe may import companion files in the snapshot. Don't allow it
        # to fetch inputs, read the caller's NIX_PATH, or instantiate a build.
        return json.loads(subprocess.check_output(
            [
                os.environ.get("NIX_BIN") or shutil.which("nix") or "nix",
                "--store", "daemon", "--extra-experimental-features", "nix-command", "eval",
                "--json", "--impure", "--offline",
                "--option", "restrict-eval", "true",
                "--option", "allowed-uris", "",
                "--option", "builders", "", "--option", "substitute", "false",
                "--option", "allow-import-from-derivation", "false",
                "-I", f"catalog-root={root}", "--expr", CATALOG_EXPR,
            ],
            env={**os.environ, "NIX_PATH": ""},
        ))


def date(value, label):
    if isinstance(value, str) and re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}", value):
        try:
            return dt.date.fromisoformat(value)
        except ValueError:
            pass
    raise ValueError(f"{label} must be a Gregorian date (YYYY-MM-DD)")


def fields(value, label, required, optional=()):
    if not isinstance(value, dict):
        raise ValueError(f"{label} must be an attribute set")
    missing = sorted(set(required) - value.keys())
    extra = sorted(value.keys() - set(required) - set(optional))
    if missing:
        raise ValueError(f"{label}: missing field(s): {', '.join(missing)}")
    if extra:
        raise ValueError(f"{label}: unknown field(s): {', '.join(extra)}")


def check_pins(entry, label):
    for field in ("rev", "sha256"):
        if not isinstance(entry[field], str) or not entry[field]:
            raise ValueError(f"{label}.{field} must be a nonempty string")


def check_patches(patches, label):
    if not isinstance(patches, list) or not all(isinstance(p, str) and p for p in patches):
        raise ValueError(f"{label} must be a list of patch paths")


def check_build(build, label, hashes):
    fields(build, label, ("nixpkgs", "recipe", "rev", "sha256", "zfs"),
           ("features", "structuredExtraConfig", "postConfigPatches", "kernelPatches"))
    pin = build["nixpkgs"]
    fields(pin, f"{label}.nixpkgs", ("rev", "narHash"))
    if not isinstance(pin["rev"], str) or not re.fullmatch(r"[0-9a-f]{40}", pin["rev"]):
        raise ValueError(f"{label}.nixpkgs.rev must be a full lowercase commit SHA")
    try:
        hash_ = pin["narHash"]
        raw = base64.b64decode(hash_.removeprefix("sha256-"), validate=True)
        if len(raw) != 32 or "sha256-" + base64.b64encode(raw).decode() != hash_:
            raise ValueError()
    except (ValueError, TypeError, AttributeError):
        raise ValueError(f"{label}.nixpkgs.narHash must be a SHA-256 SRI tree hash") from None
    if hashes.setdefault(pin["rev"], hash_) != hash_:
        raise ValueError(f"conflicting nixpkgs hashes for {pin['rev']}")
    if not isinstance(build["recipe"], str) or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_-]*", build["recipe"]):
        raise ValueError(f"{label}.recipe must be v1 or a safe recipe directory name")
    check_build_fields(build, label)


def check_build_fields(build, label):
    check_pins(build, label)
    zfs = build["zfs"]
    fields(zfs, f"{label}.zfs", ("rev", "sha256"), ("patches",))
    check_pins(zfs, f"{label}.zfs")
    check_patches(zfs.get("patches", []), f"{label}.zfs.patches")
    check_patches(build.get("postConfigPatches", []), f"{label}.postConfigPatches")
    if not isinstance(build.get("structuredExtraConfig", {}), dict):
        raise ValueError(f"{label}.structuredExtraConfig must be an attribute set")
    features = build.get("features", {})
    if not isinstance(features, dict) or not all(isinstance(v, bool) for v in features.values()):
        raise ValueError(f"{label}.features must be an attribute set of booleans")
    patches = build.get("kernelPatches", [])
    if not isinstance(patches, list):
        raise ValueError(f"{label}.kernelPatches must be a list")
    for patch in patches:
        fields(patch, f"{label}.kernelPatches", ("name", "patch"),
               ("extraConfig", "extraStructuredConfig", "features"))
        if not isinstance(patch["name"], str) or not patch["name"]:
            raise ValueError(f"{label}.kernelPatches.name must be a nonempty string")
        check_patches([patch["patch"]], f"{label}.kernelPatches.patch")
        if not isinstance(patch.get("extraConfig", ""), str):
            raise ValueError(f"{label}.kernelPatches.extraConfig must be a string")
        if not isinstance(patch.get("extraStructuredConfig", {}), dict):
            raise ValueError(f"{label}.kernelPatches.extraStructuredConfig must be an attribute set")
        if not isinstance(patch.get("features", {}), dict) or not all(
                isinstance(v, bool) for v in patch.get("features", {}).values()):
            raise ValueError(f"{label}.kernelPatches.features must contain booleans")


def check_catalog(catalog, as_of, *, allow_legacy=False):
    selectors = ("stableKernelVersion", "unstableKernelVersion")
    fields(catalog, "catalog", (*selectors, "kernels"))
    kernels = catalog["kernels"]
    if not isinstance(kernels, dict) or not kernels:
        raise ValueError("kernels must be a nonempty attribute set")
    for selector in selectors:
        key = catalog[selector]
        if not isinstance(key, str) or key not in kernels:
            raise ValueError(f"{selector} must select an existing kernel key")
    hashes = {}
    for key, entry in kernels.items():
        if not re.fullmatch(r"(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}", key):
            raise ValueError(f"kernel {key!r}: expected a version key in X.Y.Z form")
        legacy = allow_legacy and isinstance(entry, dict) and "builds" not in entry
        fields(entry, key, ("dateAdded", "rev", "sha256", "zfs") if legacy else ("dateAdded", "builds"),
               ("keepUntil", "structuredExtraConfig", "features", "postConfigPatches") if legacy else ("keepUntil",))
        added = date(entry["dateAdded"], f"{key}.dateAdded")
        if added > as_of:
            raise ValueError(f"{key}.dateAdded is later than the evaluation date")
        if "keepUntil" in entry and date(entry["keepUntil"], f"{key}.keepUntil") < added:
            raise ValueError(f"{key}.keepUntil is before dateAdded")
        if legacy:
            check_build_fields(entry, key)
            continue
        builds = entry["builds"]
        if not isinstance(builds, dict) or "1" not in builds or not all(
                re.fullmatch(r"[1-9][0-9]*", r) for r in builds):
            raise ValueError(f"{key}.builds must use positive revision keys and include revision 1")
        for revision, build in builds.items():
            check_build(build, f"{key}.builds.{revision}", hashes)
    return kernels


def tree_files(tree):
    result = {}
    for row in subprocess.check_output(["git", "ls-tree", "-rz", tree], env=GIT_ENV).split(b"\0")[:-1]:
        spec, path = row.split(b"\t", 1)
        mode, kind, oid = spec.decode().split()
        result[os.fsdecode(path)] = (mode, kind, oid)
    return result


def require_regular(path, files):
    if (not isinstance(path, str)
            or not re.fullmatch(r"[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)*", path)
            or any(part in (".", "..") for part in path.split("/"))
            or path not in files
            or files[path][:2] not in (("100644", "blob"), ("100755", "blob"))):
        raise ValueError(f"recipe/patch source must be a tracked regular file: {path}")


def recipe_paths(recipe, files):
    if recipe == "v1":
        return set(RECIPE_V1)
    directory = f"os/packages/linux/recipes/{recipe}"
    markers = {f"{directory}/policy.json", f"{directory}/environment.nix"}
    for path in markers:
        require_regular(path, files)
    policy = json.loads(git("cat-file", "blob", files[f"{directory}/policy.json"][2]))
    fields(policy, f"{directory}/policy.json",
           ("bindNativeTools", "preserveTargetSymvers", "mergeZfsFeatures", "protectedSources"))
    if (not all(isinstance(policy[key], bool) for key in
                ("bindNativeTools", "preserveTargetSymvers", "mergeZfsFeatures"))
            or not isinstance(policy["protectedSources"], list)):
        raise ValueError(f"invalid recipe policy: {directory}")
    for path in policy["protectedSources"]:
        require_regular(path, files)
    return markers | set(policy["protectedSources"])


def build_paths(build, files):
    return recipe_paths(build["recipe"], files) | set(build.get("postConfigPatches", [])) | set(
        build["zfs"].get("patches", [])) | {p["patch"] for p in build.get("kernelPatches", [])}


def require_sources(kernels, files):
    for entry in kernels.values():
        for build in entry["builds"].values():
            for path in build_paths(build, files):
                require_regular(path, files)


def normalized_build(build):
    result = {k: v for k, v in build.items() if k not in ("dateAdded", "keepUntil")}
    for key, default in (("features", {}), ("structuredExtraConfig", {}),
                         ("postConfigPatches", []), ("kernelPatches", [])):
        result.setdefault(key, default)
    result["zfs"] = {**result["zfs"], "patches": result["zfs"].get("patches", [])}
    return result


def moves_undeployed_6_12_122_patch_to_linux(before, after, old_files, new_files):
    # This unused 6.12.122 construction is replaced by the equivalent Linux
    # source with the GCC 16 backport already applied.
    path = "os/packages/linux/catalog/6.12.122.nix"
    owner = f"{GCC16_PATCH_DIRECTORY}/default.nix"
    return (
        old_files.get(path) == ("100644", "blob", "06dc8a7176ce32f190fe3d46e326a54494b8b7fd")
        and new_files.get(path) == ("100644", "blob", "fa137250d3ecb18ccb84669f8399dce478623977")
        and old_files.get(owner) == ("100644", "blob", "21dbeb4c30c88a25ba713fe8f06f8630f77e595a")
        and old_files.get(GCC16_PATCH) == ("100644", "blob", "d16c216e9bad91cfb24848a069c7b9c6cc2b15bc")
        and owner not in new_files
        and GCC16_PATCH not in new_files
        and before["rev"] == "94dbb72c4b3a0c0dff5062e710206b688087d0ad"
        and before["sha256"] == "sha256-oeFLtGS3Ay70IpatDNymgS4g7tetk6X8oEgx8oW7EXo="
        and before["nixpkgs"] == {
            "rev": "ff8c1669a92f2e940794464130164ea73ed8c9a6",
            "narHash": "sha256-8pBgmprtVWV3hA7J31K7NwHl9W8G9B27mjrBEAHa/yM=",
        }
        and before["kernelPatches"] == [{
            "name": "gcc-plugins-gcc16",
            "patch": GCC16_PATCH,
        }]
        and {
            **before,
            "nixpkgs": {
                "rev": "58ac2f0e900fb9d4929b18f4e4c5864aeabeb978",
                "narHash": "sha256-cYyke1a3amlesLdu33moyhg7741pkxk5mSHfta6kYyo=",
            },
            "rev": "94fd94e70368d92109f5191be0ca9c37cbf208fd",
            "sha256": "sha256-u1n5xcc6x5IHmK2mqRtAPSVRdgVVSeX9NSUJExBm+r0=",
            "kernelPatches": [],
        } == after
    )


def replaces_undeployed_6_12_123_build(before, after, old_files, new_files):
    # Replace the unused v2 build with the patched Git tree and its tar recipe.
    path = "os/packages/linux/catalog/6.12.123.nix"
    recipe = "os/packages/linux/recipes/git-tar"
    # The base may not use git-tar yet, so retained-file checks cannot pin it.
    recipe_blobs = {
        "environment.nix": "6488a91df5e66c3ae125ca1239f37355e1a89a1b",
        "policy.json": "4a3808c02234a4e2af55da5aabb34c3b97067411",
        "source.nix": "07100738d1869c7e39eca0bbab1ac06f53a593ad",
    }
    original = normalized_build({
        "recipe": "v2",
        "rev": "3a5b415a9f267ea289cb5b208c2f5ffe9f1ec1df",
        "sha256": "sha256-L2QtUa+UTFAjVgPHKfh/b/C88Xz8oONxFDcAOVGAzN4=",
        "nixpkgs": {
            "rev": "278fc0985ac9e8660f513971a9192699f0b63dd1",
            "narHash": "sha256-UgwRsfGoNoMjKFOyAY/xWPsF2XcxUUAt54h///W4ceU=",
        },
        "zfs": {
            "rev": "481845fca6ae3f61ca2262c1a5693a58ae364650",
            "sha256": "sha256-/zeZH5EJYa0zaNcbMUoeHp6UnHNAMUrjgok/VgWI88A=",
            "patches": ["os/packages/zfs/zfs235-free-account.patch"],
        },
    })
    return (
        old_files.get(path) == ("100644", "blob", "23921f27bca569ddf809e1428de81b3d33789f76")
        and new_files.get(path) == ("100644", "blob", "2bbe16f4f0d19d23d0e7ae56ffaebc535e1a19d7")
        and all(new_files.get(f"{recipe}/{name}") == ("100644", "blob", blob)
                for name, blob in recipe_blobs.items())
        and before == original
        and {
            **original,
            "recipe": "git-tar",
            "rev": "22b531a15b21fb6631fecb059e1684163570d626",
            "sha256": "sha256-UzAMrVkPgGahunRXXo0C4oI0+9OSNbEgD5rETRC37/0=",
            "nixpkgs": {
                "rev": "1fbe61b5b2777efca71359c92e61e1a638760997",
                "narHash": "sha256-vJFigjmXHH8iHNqF5rExgZeRZktXNgyxaGLo+jFnY28=",
            },
        } == after
    )


def compare(previous, current, old_files, new_files):
    for key in sorted(previous.keys() & current.keys()):
        before, after = previous[key], current[key]
        if before["dateAdded"] != after["dateAdded"]:
            raise ValueError(f"{key}.dateAdded cannot change from {before['dateAdded']} to {after['dateAdded']}")
        if "builds" not in before:  # One-way conversion, never a production fallback.
            migrated = dict(after["builds"]["1"])
            for field in ("nixpkgs", "recipe", "kernelPatches"):
                migrated.pop(field, None)
            if normalized_build(before) != normalized_build(migrated):
                raise ValueError(f"{key}: legacy migration must preserve original build fields")
            # Migration may establish the recipe, but must preserve old patch bytes/modes.
            paths = set(before.get("postConfigPatches", [])) | set(before["zfs"].get("patches", []))
        else:
            old_builds, new_builds = before["builds"], after["builds"]
            if old_builds.keys() - new_builds.keys():
                raise ValueError(f"{key}: cannot remove a revision of a retained version")
            paths = set()
            for revision, build in old_builds.items():
                original = normalized_build(build)
                replacement = normalized_build(new_builds[revision])
                removed_paths = set()
                if original != replacement:
                    only_revision_one = revision == "1" and old_builds.keys() == new_builds.keys() == {"1"}
                    if (
                        only_revision_one and key == "6.12.122"
                        and moves_undeployed_6_12_122_patch_to_linux(original, replacement, old_files, new_files)
                    ):
                        removed_paths = {GCC16_PATCH}
                    elif not (
                        only_revision_one and key == "6.12.123"
                        and replaces_undeployed_6_12_123_build(original, replacement, old_files, new_files)
                    ):
                        raise ValueError(f"{key}.builds.{revision} is immutable; add a new revision")
                paths.update(build_paths(build, old_files) - removed_paths)
        for path in sorted(paths):
            if old_files.get(path) != new_files.get(path):
                raise ValueError(f"retained recipe/patch source is immutable: {path}")


def commit_sha(value):
    if not re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", value):
        raise ValueError("expected a full commit SHA")
    if git("cat-file", "-t", value) != "commit":
        raise ValueError(f"{value} is not a commit")
    return value


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    subcommands = parser.add_subparsers(required=True)
    check = subcommands.add_parser("check")
    check.add_argument("--as-of", required=True, help="UTC date (YYYY-MM-DD)")
    check.add_argument("--base", required=True, help="base commit SHA")
    candidate = check.add_mutually_exclusive_group(required=True)
    candidate.add_argument("--tree", help="candidate commit SHA")
    candidate.add_argument("--index", action="store_true", help="use the staged index")
    args = parser.parse_args()

    try:
        as_of = date(args.as_of, "--as-of")
        base = commit_sha(args.base)
        if args.tree:
            tree = commit_sha(args.tree)
            git("merge-base", "--is-ancestor", base, tree)
        else:
            tree = git("write-tree")
        current = check_catalog(evaluate(tree), as_of)
        new_files = tree_files(tree)
        require_sources(current, new_files)
        if git("rev-parse", f"{base}:{CATALOG}") != LEGACY_BLOB:
            previous = check_catalog(evaluate(base), as_of, allow_legacy=True)
            compare(previous, current, tree_files(base), new_files)
    except (ValueError, OSError, subprocess.CalledProcessError) as exc:
        print(f"kernel entry check: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
