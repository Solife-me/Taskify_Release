import sqlite3
import sys
import tempfile
import unittest
from contextlib import closing
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import reply_history


class ReplyHistoryTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.path = Path(directory.name) / "history.sqlite3"
        self.secret = b"z" * 32
        self.history = reply_history.ReplyHistory(self.path, self.secret)

    def test_ciphertext_and_conversation_boundary_survive_reopen(self):
        data = ("private-conversation", "secret-rumor-id", "hidden-author", "The reply target")
        self.history.remember(*data)
        reopened = reply_history.ReplyHistory(self.path, self.secret)
        self.assertEqual(reopened.get(*data[:2]), data[2:])
        self.assertIsNone(reopened.get("other-conversation", data[1]))
        self.assertIsNone(reply_history.ReplyHistory(self.path, b"x" * 32).get(*data[:2]))
        self.assertEqual(self.path.stat().st_mode & 0o777, 0o600)
        for value in data:
            self.assertNotIn(value.encode(), self.path.read_bytes())

    def test_rejects_swapped_ciphertext(self):
        self.history.remember("room", "first", "author", "First message")
        self.history.remember("room", "second", "author", "Second message")
        with closing(sqlite3.connect(self.path)) as db, db:
            db.execute("UPDATE replies SET payload = (SELECT payload FROM replies WHERE lookup = ?) WHERE lookup = ?",
                       (self.history._lookup("room", "first"), self.history._lookup("room", "second")))
        self.assertIsNone(self.history.get("room", "second"))

    def test_size_and_age_limits(self):
        with patch.object(reply_history, "MAX_ENTRIES", 2), patch.object(reply_history.time, "time") as clock:
            for number in range(3):
                clock.return_value = number
                self.history.remember("room", str(number), "author", f"message {number}")
            self.assertIsNone(self.history.get("room", "0"))
            self.assertIsNotNone(self.history.get("room", "2"))
            clock.return_value = reply_history.RETENTION_SECONDS + 3
            self.assertIsNone(self.history.get("room", "2"))
            self.history.remember("room", "fresh", "author", "newest")
        with closing(sqlite3.connect(self.path)) as db:
            self.assertEqual(db.execute("SELECT count(*) FROM replies").fetchone()[0], 1)
