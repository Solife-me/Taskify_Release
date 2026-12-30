import sys
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from taskify_commands import (
    PickerMenus, command_menu, command_tags, model_listing, permission_commands, session_options,
)


class TaskifyCommandTests(unittest.TestCase):
    def test_public_catalog_lists_commands_the_bot_accepts(self):
        registry = [
            SimpleNamespace(name="queue", description="Queue\na prompt", args_hint="<prompt>"),
            SimpleNamespace(name="model", description="Choose a model", args_hint="[model]"),
            SimpleNamespace(name="new", description="Start a new session", args_hint="[name]"),
            SimpleNamespace(name="resume", description="Resume a session", args_hint="[session]"),
            SimpleNamespace(name="cli", description="CLI only"),
        ]
        family = (("new", "new", "Start a new session", "[name]"),
                  ("resume", "resume", "Browse previous sessions or resume one", "[session ID]"))
        tags = command_tags(registry, lambda command: command.name != "cli", family)
        self.assertEqual(tags[0], ["d", "taskify-bot-commands"])
        self.assertIn(["command", "model", "Choose a model", "role:owner"], tags)
        self.assertIn(["command", "role", "Manage family and friend access", "role:owner"], tags)
        self.assertIn(["command", "queue", "Queue a prompt", "requires-arguments", "role:owner"], tags)
        self.assertIn(["command", "whoami", "Show your Nostr access role",
                       "role:owner", "role:family", "role:friend"], tags)
        self.assertIn(["command", "resume", "Resume a session", "role:owner", "role:family"], tags)
        self.assertNotIn("sessions", [tag[1] for tag in tags if tag[0] == "command"])
        self.assertNotIn("cli", [tag[1] for tag in tags if tag[0] == "command"])
        roles = {tag[1]: [part for part in tag[2:] if part.startswith("role:")]
                 for tag in tags if tag[0] == "command"}
        self.assertEqual(roles["role"], ["role:owner"])
        self.assertEqual(roles["resume"], ["role:owner", "role:family"])
        self.assertEqual(roles["new"], ["role:owner", "role:family"])
        self.assertEqual(roles["command_permissions"], ["role:owner", "role:family", "role:friend"])

    def test_permission_receipt_includes_plugin_local_commands_and_deduplicates(self):
        registry = [
            SimpleNamespace(name="model", description="Model"),
            SimpleNamespace(name="resume", description="Resume"),
            SimpleNamespace(name="cli", description="CLI only"),
        ]
        family = (("resume", "resume", "Browse previous sessions or resume one", "[session ID]"),
                  ("status", "status", "Status", ""))
        allowed = lambda name: name in {"model", "resume", "status"}
        owner = permission_commands("owner", allowed, family, registry)
        family_names = permission_commands("family", allowed, family, registry)
        for name in ("commands", "command_permissions", "whoami", "role", "pending", "approve", "deny"):
            self.assertIn(name, owner)
        for name in ("commands", "command_permissions", "whoami", "resume", "status"):
            self.assertIn(name, family_names)
        self.assertNotIn("sessions", family_names)
        self.assertNotIn("sessions", owner)
        self.assertEqual(family_names.count("resume"), 1)
        self.assertEqual(owner.count("model"), 1)
        self.assertNotIn("cli", owner)

    def test_private_menu_only_names_permitted_commands(self):
        registry = [
            SimpleNamespace(name="queue", description="Queue a prompt", args_hint="<prompt>"),
            SimpleNamespace(name="model", description="Choose a model", args_hint="[model]"),
            SimpleNamespace(name="resume", description="Resume a session", args_hint="[session]"),
        ]
        family = (("resume", "resume", "Browse previous sessions or resume one", "[session ID]"),
                  ("status", "status", "Show status", ""))
        allowed = lambda command: command != "status"
        owner_menu = command_menu("owner", allowed, family, registry)
        family_menu = command_menu("family", allowed, family, registry)
        friend_menu = command_menu("friend", allowed, family, registry)
        # The readable menu stays role-scoped even though the public catalog is a union.
        self.assertNotIn("/role", family_menu)
        self.assertNotIn("/approve", family_menu)
        self.assertIn("/model [model]", owner_menu)
        self.assertIn("/queue <prompt>", owner_menu)
        self.assertIn("/role", owner_menu)
        self.assertIn("/resume [session ID]", family_menu)
        self.assertNotIn("/sessions", family_menu)
        self.assertNotIn("/status", family_menu)
        self.assertNotIn("/model", family_menu)
        self.assertNotIn("/role", family_menu)
        self.assertNotIn("/sessions", friend_menu)
        self.assertIn("/whoami", friend_menu)

    def test_model_listing_pairs_each_button_with_a_valid_provider_model(self):
        content, options = model_listing(
            [
                {"slug": "custom:local", "name": "Local", "models": ["good:model", "unsafe model"],
                 "total_models": 5},
                {"slug": "nous", "name": "Nous Portal", "models": ["anthropic/example"]},
            ],
            "good:model", "custom:local", 1000,
        )
        self.assertIn("**Local** `--provider custom:local` (current):", content)
        self.assertIn("`good:model` (+4 more)", content)
        self.assertEqual(options, {("custom:local", "good:model"), ("nous", "anthropic/example")})

    def test_model_action_is_bound_to_peer_menu_and_exact_command(self):
        menus = PickerMenus()
        parent = "a" * 64
        menus.remember("me", "model", parent, {("nous", "anthropic/example")})
        tag = ["taskify-bot-ui", "v1", "model-select", parent, "nous", "anthropic/example"]
        command = "/model anthropic/example --provider nous"
        self.assertIsNone(menus.validate("me", [tag], [parent], command))
        self.assertIsNotNone(menus.validate("another", [tag], [parent], command))
        self.assertIsNotNone(menus.validate("me", [tag], ["b" * 64], command))
        self.assertIsNotNone(menus.validate("me", [tag], [parent], command + " --global"))
        menus.remember("me", "model", "b" * 64, {("nous", "anthropic/example")})
        self.assertIn("expired", menus.validate("me", [tag], [parent], command))

    def test_late_publish_failure_does_not_replace_newer_picker(self):
        menus = PickerMenus()
        with self.assertRaises(OSError):
            with menus.publishing("me", "model", "a" * 64, {("local", "first")}):
                with menus.publishing("me", "model", "b" * 64, {("local", "second")}):
                    pass
                raise OSError("late failure")
        self.assertTrue(menus.offered("me", "model", ("local", "second")))
        self.assertFalse(menus.offered("me", "model", ("local", "first")))

    def test_session_action_uses_only_ids_in_the_named_session_list(self):
        session_id = "20261109_013330_790ece03"
        listing = f"📋 **Named Sessions**\n\n1. **Audit** (current) — `{session_id}` — _notes_"
        self.assertEqual(session_options(listing), {session_id})
        self.assertEqual(session_options(listing.splitlines()[-1]), set())
        parent = "c" * 64
        menus = PickerMenus()
        menus.remember("me", "sessions", parent, session_options(listing))
        tag = ["taskify-bot-ui", "v1", "session-resume", parent, session_id]
        command = f"/resume {session_id}"
        self.assertIsNone(menus.validate("me", [tag], [parent], command))
        self.assertIsNotNone(menus.validate("me", [tag], [], command))
        other_session = "20261109_013330_790ece99"
        tag[-1] = other_session
        self.assertIsNotNone(menus.validate("me", [tag], [parent], f"/resume {other_session}"))

    def test_expired_session_picker_points_at_resume_not_retired_sessions(self):
        # /sessions is retired core-side; the internal picker kind must not
        # leak it back to the sender when the menu expires.
        menus = PickerMenus()
        parent = "d" * 64
        session_id = "20261109_013330_790ece03"
        with patch("taskify_commands.time.monotonic", return_value=10):
            menus.remember("me", "sessions", parent,
                           {session_id})
        with patch("taskify_commands.time.monotonic", return_value=3610):
            error = menus.validate(
                "me",
                [["taskify-bot-ui", "v1", "session-resume", parent, session_id]],
                [parent],
                f"/resume {session_id}",
            )
        self.assertIn("Send /resume", error)
        self.assertNotIn("/sessions", error)

    def test_menu_actions_expire(self):
        parent = "c" * 64
        menus = PickerMenus()
        with patch("taskify_commands.time.monotonic", return_value=10):
            menus.remember("me", "model", parent, {("nous", "model")})
        action = ["taskify-bot-ui", "v1", "model-select", parent, "nous", "model"]
        with patch("taskify_commands.time.monotonic", return_value=3610):
            self.assertIn("expired", menus.validate("me", [action], [parent], "/model model --provider nous"))


if __name__ == "__main__":
    unittest.main()
