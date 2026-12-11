"""Generated-file delivery and Blossom retention tests."""

import hashlib
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import types
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch


PLUGIN = Path(__file__).resolve().parents[1]
HERMES_AGENT = os.environ.get("HERMES_AGENT_DIR", "")
if HERMES_AGENT:
    sys.path.insert(0, HERMES_AGENT)

# The adapter only needs these symbols for import. The real Hermes checkout supplies
# them in production; tests that exercise the local upload path do not call gateway code.
for module_name, attributes in {
    "gateway": {},
    "gateway.config": {"Platform": type("Platform", (str,), {}),
                       "PlatformConfig": type("PlatformConfig", (), {})},
    "gateway.platforms": {},
    "gateway.platforms.base": {
        "BasePlatformAdapter": type("BasePlatformAdapter", (), {}),
        "MessageEvent": type("MessageEvent", (), {}),
        "MessageType": type("MessageType", (), {"TEXT": "text", "VOICE": "voice", "PHOTO": "photo", "DOCUMENT": "document"}),
        "SendResult": type("SendResult", (), {"__init__": lambda self, **kw: self.__dict__.update(kw)}),
    },
    "agent": {},
    "agent.secret_scope": {
        "UnscopedSecretError": type("UnscopedSecretError", (RuntimeError,), {}),
        "get_secret": lambda name: os.environ.get(name),
    },
}.items():
    module = types.ModuleType(module_name)
    for attribute, value in attributes.items():
        setattr(module, attribute, value)
    sys.modules.setdefault(module_name, module)
sys.modules["gateway"].config = sys.modules["gateway.config"]
sys.modules["gateway"].platforms = sys.modules["gateway.platforms"]
sys.modules["gateway.platforms"].base = sys.modules["gateway.platforms.base"]
sys.modules["agent"].secret_scope = sys.modules["agent.secret_scope"]

PACKAGE_NAME = "nostr_dm_attachment_test"
package = types.ModuleType(PACKAGE_NAME)
package.__path__ = [str(PLUGIN)]
sys.modules[PACKAGE_NAME] = package


def _load(name):
    spec = importlib.util.spec_from_file_location(f"{PACKAGE_NAME}.{name}", PLUGIN / f"{name}.py")
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


policy = _load("policy")
tools = _load("attachment_tools")


class _Result:
    def __init__(self, success=True, error=None, message_id="rumor"):
        self.success = success
        self.error = error
        self.message_id = message_id


class GeneratedAttachmentTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.file = Path(self.directory.name) / "generated.png"
        self.file.write_bytes(b"PNG fixture")

    def test_tool_uses_current_conversation_and_standard_retention_by_default(self):
        proxy = types.SimpleNamespace(
            send_attachment=lambda conversation, path, caption, protected: _Result(
                message_id=f"{conversation}:{protected}:{caption}",
            ),
        )
        with patch.object(policy, "get_conversation", return_value="64" * 32), \
             patch.object(policy, "approval_proxy", return_value=proxy):
            raw = tools.send_attachment(str(self.file), caption="  Here it is  ")
        self.assertIsInstance(raw, str)
        result = json.loads(raw)
        self.assertIs(result["ok"], True)
        self.assertEqual(result["retention"], "standard")
        self.assertEqual(result["message_id"], f"{'64' * 32}:False:Here it is")

    def test_tool_marks_protected_only_when_requested(self):
        calls = []
        proxy = types.SimpleNamespace(
            send_attachment=lambda *args: calls.append(args) or _Result(),
        )
        with patch.object(policy, "get_conversation", return_value="ab" * 32), \
             patch.object(policy, "approval_proxy", return_value=proxy):
            tools.send_attachment(str(self.file), protected=True)
        self.assertEqual(calls[0][-1], True)

    def test_tool_rejects_relative_missing_empty_and_directory_paths(self):
        empty = Path(self.directory.name) / "empty"
        empty.write_bytes(b"")
        for value in ("relative.png", str(Path(self.directory.name) / "missing.png"),
                      str(empty), self.directory.name, "  "):
            with self.subTest(value=value), self.assertRaises(ValueError):
                tools.send_attachment(value)

    def test_tool_requires_an_authenticated_nostr_turn(self):
        with patch.object(policy, "get_conversation", return_value=""):
            with self.assertRaisesRegex(RuntimeError, "authenticated Taskify conversation"):
                tools.send_attachment(str(self.file))

    def test_registered_handler_returns_json_string_not_dict(self):
        registered = []
        ctx = types.SimpleNamespace(register_tool=lambda **kwargs: registered.append(kwargs))
        tools.register_attachment_tool(ctx)
        proxy = types.SimpleNamespace(
            send_attachment=lambda *args: _Result(message_id="tool-result-message"),
        )
        with patch.object(policy, "get_conversation", return_value="ab" * 32), \
             patch.object(policy, "approval_proxy", return_value=proxy):
            raw = registered[0]["handler"]({"file_path": str(self.file)})
        self.assertIsInstance(raw, str)
        self.assertEqual(json.loads(raw), {
            "ok": True,
            "message_id": "tool-result-message",
            "file_name": "generated.png",
            "retention": "standard",
        })

    def test_register_tool_exposes_only_safe_inputs(self):
        registered = []
        ctx = types.SimpleNamespace(register_tool=lambda **kwargs: registered.append(kwargs))
        tools.register_attachment_tool(ctx)
        self.assertEqual(registered[0]["name"], "send_attachment")
        properties = registered[0]["schema"]["parameters"]["properties"]
        self.assertEqual(set(properties), {"file_path", "caption", "protected"})
        self.assertNotIn("chat_id", properties)
        self.assertNotIn("nsec", properties)


