"""State lands in the profile being served, not the launch profile's home.

Regression for the multiplex leak: the local profile's bot key queued every
delivery copy into the default profile's ``nostr-outbox-<key>`` because
``_outbox_for`` read ``os.environ['HERMES_HOME']``, which one gateway process
holds at the default profile's value for every adapter it runs.
"""

import importlib.util
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

PLUGIN = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(PLUGIN))
_SPEC = importlib.util.spec_from_file_location("nostr_dm_adapter_state_home", PLUGIN / "adapter.py")
adapter = importlib.util.module_from_spec(_SPEC)
sys.modules[_SPEC.name] = adapter
_SPEC.loader.exec_module(adapter)


class StateHomeTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.launch_home = self.root / "launch"
        self.profile_home = self.root / "profiles" / "local"
        self.launch_home.mkdir()
        self.profile_home.mkdir(parents=True)

    def test_state_home_follows_the_bound_profile(self):
        with patch.dict(os.environ, {"HERMES_HOME": str(self.launch_home)}), \
                patch("hermes_constants.get_hermes_home", lambda: self.profile_home):
            self.assertEqual(adapter._state_home(), self.profile_home)

    def test_outbox_lives_under_the_bound_profile(self):
        with patch.dict(os.environ, {"HERMES_HOME": str(self.launch_home)}), \
                patch("hermes_constants.get_hermes_home", lambda: self.profile_home):
            queue = adapter._outbox_for("ab" * 32)
        self.assertTrue(
            Path(queue.path).is_relative_to(self.profile_home),
            f"{queue.path} escaped {self.profile_home}",
        )
        self.assertFalse(list(self.launch_home.glob("nostr-outbox-*")))

    def test_state_home_falls_back_to_env_without_the_core_helper(self):
        with patch.dict(os.environ, {"HERMES_HOME": str(self.launch_home)}), \
                patch.dict(sys.modules, {"hermes_constants": None}):
            self.assertEqual(adapter._state_home(), self.launch_home)


if __name__ == "__main__":
    unittest.main()
