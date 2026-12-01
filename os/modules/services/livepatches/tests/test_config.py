"""Exercise the immutable generated configuration boundary before any action."""
import copy
import importlib.util
import json
from pathlib import Path
import sys
import tempfile
import unittest

spec = importlib.util.spec_from_file_location("live_patches", sys.argv[1])
manager = importlib.util.module_from_spec(spec)
spec.loader.exec_module(manager)
CONFIG = json.loads(Path(sys.argv[2]).read_bytes())
sys.argv = sys.argv[:1]


class ConfigTest(unittest.TestCase):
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
