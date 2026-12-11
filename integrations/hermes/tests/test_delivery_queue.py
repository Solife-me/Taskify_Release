import sqlite3
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import delivery_queue as queue


class DeliveryQueueTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.path = Path(directory.name) / "deliveries.sqlite3"
        self.queue = queue.DeliveryQueue(self.path)

    def test_reopened_queue_retries_only_unacknowledged_recipient(self):
        with patch.object(queue.time, "time", return_value=10):
            self.queue.enqueue("rumor", [("alice", "signed-alice"), ("bob", "signed-bob")])
            for recipient, acknowledged in (("alice", True), ("bob", False)):
                key = ("rumor", recipient)
                _, attempts, lease, room = self.queue.claim(key)
                self.assertIsNone(room)
                self.queue.finish(key, lease, attempts, acknowledged)
        reopened = queue.DeliveryQueue(self.path)
        with patch.object(queue.time, "time", return_value=16):
            self.assertEqual(reopened.ready(), [("rumor", "bob")])
            self.assertTrue(reopened.acknowledged(("rumor", "alice")))
            self.assertEqual(reopened.claim(("rumor", "bob"))[:2], ("signed-bob", 2))

    def test_sender_copy_waits_for_recipient_acknowledgement_and_survives_restart(self):
        recipient = ("rumor", "alice")
        sender = ("rumor", "bot")
        with patch.object(queue.time, "time", return_value=10):
            self.queue.enqueue("rumor", [("alice", "signed-alice")],
                               sender_copy=("bot", "signed-bot"))
            self.assertEqual(self.queue.ready(), [recipient])
            self.assertIsNone(self.queue.claim(sender))
            _, attempts, lease, _ = self.queue.claim(recipient)
            self.queue.finish(recipient, lease, attempts, False)

        reopened = queue.DeliveryQueue(self.path)
        with patch.object(queue.time, "time", return_value=16):
            self.assertEqual(reopened.ready(), [recipient])
            _, attempts, lease, _ = reopened.claim(recipient)
            reopened.finish(recipient, lease, attempts, True)
            self.assertEqual(reopened.ready(), [sender])
            self.assertEqual(reopened.claim(sender)[0], "signed-bot")

    def test_expired_lease_recovers_same_event_and_old_worker_cannot_replace_state(self):
        self.queue.enqueue("rumor", [("bob", "signed")])
        key = ("rumor", "bob")
        _, tries, old_lease, _ = self.queue.claim(key)
        self.assertIsNone(queue.DeliveryQueue(self.path).claim(key))
        now = queue.time.time()
        with patch.object(queue.time, "time", return_value=now + queue.LEASE_SECONDS + 1):
            event, attempts, lease, _ = self.queue.claim(key)
            self.queue.finish(key, old_lease, tries, True)
            self.assertFalse(self.queue.acknowledged(key))
            self.assertEqual(event, "signed")
            self.queue.finish(key, lease, attempts, True)
            self.assertTrue(self.queue.acknowledged(key))
            self.queue.enqueue("rumor", [("bob", "different-wrap")])
            self.assertIsNone(self.queue.claim(key))

    def test_inbound_receipt_survives_reopening_and_expires(self):
        with patch.object(queue.time, "time", return_value=10):
            self.assertTrue(self.queue.claim_inbound("admitted-rumor"))
            self.assertFalse(queue.DeliveryQueue(self.path).claim_inbound("admitted-rumor"))
        with patch.object(queue.time, "time", return_value=11 + queue.RETENTION_SECONDS):
            self.queue.ready()
            self.assertTrue(self.queue.claim_inbound("admitted-rumor"))

    def test_room_revocation_discards_only_pending_replies_for_that_room(self):
        self.queue.enqueue("group", [("alice", "one"), ("bob", "two")], room="room")
        self.queue.enqueue("private", [("alice", "dm")])
        restarted = queue.DeliveryQueue(self.path)
        self.assertEqual(restarted.claim(("group", "alice"))[3], "room")
        restarted.discard_room("room")
        self.assertIsNone(restarted.claim(("group", "bob")))
        self.assertEqual(restarted.ready(), [("private", "alice")])

    def test_upgrade_discards_legacy_group_retries_and_keeps_pending_dms(self):
        with sqlite3.connect(self.path) as db:
            db.execute("ALTER TABLE deliveries DROP COLUMN room")
            db.executemany("INSERT INTO deliveries(rumor, recipient, event, created, due) VALUES (?, ?, ?, ?, ?)", [
                ("group", "alice", "wrap-a", 10, 10), ("group", "bob", "wrap-b", 10, 10),
                ("dm", "alice", "wrap-dm", 10, 10),
            ])
        with patch.object(queue.time, "time", return_value=11):
            self.assertEqual(queue.DeliveryQueue(self.path).ready(), [("dm", "alice")])
