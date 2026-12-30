import asyncio
import importlib.util
import json
import os
import sys
import tempfile
import threading
import time
import unittest
from collections import OrderedDict
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock, patch

SPEC = importlib.util.spec_from_file_location(
    "nostr_dm_adapter_hardening", Path(__file__).resolve().parents[1] / "adapter.py"
)
adapter = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(adapter)
ns = adapter.ns
policy = adapter._role_policy


class HardeningTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.owner_keys = ns.Keys.generate()
        self.owner = self.owner_keys.public_key().to_hex()
        self.peer = ns.Keys.generate().public_key().to_hex()
        self.bot = ns.Keys.generate()
        self.app = object.__new__(adapter.NostrDmAdapter)
        self.app._configured_owner = self.owner
        self.app._my_hex = self.bot.public_key().to_hex()
        self.app._signer = adapter._sdk_signer(self.bot)
        self.app._roles = None
        self.app.extra = {}
        self.app._taskify_menus = adapter._taskify.PickerMenus()
        self.app._command_catalog_changed = asyncio.Event()
        self.app._command_approvals = OrderedDict()
        self.app._groups = None
        self.app._loop_guard = None
        self.app._boot_ts = int(time.time())
        self.app._recent_messages = OrderedDict()
        self.app._recent_inbound_wraps = OrderedDict()
        self.app._sender_copies = set()
        self.app._reply_history = None
        self.app._pending_messages = {}
        self.app._pending_files = {}
        self.app._queue = asyncio.Queue()
        self.app._taskify_requests = OrderedDict()
        self.app._family_prompts = OrderedDict()
        self.app.build_source = Mock(side_effect=lambda **fields: SimpleNamespace(**fields))
        self.app.handle_message = AsyncMock()
        self.app._fallback_relays = ["wss://relay.example"]
        self.app._peer_relays = []
        self.app._target_relays = AsyncMock(return_value=self.app._fallback_relays)
        self.app._publish_sender_copy = AsyncMock()
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.app._delivery_queue = adapter._delivery_queue.DeliveryQueue(Path(directory.name) / "queue.db")
        for field, store in (
            ("_ALLOWANCES", policy.Allowances(Path(directory.name) / "allowances.json")),
            ("_APPROVALS_STORE", policy.ApprovalStore(Path(directory.name) / "approval.json")),
        ):
            scoped = patch.object(policy, field, store)
            scoped.start()
            self.addCleanup(scoped.stop)

    async def test_model_selection_can_arrive_before_publish_returns(self):
        menus = self.app._taskify_menus
        command = "/model qwen4:latest --provider custom:local"
        providers = [{"slug": "custom:local", "models": ["qwen4:latest"]}]
        responses = []

        async def publish(signer, peer, rumor, relays):
            parent = rumor.id().to_hex()
            tag = ["taskify-bot-ui", "v1", "model-select", parent, "custom:local", "qwen4:latest"]
            responses.append(menus.validate(peer, [tag], [parent], command))

        with patch.object(adapter, "_publish_recipient_wrap", publish), patch.object(
            self.app, "_persist_sender_copy", AsyncMock()
        ):
            result = await self.app.send_model_picker(self.owner, providers, "", "", None, None)
        self.assertTrue(result.success, result.error)
        self.assertEqual(responses, [None])

    async def test_failed_picker_publish_preserves_previous_menu(self):
        menus = self.app._taskify_menus
        menus.remember(self.owner, "model", "a" * 64, {("local", "old")})
        with patch.object(adapter, "_publish_recipient_wrap", AsyncMock(side_effect=OSError("offline"))):
            result = await self.app.send_model_picker(
                self.owner, [{"slug": "local", "models": ["new"]}], "", "", None, None,
            )
        self.assertFalse(result.success)
        self.assertTrue(menus.offered(self.owner, "model", ("local", "old")))
        self.assertFalse(menus.offered(self.owner, "model", ("local", "new")))

    async def test_voice_dispatch_uses_dm_identity_and_disables_control(self):
        await self.app._voice_dispatch(self.peer, "hello")
        self.app.handle_message.assert_not_awaited()
        await self.app._voice_dispatch(self.owner, "/reset")
        event = self.app.handle_message.await_args.args[0]
        self.assertEqual(event.message_type, adapter.MessageType.VOICE)
        self.assertFalse(event.allow_gateway_control)
        self.assertEqual(event.source.user_id, self.owner)
        self.assertEqual(event.source.chat_id, self.owner)
        self.assertFalse(event.media_urls)

    async def test_phonon_owns_call_audio_even_with_a_streaming_profile(self):
        try:
            import voice
        except ImportError:
            self.skipTest("Install voice dependencies")
        self.app._voice_module = voice
        self.app._voice = SimpleNamespace(allowed=self.app._voice_allowed, phonon=object())
        call = voice.Call(self.app._voice, self.owner, "call")
        call.turn = voice.Turn(call)
        self.addAsyncCleanup(call.close)
        fmt = SimpleNamespace(sample_rate=24000, channels=1, sample_width=2)
        with self.app.claim_admission_turn(None, call.turn):
            self.assertFalse(self.app._should_auto_tts_for_chat(self.owner))
            self.assertIsNone(await self.app.begin_streaming_tts(self.owner, fmt))
            with patch.object(call.turn, "speak", new_callable=AsyncMock) as speak:
                await self.app.send(self.owner, "Hello.")
                speak.assert_awaited_once_with("Hello.")

    async def test_phonon_speaks_the_answer_after_repeated_busy_interrupts(self):
        try:
            import voice
        except ImportError:
            self.skipTest("Install voice dependencies")
        from agent.i18n import t
        spoken = []

        async def stream(text, turn):
            spoken.append(text)
            await turn.write(bytes([1, 2]) * 4800, 24000)

        self.app._voice_module = voice
        service = self.app._voice = SimpleNamespace(allowed=self.app._voice_allowed,
            phonon=SimpleNamespace(stream=stream), speed=1.25, deliver=AsyncMock())
        call = voice.Call(service, self.owner, "call", transcript=True)
        self.addAsyncCleanup(call.close)
        call.local = service.phonon
        old = call.turn = voice.Turn(call)
        for i in range(6):
            call.interrupt()
            call.turn = voice.Turn(call)
            with self.app.claim_admission_turn(None, call.turn):
                ack = t("gateway.busy.interrupting_head") + t("gateway.busy.interrupting_tail")
                await self.app.send(self.owner, ack)
                self.assertTrue(call.out.queue.empty())
                with self.app.claim_admission_turn(None, old):
                    await self.app.send(self.owner, "Stale response.")
                await self.app.send(self.owner, "Here is the answer.")
                self.assertFalse(call.out.queue.empty())
                self.assertTrue(call.turn.audible)
            old = call.turn
        self.assertEqual(spoken, ["Here is the answer."] * 6)
        self.assertEqual(call.transcript, ["Hermes: Here is the answer."] * 6)
        await call.close()
        service.deliver.assert_awaited_once()

    async def test_dropped_call_sends_one_encrypted_transcript_to_caller(self):
        try:
            import voice
        except ImportError:
            self.skipTest("Install voice dependencies")
        self.app._voice_module = voice
        service = self.app._voice = SimpleNamespace(allowed=self.app._voice_allowed, deliver=self.app.send)
        call = voice.Call(service, self.owner, "id", transcript=True)
        call.turn = voice.Turn(call)
        call.record("You", "Hello")
        call.record("Hermes", "Hi")
        publish = AsyncMock(return_value="accepted")
        with self.app.claim_admission_turn(None, call.turn), patch.object(adapter, "_send_wrap", publish), \
             patch.object(adapter._relay_pow_mod, "nip11_min_pow", return_value=0):
            await call.close("session disconnected")
            await call.close()
            await asyncio.gather(*self.app._sender_copies)
        publish.assert_awaited_once()
        wrap = publish.await_args.args[1]
        signer = adapter._sdk_signer(self.owner_keys)
        if hasattr(ns, "ReqTarget"):
            gift = await asyncio.to_thread(ns.UnwrappedGift.from_gift_wrap, signer, wrap)
        else:
            gift = await ns.UnwrappedGift.from_gift_wrap(signer, wrap)
        self.assertEqual(gift.sender().to_hex(), self.app._my_hex)
        self.assertEqual(gift.rumor().kind().as_u16(), 14)
        self.assertEqual(gift.rumor().content(), "Voice call transcript\n\nYou: Hello\n\nHermes: Hi")

    async def test_voice_stream_only_belongs_to_its_call_row(self):
        try:
            import voice
        except ImportError:
            self.skipTest("Install voice dependencies")
        self.app._voice_module = voice
        self.app._voice = SimpleNamespace(allowed=self.app._voice_allowed)
        call = voice.Call(self.app._voice, self.owner, "call")
        call.turn = voice.Turn(call)
        fmt = SimpleNamespace(sample_rate=24000, channels=1, sample_width=2)
        with self.app.claim_admission_turn(None, call.turn):
            self.assertTrue(self.app._should_auto_tts_for_chat(self.owner))
            self.assertFalse(self.app.supports_streaming_tts(self.peer, fmt))
            handle = await self.app.begin_streaming_tts(self.owner, fmt)
            await self.app.write_streaming_tts(handle, bytes(2400))
            self.assertTrue(handle.audible)
            with self.app.claim_admission_turn(None, None):
                self.assertFalse(self.app.supports_streaming_tts(self.owner, fmt))
            await self.app.abort_streaming_tts(handle)
            await self.app.write_streaming_tts(handle, bytes(2400))
            self.assertTrue(call.out.queue.empty())
        self.assertIsNone(self.app._voice_turn(self.owner))
        await call.close()

    async def test_unconfigured_owner_does_not_admit_first_sender_or_connect(self):
        self.app._configured_owner = ""
        self.app._secret = self.bot.secret_key().to_hex()
        self.assertFalse(self.app._roles_authorized(self.peer))
        self.assertEqual(self.app.resolved_allowlist_user_ids(), set())
        with patch.object(adapter, "_relay_client") as client, self.assertLogs(adapter.log, level="ERROR"):
            self.assertFalse(await self.app.connect())
            client.assert_not_called()

    async def test_corrupt_store_or_missing_hook_cannot_elevate_a_family_sender(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "roles.json"
            self.app._roles = policy.RoleStore(str(path))
            self.assertTrue(self.app._roles.set(self.peer, "family"))
            with patch.object(policy, "hook_registered", return_value=True):
                self.assertEqual(self.app._sender_role(self.peer), "family")
                path.write_text("invalid JSON")
                self.assertIsNone(self.app._sender_role(self.peer))
                self.assertEqual(self.app._sender_role(self.owner), "owner")
            with patch.object(policy, "hook_registered", return_value=False):
                self.assertIsNone(self.app._sender_role(self.peer))

    async def test_hook_fails_closed_without_a_verified_actor_and_conversation(self):
        self.assertEqual(
            policy._module_level_pre_tool_call("terminal", platform="nostr")["action"], "block",
        )
        with patch.object(policy, "restricted_role", return_value="family"):
            token = policy.set_actor(self.peer)
            try:
                self.assertEqual(policy._module_level_pre_tool_call("other_tool")["action"], "block")
                self.assertIsNone(policy._module_level_pre_tool_call("read_file"))
            finally:
                policy.reset_actor(token)
        self.assertFalse(policy.family_slash_allowed("sessions", ""))
        self.assertTrue(policy.family_slash_allowed("resume", ""))
        self.assertFalse(policy.family_slash_allowed("model", "example --global"))

    async def test_dispatch_failure_does_not_stop_next_message(self):
        done = asyncio.Event()

        async def dispatch(event):
            if event == "failed message":
                raise ValueError("message failure")
            done.set()

        self.app._queue = asyncio.Queue()
        self.app._dispatch_wrap = AsyncMock(side_effect=dispatch)
        self.app._queue.put_nowait(("event", "failed message"))
        self.app._queue.put_nowait(("event", "next message"))
        with self.assertLogs(adapter.log, level="ERROR"):
            pump = asyncio.create_task(self.app._pump())
            try:
                await asyncio.wait_for(done.wait(), 2)
            finally:
                pump.cancel()
                await asyncio.gather(pump, return_exceptions=True)
        self.assertEqual(self.app._dispatch_wrap.await_count, 2)

    async def test_owner_can_dispatch_a_signed_and_encrypted_resume_command(self):
        self.app._boot_ts = int(time.time())
        self.app._groups = None
        self.app._loop_guard = None
        self.app._taskify_requests = OrderedDict()
        self.app.build_source = Mock(return_value=SimpleNamespace(chat_id=self.owner))

        async def receive_command(event):
            self.assertEqual(event.text, "/resume")
            self.assertEqual(event.message_type, adapter.MessageType.COMMAND)
            self.assertEqual(policy.get_actor(), self.owner)
            self.assertIsNone(policy._module_level_pre_tool_call("terminal"))

        self.app.handle_message = AsyncMock(side_effect=receive_command)
        rumor = adapter._unsigned(adapter._private_msg_rumor(self.bot.public_key(), "/resume"),
                                  self.owner_keys.public_key())
        with patch.object(adapter._relay_pow_mod, "nip11_min_pow", return_value=0):
            wrap = await adapter._build_recipient_wrap(
                adapter._sdk_signer(self.owner_keys), self.app._my_hex, rumor, self.app._fallback_relays,
            )
        await self.app._dispatch_wrap(wrap)
        self.app.handle_message.assert_awaited_once()
        self.assertIsNone(policy.get_actor())

    async def test_encrypted_command_approval_settles_only_the_displayed_gateway_request(self):
        from tools import approval

        self.app._boot_ts = int(time.time())
        self.app._groups = None
        self.app._taskify_requests = OrderedDict()
        self.app._command_approvals = OrderedDict()
        self.app._sender_copies = set()
        self.app.config = SimpleNamespace(extra={})
        self.app._publish_multiple_recipients = AsyncMock(return_value=None)
        session = "agent:main:nostr:dm:" + self.owner
        entries = [SimpleNamespace(data={"request_id": request_id}, card_deny_only=True,
                                   authority={"requester_id": self.owner, "approvers": []},
                                   event=threading.Event(), result=None)
                   for request_id in ("older-approval", "newer-approval")]

        async def deliver_reply(parent, choice, *, text=None):
            builder = adapter._private_msg_rumor(self.bot.public_key(), text or f"/{choice}")
            rumor = adapter._unsigned(builder.tags([
                ns.Tag.parse(["p", self.app._my_hex]), ns.Tag.parse(["e", parent]),
                ns.Tag.parse(["taskify-bot-ui", "v1", "command-approval", parent, choice]),
            ]), self.owner_keys.public_key())
            wrap = await adapter._build_recipient_wrap(
                adapter._sdk_signer(self.owner_keys), self.app._my_hex, rumor, self.app._fallback_relays,
            )
            await self.app._dispatch_wrap(wrap)

        publish = AsyncMock(return_value="accepted")
        with patch.dict(approval._gateway_queues, {session: entries.copy()}), \
             patch.object(adapter, "_publish_recipient_wrap", publish), \
             patch.object(adapter._relay_pow_mod, "nip11_min_pow", return_value=0), \
             patch("gateway.platforms.base_exec_approval.approval_timeout_seconds", return_value=300), \
             patch.object(adapter.time, "time", return_value=self.app._boot_ts):
            self.assertTrue(self.app.supports_exec_approval_buttons())
            prompts = []
            for entry in entries:
                result = await self.app.send_exec_approval(
                    chat_id=self.owner, session_key=session, request_id=entry.data["request_id"],
                    command="review this harmless test command", description="fixture",
                    allow_permanent=False, allow_session=False,
                )
                self.assertTrue(result.success, result.error)
                prompts.append(result.message_id)
            self.assertNotEqual(*prompts)
            self.app._publish_multiple_recipients.assert_not_awaited()
            self.assertIn("If you don't answer within 5 minutes", publish.await_args.args[2].content())
            self.app._source_session_key = lambda _: session
            self.app.build_source = Mock()
            self.assertTrue(self.app._is_native_approval_command(self.owner, "/approve"))
            self.assertTrue(self.app._is_native_approval_command(self.owner, "/approve all session"))
            self.assertTrue(self.app._is_native_approval_command(self.owner, "/deny all do not run this"))
            self.assertFalse(self.app._is_native_approval_command(self.owner, "/approve family-request"))
            self.assertFalse(self.app._is_native_approval_command(self.peer, "/approve"))

            await deliver_reply(prompts[1], "session", text="/approve session")
            self.assertIsNone(entries[1].result, "session approval must have been offered by Hermes")
            await deliver_reply(prompts[1], "approve", text="/deny")
            self.assertIsNone(entries[1].result)
            await deliver_reply(prompts[1], "approve")
            self.assertEqual(entries[1].result, "once")
            self.assertTrue(entries[1].event.is_set())
            self.assertIsNone(entries[0].result)
            await deliver_reply(prompts[1], "deny")
            self.assertIsNone(entries[0].result)
            await deliver_reply(prompts[0], "deny")
            self.assertEqual(entries[0].result, "deny")
            await asyncio.gather(*self.app._sender_copies)

    async def test_nextcloud_tool_request_delivers_owner_card_and_resumes_in_family_chat(self):
        from gateway.session_context import clear_session_vars, set_session_vars

        worker = ns.Keys.generate()
        actor = worker.public_key().to_hex()
        with tempfile.TemporaryDirectory() as directory:
            store_path = Path(directory) / "approval.json"
            store = policy.ApprovalStore(str(store_path))
            sent = asyncio.Event()
            published = []

            async def publish(rumor, recipients, routes):
                published.append((rumor, recipients))
                sent.set()
                return None

            self.app._publish_multiple_recipients = AsyncMock(side_effect=publish)
            self.app._roles = Mock()
            self.app._roles.get.return_value = "family"
            proxy = policy.ApprovalProxy()
            proxy.bind(asyncio.get_running_loop(), self.app.send, self.app._owner_hex,
                       request_fn=self.app._send_family_approval,
                       prompt_fn=self.app._family_prompt,
                       resume_fn=self.app._resume_family_request)
            tool = "mcp_nextcloud_create_task"
            args = {"list": "Groceries", "title": "Buy milk"}
            resumed = asyncio.Event()
            executed = []

            async def handle(event):
                self.assertEqual(event.source.chat_id, actor)
                self.assertIn("Add a grocery task to Nextcloud", event.text)
                self.assertNotIn("An unrelated follow-up", event.text)
                if await asyncio.to_thread(policy._module_level_pre_tool_call, tool, args) is None:
                    executed.append(args)
                resumed.set()

            with patch.object(policy, "_approval_store", return_value=store), \
                 patch.object(policy, "approval_proxy", return_value=proxy), \
                 patch.object(policy, "restricted_role", return_value="family"), \
                 patch.object(policy, "hook_registered", return_value=True):
                first = self._rumor(14, "Add a grocery task to Nextcloud", sender=worker)
                await self._receive(first, sender=worker)
                self.assertEqual(self.app.handle_message.await_args.args[0].source.message_id, first.id().to_hex())
                await self._receive(self._rumor(14, "An unrelated follow-up", sender=worker), sender=worker)
                self.app.handle_message.side_effect = handle

                def gated_call():
                    tokens = set_session_vars(platform="nostr", user_id=actor, chat_id=actor,
                                              message_id=first.id().to_hex())
                    try:
                        return policy._module_level_pre_tool_call(tool, args)
                    finally:
                        clear_session_vars(tokens)

                self.assertEqual((await asyncio.to_thread(gated_call))["action"], "block")
                await asyncio.wait_for(sent.wait(), 2)
                prompt, recipients = published[0]
                self.assertEqual(recipients, [self.owner])
                request_id = store.pending()[0]["id"]
                parent = prompt.id().to_hex()
                self.assertIn(f"Hermes family approval {request_id}", prompt.content())
                self.assertIn("Buy milk", prompt.content())
                self.assertIn("Add a grocery task to Nextcloud", prompt.content())
                self.assertNotIn("An unrelated follow-up", prompt.content())
                self.assertEqual(policy.ApprovalStore(str(store_path)).find_card(self.owner, parent), request_id)

                async def tap(request, target, *, keys=None, decision="approve"):
                    return await self._receive(self._rumor(14, f"/{decision} {request}", [
                        ["e", target], ["taskify-bot-ui", "v1", "command-approval", target, decision, request],
                    ], sender=keys), sender=keys)

                await tap(request_id, parent, keys=worker)
                await tap(request_id, "f" * 64)
                await self._receive(self._rumor(14, "/approve session", [["e", parent]]))
                self.assertEqual(store.grants(), [])
                self.assertIn("one operation at a time", published[-1][0].content())

                await tap(request_id, parent)
                await asyncio.wait_for(resumed.wait(), 2)
                self.assertEqual(executed, [args])
                await tap(request_id, parent, decision="deny")
                self.assertIsNone(store.consume(actor, tool, args, actor))
                self.assertIn("No open request", published[-1][0].content())

                later = store.create(actor, tool, args=args, conversation=actor)
                result = await self.app._send_family_approval(self.owner, later)
                await self._receive(self._rumor(14, "/approve", [["e", result.message_id]]))
                self.assertEqual(store.consume(actor, tool, args, actor), later["id"])

    async def test_session_button_answers_native_request_when_hermes_offers_it(self):
        from tools import approval

        self.app.config = SimpleNamespace(extra={})
        self.app._sender_copies = set()
        session = "agent:main:nostr:dm:" + self.owner
        entry = SimpleNamespace(data={"request_id": "native-session"}, card_deny_only=True,
                                authority={"requester_id": self.owner, "approvers": []},
                                event=threading.Event(), result=None)
        publish = AsyncMock(return_value="accepted")
        with patch.dict(approval._gateway_queues, {session: [entry]}), \
             patch.object(adapter, "_publish_recipient_wrap", publish):
            result = await self.app.send_exec_approval(
                chat_id=self.owner, session_key=session, request_id="native-session",
                command="review this harmless test command", allow_permanent=False, allow_session=True,
            )
            self.assertTrue(result.success, result.error)
            self.assertIn(adapter.NATIVE_SESSION_HINT, publish.await_args.args[2].content())
            self.app._publish_multiple_recipients = AsyncMock(return_value=None)
            self.app._source_session_key = lambda _: session
            self.assertTrue(self.app._is_native_approval_command(self.owner, "/approve session"))
            await self._receive(self._rumor(14, "/approve session", [
                ["e", result.message_id],
                ["taskify-bot-ui", "v1", "command-approval", result.message_id, "session"],
            ]))
            self.assertEqual(entry.result, "session")
            self.assertTrue(entry.event.is_set())
            await asyncio.gather(*self.app._sender_copies)

    async def test_family_native_approval_goes_to_owner_for_one_execution(self):
        from tools import approval

        keys = ns.Keys.generate()
        actor = keys.public_key().to_hex()
        self.app._roles = Mock()
        self.app._roles.get.return_value = "family"
        self.app.config = SimpleNamespace(extra={})
        self.app._sender_copies = set()
        self.app._publish_multiple_recipients = AsyncMock(return_value=None)
        session = "agent:main:nostr:dm:" + actor
        entry = SimpleNamespace(data={"request_id": "family-native"}, card_deny_only=True,
                                authority={"requester_id": actor, "chat_type": "dm", "approvers": ["*"]},
                                event=threading.Event(), result=None)
        publish = AsyncMock(return_value="accepted")
        with patch.dict(approval._gateway_queues, {session: [entry]}), \
             patch.object(adapter, "_publish_recipient_wrap", publish), \
             patch.object(policy, "hook_registered", return_value=True), \
             patch.object(policy, "has_all_tools_allowance", return_value=True):
            result = await self.app.send_exec_approval(
                chat_id=actor, session_key=session, request_id="family-native",
                command="review this harmless Nextcloud test command",
            )
            self.assertTrue(result.success, result.error)
            self.assertEqual(publish.await_args.args[1], self.owner)
            content = publish.await_args.args[2].content()
            lines = [line for line in content.splitlines() if line]
            self.assertEqual(lines[1], "Reply `/approve` to run it once, or `/deny` to cancel.")
            self.assertTrue(lines[2].startswith("If you don't answer within "))
            self.assertIn("Requested in the family DM", content)
            self.assertNotIn(adapter.NATIVE_SESSION_HINT, content)
            link = [["e", result.message_id]]
            await self._receive(self._rumor(14, "/approve", link, sender=keys), sender=keys)
            await self._receive(self._rumor(14, "/approve session", link))
            self.assertIsNone(entry.result)
            await self._receive(self._rumor(14, "/approve", link))
            self.assertEqual(entry.result, "once")
            self.assertTrue(entry.event.is_set())
            await asyncio.gather(*self.app._sender_copies)

    async def test_all_tools_family_can_answer_a_clarification_without_gateway_controls(self):
        from approval import clarify_gateway
        from gateway.run_inbound import GatewayInboundMixin

        keys = ns.Keys.generate()
        actor = keys.public_key().to_hex()
        self.app._roles = Mock()
        self.app._roles.get.return_value = "family"
        self.app._publish_multiple_recipients = AsyncMock(return_value=None)
        self.app._source_session_key = lambda source: f"agent:main:nostr:dm:{source.user_id}"
        runner = GatewayInboundMixin()
        runner._prompt_admin_ids = lambda _: ()
        runner._delivery_adapter_for = lambda _: None
        self.app.gateway_runner = runner
        entry = clarify_gateway.register("test-nostr-family-clarify", f"agent:main:nostr:dm:{actor}",
                                         "Which list?", None, authority={"requester_id": actor})
        try:
            with patch.object(policy, "hook_registered", return_value=True), \
                 patch.object(policy, "has_all_tools_allowance", return_value=True):
                await self._receive(self._rumor(14, "/restart", sender=keys), sender=keys)
                self.assertIsNone(entry.response)
                await self._receive(self._rumor(14, "Groceries", sender=keys), sender=keys)
                self.assertEqual(entry.response, "Groceries")
                self.app.handle_message.assert_not_awaited()
                await self._receive(self._rumor(14, "restart gateway", sender=keys), sender=keys)
                self.assertFalse(self.app.handle_message.await_args.args[0].allow_gateway_control)
        finally:
            clarify_gateway.wait_for_response(entry.clarify_id, 0.1)

    async def test_all_tools_family_group_approval_is_sent_only_to_the_owner(self):
        from tools import approval

        self.app._groups = adapter._groups_mod.GroupState(self.app._my_hex)
        room = self.app._groups.classify(self.peer, [self.owner, self.app._my_hex])
        policy.set_group_access(self.owner, room, approved=True)
        self.app._roles = Mock()
        self.app._roles.get.return_value = "family"
        self.app.config = SimpleNamespace(extra={})
        self.app._sender_copies = set()
        self.app._publish_multiple_recipients = AsyncMock(return_value=None)
        session = f"agent:main:nostr:group:{room}:{self.peer}"
        entry = SimpleNamespace(data={"request_id": "family-group-native"}, card_deny_only=True,
                                authority={"requester_id": self.peer, "chat_type": "group", "approvers": ["*"]},
                                event=threading.Event(), result=None)
        publish = AsyncMock(return_value="accepted")
        with patch.dict(approval._gateway_queues, {session: [entry]}), \
             patch.object(adapter, "_publish_recipient_wrap", publish), \
             patch.object(policy, "hook_registered", return_value=True), \
             patch.object(policy, "has_all_tools_allowance", return_value=True):
            result = await self.app.send_exec_approval(
                chat_id=room, session_key=session, request_id="family-group-native",
                command="a" * 4000,
            )
            self.assertTrue(result.success, result.error)
            self.assertEqual(publish.await_args.args[1], self.owner)
            self.assertIn("a" * 4000, publish.await_args.args[2].content())
            self.assertEqual(self.app._resolve_native_card(self.owner, result.message_id, "approve"),
                             "Command approved once.")
            self.assertEqual(entry.result, "once")
            for destination in (self.peer, room):
                fallback = await self.app.send(destination, "Approval fallback", metadata={"is_approval_prompt": True})
                self.assertFalse(fallback.success)
            self.app._publish_multiple_recipients.assert_not_awaited()
            publish.assert_awaited_once()
            await asyncio.gather(*self.app._sender_copies)

    async def test_owner_binding_recovers_only_for_authenticated_gateway_identity_in_its_profile(self):
        from gateway.session_context import clear_session_vars, set_session_vars

        with patch.object(policy, "_profile_key", return_value="test-profile") as profile:
            release = policy.bind_profile_owner(self.owner)
            tokens = set_session_vars(platform="nostr", user_id=self.owner)
            try:
                self.assertIsNone(policy._module_level_pre_tool_call("read_file"))
                profile.return_value = "other-profile"
                self.assertEqual(policy._module_level_pre_tool_call("read_file")["action"], "block")
                profile.return_value = "test-profile"
                token = policy.set_actor(self.peer, owner=self.owner)
                try:
                    self.assertEqual(policy._module_level_pre_tool_call("read_file")["action"], "block")
                finally:
                    policy.reset_actor(token)
            finally:
                clear_session_vars(tokens)
                release()

    async def test_group_tools_use_the_bound_turn_actor_instead_of_inherited_owner_context(self):
        from gateway.session_context import clear_session_vars, set_session_vars

        release = policy.bind_profile_owner(self.owner)
        token = policy.set_actor(self.owner, owner=self.owner, conversation=self.owner)
        room = "c" * 64
        policy.set_group_access(self.owner, room, approved=True)
        event = SimpleNamespace(user_id=self.peer)
        tokens = set_session_vars(platform="nostr", chat_type="group", chat_id=room,
                                  user_id=self.owner, actor_id=self.peer, turn_event=event)
        try:
            with patch.object(policy, "restricted_role", return_value="family"), \
                 patch.object(policy, "_family_verdict") as verdict:
                policy._module_level_pre_tool_call("mcp_nextcloud_create_task", {})
                verdict.assert_called_once_with(self.peer, "mcp_nextcloud_create_task", {})
                self.assertEqual(policy.get_conversation(), room)
                event.user_id = ""
                self.assertEqual(policy._module_level_pre_tool_call("read_file")["action"], "block")
        finally:
            clear_session_vars(tokens)
            policy.reset_actor(token)
            release()

    def _rumor(self, kind, text, tags=(), *, sender=None, other_recipients=()):
        builder = ns.EventBuilder(ns.Kind(kind), text).tags([
            ns.Tag.parse(tag) for tag in [["p", self.app._my_hex], *(
                ["p", recipient] for recipient in other_recipients
            ), *tags]
        ])
        return adapter._unsigned(builder, (sender or self.owner_keys).public_key())

    async def _receive(self, rumor, *, sender=None):
        with patch.object(adapter._relay_pow_mod, "nip11_min_pow", return_value=0):
            wrap = await adapter._build_recipient_wrap(
                adapter._sdk_signer(sender or self.owner_keys), self.app._my_hex, rumor, self.app._fallback_relays,
            )
        await self.app._dispatch_wrap(wrap)

    async def test_group_attachment_passes_its_rumor_id(self):
        self.app._groups = adapter._groups_mod.GroupState(self.app._my_hex)
        room = self.app._groups.classify(self.owner, [self.peer, self.app._my_hex])
        policy.set_group_access(self.owner, room, approved=True)
        self.app._process_file_rumor = Mock(
            return_value=("[file: notes.pdf]", ["/tmp/fixture.pdf"], adapter.MessageType.DOCUMENT, ["application/pdf"]),
        )
        url = "https://files.example/blob"
        rumor = self._rumor(15, url, [["caption", "@Hermes read this"], ["filename", "notes.pdf"]],
                            other_recipients=[self.peer])
        await self._receive(rumor)
        _, received_url, rumor_id, is_owner = self.app._process_file_rumor.call_args.args
        self.assertEqual((received_url, rumor_id, is_owner), (url, rumor.id().to_hex(), True))
        event = self.app.handle_message.await_args.args[0]
        self.assertEqual(event.source.chat_type, "group")
        self.assertEqual(event.media_urls, ["/tmp/fixture.pdf"])
        self.assertNotIn(url, event.text)

    async def test_family_attachment_instruction_joins_all_files_in_rumor_order(self):
        keys = ns.Keys.generate()
        actor = keys.public_key().to_hex()
        self.app._roles = Mock()
        self.app._roles.get.return_value = "family"
        parent = self._rumor(14, "What should I compare?", sender=keys)
        reply = ["e", parent.id().to_hex(), "", "reply"]
        first = self._rumor(15, "https://files.example/one",
                            [adapter.ATTACHMENT_BATCH_TAG, ["filename", "one.png"], reply], sender=keys)
        last = self._rumor(15, "https://files.example/two",
                           [adapter.ATTACHMENT_BATCH_TAG, ["filename", "two.pdf"], reply], sender=keys)
        ids = [first.id().to_hex(), last.id().to_hex()]
        caption = self._rumor(14, "Compare these", [
            ["e", ids[-1]], adapter.ATTACHMENT_BATCH_TAG + ids,
        ], sender=keys)
        self.app._process_file_rumor = Mock(side_effect=[
            ("[Image: one.png]", ["/tmp/one"], adapter.MessageType.PHOTO, ["image/png"]),
            ("[File: two.pdf]", ["/tmp/two"], adapter.MessageType.DOCUMENT, ["application/pdf"]),
        ])
        with patch.object(policy, "hook_registered", return_value=True):
            await self._receive(parent, sender=keys)
            self.app.handle_message.reset_mock()
            await self._receive(caption, sender=keys)
            await self._receive(last, sender=keys)
            self.app.handle_message.assert_not_awaited()
            await self._receive(first, sender=keys)
            await self._receive(last, sender=keys)
        self.app.handle_message.assert_awaited_once()
        event = self.app.handle_message.await_args.args[0]
        self.assertEqual(event.user_id, actor)
        self.assertEqual(event.message_id, caption.id().to_hex())
        self.assertEqual(event.media_urls, ["/tmp/one", "/tmp/two"])
        self.assertEqual(event.media_types, ["image/png", "application/pdf"])
        self.assertEqual(event.media_filenames, ["one.png", "two.pdf"])
        self.assertTrue(event.text.startswith("Compare these"))
        self.assertEqual(event.reply_to_message_id, parent.id().to_hex())
        self.assertEqual(event.reply_to_text, "What should I compare?")
        self.assertEqual([call.args[-1] for call in self.app._process_file_rumor.call_args_list], [False, False])

    async def test_legacy_linked_file_is_delivered_once_with_its_instruction(self):
        url = "https://files.example/blob"
        rumor = self._rumor(15, url, [["filename", "notes.pdf"]])
        rid = rumor.id().to_hex()
        instruction = self._rumor(14, "Summarize this", [["e", rid]])
        self.app._process_file_rumor = Mock(
            return_value=("[File: notes.pdf]", ["/tmp/fixture.pdf"], adapter.MessageType.DOCUMENT, ["application/pdf"]),
        )
        await self._receive(rumor)
        self.app.handle_message.assert_not_awaited()
        await self._receive(instruction)
        await self.app._finish_pending_file((self.owner, rid))
        self.app.handle_message.assert_awaited_once()
        event = self.app.handle_message.await_args.args[0]
        self.assertIn("Summarize this", event.text)
        self.assertEqual(event.media_urls, ["/tmp/fixture.pdf"])

    async def test_legacy_instruction_can_arrive_before_its_file(self):
        rumor = self._rumor(15, "https://files.example/blob")
        rid = rumor.id().to_hex()
        self.app._process_file_rumor = Mock(
            return_value=("[File]", ["/tmp/fixture"], adapter.MessageType.DOCUMENT, ["application/pdf"]),
        )
        await self._receive(self._rumor(14, "Summarize this", [["e", rid]]))
        self.app.handle_message.assert_not_awaited()
        await self._receive(rumor)
        self.assertNotIn((self.owner, rid), self.app._pending_files)
        self.app.handle_message.assert_awaited_once()

    async def test_standalone_file_falls_back_to_its_own_turn(self):
        handled = asyncio.Event()
        self.app.handle_message.side_effect = lambda _: handled.set()
        self.app._process_file_rumor = Mock(
            return_value=("[File]", ["/tmp/fixture"], adapter.MessageType.DOCUMENT, ["application/pdf"]),
        )
        with patch.object(adapter, "LEGACY_ATTACHMENT_WAIT", 0):
            await self._receive(self._rumor(15, "https://files.example/blob"))
            self.app.handle_message.assert_not_awaited()
            pump = asyncio.create_task(self.app._pump())
            try:
                await asyncio.wait_for(handled.wait(), 2)
            finally:
                pump.cancel()
                await asyncio.gather(pump, return_exceptions=True)
        self.app.handle_message.assert_awaited_once()

    async def test_attachment_caption_stays_text_even_when_it_starts_with_a_slash(self):
        rumor = self._rumor(15, "https://files.example/blob", [adapter.ATTACHMENT_BATCH_TAG])
        rid = rumor.id().to_hex()
        caption = self._rumor(14, "/status", [["e", rid], adapter.ATTACHMENT_BATCH_TAG + [rid]])
        self.app._process_file_rumor = Mock(
            return_value=("[File]", ["/tmp/fixture"], adapter.MessageType.DOCUMENT, ["application/pdf"]),
        )
        await self._receive(rumor)
        await self._receive(caption)
        self.app.handle_message.assert_awaited_once()
        event = self.app.handle_message.await_args.args[0]
        self.assertFalse(event.is_command())
        self.assertFalse(event.allow_gateway_control)
        self.assertEqual(event.media_urls, ["/tmp/fixture"])

    async def test_reply_and_reaction_resolve_outbound_message_in_same_chat(self):
        self.app._publish_multiple_recipients = AsyncMock(return_value=None)
        outgoing = await self.app.send(self.owner, "The second option uses a different time.")
        self.assertTrue(outgoing.success)
        parent = outgoing.message_id
        await self._receive(self._rumor(14, "Let's use that one", [["e", parent]]))
        reply = self.app.handle_message.await_args.args[0]
        self.assertEqual(reply.reply_to_message_id, parent)
        self.assertEqual(reply.reply_to_text, "The second option uses a different time.")
        self.assertEqual(reply.reply_to_author_id, self.app._my_hex)
        self.assertTrue(reply.reply_to_is_own_message)
        reaction = self._rumor(7, "+", [["e", "a" * 64], ["e", parent]])
        await self._receive(reaction)
        reacted = self.app.handle_message.await_args.args[0]
        self.assertIn("👍", reacted.text)
        self.assertEqual(reacted.reply_to_message_id, parent)
        self.assertEqual(reacted.reply_to_text, reply.reply_to_text)
        self.assertFalse(reacted.allow_gateway_control)
        self.assertEqual((await self.app._reply_context(self.peer, parent))["reply_to_text"], "[Original message unavailable]")

    async def test_group_reply_and_reaction_keep_bot_context_after_restart(self):
        self.app._groups = adapter._groups_mod.GroupState(self.app._my_hex)
        self.app._publish_multiple_recipients = AsyncMock(return_value=None)
        recipients = [self.peer]
        history_path = self.app._delivery_queue.path.with_name("history.sqlite3")
        secret = bytes.fromhex(self.bot.secret_key().to_hex())
        self.app._reply_history = adapter._reply_history.ReplyHistory(history_path, secret)
        await self._receive(self._rumor(14, "Group discussion", other_recipients=recipients))
        room_id, = self.app._groups.rooms
        policy.set_group_access(self.owner, room_id, approved=True)
        outgoing = await self.app.send_group(room_id, "I would choose option two.")
        self.assertTrue(outgoing.success)
        self.app._recent_messages.clear()
        self.app._groups = adapter._groups_mod.GroupState(self.app._my_hex)
        self.app._reply_history = adapter._reply_history.ReplyHistory(history_path, secret)

        parent = [["e", outgoing.message_id]]
        reply = self._rumor(14, "Let's do that", parent, other_recipients=recipients)
        reaction = self._rumor(7, "+", parent, other_recipients=recipients)
        # Force timeout on references missing from the freshly started in-memory cache.
        with patch.object(adapter, "LEGACY_ATTACHMENT_WAIT", 0):
            await self._receive(reply)
            await self._receive(reaction)
            finished = asyncio.Event()
            self.app.handle_message.side_effect = lambda _: (
                finished.set() if self.app.handle_message.await_count == 2 else None
            )
            pump = asyncio.create_task(self.app._pump())
            try:
                await asyncio.wait_for(finished.wait(), 2)
            finally:
                pump.cancel()
                await asyncio.gather(pump, return_exceptions=True)
        self.assertEqual([call.args[0].reply_to_text for call in self.app.handle_message.await_args_list],
                         ["I would choose option two."] * 2)
        self.assertEqual((await self.app._reply_context(self.owner, outgoing.message_id))["reply_to_text"],
                         "[Original message unavailable]")

    async def test_dm_menu_and_command_gate_use_family_role_and_gateway_allowlist(self):
        keys = ns.Keys.generate()
        sender = keys.public_key().to_hex()
        self.app._roles = Mock()
        self.app._roles.get.return_value = "family"
        self.app.extra = {"allow_admin_from": [self.owner], "user_allowed_commands": ["resume", "usage"]}
        self.app._publish_multiple_recipients = AsyncMock(return_value=None)
        with patch.object(policy, "hook_registered", return_value=True):
            await self._receive(self._rumor(14, "/commands", sender=keys), sender=keys)
            reply = self.app._publish_multiple_recipients.await_args.args[0]
            self.assertIn("/resume", reply.content())
            self.assertNotIn("/sessions", reply.content())
            self.assertIn("/usage", reply.content())
            for command in ("/new", "/stop", "/title", "/model", "/restart"):
                self.assertNotIn(command, reply.content())
            # The readable role menu is addressed to the requester only.
            p_tags = [tag[1] for tag in adapter._tag_vectors(reply) if tag[0] == "p"]
            self.assertEqual(p_tags, [sender])

            for command in ("/new", "/usage reset", "/model example --global", "/restart", "/resume --all",
                            "/resume 20261109_013330_790ece03"):
                await self._receive(self._rumor(14, command, sender=keys), sender=keys)
            self.app.handle_message.assert_not_awaited()

            self.app._taskify_menus.remember(sender, "sessions", "a" * 64, {"20261109_013330_790ece03"})
            tagged_rumor = self._rumor(14, "/resume 20261109_013330_790ece03", [["e", "a" * 64]], sender=keys)
            await self._receive(tagged_rumor, sender=keys)
            self.assertEqual(self.app.handle_message.await_args.args[0].get_command(), "resume")

            self.app._roles.get.return_value = "friend"
            await self._receive(self._rumor(14, "/help", sender=keys), sender=keys)
            reply = self.app._publish_multiple_recipients.await_args.args[0]
            self.assertIn("friend", reply.content())
            self.assertIn("/whoami", reply.content())
            self.assertNotIn("/sessions", reply.content())
            self.app.handle_message.assert_awaited_once()

    async def test_family_session_controls_match_menu_receipt_and_dispatch(self):
        keys = ns.Keys.generate()
        self.app._roles = Mock()
        self.app._roles.get.return_value = "family"
        self.app._publish_multiple_recipients = AsyncMock(return_value=None)
        with patch.object(policy, "hook_registered", return_value=True):
            await self._receive(self._rumor(14, "/commands", sender=keys), sender=keys)
            menu = self.app._publish_multiple_recipients.await_args.args[0].content()
            await self._receive(self._rumor(14, "/command_permissions", sender=keys), sender=keys)
            receipt = self.app._publish_multiple_recipients.await_args.args[0]
            for name in ("new", "stop"):
                self.assertIn(f"/{name} ", menu)
                self.assertIn(["command", name], adapter._tag_vectors(receipt))
            await self._receive(self._rumor(14, "  ", sender=keys), sender=keys)
            for invocation in ("/new", "/new Weekend", "/reset", "/stop"):
                await self._receive(self._rumor(14, invocation, sender=keys), sender=keys)
                self.assertEqual(self.app.handle_message.await_args.args[0].text, invocation)
            self.assertEqual(self.app.handle_message.await_count, 4)

    async def test_permission_request_is_bound_to_admitted_role_and_request(self):
        keys = ns.Keys.generate()
        sender = keys.public_key().to_hex()
        self.app._roles = Mock()
        self.app._roles.get.return_value = "family"
        self.app.extra = {"allow_admin_from": [self.owner], "user_allowed_commands": ["resume", "usage"]}
        self.app._publish_multiple_recipients = AsyncMock(return_value=None)
        with patch.object(policy, "hook_registered", return_value=True):
            request = self._rumor(14, "/command_permissions", sender=keys)
            await self._receive(request, sender=keys)
        event = self.app._publish_multiple_recipients.await_args.args[0]
        tags = adapter._tag_vectors(event)
        self.assertEqual([tag[1] for tag in tags if tag[0] == "p"], [sender])
        self.assertIn(["e", request.id().to_hex()], tags)
        self.assertIn(["taskify-bot-command-permissions", "v1", "response"], tags)
        self.assertIn(["role", "family"], tags)
        permitted = [tag[1] for tag in tags if tag[0] == "command"]
        self.assertEqual(permitted, ["whoami", "commands", "command_permissions",
                                     "resume", "usage"])
        self.assertEqual(permitted.count("resume"), 1)
        self.assertNotIn("role", permitted)

    async def test_group_reaction_dispatches_only_for_bot_target(self):
        self.app._groups = adapter._groups_mod.GroupState(self.app._my_hex)
        self.app._publish_multiple_recipients = AsyncMock(return_value=None)
        recipients = [self.peer]
        earlier = self._rumor(14, "A group member's message", other_recipients=recipients)
        await self._receive(earlier)
        await self._receive(self._rumor(7, "Hermes", [["e", earlier.id().to_hex()]], other_recipients=recipients))
        self.app.handle_message.assert_not_awaited()

        room_id, = self.app._groups.rooms
        policy.set_group_access(self.owner, room_id, approved=True)
        outgoing = await self.app.send_group(room_id, "Hermes's answer")
        await self._receive(self._rumor(7, "🔥", [["e", outgoing.message_id]], other_recipients=recipients))
        event = self.app.handle_message.await_args.args[0]
        self.assertEqual(event.source.chat_id, room_id)
        self.assertEqual(event.reply_to_text, "Hermes's answer")

    async def test_friend_gets_quoted_text_without_using_gateway_or_fetching_files(self):
        keys = ns.Keys.generate()
        actor = keys.public_key().to_hex()
        self.app._roles = Mock()
        self.app._roles.get.return_value = "friend"
        self.app._process_file_rumor = Mock()
        self.app._publish_multiple_recipients = AsyncMock(return_value=None)
        document = self._rumor(15, "https://files.example/blob", [["filename", "draft.txt"]], sender=keys)
        parent = document.id().to_hex()
        instruction = self._rumor(14, "What is this?", [["e", parent]], sender=keys)
        with patch.object(policy, "hook_registered", return_value=True), \
             patch.object(policy, "run_friend_turn", return_value="Try forwarding the text.") as friend:
            await self._receive(document, sender=keys)
            await self._receive(instruction, sender=keys)
        self.app.handle_message.assert_not_awaited()
        self.app._process_file_rumor.assert_not_called()
        prompt, sender = friend.call_args.args
        self.assertEqual(sender, actor)
        self.assertIn("[File: draft.txt]", prompt)
        self.assertIn("File contents are unavailable in this chat", prompt)
        self.assertIn("What is this?", prompt)

    def test_friend_agent_uses_fresh_nonpersistent_web_only_turns_and_closes(self):
        class FriendAgent:
            instances = []

            def __init__(self, **options):
                self.options = options
                self.instances.append(self)

            def chat(self, text):
                self.ephemeral = self._persist_disabled
                return text

            def close(self):
                self.closed = True

        with patch.dict(sys.modules, {"run_agent": SimpleNamespace(AIAgent=FriendAgent)}):
            self.assertEqual(policy.run_friend_turn("first", self.peer), "first")
            self.assertEqual(policy.run_friend_turn("second", self.peer), "second")
        first, second = FriendAgent.instances
        self.assertNotEqual(first.options["session_id"], second.options["session_id"])
        for agent in FriendAgent.instances:
            self.assertTrue(agent.ephemeral)
            self.assertTrue(agent.closed)
            self.assertTrue(agent.options["skip_context_files"])
            self.assertTrue(agent.options["skip_memory"])
            self.assertEqual(agent.options["enabled_toolsets"], ["web"])

    async def test_completed_turn_removes_only_plugin_staged_attachments(self):
        with tempfile.TemporaryDirectory() as directory:
            self.app._media_dir = Path(directory)
            staged = self.app._media_dir / "nostr-k15-note.wav"
            unrelated = self.app._media_dir / "other.wav"
            staged.write_bytes(b"test")
            unrelated.write_bytes(b"other")
            with patch.object(adapter.BasePlatformAdapter, "on_processing_complete", AsyncMock(), create=True):
                await self.app.on_processing_complete(
                    SimpleNamespace(media_urls=[str(staged), str(unrelated)]), "success",
                )
            self.assertFalse(staged.exists())
            self.assertTrue(unrelated.exists())

    async def test_discovery_uses_signed_approved_routes_and_configured_fallback(self):
        keys = ns.Keys.generate()
        recipient = keys.public_key().to_hex()
        builder = ns.EventBuilder(ns.Kind(10050), "").tags([
            ns.Tag.parse(["relay", "wss://unknown.example"]),
            ns.Tag.parse(["relay", "wss://approved.example/inbox"]),
        ])
        event = builder.finalize(keys) if hasattr(builder, "finalize") else builder.sign_with_keys(keys)
        self.app._peer_relays = ["wss://approved.example/inbox"]
        self.app._relays_client = SimpleNamespace()
        self.app._inbox_relay_cache, self.app._inbox_cache_ts = {}, {}
        with patch.object(adapter, "_fetch_events", AsyncMock(return_value=[event])):
            relays = await adapter.NostrDmAdapter._target_relays(self.app, recipient)
        self.assertEqual(relays, ["wss://approved.example/inbox", "wss://relay.example"])

    async def test_payload_delivery_requires_ack_and_closes_relay_client(self):
        signer = self.app._signer
        wrap = SimpleNamespace(id=lambda: SimpleNamespace(to_hex=lambda: "wrap-id"))
        with patch.object(adapter, "_build_recipient_wrap", AsyncMock(return_value=wrap)), \
             patch.object(adapter, "_relay_client") as factory:
            client = factory.return_value
            client.add_relay, client.connect, client.shutdown = AsyncMock(), AsyncMock(), AsyncMock()
            client.send_event = AsyncMock(side_effect=[
                SimpleNamespace(success=[]), SimpleNamespace(success=["relay"]),
            ])
            with self.assertRaisesRegex(OSError, "No relay accepted"):
                await adapter._publish_recipient_wrap(signer, self.peer, object(), self.app._fallback_relays)
            self.assertEqual(
                await adapter._publish_recipient_wrap(signer, self.peer, object(), self.app._fallback_relays),
                "wrap-id",
            )
            self.assertEqual(client.shutdown.await_count, 2)

    async def test_partial_group_delivery_is_reported_and_uses_per_recipient_routes(self):
        self.app._target_relays = AsyncMock(side_effect=[["wss://owner.example"], ["wss://peer.example"]])
        publish = AsyncMock(side_effect=["wrap-one", OSError("rejected")])
        with patch.object(adapter, "_send_wrap", publish), patch.object(adapter._relay_pow_mod, "nip11_min_pow", return_value=0):
            rumor = adapter._unsigned(adapter._private_msg_rumor(self.bot.public_key(), "test"), self.bot.public_key())
            status = await self.app._publish_multiple_recipients(rumor, [self.owner, self.peer])
            await asyncio.gather(*self.app._sender_copies)
        self.assertIn("1 of 2", status)
        self.assertCountEqual([call.args[-1] for call in publish.await_args_list],
                              [["wss://owner.example"], ["wss://peer.example"]])
        self.app._publish_sender_copy.assert_awaited_once()

    async def test_group_delivery_does_not_wait_for_the_first_relay_or_sender_copy(self):
        slow_ack = asyncio.Event()
        fast_delivery = asyncio.Event()
        copy_started = asyncio.Event()
        copy_continue = asyncio.Event()

        async def publish(_signer, _wrap, relays):
            if relays == ["wss://slow.example"]:
                await slow_ack.wait()
            else:
                fast_delivery.set()
            return "acknowledged"

        async def sender_copy(_rumor):
            copy_started.set()
            await copy_continue.wait()

        self.app._publish_sender_copy = AsyncMock(side_effect=sender_copy)
        routes = {self.owner: ["wss://slow.example"], self.peer: ["wss://fast.example"]}
        rumor = adapter._unsigned(adapter._private_msg_rumor(self.bot.public_key(), "test"), self.bot.public_key())
        with patch.object(adapter, "_send_wrap", publish), patch.object(adapter._relay_pow_mod, "nip11_min_pow", return_value=0):
            delivery = asyncio.create_task(self.app._publish_multiple_recipients(rumor, [self.owner, self.peer], routes))
            try:
                await asyncio.wait_for(fast_delivery.wait(), timeout=2)
                self.assertFalse(delivery.done())
                slow_ack.set()
                self.assertIsNone(await asyncio.wait_for(asyncio.shield(delivery), timeout=2))
                await asyncio.wait_for(copy_started.wait(), timeout=2)
            finally:
                slow_ack.set()
                copy_continue.set()
                await delivery
                await asyncio.gather(*self.app._sender_copies)

    async def test_confirmed_send_retains_its_sender_copy_across_restart(self):
        held_copy = asyncio.Event()

        async def sender_copy(_rumor_id):
            await held_copy.wait()

        self.app._publish_sender_copy = AsyncMock(side_effect=sender_copy)
        rumor = adapter._unsigned(adapter._private_msg_rumor(self.bot.public_key(), "durable sender copy"),
                                  self.bot.public_key())
        rumor_id = rumor.id().to_hex()
        publish = AsyncMock(return_value="accepted")
        with patch.object(adapter, "_send_wrap", publish), \
             patch.object(adapter._relay_pow_mod, "nip11_min_pow", return_value=0):
            try:
                self.assertIsNone(await self.app._publish_multiple_recipients(rumor, [self.peer]))
                reopened = adapter._delivery_queue.DeliveryQueue(self.app._delivery_queue.path)
                self.assertEqual(reopened.ready(), [(rumor_id, self.app._my_hex)])
            finally:
                tasks = list(self.app._sender_copies)
                for task in tasks:
                    task.cancel()
                await asyncio.gather(*tasks, return_exceptions=True)

            self.app._delivery_queue = reopened
            await adapter.NostrDmAdapter._publish_sender_copy(self.app, rumor_id)
            self.assertTrue(reopened.acknowledged((rumor_id, self.app._my_hex)))
            self.assertEqual(publish.await_args.args[2], self.app._fallback_relays)

    async def test_group_send_reports_partial_delivery(self):
        backlog = adapter._groups_mod.Backlog()
        self.app._groups = SimpleNamespace(
            rooms={"room": {"members": [self.app._my_hex, self.owner, self.peer], "backlog": backlog}},
        )
        policy.set_group_access(self.owner, "room", approved=True)
        publish = AsyncMock(side_effect=["acknowledged", OSError("rejected")])
        with patch.object(adapter, "_send_wrap", publish), patch.object(adapter._relay_pow_mod, "nip11_min_pow", return_value=0):
            result = await self.app.send_group("room", "group message")
        self.assertFalse(result.success)
        self.assertIn("1 of 2", result.error)
        self.assertEqual(len(backlog), 0)

    async def test_file_send_reports_recipient_rejection(self):
        self.app._upload_blossom = AsyncMock(return_value="https://blossom.solife.me/test")
        publish = AsyncMock(side_effect=OSError("rejected"))
        file = self.app._export_directory(self.peer) / "notes.pdf"
        file.write_bytes(b"fixture")
        with patch.object(adapter, "_send_wrap", publish), patch.object(adapter._relay_pow_mod, "nip11_min_pow", return_value=0):
            result = await self.app._send_file_msg(self.peer, str(file), None, None, False)
        self.assertFalse(result.success)
        self.assertIn("1 of 1", result.error)
        self.app._publish_sender_copy.assert_not_awaited()

    async def test_file_delivery_uses_the_current_chats_export_folder(self):
        self.app._upload_blossom = AsyncMock(return_value="https://blossom.solife.me/test")
        self.app._publish_multiple_recipients = AsyncMock(return_value=None)
        current = self.app._export_directory(self.peer)
        other = self.app._export_directory(self.owner) / "report.pdf"
        other.write_bytes(b"fixture for a different chat")
        symlink = current / "symlink.pdf"
        hardlink = current / "hardlink.pdf"
        symlink.symlink_to(other)
        os.link(other, hardlink)
        for source in (other, symlink, hardlink, current / "missing.pdf"):
            with self.subTest(source=source.name):
                result = await self.app.send_document(self.peer, str(source))
                self.assertFalse(result.success)
        self.app._upload_blossom.assert_not_awaited()
        prepared = current / "report.pdf"
        prepared.write_bytes(b"prepared fixture")
        self.assertTrue((await self.app.send_document(self.peer, str(prepared))).success)
        self.app._upload_blossom.assert_awaited_once()

    async def test_gateway_generated_voice_replies_keep_working(self):
        self.app._upload_blossom = AsyncMock(return_value="https://blossom.solife.me/test")
        self.app._publish_multiple_recipients = AsyncMock(return_value=None)
        self.app._record_expiring_blob = Mock()
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            voice = root / "hermes_voice" / "tts_reply_123456789abc.part01.mp3"
            voice.parent.mkdir()
            voice.write_bytes(b"voice fixture")
            with patch.object(adapter.tempfile, "gettempdir", return_value=str(root)):
                model_send = await self.app.send_voice(self.peer, str(voice), metadata={"_nostr_model_media": True})
                self.assertFalse(model_send.success)
                self.assertTrue((await self.app.send_voice(self.peer, str(voice))).success)
        self.app._upload_blossom.assert_awaited_once()
        self.app._record_expiring_blob.assert_called_once()

    async def test_redundant_relay_copies_skip_the_inbound_database(self):
        rumor = self._rumor(14, "Hello again, Hermes.")
        with patch.object(adapter._relay_pow_mod, "nip11_min_pow", return_value=0):
            wrap = await adapter._build_recipient_wrap(
                adapter._sdk_signer(self.owner_keys), self.app._my_hex, rumor, self.app._fallback_relays,
            )
        with patch.object(self.app._delivery_queue, "claim_inbound", wraps=self.app._delivery_queue.claim_inbound) as claim:
            await self.app._dispatch_wrap(wrap)
            await self.app._dispatch_wrap(wrap)
            claim.assert_called_once()
        self.app.handle_message.assert_awaited_once()

    async def test_restart_does_not_dispatch_an_already_admitted_rumor(self):
        incoming = self._rumor(14, "Hello, Hermes.")
        await self._receive(incoming)
        path = self.app._delivery_queue.path
        self.app._delivery_queue = adapter._delivery_queue.DeliveryQueue(path)
        self.app._recent_messages.clear()
        await self._receive(incoming)
        self.app.handle_message.assert_awaited_once()

    async def test_group_tools_are_opt_in_for_the_exact_room_membership(self):
        keys = ns.Keys.generate()
        actor = keys.public_key().to_hex()
        self.app._groups = adapter._groups_mod.GroupState(self.app._my_hex)
        self.app._roles = Mock()
        self.app._roles.get.return_value = "family"
        self.app._publish_multiple_recipients = AsyncMock(return_value=None)
        owner_members = [self.owner]
        with patch.object(policy, "hook_registered", return_value=True), \
             patch.object(policy, "run_friend_turn", return_value="Public answer") as public:
            await self._receive(self._rumor(14, "@Hermes /room allow", sender=keys,
                                            other_recipients=owner_members), sender=keys)
            room, = self.app._groups.rooms
            self.assertFalse(self.app._group_is_approved(room))
            await self._receive(self._rumor(14, "@Hermes what's the weather?", sender=keys,
                                            other_recipients=owner_members), sender=keys)
            public.assert_called_once()
            self.app.handle_message.assert_not_awaited()
            self.assertFalse((await self.app.send(room, "private tool result")).success)

            await self._receive(self._rumor(14, "@Hermes /room allow", other_recipients=[actor]))
            self.assertTrue(self.app._group_is_approved(room))
            await self._receive(self._rumor(14, "@Hermes add a grocery task", sender=keys,
                                            other_recipients=owner_members), sender=keys)
            event = self.app.handle_message.await_args.args[0]
            self.assertEqual(event.source.chat_id, room)
            self.assertIn(str(self.app._export_directory(room)), event.channel_prompt)

            await self._receive(self._rumor(14, "@Hermes add a grocery task", sender=keys,
                                            other_recipients=[self.owner, self.peer]), sender=keys)
            self.app.handle_message.assert_awaited_once()
            self.assertEqual(public.call_count, 2)

            await self._receive(self._rumor(14, "@Hermes /room deny", other_recipients=[actor]))
            self.assertFalse(self.app._group_is_approved(room))


class CommandCatalogPublishTests(unittest.IsolatedAsyncioTestCase):
    class _Relay:
        def __init__(self, url):
            self.url = url

        def status(self):
            return ns.RelayStatus.CONNECTED

    class _Client:
        def __init__(self, results):
            self.results = list(results)
            self.waited = None
            self.sent = []

        async def add_relay(self, relay):
            return None

        async def connect(self):
            return None

        async def wait_for_connection(self, timeout):
            self.waited = timeout

        async def send_event_to(self, relays, event):
            self.sent.append(str(relays[0]))
            result = self.results.pop(0)
            if isinstance(result, Exception):
                raise result
            return result

        async def shutdown(self):
            pass

    async def test_catalog_waits_then_checks_each_relay_and_logs_actual_failure(self):
        successful = SimpleNamespace(id="event", success=["wss://relay.damus.io"], failed={})
        rejected = SimpleNamespace(id="event", success=[], failed={"wss://nos.lol": "rate-limited"})
        client = self._Client([successful, rejected])
        owner = ns.Keys.generate()
        family = ns.Keys.generate()
        app = object.__new__(adapter.NostrDmAdapter)
        app._keys = ns.Keys.generate()
        app._my_hex = app._keys.public_key().to_hex()
        app._signer = adapter._sdk_signer(app._keys)
        app._command_catalog_created_at = 0
        app._configured_owner = owner.public_key().to_hex()
        app._roles = Mock()
        app._roles.all_non_owner.return_value = {family.public_key().to_hex(): "family"}
        app._roles.get.return_value = "family"
        app._gateway_command_allowed = Mock(side_effect=lambda peer, name: name != "resume")
        client.send_event_to = AsyncMock(wraps=client.send_event_to)
        app._target_relays = AsyncMock(return_value=["wss://relay.damus.io", "wss://nos.lol"])
        with patch.object(adapter._taskify, "DISCOVERY_RELAYS", ()), \
             patch.object(policy, "hook_registered", return_value=True), \
             patch.object(adapter, "_relay_client", return_value=client), \
             patch.object(adapter._relay_pow_mod, "nip11_min_pow", return_value=0), \
             patch.object(adapter.NostrDmAdapter, "_wait_for_command_relays") as wait, \
             self.assertLogs(adapter.log, level="INFO") as logs:
            # Two relays are added even when _target_relays returns their base route.
            app._target_relays = AsyncMock(return_value=["wss://relay.damus.io", "wss://nos.lol"])
            await app._publish_taskify_commands()
        wait.assert_awaited_once_with(client, ["wss://relay.damus.io", "wss://nos.lol"])
        self.assertEqual(client.sent, ["wss://relay.damus.io", "wss://nos.lol"])
        self.assertTrue(any("published to 1 of 2 relays" in line for line in logs.output), logs.output)
        event = client.send_event_to.await_args.args[1]
        tags = adapter._tag_vectors(event)
        ciphertexts = next(tag[2:] for tag in tags if tag[:2] == ["taskify-bot-command-grants", "v1"])
        self.assertEqual(len(ciphertexts), 2)
        self.assertNotIn(family.public_key().to_hex(), event.as_json())
        names = [tag[1] for tag in tags if tag[0] == "command"]
        for recipient, role in ((owner, "owner"), (family, "family")):
            grants = []
            for ciphertext in ciphertexts:
                try:
                    grants.append(json.loads(ns.nip44_decrypt(
                        recipient.secret_key(), app._keys.public_key(), ciphertext,
                    )))
                except Exception:
                    continue  # The other role's ciphertext cannot be opened.
            self.assertEqual(len(grants), 1)
            self.assertEqual(grants[0]["role"], role)
            allowed = {name for name, bit in zip(names, grants[0]["mask"]) if bit == "1"}
            self.assertIn("whoami", allowed)
            self.assertEqual("role" in allowed, role == "owner")
            self.assertNotIn("sessions", allowed)

    async def test_catalog_no_acknowledgement_is_a_warning_and_connection_failure_is_recoverable(self):
        client = self._Client([
            SimpleNamespace(id="event", success=[], failed={"wss://relay.damus.io": "timeout"}),
            SimpleNamespace(id="event", success=[], failed={"wss://nos.lol": "offline"}),
        ])
        app = object.__new__(adapter.NostrDmAdapter)
        app._my_hex = "b" * 64
        app._keys = ns.Keys.generate()
        app._signer = adapter._sdk_signer(app._keys)
        app._command_catalog_created_at = 0
        app._configured_owner = ""
        app._roles = None
        app._target_relays = AsyncMock(return_value=["wss://relay.damus.io", "wss://nos.lol"])
        with patch.object(adapter._taskify, "DISCOVERY_RELAYS", ()), \
             patch.object(adapter, "_relay_client", return_value=client), \
             patch.object(adapter._relay_pow_mod, "nip11_min_pow", return_value=0), \
             patch.object(adapter.NostrDmAdapter, "_wait_for_command_relays", new=AsyncMock()), \
             self.assertLogs(adapter.log, level="WARNING") as logs:
            await app._publish_taskify_commands()
        output = "\n".join(logs.output)
        self.assertIn("no relay accepted the Taskify command list", output)
        self.assertIn("timeout", output)
        self.assertIn("offline", output)


class StandaloneDeliveryTests(unittest.TestCase):
    def test_cron_reports_rejected_delivery_as_error(self):
        keys = ns.Keys.generate()
        recipient = ns.Keys.generate().public_key().to_hex()
        with tempfile.TemporaryDirectory() as directory, \
             patch.dict(os.environ, {"NOSTR_DM_NSEC": keys.secret_key().to_hex(), "HERMES_HOME": directory}), \
             patch.object(adapter._relay_pow_mod, "nip11_min_pow", return_value=0), \
             patch.object(adapter, "_send_wrap", AsyncMock(side_effect=OSError("rejected"))):
            result = adapter._standalone_send(chat_id=recipient, message="scheduled test")
        self.assertIn("queued", result["error"])
        self.assertNotIn("success", result)
