"""Small encrypted index of Nostr reply targets, scoped to one profile and bot."""

import hashlib
import hmac
import json
import os
import sqlite3
import stat
import time
from contextlib import closing
from pathlib import Path

from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

MAX_ENTRIES = 512
RETENTION_SECONDS = 7 * 86400


class ReplyHistory:
    def __init__(self, path: Path, bot_secret: bytes):
        self.path = path
        key = HKDF(algorithm=hashes.SHA256(), length=64, salt=None,
                   info=b"taskify/nostr-reply-history/v1").derive(bot_secret)
        self._cipher = AESGCM(key[:32])
        self._index_key = key[32:]
        fd = os.open(path, os.O_CREAT | os.O_WRONLY | os.O_NOFOLLOW, 0o600)
        try:
            mode = os.fstat(fd).st_mode
            if not stat.S_ISREG(mode) or mode & 0o077:
                raise OSError("Nostr reply history must be a private regular file")
        finally:
            os.close(fd)
        with closing(self._connect()) as db, db:
            db.execute("""
                CREATE TABLE IF NOT EXISTS replies (
                    lookup BLOB PRIMARY KEY NOT NULL, payload BLOB NOT NULL, observed REAL NOT NULL
                )
            """)
            db.execute("CREATE INDEX IF NOT EXISTS replies_observed ON replies(observed)")
            self._prune(db, time.time())

    def _connect(self):
        return sqlite3.connect(self.path, timeout=1)

    def _lookup(self, chat_id, rumor_id):
        key = json.dumps((chat_id, rumor_id), separators=(",", ":")).encode()
        return hmac.digest(self._index_key, key, hashlib.sha256)

    @staticmethod
    def _prune(db, now):
        db.execute("DELETE FROM replies WHERE observed < ?", (now - RETENTION_SECONDS,))
        db.execute("""
            DELETE FROM replies WHERE lookup IN (
                SELECT lookup FROM replies ORDER BY observed DESC, lookup LIMIT -1 OFFSET ?
            )
        """, (MAX_ENTRIES,))

    def remember(self, chat_id, rumor_id, author, text):
        lookup = self._lookup(chat_id, rumor_id)
        nonce = os.urandom(12)
        payload = nonce + self._cipher.encrypt(nonce, json.dumps([author, text]).encode(), lookup)
        now = time.time()
        with closing(self._connect()) as db, db:
            db.execute("""
                INSERT INTO replies(lookup, payload, observed) VALUES (?, ?, ?)
                ON CONFLICT(lookup) DO UPDATE SET payload = excluded.payload, observed = excluded.observed
            """, (lookup, payload, now))
            self._prune(db, now)

    def get(self, chat_id, rumor_id):
        lookup = self._lookup(chat_id, rumor_id)
        with closing(self._connect()) as db:
            row = db.execute("SELECT payload FROM replies WHERE lookup = ? AND observed >= ?",
                             (lookup, time.time() - RETENTION_SECONDS)).fetchone()
        if row is None:
            return None
        payload = row[0]
        try:
            author, text = json.loads(self._cipher.decrypt(payload[:12], payload[12:], lookup))
            if isinstance(author, str) and isinstance(text, str):
                return author, text
        except (InvalidTag, ValueError, TypeError):
            pass
        return None
