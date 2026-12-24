"""Exercise the CLI on synthetic Git trees and a staged index (requires Nix)."""

from pathlib import Path
import subprocess
import re
import importlib.util
import json
import sys
import tempfile
import unittest
from unittest.mock import patch


CHECKER = Path(__file__).with_name("kernel-entry-check.py").resolve()
CATALOG = Path("os/packages/linux/available-kernels.nix")
LEGACY_ENTRY = 'dateAdded = "2024-02-29"; rev = "rev"; sha256 = "hash"; zfs = { rev = "rev"; sha256 = "hash"; };'
PIN = 'nixpkgs = { rev = "' + 'a' * 40 + '"; narHash = "sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="; };'
BUILD = PIN + ' recipe = "v1"; rev = "rev"; sha256 = "hash"; zfs = { rev = "rev"; sha256 = "hash"; };'
ENTRY = 'dateAdded = "2024-02-29"; builds."1" = { ' + BUILD + ' };'
spec = importlib.util.spec_from_file_location("kernel_entry_check", CHECKER)
checker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(checker)
CATALOG_TEXT = '''{ lib }:
let
  entry = import ./entry.nix;
in {
  stableKernelVersion = "6.12.10";
  unstableKernelVersion = "6.12.10";
  kernels."6.12.10" = entry;
}
'''


class CheckTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory(prefix="test-kernel-entry-")
        self.addCleanup(directory.cleanup)
        self.repo = Path(directory.name)
        self.git("init", "--quiet")
        self.git("config", "user.name", "Metadata fixture")
        self.git("config", "user.email", "fixture@example.invalid")
        (self.repo / CATALOG.parent).mkdir(parents=True)
        self.write(CATALOG, CATALOG_TEXT)
        self.entry = CATALOG.with_name("entry.nix")
        self.write(self.entry, f"{{ {ENTRY} }}")
        for path in checker.RECIPE_V1:
            self.write(Path(path), "# immutable recipe fixture\n")
        self.base = self.commit()

    def git(self, *args):
        return subprocess.check_output(["git", *args], cwd=self.repo, text=True).strip()

    def write(self, path, text):
        (self.repo / path).parent.mkdir(parents=True, exist_ok=True)
        (self.repo / path).write_text(text, encoding="utf-8")

    def commit(self):
        self.git("add", "--all")
        # Build local fixture commits without touching the project index or hooks.
        tree = self.git("write-tree")
        parents = ["-p", self.base] if hasattr(self, "base") else []
        return self.git("commit-tree", tree, *parents, "-m", "test snapshot")

    def check(self, *snapshot, base=None, day="2024-03-30", error=None):
        result = subprocess.run(
            [sys.executable, CHECKER, "check", "--as-of", day, "--base", base or self.base, *snapshot],
            cwd=self.repo, capture_output=True, text=True, check=False,
        )
        if error is None:
            self.assertEqual(result.returncode, 0, result.stderr)
        else:
            self.assertNotEqual(result.returncode, 0, result.stderr)
            self.assertIn(error, result.stderr)

    def test_docs_only_candidate_and_inclusive_calendar_day(self):
        self.write(Path("README.md"), "docs only\n")
        tree = self.commit()
        for day in ("2024-02-29", "2024-03-30", "2024-03-31"):
            with self.subTest(day=day):
                self.check("--tree", tree, day=day)

    def test_new_key_on_candidate_tree(self):
        for fields, error in [
            (ENTRY.replace('dateAdded = "2024-02-29"; ', ''), "missing field(s): dateAdded"),
            (ENTRY.replace('"2024-02-29"', '"2023-02-29"'), "Gregorian date"),
            (ENTRY.replace('"2024-02-29"', '"2024-04-31"'), "Gregorian date"),
            (ENTRY.replace('"2024-02-29"', '"2024-2-29"'), "Gregorian date"),
            (ENTRY.replace('"2024-02-29"', '"2024-02-２９"'), "Gregorian date"),
            (ENTRY.replace('"2024-02-29"', '"0000-01-01"'), "Gregorian date"),
            (ENTRY.replace('"2024-02-29"', 'null'), "Gregorian date"),
            (ENTRY.replace('"2024-02-29"', '"2024-04-01"'), "later than the evaluation date"),
            (ENTRY + ' keepUntil = "2024-02-28";', "before dateAdded"),
            (ENTRY + ' keepUntil = null;', "Gregorian date"),
            (ENTRY + ' keepUntill = "2024-05-29";', "unknown field(s): keepUntill"),
            (ENTRY + ' keepUntil = "2024-05-29";', None),
        ]:
            with self.subTest(fields=fields):
                text = CATALOG_TEXT.replace('  kernels."6.12.10" = entry;',
                                            f'  kernels."6.12.10" = entry;\n  kernels."6.12.11" = {{ {fields} }};')
                self.write(CATALOG, text)
                self.check("--tree", self.commit(), error=error)

    def test_staged_companion_wins_over_unstaged_content(self):
        self.write(self.entry, f"{{ {ENTRY} keepUntil = null; }}")
        self.git("add", self.entry)
        self.write(self.entry, f"{{ {ENTRY} }}")
        self.check("--index", error="keepUntil must be a Gregorian date")
        self.git("add", self.entry)
        self.write(self.entry, "throw \"unstaged content must not be read\"")
        self.check("--index")

    def test_selector_and_immutable_date(self):
        self.write(CATALOG, CATALOG_TEXT.replace('unstableKernelVersion = "6.12.10"',
                                                'unstableKernelVersion = "6.12.11"'))
        self.check("--tree", self.commit(), error="unstableKernelVersion must select")
        self.write(CATALOG, CATALOG_TEXT)
        self.write(self.entry, f"{{ {ENTRY.replace('2024-02-29', '2024-02-28')} }}")
        self.check("--tree", self.commit(), error="dateAdded cannot change")

    def test_companion_rename_repin_retirement_and_restoration(self):
        self.git("mv", self.entry, self.entry.with_name("new-name.nix"))
        text = CATALOG_TEXT.replace('./entry.nix', './new-name.nix')
        self.write(CATALOG, text)
        repinned = ENTRY.replace('rev = "rev"', 'rev = "new-revision"', 1)
        self.write(self.entry.with_name("new-name.nix"), f"{{ {repinned} }}")
        self.check("--tree", self.commit(), error="immutable")
        self.write(CATALOG, text.replace("6.12.10", "6.12.11"))
        self.base = self.commit()
        self.write(CATALOG, text.replace('  kernels."6.12.10" = entry;',
                                         '  kernels."6.12.10" = entry;\n  kernels."6.12.11" = entry;'))
        self.check("--tree", self.commit())

    def test_only_regular_version_files_are_catalog_records(self):
        catalog_text = CHECKER.parents[1].joinpath(CATALOG).read_text()
        self.write(CATALOG, catalog_text)
        selectors = re.findall(r'(?:stable|unstable)KernelVersion = "([0-9.]+)";', catalog_text)
        self.assertEqual(len(selectors), 2)
        records = CATALOG.with_name("catalog")
        (self.repo / records).mkdir()
        (self.repo / self.entry).unlink()
        for key in selectors:
            self.write(records / f"{key}.nix", f"{{ lib }}: {{ {ENTRY} }}")
        self.check("--tree", self.commit())
        self.write(records / "2024-02-29.nix", f"{{ lib }}: {{ {ENTRY} }}")
        self.check("--tree", self.commit(), error="Invalid kernel catalog record")
        (self.repo / records / "2024-02-29.nix").unlink()
        (self.repo / records / "6.12.10.nix").symlink_to(f"{selectors[0]}.nix")
        self.check("--tree", self.commit(), error="Invalid kernel catalog record")

    def test_revision_addition_and_refusals(self):
        self.write(self.entry, '{ ' + ENTRY + ' builds."2" = { ' + BUILD + ' }; }')
        self.check("--tree", self.commit())
        for entry, error in (
            (ENTRY.replace('builds."1"', 'builds."2"'), "include revision 1"),
            (ENTRY + ' builds."01" = { ' + BUILD + ' };', "positive revision keys"),
            (ENTRY.replace('recipe = "v1"', 'recipe = "../v2"'), "safe recipe directory"),
            (ENTRY.replace('rev = "' + 'a' * 40 + '"', 'rev = "main"'), "full lowercase commit"),
            (ENTRY.replace('sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=', 'sha256-bad'), "SRI tree hash"),
            (ENTRY.replace('rev = "rev"', 'rev = "changed"', 1), "immutable"),
            (ENTRY.replace('recipe = "v1";', 'recipe = "v1"; structuredExtraConfig.X = true;'), "immutable"),
            (ENTRY.replace('recipe = "v1";', 'recipe = "v1"; features.X = 1;'), "booleans"),
            (ENTRY.replace('recipe = "v1";', 'recipe = "v1"; unknown = true;'), "unknown field"),
            (ENTRY + ' builds."2" = { ' + BUILD.replace('AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
                'AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE=') + ' };', "conflicting nixpkgs hashes"),
        ):
            with self.subTest(error=error, entry=entry):
                self.write(self.entry, '{ ' + entry + ' }')
                self.check("--tree", self.commit(), error=error)

    def test_legacy_migration_preserves_fields_and_patch_blobs(self):
        self.write(Path("patch.diff"), "original patch\n")
        legacy = LEGACY_ENTRY.replace('sha256 = "hash"; };', 'sha256 = "hash"; patches = [ ../../../patch.diff ]; };')
        self.write(self.entry, '{ ' + legacy + ' }')
        self.base = self.commit()
        migrated = ENTRY.replace('sha256 = "hash"; };', 'sha256 = "hash"; patches = [ ../../../patch.diff ]; };')
        self.write(self.entry, '{ ' + migrated + ' }')
        self.check("--tree", self.commit())
        self.write(Path("patch.diff"), "mutated patch\n")
        self.check("--tree", self.commit(), error="source is immutable")
        self.write(Path("patch.diff"), "original patch\n")
        self.write(self.entry, '{ ' + migrated.replace('rev = "rev"', 'rev = "changed"', 1) + ' }')
        self.check("--tree", self.commit(), error="preserve original build fields")

    def test_exact_6_12_122_patch_migration(self):
        catalog = "os/packages/linux/catalog/6.12.122.nix"
        gcc_owner = "os/packages/linux/kernel-specific/6.12.122/default.nix"
        gcc_patch = "os/packages/linux/kernel-specific/6.12.122/gcc-plugins-gcc16.patch"
        zfs_patch = "os/packages/zfs/zfs235-free-account.patch"
        resolver = "os/packages/linux/nixpkgs.nix"
        policy_path = "os/packages/linux/recipes/v2/policy.json"
        environment = "os/packages/linux/recipes/v2/environment.nix"
        protected = [*checker.RECIPE_V1, resolver]
        self.write(Path(policy_path), json.dumps({
            "bindNativeTools": True, "preserveTargetSymvers": False, "mergeZfsFeatures": False,
            "protectedSources": protected,
        }))
        policy_oid = self.git("hash-object", "-w", policy_path)
        regular = ("100644", "blob")
        original = ("100644", "blob", "06dc8a7176ce32f190fe3d46e326a54494b8b7fd")
        obsolete = ("100644", "blob", "a8622224088265e8568c01a8bdafc09eb3b2d7e8")
        corrected = ("100644", "blob", "fa137250d3ecb18ccb84669f8399dce478623977")
        shared = {path: (*regular, "a" * 40) for path in [*protected, zfs_patch, environment]}
        shared[policy_path] = (*regular, policy_oid)
        old_files = {
            **shared,
            catalog: original,
            gcc_owner: (*regular, "21dbeb4c30c88a25ba713fe8f06f8630f77e595a"),
            gcc_patch: (*regular, "d16c216e9bad91cfb24848a069c7b9c6cc2b15bc"),
        }
        new_files = {**shared, catalog: corrected}
        old_build = {
            "recipe": "v2",
            "nixpkgs": {
                "rev": "ff8c1669a92f2e940794464130164ea73ed8c9a6",
                "narHash": "sha256-8pBgmprtVWV3hA7J31K7NwHl9W8G9B27mjrBEAHa/yM=",
            },
            "rev": "94dbb72c4b3a0c0dff5062e710206b688087d0ad",
            "sha256": "sha256-oeFLtGS3Ay70IpatDNymgS4g7tetk6X8oEgx8oW7EXo=",
            "kernelPatches": [{"name": "gcc-plugins-gcc16", "patch": gcc_patch}],
            "zfs": {"rev": "zfs-rev", "sha256": "zfs-hash", "patches": [zfs_patch]},
        }
        new_build = {
            **old_build,
            "nixpkgs": {
                "rev": "58ac2f0e900fb9d4929b18f4e4c5864aeabeb978",
                "narHash": "sha256-cYyke1a3amlesLdu33moyhg7741pkxk5mSHfta6kYyo=",
            },
            "rev": "94fd94e70368d92109f5191be0ca9c37cbf208fd",
            "sha256": "sha256-u1n5xcc6x5IHmK2mqRtAPSVRdgVVSeX9NSUJExBm+r0=",
            "kernelPatches": [],
        }

        def version(build):
            return {"dateAdded": "2026-12-14", "builds": {"1": build}}

        old = {"6.12.122": version(old_build)}
        new = {"6.12.122": version(new_build)}
        immutable = r"6\.12\.122\.builds\.1 is immutable"
        changed = (*regular, "b" * 40)
        with patch.object(checker, "git", self.git):
            checker.require_sources(new, new_files)
            checker.compare(old, new, old_files, new_files)
            with self.assertRaisesRegex(ValueError, immutable):
                checker.compare(new, old, new_files, old_files)
            obsolete_build = {**new_build, "nixpkgs": old_build["nixpkgs"]}
            obsolete_catalog = {"6.12.122": version(obsolete_build)}
            obsolete_files = {**new_files, catalog: obsolete}
            with self.assertRaisesRegex(ValueError, immutable):
                checker.compare(old, obsolete_catalog, old_files, obsolete_files)
            with self.assertRaisesRegex(ValueError, immutable):
                checker.compare(obsolete_catalog, new, obsolete_files, new_files)
            spent = {
                **old_build, "recipe": "v1", "kernelPatches": [],
                "nixpkgs": {
                    "rev": "3c1b4aef12b6d7161428c0a4caf721a9ebc69277",
                    "narHash": "sha256-OLXAYm7X3o5DT6GcQrD/RzZ5EzR1gPrAja/KVTvVoYI=",
                },
            }
            spent_files = {**shared, catalog: (*regular, "49183b7b608c63fd43af86472f5f8ea3837f196e")}
            with self.assertRaisesRegex(ValueError, immutable):
                checker.compare({"6.12.122": version(spent)}, old, spent_files, old_files)

            for path, before, after in (
                (catalog, changed, corrected),
                (catalog, original, changed),
                (catalog, original, obsolete),
                (catalog, original, ("100755", *corrected[1:])),
                (gcc_owner, changed, None),
                (gcc_patch, changed, None),
                (gcc_owner, old_files[gcc_owner], old_files[gcc_owner]),
                (gcc_patch, old_files[gcc_patch], old_files[gcc_patch]),
            ):
                with self.subTest(path=path, before=before, after=after):
                    new_variant = dict(new_files)
                    if after is not None:
                        new_variant[path] = after
                    with self.assertRaisesRegex(ValueError, immutable):
                        checker.compare(old, new, {**old_files, path: before}, new_variant)
            for path in (gcc_owner, gcc_patch):
                with self.subTest(old_mode=path), self.assertRaisesRegex(ValueError, immutable):
                    checker.compare(old, new, {**old_files, path: ("100755", *old_files[path][1:])}, new_files)

            # Model evaluated companion overrides while the catalog blobs stay exact.
            for override in (
                {"rev": "other"}, {"sha256": "other"}, {"recipe": "v1"},
                {"features": {"extra": True}}, {"zfs": {**new_build["zfs"], "rev": "other"}},
                {"kernelPatches": old_build["kernelPatches"]},
            ):
                with self.subTest(override=override), self.assertRaisesRegex(ValueError, immutable):
                    checker.compare(old, {"6.12.122": version({**new_build, **override})}, old_files, new_files)
            old_pin, new_pin = old_build["nixpkgs"], new_build["nixpkgs"]
            wrong_pins = (
                {"rev": "b" * 40, "narHash": new_pin["narHash"]},
                {"rev": old_pin["rev"], "narHash": new_pin["narHash"]},
                {"rev": new_pin["rev"], "narHash": old_pin["narHash"]},
            )
            for substituted in (old_pin, *wrong_pins):
                with self.subTest(candidate_pin=substituted), self.assertRaisesRegex(ValueError, immutable):
                    checker.compare(old, {"6.12.122": version({**new_build, "nixpkgs": substituted})},
                                    old_files, new_files)
            for substituted in (new_pin, *wrong_pins):
                with self.subTest(staging_pin=substituted), self.assertRaisesRegex(ValueError, immutable):
                    checker.compare({"6.12.122": version({**old_build, "nixpkgs": substituted})}, new,
                                    old_files, new_files)
            wrong_record = {**old_build["kernelPatches"][0], "extraConfig": "CONFIG_EXTRA=y"}
            with self.assertRaisesRegex(ValueError, immutable):
                checker.compare({"6.12.122": version({**old_build, "kernelPatches": [wrong_record]})},
                                new, old_files, new_files)
            with self.assertRaisesRegex(ValueError, "dateAdded cannot change"):
                checker.compare(old, {"6.12.122": {**version(new_build), "dateAdded": "2026-12-13"}},
                                old_files, new_files)
            with self.assertRaisesRegex(ValueError, immutable):
                checker.compare(old, {"6.12.122": {**version(new_build), "builds": {"1": new_build, "2": old_build}}},
                                old_files, new_files)
            with self.assertRaisesRegex(ValueError, r"6\.12\.121\.builds\.1 is immutable"):
                checker.compare({**old, "6.12.121": version(old_build)},
                                {**new, "6.12.121": version(new_build)}, old_files, new_files)

            for source in (resolver, zfs_patch, environment):
                for new_record in (changed, ("100755", *shared[source][1:])):
                    with self.subTest(source=source, new_record=new_record):
                        with self.assertRaisesRegex(ValueError, "retained recipe/patch source is immutable"):
                            checker.compare(old, new, old_files, {**new_files, source: new_record})
            with self.assertRaisesRegex(ValueError, "retained recipe/patch source is immutable"):
                # A second owner still needs the file even though .122 moved its use.
                checker.compare({**old, "6.12.121": version(old_build)},
                                {**new, "6.12.121": version(old_build)}, old_files, new_files)

    def test_exact_6_12_123_slot_one_replacement(self):
        version = "6.12.123"
        catalog = f"os/packages/linux/catalog/{version}.nix"
        zfs_patch = "os/packages/zfs/zfs235-free-account.patch"
        old_build = {
            "recipe": "v2",
            "nixpkgs": {
                "rev": "278fc0985ac9e8660f513971a9192699f0b63dd1",
                "narHash": "sha256-UgwRsfGoNoMjKFOyAY/xWPsF2XcxUUAt54h///W4ceU=",
            },
            "rev": "3a5b415a9f267ea289cb5b208c2f5ffe9f1ec1df",
            "sha256": "sha256-L2QtUa+UTFAjVgPHKfh/b/C88Xz8oONxFDcAOVGAzN4=",
            "zfs": {
                "rev": "481845fca6ae3f61ca2262c1a5693a58ae364650",
                "sha256": "sha256-/zeZH5EJYa0zaNcbMUoeHp6UnHNAMUrjgok/VgWI88A=",
                "patches": [zfs_patch],
            },
        }
        new_build = {
            **old_build,
            "recipe": "git-tar",
            "nixpkgs": {
                "rev": "1fbe61b5b2777efca71359c92e61e1a638760997",
                "narHash": "sha256-vJFigjmXHH8iHNqF5rExgZeRZktXNgyxaGLo+jFnY28=",
            },
            "rev": "22b531a15b21fb6631fecb059e1684163570d626",
            "sha256": "sha256-UzAMrVkPgGahunRXXo0C4oI0+9OSNbEgD5rETRC37/0=",
        }

        def entry(build, sibling=None, *, kernel_version=version, day="2026-12-20"):
            builds = {"1": build}
            if sibling is not None:
                builds["2"] = sibling
            return {kernel_version: {"dateAdded": day, "builds": builds}}

        linux = "os/packages/linux"
        v2 = f"{linux}/recipes/v2"
        git_tar = f"{linux}/recipes/git-tar"
        builder = f"{linux}/default.nix"
        regular = ("100644", "blob")
        policy = json.loads((CHECKER.parents[1] / git_tar / "policy.json").read_bytes())
        v2_policy = f"{v2}/policy.json"
        self.write(Path(v2_policy), json.dumps({
            **policy, "protectedSources": [builder],
        }))
        recipe_paths = [f"{git_tar}/{name}" for name in ("environment.nix", "policy.json", "source.nix")]
        recipe_files = {}
        different_blobs = {}
        for path in recipe_paths:
            fixture = self.repo / path
            fixture.parent.mkdir(parents=True, exist_ok=True)
            data = (CHECKER.parents[1] / path).read_bytes()
            fixture.write_bytes(data)
            recipe_files[path] = (*regular, self.git("hash-object", "-w", path))
            fixture.write_bytes(data + b"\n")
            different_blobs[path] = (*regular, self.git("hash-object", "-w", path))
        old_files = {
            **{path: (*regular, "a" * 40) for path in policy["protectedSources"] if path not in recipe_paths},
            v2_policy: (*regular, self.git("hash-object", "-w", v2_policy)),
            f"{v2}/environment.nix": (*regular, "a" * 40),
            zfs_patch: (*regular, "a" * 40),
            catalog: (*regular, "23921f27bca569ddf809e1428de81b3d33789f76"),
        }
        t1_files = {**old_files, **recipe_files}
        new_files = {
            **t1_files,
            catalog: (*regular, "2bbe16f4f0d19d23d0e7ae56ffaebc535e1a19d7"),
        }
        old, new = entry(old_build), entry(new_build)
        immutable = r"6\.12\.123\.builds\.1 is immutable"

        with patch.object(checker, "git", self.git):
            checker.require_sources(new, new_files)
            checker.compare(old, new, old_files, new_files)
            checker.compare(old, new, t1_files, new_files)
            with self.assertRaisesRegex(ValueError, immutable):
                checker.compare(new, old, new_files, old_files)
            with self.assertRaisesRegex(ValueError, immutable):
                checker.compare(old, entry(new_build, old_build), old_files, new_files)
            with self.assertRaisesRegex(ValueError, immutable):
                checker.compare(new, entry({**new_build, "rev": old_build["rev"]}), new_files, new_files)
            with self.assertRaisesRegex(ValueError, "cannot remove a revision"):
                checker.compare(entry(old_build, new_build), new, old_files, new_files)
            with self.assertRaisesRegex(ValueError, r"6\.12\.120\.builds\.1 is immutable"):
                checker.compare(entry(old_build, kernel_version="6.12.120"),
                                entry(new_build, kernel_version="6.12.120"), old_files, new_files)
            with self.assertRaisesRegex(ValueError, "dateAdded cannot change"):
                checker.compare(old, entry(new_build, day="2026-12-21"), old_files, new_files)
            for key, value in (("recipe", "v2"), ("rev", "d" * 40), ("sha256", old_build["sha256"]),
                               ("nixpkgs", old_build["nixpkgs"]), ("features", {"x": True}),
                               ("zfs", {**new_build["zfs"], "patches": []})):
                with self.subTest(field=key), self.assertRaisesRegex(ValueError, immutable):
                    checker.compare(old, entry({**new_build, key: value}), old_files, new_files)
            for label, base_blob, candidate_blob in (
                    ("old blob", (*regular, "d" * 40), new_files[catalog]),
                    ("old mode", ("100755", *old_files[catalog][1:]), new_files[catalog]),
                    ("new mode", old_files[catalog], ("100755", *new_files[catalog][1:])),
                    ("new blob", old_files[catalog], (*regular, "d" * 40))):
                with self.subTest(label=label), self.assertRaisesRegex(ValueError, immutable):
                    checker.compare(old, new, {**old_files, catalog: base_blob},
                                    {**new_files, catalog: candidate_blob})
            for path in (builder, f"{v2}/environment.nix", zfs_patch):
                with self.subTest(path=path), self.assertRaisesRegex(ValueError, "retained recipe/patch source"):
                    checker.compare(old, new, old_files, {**new_files, path: (*regular, "d" * 40)})
            for path in recipe_paths:
                missing = {name: row for name, row in new_files.items() if name != path}
                with self.subTest(path=path, mutation="missing"):
                    with self.assertRaisesRegex(ValueError, "source must be a tracked regular file"):
                        checker.require_sources(new, missing)
                    with self.assertRaisesRegex(ValueError, immutable):
                        checker.compare(old, new, old_files, missing)
                for label, row in (("blob", different_blobs[path]), ("mode", ("100755", *new_files[path][1:]))):
                    with self.subTest(path=path, mutation=label):
                        changed = {**new_files, path: row}
                        checker.require_sources(new, changed)
                        with self.assertRaisesRegex(ValueError, immutable):
                            checker.compare(old, new, old_files, changed)
                        with self.assertRaisesRegex(ValueError, "retained recipe/patch source"):
                            checker.compare(new, new, new_files, changed)

    def test_shared_recipe_and_patch_immutability_and_last_owner(self):
        self.write(Path("patch.diff"), "patch\n")
        patched = ENTRY.replace('recipe = "v1";', 'recipe = "v1"; postConfigPatches = [ ../../../patch.diff ];')
        self.write(self.entry, '{ ' + patched + ' }')
        self.base = self.commit()
        self.write(Path("patch.diff"), "changed\n")
        self.check("--tree", self.commit(), error="source is immutable")
        self.write(Path("patch.diff"), "patch\n")
        path = self.repo / checker.RECIPE_V1[0]
        path.chmod(0o755)
        self.check("--tree", self.commit(), error="source is immutable")
        path.chmod(0o644)
        path.unlink()
        self.check("--tree", self.commit(), error="tracked regular file")
        self.write(Path(checker.RECIPE_V1[0]), "# immutable recipe fixture\n")
        # Whole-version retirement is allowed; its patch is no longer owned.
        self.write(CATALOG, CATALOG_TEXT.replace("6.12.10", "6.12.11"))
        self.write(self.entry, '{ ' + ENTRY + ' }')
        (self.repo / "patch.diff").unlink()
        self.check("--tree", self.commit())
        path.write_text("changed shared recipe\n")
        # The replacement is new, but a second surviving owner protects v1.
        self.write(CATALOG, CATALOG_TEXT.replace('  kernels."6.12.10" = entry;',
            '  kernels."6.12.10" = entry; kernels."6.12.11" = entry;'))
        self.write(self.entry, '{ ' + patched + ' }')
        self.write(Path("patch.diff"), "patch\n")
        self.check("--tree", self.commit(), error="source is immutable")

    def test_recipe_policy_and_old_source_closure_are_immutable(self):
        recipe = "os/packages/linux/recipes/fixture"
        policy_path = Path(recipe + "/policy.json")
        environment = Path(recipe + "/environment.nix")
        shared = Path("shared-factory.nix")
        entry = ENTRY.replace('recipe = "v1"', 'recipe = "fixture"')
        self.write(CATALOG, CATALOG_TEXT.replace("6.12.10", "6.12.11"))
        self.write(self.entry, '{ ' + entry + ' }')
        self.check("--tree", self.commit(), error="tracked regular file")
        policy = {"bindNativeTools": False, "preserveTargetSymvers": False,
                  "mergeZfsFeatures": True, "protectedSources": [str(shared)]}
        original = json.dumps(policy)
        self.write(policy_path, original)
        self.write(environment, "# dedicated environment\n")
        self.write(shared, "# shared factory\n")
        self.check("--tree", self.commit())
        self.base = self.commit()
        for path, replacement in ((environment, "changed"), (shared, "changed"),
                                  (policy_path, json.dumps({**policy, "bindNativeTools": True})),
                                  (policy_path, json.dumps({**policy, "protectedSources": []}))):
            previous = (self.repo / path).read_text()
            self.write(path, replacement)
            self.check("--tree", self.commit(), error="source is immutable")
            self.write(path, previous)
        (self.repo / shared).unlink()
        self.check("--tree", self.commit(), error="tracked regular file")
        # Dropping the source from the new list cannot hide its deletion.
        self.write(policy_path, json.dumps({**policy, "protectedSources": []}))
        self.check("--tree", self.commit(), error="source is immutable")
        self.write(shared, "# shared factory\n")
        for paths in (["../outside"], ["/outside"], ["missing"], ["shared-factory.nix/../escape"]):
            self.write(policy_path, json.dumps({**policy, "protectedSources": paths}))
            self.check("--tree", self.commit(), error="tracked regular file")
        self.write(policy_path, original)
        (self.repo / shared).unlink()
        (self.repo / shared).symlink_to("os/packages/linux/default.nix")
        self.check("--tree", self.commit(), error="tracked regular file")
        (self.repo / shared).unlink()
        # Whole-owner removal permits its dedicated environment and policy to go.
        self.write(CATALOG, CATALOG_TEXT.replace("6.12.10", "6.12.12"))
        self.write(self.entry, '{ ' + ENTRY + ' }')
        (self.repo / policy_path).unlink()
        (self.repo / environment).unlink()
        self.check("--tree", self.commit())

    def test_missing_tree_and_eval_error_fail_closed(self):
        self.check("--tree", "a" * 40, error="kernel entry check:")
        self.write(self.entry, 'throw "bad companion"')
        self.check("--tree", self.commit(), error="bad companion")


if __name__ == "__main__":
    unittest.main()