class TurnBindingFallbackTests(unittest.TestCase):
    def test_context_actor_and_conversation_take_precedence(self):
        token = policy.set_actor("ab" * 32, conversation="chat-context")
        try:
            with patch.object(policy, "_bound_session_env", return_value="") as bound:
                self.assertEqual(policy.get_actor(), "ab" * 32)
                self.assertEqual(policy.get_conversation(), "chat-context")
            bound.assert_not_called()
        finally:
            policy.reset_actor(token)

    def test_empty_context_falls_back_to_bound_nostr_turn(self):
        token = policy.set_actor(None, conversation="")
        try:
            bound = {
                "HERMES_SESSION_PLATFORM": "nostr",
                "HERMES_SESSION_ACTOR_ID": "ab" * 32,
                "HERMES_SESSION_CHAT_ID": "cd" * 32,
            }
            with patch.object(policy, "_bound_session_env", side_effect=bound.get):
                self.assertEqual(policy.get_actor(), "ab" * 32)
                self.assertEqual(policy.get_conversation(), "cd" * 32)
        finally:
            policy.reset_actor(token)

    def test_friend_lane_uses_the_same_bound_turn_fallback(self):
        token = policy.set_actor(None, conversation="")
        try:
            bound = {
                "HERMES_SESSION_PLATFORM": "nostr-friend",
                "HERMES_SESSION_USER_ID": "ef" * 32,
                "HERMES_SESSION_CHAT_ID": "12" * 32,
            }
            with patch.object(policy, "_bound_session_env", side_effect=bound.get):
                self.assertEqual(policy.get_actor(), "ef" * 32)
                self.assertEqual(policy.get_conversation(), "12" * 32)
        finally:
            policy.reset_actor(token)

    def test_cleared_or_non_nostr_binding_returns_no_context(self):
        token = policy.set_actor(None, conversation="")
        try:
            for platform in ("", "telegram"):
                bound = {"HERMES_SESSION_PLATFORM": platform}
                with self.subTest(platform=platform),                      patch.object(policy, "_bound_session_env", side_effect=bound.get):
                    self.assertIsNone(policy.get_actor())
                    self.assertEqual(policy.get_conversation(), "")
        finally:
            policy.reset_actor(token)

    def test_environment_values_are_not_an_implicit_fallback(self):
        token = policy.set_actor(None, conversation="")
        try:
            with patch.dict(os.environ, {
                "HERMES_SESSION_PLATFORM": "nostr",
                "HERMES_SESSION_ACTOR_ID": "ab" * 32,
                "HERMES_SESSION_CHAT_ID": "cd" * 32,
            }, clear=False), patch.object(policy, "_bound_session_env", return_value=""):
                self.assertIsNone(policy.get_actor())
                self.assertEqual(policy.get_conversation(), "")
        finally:
            policy.reset_actor(token)


class ApprovalProxyRuntimeTests(unittest.TestCase):
    def test_attachment_and_owner_notification_run_on_gateway_loop(self):
        import asyncio
        import threading

        loop = asyncio.new_event_loop()
        loop_ready = threading.Event()
        delivered = threading.Event()
        calls = []

        def run_loop():
            asyncio.set_event_loop(loop)
            loop.call_soon(loop_ready.set)
            loop.run_forever()

        thread = threading.Thread(target=run_loop, daemon=True)
        thread.start()
        self.assertTrue(loop_ready.wait(2))

        async def attachment_fn(conversation, path, caption, protected):
            calls.append(("attachment", conversation, path, caption, protected))
            return _Result(message_id="file-message")

        async def request_fn(owner, record):
            calls.append(("request", owner, record["id"]))
            delivered.set()

        async def text_fn(owner, text):
            calls.append(("text", owner, text))

        proxy = policy.ApprovalProxy()
        proxy.bind(
            loop,
            text_fn,
            lambda: "cd" * 32,
            request_fn=request_fn,
            attachment_fn=attachment_fn,
        )
        try:
            result = proxy.send_attachment(
                "ab" * 32, "/tmp/generated.png", "Generated image", True,
            )
            self.assertEqual(result.message_id, "file-message")
            proxy.notify_request({
                "id": "1234",
                "actor": "ab" * 32,
                "tool": "send_attachment",
            })
            self.assertTrue(delivered.wait(2))
        finally:
            loop.call_soon_threadsafe(loop.stop)
            thread.join(2)
            loop.close()

        self.assertIn(
            ("attachment", "ab" * 32, "/tmp/generated.png", "Generated image", True),
            calls,
        )
        self.assertIn(("request", "cd" * 32, "1234"), calls)


