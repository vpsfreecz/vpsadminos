"""Exercise the immutable generated configuration boundary before any action."""
import copy
import importlib.util
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest import mock

spec = importlib.util.spec_from_file_location("live_patches", sys.argv[1])
manager = importlib.util.module_from_spec(spec)
spec.loader.exec_module(manager)
CONFIG = json.loads(Path(sys.argv[2]).read_bytes())
sys.argv = sys.argv[:1] + sys.argv[3:]


class ConfigTest(unittest.TestCase):
    def test_unknown_loaded_old_identity_is_refused_without_mutation(self):
        # Published previous-target identities remain owned by their generation.
        old_names = ("lp_612113_1_c7a5b8bcc826", "lp_612113_1_4e10860a4326")
        for old_name in old_names:
            with self.subTest(module=old_name), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                config = copy.deepcopy(CONFIG)
                config["runtime"]["livepatchRoot"] = str(root / "livepatch")
                config["runtime"]["appliedDir"] = str(root / "applied")
                loaded = root / "livepatch" / old_name
                loaded.mkdir(parents=True)
                (loaded / "enabled").write_text("1\n")
                (loaded / "transition").write_text("0\n")
                (root / "applied").mkdir()
                marker = root / "applied" / f"{old_name}.applied-at"
                marker.write_text("previous generation owns this marker\n")
                before = {str(path): path.read_bytes() for path in root.rglob("*") if path.is_file()}
                instance = manager.Manager(config)
                self.assertNotIn(old_name, instance.names)
                with mock.patch.object(instance, "command") as command:
                    with self.assertRaisesRegex(manager.Refusal, f"unsupported livepatch {old_name}"):
                        instance.scan()
                    command.assert_not_called()
                self.assertEqual(before, {str(path): path.read_bytes() for path in root.rglob("*") if path.is_file()})

    def load(self, config):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "config.json"
            path.write_text(json.dumps(config))
            return manager.load_config(path)

    def test_rendered_configuration_and_exact_argv(self):
        self.assertEqual(CONFIG, self.load(CONFIG))
        self.assertEqual([1, 2, 3], [b["ordinal"] for b in CONFIG["batches"]])
        for command in CONFIG["commands"].values():
            self.assertEqual(1, len(command))
            self.assertTrue(command[0].startswith("/nix/store/"))

    def test_duplicate_keys_are_refused(self):
        with self.assertRaises(ValueError):
            json.loads('{"schemaVersion":1,"schemaVersion":1}', object_pairs_hook=manager.unique_object)

    def test_invalid_configuration_is_refused_before_a_command(self):
        for mutate in (
            lambda c: c.update(schemaVersion=2),
            lambda c: c.update(schemaVersion=True),
            lambda c: c.update(extra="mutable override"),
            lambda c: c["runtime"].update(lockFile="relative"),
            lambda c: c["runtime"].update(pollAttempts=False),
            lambda c: c["commands"].update(insmod=["sh", "-c", "anything"]),
            lambda c: c["batches"][1].update(ordinal=3),
            lambda c: c["batches"][1].update(rollback="wrong"),
            lambda c: c["batches"][1]["variants"][0].update(name=c["batches"][0]["variants"][0]["name"]),
            lambda c: c["batches"][0]["variants"][0].update(moduleSha="wrong"),
            lambda c: c["batches"][0]["functions"][0].update(object="../vmlinux"),
        ):
            config = copy.deepcopy(CONFIG)
            mutate(config)
            with self.subTest(config=config), self.assertRaises(manager.Refusal):
                self.load(config)
        for config in (None, [], {}, "configuration"):
            with self.assertRaises(manager.Refusal):
                self.load(config)


unittest.main()
