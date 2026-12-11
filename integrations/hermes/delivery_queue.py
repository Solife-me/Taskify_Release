"""Persist outbound deliveries and inbound replay receipts for one bot."""

import sqlite3
import time
import uuid
from contextlib import contextmanager

RETENTION_SECONDS = 7 * 86400
LEASE_SECONDS = 120

# A staged sender copy becomes eligible when any remote delivery is acknowledged.
DELIVERY_ELIGIBLE = """
    (requires_recipient_ack = 0 OR EXISTS (
        SELECT 1 FROM deliveries AS remote
        WHERE remote.rumor = deliveries.rumor AND remote.recipient != deliveries.recipient
            AND remote.acknowledged = 1
    ))
"""


class DeliveryQueue:
    def __init__(self, path):
        self.path = path
        with self._connect() as db:
            db.execute("BEGIN IMMEDIATE")
            db.execute("""
                CREATE TABLE IF NOT EXISTS deliveries (
                    rumor TEXT NOT NULL, recipient TEXT NOT NULL, event TEXT NOT NULL,
                    created REAL NOT NULL, due REAL NOT NULL, attempts INTEGER NOT NULL DEFAULT 0,
                    lease TEXT, lease_until REAL NOT NULL DEFAULT 0, acknowledged INTEGER NOT NULL DEFAULT 0,
                    room TEXT,
                    requires_recipient_ack INTEGER NOT NULL DEFAULT 0,
                    PRIMARY KEY (rumor, recipient)
                )
            """)
            columns = {column[1] for column in db.execute("PRAGMA table_info(deliveries)")}
            if "room" not in columns:
                db.execute("ALTER TABLE deliveries ADD COLUMN room TEXT")
                # Legacy group sends have multiple recipient copies and no durable room binding.
                db.execute("""
                    DELETE FROM deliveries WHERE acknowledged = 0 AND rumor IN (
                        SELECT rumor FROM deliveries GROUP BY rumor HAVING COUNT(*) > 1
                    )
                """)
            if "requires_recipient_ack" not in columns:
                db.execute("ALTER TABLE deliveries ADD COLUMN requires_recipient_ack INTEGER NOT NULL DEFAULT 0")
            db.execute("CREATE INDEX IF NOT EXISTS deliveries_due ON deliveries(acknowledged, due)")
            db.execute("CREATE TABLE IF NOT EXISTS inbound (rumor TEXT PRIMARY KEY, observed REAL NOT NULL)")
            db.execute("CREATE INDEX IF NOT EXISTS inbound_observed ON inbound(observed)")

    @contextmanager
    def _connect(self):
        db = sqlite3.connect(self.path, timeout=5)
        try:
            with db:
                yield db
        finally:
            db.close()

    def enqueue(self, rumor, wraps, room=None, *, sender_copy=None):
        now = time.time()
        with self._connect() as db:
            db.executemany(
                "INSERT OR IGNORE INTO deliveries(rumor, recipient, event, created, due, room) VALUES (?, ?, ?, ?, ?, ?)",
                [(rumor, recipient, event, now, now, room) for recipient, event in wraps],
            )
            if sender_copy:
                recipient, event = sender_copy
                db.execute(
                    """INSERT OR IGNORE INTO deliveries
                       (rumor, recipient, event, created, due, requires_recipient_ack)
                       VALUES (?, ?, ?, ?, ?, 1)""",
                    (rumor, recipient, event, now, now),
                )

    def ready(self, limit=16):
        now = time.time()
        with self._connect() as db:
            db.execute("DELETE FROM inbound WHERE observed < ?", (now - RETENTION_SECONDS,))
            db.execute("DELETE FROM deliveries WHERE created < ? AND lease_until <= ?",
                       (now - RETENTION_SECONDS, now))
            return db.execute(f"""
                SELECT rumor, recipient FROM deliveries
                WHERE acknowledged = 0 AND due <= ? AND lease_until <= ?
                    AND {DELIVERY_ELIGIBLE}
                ORDER BY due LIMIT ?
            """, (now, now, limit)).fetchall()

    def claim_inbound(self, rumor):
        """True only for the first admitted copy, including across gateway restarts."""
        with self._connect() as db:
            return db.execute("INSERT OR IGNORE INTO inbound VALUES (?, ?)",
                              (rumor, time.time())).rowcount == 1

    def discard_room(self, room):
        with self._connect() as db:
            db.execute("DELETE FROM deliveries WHERE room = ? AND acknowledged = 0", (room,))

    def claim(self, key):
        now = time.time()
        lease = uuid.uuid4().hex
        with self._connect() as db:
            changed = db.execute(f"""
                UPDATE deliveries SET lease = ?, lease_until = ?, attempts = attempts + 1
                WHERE rumor = ? AND recipient = ? AND acknowledged = 0 AND due <= ? AND lease_until <= ?
                    AND {DELIVERY_ELIGIBLE}
            """, (lease, now + LEASE_SECONDS, *key, now, now)).rowcount
            if not changed:
                return None
            return db.execute(
                "SELECT event, attempts, lease, room FROM deliveries WHERE rumor = ? AND recipient = ?", key,
            ).fetchone()

    def acknowledged(self, key):
        with self._connect() as db:
            row = db.execute(
                "SELECT acknowledged FROM deliveries WHERE rumor = ? AND recipient = ?", key,
            ).fetchone()
            return row is not None and bool(row[0])

    def finish(self, key, lease, attempts, acknowledged):
        now = time.time()
        with self._connect() as db:
            if acknowledged:
                db.execute("""
                    UPDATE deliveries SET acknowledged = 1, event = '', lease = NULL, lease_until = 0
                    WHERE rumor = ? AND recipient = ? AND lease = ?
                """, (*key, lease))
            else:
                delay = min(3600, 5 * 2 ** min(attempts - 1, 10))
                db.execute("""
                    UPDATE deliveries SET due = ?, lease = NULL, lease_until = 0
                    WHERE rumor = ? AND recipient = ? AND lease = ?
                """, (now + delay, *key, lease))
