"""Kind-10050 publication for the bot's configured NIP-17 inbox relays."""

import asyncio
import importlib.util
import time
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch

SPEC = importlib.util.spec_from_file_location(
    "nostr_dm_adapter_inbox_relays", Path(__file__).resolve().parents[1] / "adapter.py"
)
adapter = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(adapter)
ns = adapter.ns


class InboxRelayPublishTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.keys = ns.Keys.generate()
        self.app = object.__new__(adapter.NostrDmAdapter)
        self.app._keys = self.keys
        self.app._my_hex = self.keys.public_key().to_hex()
        self.app._signer = adapter._sdk_signer(self.keys)
        self.app._fallback_relays = [
            "wss://push.solife.me",
            "wss://relay.solife.me",
            "wss://nos.lol",
            "wss://relay.solife.me",
        ]
        self.client = SimpleNamespace(
            add_relay=AsyncMock(),
            connect=AsyncMock(),
            shutdown=AsyncMock(),
        )
        self.published = None
        patches = [
            patch.object(adapter, "_relay_client", return_value=self.client),
            patch.object(adapter.NostrDmAdapter, "_wait_for_command_relays", AsyncMock()),
            patch.object(adapter._relay_pow_mod, "nip11_min_pow", return_value=10),
        ]

        async def send(_client, event, relays):
            self.published = (event, relays)
            return relays[:2], {relays[2]: "offline"}

        patches.append(patch.object(
            adapter.NostrDmAdapter, "_send_command_event", AsyncMock(side_effect=send),
        ))
        for scoped in patches:
            scoped.start()
            self.addCleanup(scoped.stop)

    async def test_publishes_complete_validated_pow_and_relay_tags(self):
        with self.assertLogs(adapter.log, level="INFO") as logs:
            await self.app._publish_inbox_relays()

        event, relays = self.published
        self.assertEqual(relays, self.app._fallback_relays[:3])
        self.assertEqual(event.kind().as_u16(), 10050)
        self.assertEqual(event.author().to_hex(), self.app._my_hex)
        self.assertTrue(event.verify())
        tags = adapter._tag_vectors(event)
        self.assertEqual([tag for tag in tags if tag[0] == "relay"], [
            ["relay", "wss://push.solife.me"],
            ["relay", "wss://relay.solife.me"],
            ["relay", "wss://nos.lol"],
        ])
        nonce, = [tag for tag in tags if tag[0] == "nonce"]
        self.assertEqual(nonce[2], "10")
        self.assertGreaterEqual(adapter._relay_pow_mod.lead_zero_bits(event.id().to_hex()), 10)
        self.assertTrue(any("published to 2 of 3 relays" in line for line in logs.output))
        self.client.shutdown.assert_awaited_once()

    async def test_mining_failure_is_logged_without_escaping_the_boot_task(self):
        with patch.object(
            adapter._relay_pow_mod,
            "mine_nonce",
            side_effect=RuntimeError("NIP-13 mining budget exhausted"),
        ):
            with self.assertLogs(adapter.log, level="WARNING") as logs:
                await self.app._publish_inbox_relays()
        self.assertIsNone(self.published)
        self.assertIn("could not publish the inbox relay list", "\n".join(logs.output))
        self.client.shutdown.assert_awaited_once()


if __name__ == "__main__":
    unittest.main()