class AttachmentApprovalIntegrationTests(unittest.TestCase):
    def test_send_attachment_creates_a_pending_owner_request(self):
        home = tempfile.mkdtemp(prefix="attachment-policy-")
        self.addCleanup(__import__("shutil").rmtree, home, True)
        proc = subprocess.run(
            [sys.executable, "-", str(PLUGIN / "policy.py"), home],
            input=r"""
import importlib.util, os, pathlib, sys, types
path, home = sys.argv[1], sys.argv[2]
os.environ["HERMES_HOME"] = home
spec = importlib.util.spec_from_file_location("policy-integration", path)
policy = importlib.util.module_from_spec(spec)
spec.loader.exec_module(policy)
class Proxy:
    def last_prompt(self, *args): return "generated image"
    def notify_request(self, record): PASSED.append(record)
class Store:
    calls = []
    def consume(self, *args): return False
    def create(self, *args, **kwargs):
        self.calls.append((args, kwargs))
        return {"id": "1234", **kwargs}
proxy, store = Proxy(), Store()
PASSED = []
policy._APPROVALS_STORE = store
policy._ALLOWANCES = type("A", (), {"has": lambda self, actor, tool: False})()
policy.approval_proxy = lambda: proxy
# Avoid touching the real profile registry; the actor context is already authenticated.
policy._current_actor_context = lambda: ("ab" * 32, "cd" * 32, "ab" * 32)
token = policy.set_actor("ab" * 32, owner="cd" * 32, conversation="ab" * 32)
try:
    verdict = policy._family_verdict("ab" * 32, "send_attachment", {"file_path": "/tmp/generated.png"})
finally:
    policy.reset_actor(token)
assert verdict and verdict["action"] == "block", verdict
assert store.calls and store.calls[0][0][1] == "send_attachment", store.calls
assert PASSED and PASSED[0]["action"] == "upload a file to Blossom", PASSED
print("approved")
""",
            text=True, capture_output=True, check=False,
        )
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("approved", proc.stdout)

class BlossomRetentionTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.adapter = _load("adapter")

    def _auth_tags(self, retention):
        captured = {}

        def fake_run(args, **kwargs):
            prefix = "Authorization: Nostr "
            encoded = next(arg for arg in args if arg.startswith(prefix))[len(prefix):]
            encoded += "=" * (-len(encoded) % 4)
            import base64
            captured.update(json.loads(base64.urlsafe_b64decode(encoded)))
            ciphertext = kwargs["input"]
            return subprocess.CompletedProcess(
                args, 0, json.dumps({"url": "https://blossom.solife.me/blob",
                                     "sha256": hashlib.sha256(ciphertext).hexdigest()}).encode(), b"",
            )

        app = object.__new__(self.adapter.NostrDmAdapter)
        keys = self.adapter.ns.Keys.generate()
        app._keys = keys
        app._my_hex = keys.public_key().to_hex()
        app._signer = self.adapter._sdk_signer(keys)
        payload = b"opaque ciphertext"
        with patch.object(self.adapter.subprocess, "run", side_effect=fake_run):
            self.adapter.asyncio.run(app._upload_blossom(
                payload, hashlib.sha256(payload).hexdigest(), retention=retention,
            ))
        return {tag[0]: tag[1:] for tag in captured["tags"]}

    def test_standard_retention_is_the_default_upload_policy(self):
        self.assertEqual(self._auth_tags("standard")["retention"], ["standard"])

    def test_protected_retention_is_an_explicit_choice(self):
        self.assertEqual(self._auth_tags("protected")["retention"], ["protected"])

    def test_unknown_retention_is_refused_before_network(self):
        app = object.__new__(self.adapter.NostrDmAdapter)
        with self.assertRaisesRegex(ValueError, "standard.*protected"):
            self.adapter.asyncio.run(app._upload_blossom(b"x", hashlib.sha256(b"x").hexdigest(),
                                                        retention="forever"))


if __name__ == "__main__":
    unittest.main()
