"""Nostr NIP-17 DM platform adapter (Hermes plugin).

Receives NIP-17 private DMs (NIP-59 gift wraps) addressed to the bot's
Nostr key over its relays, dispatches them into the standard Hermes
message loop, and replies with gift-wrapped kind-14 DMs. Outbound DMs
target the recipient's published inbox relays (kind 10050) per the
NIP-17 spec, falling back to NIP-65 (kind 10002) read relays and then
to NOSTR_DM_RELAYS.

The bot signs with NOSTR_DM_NSEC. Owner access requires the separate public
key in NOSTR_DM_OWNER_NPUB. Other senders need an explicit restricted role.

Incoming: kind 1059 gift wraps -> unwrap -> rumor kind 14 (text),
15 (file/media msg), 7 (reaction; e-tag = inner rumor id).
Outgoing: rumor -> seal -> gift wrap per recipient (+ self-wrap), all
through nostr-sdk 0.45.x (pinned >=0.45.2).
"""

import asyncio
from contextlib import contextmanager
import base64
import json
import logging
import os
import subprocess
import tempfile
import time
from pathlib import Path
import hashlib
import re
import sqlite3
from collections import OrderedDict
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
from datetime import timedelta
from typing import Any, Dict, List, NamedTuple, Optional
from urllib.parse import unquote, urlsplit

try:
    import nostr_sdk as ns
    NOSTR_SDK_AVAILABLE = True
    NOSTR_SDK_VERSION = "ok"
except Exception as _e:  # pragma: no cover
    NOSTR_SDK_AVAILABLE = False
    NOSTR_SDK_VERSION = f"import failed: {_e}"
    ns = None  # type: ignore[assignment]

from gateway.config import Platform, PlatformConfig
from gateway.platforms.base import (
    BasePlatformAdapter,
    MessageEvent,
    MessageType,
    SendResult,
)

from agent.secret_scope import UnscopedSecretError as _UnscopedSecretError
from agent.secret_scope import get_secret as _scoped_get_secret

try:
    from . import policy as _role_policy  # package-internal import
except Exception:  # flat import fallback (plugin run as loose module)
    try:
        import importlib.util as _ilu
        _spec = _ilu.spec_from_file_location(
            "nostr_dm_policy",
            os.path.join(os.path.dirname(os.path.abspath(__file__)), "policy.py"),
        )
        _role_policy = _ilu.module_from_spec(_spec)
        _spec.loader.exec_module(_role_policy)
    except Exception:
        _role_policy = None

try:
    from . import groups as _groups_mod  # package-internal import
except Exception:  # flat import fallback
    try:
        import importlib.util as _ilu2
        _spec2 = _ilu2.spec_from_file_location(
            "nostr_dm_groups",
            os.path.join(os.path.dirname(os.path.abspath(__file__)), "groups.py"),
        )
        _groups_mod = _ilu2.module_from_spec(_spec2)
        _spec2.loader.exec_module(_groups_mod)
    except Exception:
        _groups_mod = None

try:
    from . import relay_pow as _relay_pow_mod  # package-internal import
except Exception:  # flat import fallback
    try:
        import importlib.util as _ilu4
        _spec4 = _ilu4.spec_from_file_location(
            "nostr_dm_relay_pow",
            os.path.join(os.path.dirname(os.path.abspath(__file__)), "relay_pow.py"),
        )
        _relay_pow_mod = _ilu4.module_from_spec(_spec4)
        _spec4.loader.exec_module(_relay_pow_mod)
    except Exception:
        _relay_pow_mod = None

# bot-to-bot loop guard (per-conversation dispatch budget)
if _groups_mod is not None:  # shares the package/flat import trick
    try:
        from . import loop_guard as _loop_guard_mod
    except Exception:
        try:
            import importlib.util as _ilu3
            _spec3 = _ilu3.spec_from_file_location(
                "nostr_dm_loop_guard",
                os.path.join(os.path.dirname(os.path.abspath(__file__)), "loop_guard.py"),
            )
            _loop_guard_mod = _ilu3.module_from_spec(_spec3)
            _spec3.loader.exec_module(_loop_guard_mod)
        except Exception:
            _loop_guard_mod = None
else:
    _loop_guard_mod = None

try:
    from . import attachment_exports as _attachment_exports
    from . import delivery_queue as _delivery_queue
    from . import network_policy as _network
    from . import reply_history as _reply_history
    from . import taskify_commands as _taskify
except ImportError:  # adapter also loads as a loose module in older Hermes releases
    import importlib.util

    def _load_sibling(name):
        spec = importlib.util.spec_from_file_location(
            f"nostr_dm_{name}", os.path.join(os.path.dirname(__file__), f"{name}.py"),
        )
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module

    _attachment_exports = _load_sibling("attachment_exports")
    _delivery_queue = _load_sibling("delivery_queue")
    _network = _load_sibling("network_policy")
    _reply_history = _load_sibling("reply_history")
    _taskify = _load_sibling("taskify_commands")

log = logging.getLogger(__name__)

MAX_MESSAGE_LENGTH = 60000  # rumor content cap (generous; relays vary)
COMMAND_APPROVAL_ACTION = "command-approval"
COMMAND_APPROVAL_DECISIONS = {"approve": "once", "session": "session", "deny": "deny"}
APPROVAL_COMMAND_TEXT = {"approve": "/approve", "session": "/approve session", "deny": "/deny"}
FAMILY_APPROVAL_ID = re.compile(r"[0-9a-f]{4,16}")
NATIVE_SESSION_HINT = "Session approval is available. Reply `/approve session` to allow it for this session."
ATTACHMENT_BATCH_TAG = ["taskify-attachments", "v1"]
MAX_BATCH_FILES = 10
LEGACY_ATTACHMENT_WAIT = 3
LINKED_MESSAGE_WAIT = 8
RECENT_MESSAGE_LIMIT = _reply_history.MAX_ENTRIES
RECENT_INBOUND_WRAP_LIMIT = 4096
COMMAND_CONNECT_TIMEOUT = 8
COMMAND_SEND_TIMEOUT = 12
COMMAND_REPUBLISH_INTERVAL = 30 * 60
REPLY_TEXT_LIMIT = 6000
MAX_PENDING_MESSAGES = 128
_AUTO_VOICE_NAME = re.compile(r"tts_reply_[0-9a-f]{12}(?:\.(?:part|chunk)[0-9]+)?\.(?:mp3|ogg|opus|wav|m4a)")


class _InboundMessage(NamedTuple):
    wrap: Any
    rumor: Any
    kind: int
    sender: str
    rumor_id: str
    content: str
    parent: Optional[str]
    room_id: Optional[str]

    @property
    def chat_id(self):
        return self.room_id or self.sender


class _RecentMessage(NamedTuple):
    author: str
    text: str
    file: Optional[_InboundMessage] = None

DEFAULT_RELAYS = [
    "wss://push.solife.me",
    "wss://relay.solife.me",
    "wss://nos.lol",
]

PLATFORM_NAME = "nostr"

# Outbound media (kind-15 file messages, 0xchat/Taskify wire format):
# per-file random 32B key + 16B IV, raw AES-GCM ciphertext uploaded as opaque
# `<sha256>.bin` to the Blossom server with a kind-24242 `Authorization: Nostr`
# header; kind-15 rumor carries file-type/encryption-algorithm/decryption-key/
# decryption-nonce (+x/size/dim/filename) with the blob URL as content.
# Sources: taskify-pwa/src/lib/messengerAttachmentCrypto.ts + useDmSend.ts.
BLOSSOM_SERVER = "https://blossom.solife.me"
BLOSSOM_RETENTION = ("standard", "protected")

# Generated voice replies are also tracked by ~/.hermes/scripts/nostr_blossom_sweep.py
# for local cleanup after this TTL. The Blossom retention policy is chosen independently
# with the kind-24242 `retention` tag.
AUDIO_BLOB_TTL_SECONDS = int(os.environ.get("NOSTR_AUDIO_BLOB_TTL", "86400"))

_MIME_BY_EXT = {
    ".png": "image/png", ".jpg": "image/jpeg", ".jpeg": "image/jpeg",
    ".gif": "image/gif", ".webp": "image/webp", ".svg": "image/svg+xml",
    ".pdf": "application/pdf", ".txt": "text/plain", ".csv": "text/csv",
    ".md": "text/markdown", ".mp3": "audio/mpeg", ".m4a": "audio/mp4",
    ".wav": "audio/wav", ".ogg": "audio/ogg", ".opus": "audio/opus",
    ".mp4": "video/mp4", ".mov": "video/quicktime", ".webm": "video/webm",
    ".zip": "application/zip", ".docx": "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
    ".xlsx": "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
}


def _mimetype_for(path: str) -> str:
    import mimetypes
    known = _MIME_BY_EXT.get(os.path.splitext(path)[1].lower())
    return known or mimetypes.guess_type(path)[0] or "application/octet-stream"


def _is_image_mime(mt: str) -> bool:
    return mt.startswith("image/") and mt != "image/svg+xml"


def _is_audio_mime(mt: str) -> bool:
    """Voice/audio attachment? Taskify sends mic recordings as audio/* kind-15 files."""
    return (mt or "").strip().lower().startswith("audio/")


def _to_mp3(path: str, bitrate: str = "64k") -> Optional[str]:
    """Transcode a voice reply to mono 24 kHz mp3; None if ffmpeg is unavailable or fails.

    TTS output is uncompressed 24 kHz mono WAV (~48 KB/s), so a 50 s reply is ~2.4 MB on
    Blossom. mp3 at 64 kbps is ~8 KB/s, about 6x smaller, and any client that plays the WAV
    plays mp3. The temp filename keeps the original stem and an explicit ``.mp3`` suffix —
    ``_mimetype_for`` infers ``audio/mpeg`` from the extension, so a wrong suffix would get
    classified as a DOCUMENT and never reach the voice player.

    Best-effort by design: a failed transcode must degrade to sending the original file,
    never to dropping the reply. The caller owns cleanup of the returned temp directory.
    """
    stem = os.path.splitext(os.path.basename(path))[0] or "voice"
    try:
        tmpdir = tempfile.mkdtemp(prefix="nostr_mp3_")
        out = os.path.join(tmpdir, f"{stem}.mp3")
        proc = subprocess.run(
            ["ffmpeg", "-v", "error", "-y", "-f", "wav", "-i", path,
             "-codec:a", "libmp3lame", "-b:a", bitrate,
             "-ar", "24000", "-ac", "1", out],
            capture_output=True, text=True, timeout=180,
        )
    except Exception as exc:
        log.warning("[nostr-dm] mp3 transcode failed, sending original: %s", exc)
        return None
    if proc.returncode != 0 or not os.path.exists(out) or os.path.getsize(out) == 0:
        log.warning("[nostr-dm] mp3 transcode failed, sending original: %s",
                    (proc.stderr or "")[:200])
        try:
            os.unlink(out)
            os.rmdir(tmpdir)
        except OSError:
            pass
        return None
    return out


def _compact_voice(payload: bytes, name: str) -> tuple[bytes, str]:
    if payload[:4] != b"RIFF" or payload[8:12] != b"WAVE":
        return payload, name
    with tempfile.TemporaryDirectory(prefix="nostr_voice_") as directory:
        wave = Path(directory) / "voice.wav"
        wave.write_bytes(payload)
        compressed = _to_mp3(str(wave))
    if compressed is None:
        return payload, name
    try:
        return Path(compressed).read_bytes(), f"{Path(name).stem}.mp3"
    finally:
        Path(compressed).unlink(missing_ok=True)
        Path(compressed).parent.rmdir()


def _get_scoped_secret(name, default=None):
    """Scope-aware credential read (default-profile startup fallback)."""
    try:
        val = _scoped_get_secret(name)
        if val:
            return val
        return os.getenv(name, default)
    except _UnscopedSecretError:
        return os.getenv(name, default)


def _load_hermes_dotenv_once() -> None:
    """Best-effort .env loader for paths that run before/without the gateway.

    The gateway exports .env into os.environ; standalone tools (tests,
    cron scripts) may not. Idempotent, never overrides existing vars.
    """
    if getattr(_load_hermes_dotenv_once, "_done", False):
        return
    _load_hermes_dotenv_once._done = True
    try:
        path = os.path.join(os.environ.get("HERMES_HOME", os.path.expanduser("~/.hermes")), ".env")
        if not os.path.exists(path):
            return
        for line in open(path):
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, _, v = line.partition("=")
            k = k.strip()
            v = v.strip().strip('"').strip("'")
            if k and k not in os.environ:
                os.environ[k] = v
        log.info("[nostr-dm] loaded %s for standalone use", path)
    except Exception:
        pass


_load_hermes_dotenv_once()


# ---------------------------------------------------------------------------
# nostr-sdk helpers (proven in /tmp/nip17_live_test.py + nip17-nostr-dm skill)
# ---------------------------------------------------------------------------

def _keys_from_secret(secret: str):
    s = secret.strip()
    if s.startswith("nsec"):
        return ns.Keys.parse(s)
    return ns.Keys.parse(s)  # nostr-sdk parses hex via same entry for Keys.parse? fallback below


def _pk(hex_or_npub: str):
    v = hex_or_npub.strip()
    if v.startswith("npub"):
        v = ns.Nip19.from_bech32(v)  # returns Nip19Profile/Event? use decode below
    return ns.PublicKey.parse(v)


def _normalize_pubkey_hex(v: str) -> str:
    """npub or hex -> lowercase hex. PublicKey.parse() accepts both."""
    v = v.strip()
    if not v:
        return ""
    try:
        return ns.PublicKey.parse(v).to_hex()
    except Exception:
        return v.lower()


def _sdk_signer(keys):
    return ns.NostrSigner.keys(keys) if not hasattr(ns, "ReqTarget") else keys


def _unsigned(builder, public_key):
    if hasattr(builder, "finalize_unsigned"):
        return builder.finalize_unsigned(public_key).ensure_id()
    return builder.build(public_key)


def _tag_vectors(event):
    tags = event.tags()
    if hasattr(tags, "to_vec"):
        return [tag.as_vec() for tag in tags.to_vec()]
    return [tag.to_vec() for tag in tags]


async def _fetch_events(client, event_filter, timeout):
    if hasattr(ns, "ReqTarget"):
        return await client.fetch_events(ns.ReqTarget.auto([event_filter]), timeout)
    return (await client.fetch_events(event_filter, timeout)).to_vec()


def _private_state_dir(path):
    path.mkdir(parents=True, mode=0o700, exist_ok=True)
    if path.is_symlink() or path.stat().st_mode & 0o077:
        raise OSError("Nostr state directory must be private")
    return path


async def _build_recipient_wrap(signer, recipient_hex, rumor, relays):
    recipient = ns.PublicKey.parse(recipient_hex)
    if hasattr(ns, "nip59_make_seal"):
        seal = await asyncio.to_thread(ns.nip59_make_seal, signer, recipient, rumor)
    else:
        seal = await (await ns.EventBuilder.seal(signer, recipient, rumor)).sign(signer)
    difficulty = await asyncio.to_thread(_relay_pow_mod.nip11_min_pow, relays)
    return await _relay_pow_mod.pow_gift_wrap(ns, ns.Keys.generate(), recipient, seal, difficulty)


async def _publish_recipient_wrap(signer, recipient_hex, rumor, relays):
    """Return the wrap ID only after a relay acknowledges the recipient copy."""
    wrap = await _build_recipient_wrap(signer, recipient_hex, rumor, relays)
    return await _send_wrap(signer, wrap, relays)


def _relay_client(signer):
    if hasattr(ns, "ReqTarget"):
        return ns.ClientBuilder().authenticator(ns.SignerAuthenticator(signer)).build()
    return ns.Client(signer)


async def _subscribe_inbox(client, event_filter, queue):
    if hasattr(ns, "ReqTarget"):
        notifications = client.notifications()
        await client.subscribe(ns.ReqTarget.auto([event_filter]))

        async def receive():
            while (notification := await notifications.next()) is not None:
                if isinstance(notification, ns.ClientNotification.SHUTDOWN):
                    return
                if isinstance(notification, ns.ClientNotification.NEW_EVENT):
                    event = notification.event
                    if event.kind().as_u16() == 1059:
                        queue.put_nowait(("event", event))

        return asyncio.create_task(receive())

    class Handler(ns.HandleNotification):
        async def handle(self, relay_url, subscription_id, event):
            if event.kind().as_u16() == 1059:
                queue.put_nowait(("event", event))

        async def handle_msg(self, relay_url, message):
            pass

    await client.subscribe(event_filter)
    return asyncio.create_task(client.handle_notifications(Handler()))


async def _send_wrap(signer, wrap, relays):
    client = _relay_client(signer)
    try:
        for relay in relays:
            try:
                await client.add_relay(ns.RelayUrl.parse(relay))
            except Exception:
                log.debug("[nostr-dm] could not add delivery relay")
        await client.connect()
        delivery = await client.send_event(wrap)
        if not delivery.success:
            raise OSError("No relay accepted the recipient copy")
        return wrap.id().to_hex()
    finally:
        try:
            await client.shutdown()
        except Exception:
            log.debug("[nostr-dm] delivery relay client shutdown failed")


def _state_home():
    """The home of the profile being served, never the launch profile's env var.

    One gateway process serves several profiles, and under multiplex
    ``os.environ['HERMES_HOME']`` holds the default profile's home for every
    adapter it runs. ``get_hermes_home()`` reads the bound profile scope, so a
    profile's queue, media and exports stay inside that profile.
    """
    try:
        from hermes_constants import get_hermes_home

        return Path(get_hermes_home())
    except Exception:
        return Path(os.environ.get("HERMES_HOME", str(Path.home() / ".hermes")))


def _outbox_for(bot_pubkey):
    directory = _private_state_dir(_state_home() / f"nostr-outbox-{bot_pubkey}")
    return _delivery_queue.DeliveryQueue(directory / "deliveries.sqlite3")


async def _attempt_queued_delivery(queue, signer, key, relays, *, room_allowed=None):
    claim = await asyncio.to_thread(queue.claim, key)
    if claim is None:
        return await asyncio.to_thread(queue.acknowledged, key)
    event, attempts, lease, room = claim
    accepted = False
    try:
        if room and (not room_allowed or not room_allowed(room)):
            await asyncio.to_thread(queue.discard_room, room)
            return False
        wrap = ns.Event.from_json(event)
        await asyncio.wait_for(_send_wrap(signer, wrap, relays), timeout=45)
        accepted = True
    except Exception:
        log.info("[nostr-dm] recipient %.12s still pending relay acknowledgement", key[1])
    finally:
        await asyncio.to_thread(queue.finish, key, lease, attempts, accepted)
    return accepted


def _private_msg_rumor(recipient, content):
    return ns.EventBuilder(ns.Kind(14), content).tags([ns.Tag.parse(["p", recipient.to_hex()])])


class NostrDmAdapter(BasePlatformAdapter):
    MAX_MESSAGE_LENGTH = MAX_MESSAGE_LENGTH
    # The owner card holds the complete command. Tell the gateway about our cap
    # so its preview helper doesn't send a clipped command to the requester's chat.
    _EA_CMD_BUDGET = MAX_MESSAGE_LENGTH
    reports_partial_delivery = False

    _voice = None
    _voice_module = None

    def __init__(self, config: PlatformConfig, media=None):
        self._voice_media = media
        extra = getattr(config, "extra", {}) or {}
        self.extra = extra
        self._secret = _get_scoped_secret("NOSTR_DM_NSEC") or extra.get("nsec") or ""
        self._fallback_relays = [
            r.strip() for r in
            (_get_scoped_secret("NOSTR_DM_RELAYS") or extra.get("relays") or ",".join(DEFAULT_RELAYS)).split(",")
            if r.strip()
        ]
        peer_relays = _get_scoped_secret("NOSTR_DM_PEER_RELAYS") or extra.get("peer_relays") or ""
        self._peer_relays = [r.strip() for r in peer_relays.split(",") if r.strip()]
        media_origins = (
            _get_scoped_secret("NOSTR_DM_ATTACHMENT_ORIGINS") or extra.get("attachment_origins") or ""
        )
        self._attachment_origins = _network.attachment_origins(
            url.strip() for url in media_origins.split(",") if url.strip()
        )
        owner_origins = _get_scoped_secret("NOSTR_DM_OWNER_PRIVATE_ATTACHMENT_ORIGINS") or extra.get(
            "owner_private_attachment_origins", ""
        )
        self._owner_private_origins = _network.attachment_origins(
            (url.strip() for url in owner_origins.split(",") if url.strip()), defaults=(),
        )
        self._owner_attachment_bytes = int(
            _get_scoped_secret("NOSTR_DM_OWNER_ATTACHMENT_MAX_MIB")
            or extra.get("owner_attachment_max_mib")
            or _network.DEFAULT_OWNER_ATTACHMENT_MIB
        ) * 1024 * 1024
        if self._owner_attachment_bytes <= 0:
            raise ValueError("NOSTR_DM_OWNER_ATTACHMENT_MAX_MIB must be positive")
        configured_owner = _get_scoped_secret("NOSTR_DM_OWNER_NPUB") or extra.get("owner_npub") or ""
        self._configured_owner = ""
        if configured_owner:
            try:
                self._configured_owner = ns.PublicKey.parse(configured_owner.strip()).to_hex()
            except Exception as exc:
                raise ValueError("NOSTR_DM_OWNER_NPUB must identify a Nostr public key") from exc
        for key in ("NOSTR_DM_ALLOW_ALL_USERS", "NOSTR_DM_AUTO_CLAIM"):
            if str(_get_scoped_secret(key) or "").strip().lower() in ("1", "true", "yes"):
                log.warning("[nostr-dm] %s is ignored. Configure an owner explicitly.", key)

        self._keys = None
        self._my_hex = None
        self._signer = None
        self._client = None
        self._relays_client = None
        self._queue: asyncio.Queue = asyncio.Queue()
        self._tasks: List[asyncio.Task] = []
        self._taskify_menus = _taskify.PickerMenus()
        self._command_catalog_changed = asyncio.Event()
        self._command_catalog_created_at = 0
        self._taskify_requests = OrderedDict()
        self._command_approvals = OrderedDict()
        self._sender_copies = set()
        self._recent_messages = OrderedDict()
        self._recent_inbound_wraps = OrderedDict()
        self._reply_history = None
        self._pending_messages = {}
        self._pending_files = {}
        self._release_profile_owner = None
        self._inbox_relay_cache: Dict[str, List[str]] = {}
        self._inbox_cache_ts: Dict[str, float] = {}
        self._boot_ts = int(time.time())
        super().__init__(config, Platform(PLATFORM_NAME))
        if not NOSTR_SDK_AVAILABLE:
            raise RuntimeError(f"nostr_sdk unavailable: {NOSTR_SDK_VERSION}")
        # ---- per-user roles (policy.py) --------------------------------
        self._roles = None
        if _role_policy is not None:
            try:
                self._roles = _role_policy._store()
                # seed from env pairs "npub1...=family,npub2...=friend" (idempotent)
                env_roles = _get_scoped_secret("NOSTR_DM_ROLES") or extra.get("roles") or ""
                for pair in env_roles.split(","):
                    pair = pair.strip()
                    if "=" in pair:
                        pk, role = pair.split("=", 1)
                        self._roles.set(_normalize_pubkey_hex(pk), role.strip().lower(), seed=True)
                log.info("[nostr-dm] role policy active (%d restricted users)", len(self._roles.all_non_owner()))
            except Exception as e:
                log.warning("[nostr-dm] role policy disabled: %s", e)
                self._roles = None
        # ---- group chat state (groups.py) -------------------------------
        self._groups = None
        # Snapshot by inbound message so an approval stays with the turn that raised it.
        self._family_prompts: OrderedDict[tuple[str, str, str], str] = OrderedDict()
        if _groups_mod is None:
            log.info("[nostr-dm] groups module unavailable; group support off")
        # ---- bot-to-bot loop guard (loop_guard.py) ----------------------
        self._loop_guard = None
        if _loop_guard_mod is not None:
            gs = _loop_guard_mod.parse_settings(extra)
            self._loop_guard = _loop_guard_mod.LoopGuard(**gs)
            if gs["enabled"]:
                log.info(
                    "[nostr-dm] loop guard active: %d events/%ds window, %ds cooldown",
                    gs["max_events"], gs["window_sec"], gs["cooldown_sec"],
                )
        else:
            log.info("[nostr-dm] loop guard module unavailable; budget off")

    # ------------------------------------------------------------------
    # platform plumbing
    # ------------------------------------------------------------------
    # Gateway-facing authz surface (own-policy adapter contract).
    #
    # The gateway re-checks authorization for every message the adapter
    # forwards (gateway/authz_mixin._is_user_authorized). Its default path
    # only knows the env allowlist, so role-assigned users (family/friend
    # from nostr_roles.json) passed the pump gate but died at the gateway
    # with "Unauthorized user ... (None)". Declaring own-policy access lets
    # the gateway trust this adapter's intake decision:
    #   - DMs: the gateway re-checks via _is_dm_allowed() — roles-aware below.
    #   - Groups: intake rubber-stamp under "allowlist" policy — the pump's
    #     roles-aware gate already admitted the sender before dispatch.
    # ------------------------------------------------------------------
    enforces_own_access_policy = True

    @property
    def _dm_policy(self) -> str:
        return "allowlist"

    @property
    def _group_policy(self) -> str:
        return "allowlist"

    def _sender_role(self, sender_hex: str) -> Optional[str]:
        if not sender_hex:
            return None
        if sender_hex == self._owner_hex():
            return "owner"
        if self._roles is None or _role_policy is None or not _role_policy.hook_registered():
            return None
        try:
            return self._roles.get(sender_hex)
        except _role_policy.RoleStoreUnavailable:
            return None

    def _roles_authorized(self, sender_hex: str) -> bool:
        return self._sender_role(sender_hex) is not None

    def _is_dm_allowed(self, user_id: str) -> bool:
        """Gateway-facing DM allowlist re-check (#34515 contract)."""
        try:
            return self._roles_authorized(_normalize_pubkey_hex(user_id or ""))
        except Exception:
            return False

    def resolved_allowlist_user_ids(self) -> set:
        """Return only explicitly authorized owners and users assigned a healthy role."""
        owner = self._owner_hex()
        ids = {owner} if owner else set()
        if self._roles is not None and _role_policy is not None and _role_policy.hook_registered():
            try:
                ids.update(self._roles.all_non_owner())
            except _role_policy.RoleStoreUnavailable:
                log.warning("[nostr-dm] restricted-user admission paused because the role store is unavailable")
        return ids

    async def connect(self, *, is_reconnect: bool = False) -> bool:
        try:
            self._keys = _keys_from_secret(self._secret)
            self._my_hex = self._keys.public_key().to_hex()
            self._signer = _sdk_signer(self._keys)
        except Exception as e:
            log.error("[nostr-dm] bad NOSTR_DM_NSEC: %s", e)
            return False

        # Bind nostr_sdk's UniFFI global event loop so the Rust side can schedule
        # NIP-42 auth callbacks (make_auth_event) from worker threads; without it
        # asyncio.get_running_loop() fails there with "no running event loop".
        set_loop = getattr(ns, "uniffi_set_event_loop", None)
        if set_loop is not None:
            try:
                set_loop(asyncio.get_running_loop())
            except RuntimeError:
                pass

        if self._owner_hex() is None:
            log.error("[nostr-dm] no owner configured. Set NOSTR_DM_OWNER_NPUB before enabling this adapter.")
            return False
        state_root = _state_home()
        self._media_dir = _private_state_dir((state_root / f"nostr-media-{self._my_hex}").absolute())
        self._delivery_queue = await asyncio.to_thread(_outbox_for, self._my_hex)
        try:
            from hermes_constants import get_hermes_home

            directory = _private_state_dir(Path(get_hermes_home()) / f"nostr-replies-{self._my_hex}")
            self._reply_history = await asyncio.to_thread(
                _reply_history.ReplyHistory, directory / "history.sqlite3",
                bytes.fromhex(self._keys.secret_key().to_hex()),
            )
        except (OSError, sqlite3.Error, ValueError):
            log.warning("[nostr-dm] encrypted reply history unavailable; using the in-memory index")
        await asyncio.to_thread(self._expire_attachments)
        relays = list(dict.fromkeys(self._fallback_relays)) or DEFAULT_RELAYS
        self._client = _relay_client(self._signer)
        for r in relays:
            try:
                await self._client.add_relay(ns.RelayUrl.parse(r))
            except Exception:
                pass
        await self._client.connect()
        # subscribe to gift wraps addressed to me
        f = ns.Filter().kind(ns.Kind(1059)).pubkey(ns.PublicKey.parse(self._my_hex))
        notif_task = await _subscribe_inbox(self._client, f, self._queue)
        pump = asyncio.create_task(self._pump())
        self._tasks = [
            notif_task, pump, asyncio.create_task(self._maintain_taskify_commands()),
            asyncio.create_task(self._publish_inbox_relays()),
            asyncio.create_task(self._attachment_janitor()),
            asyncio.create_task(self._retry_pending_deliveries()),
        ]
        self._voice = None
        endpoint = _get_scoped_secret("NOSTR_DM_VOICE_URL")
        if endpoint and self._voice_media is not None:
            try:
                if __package__:
                    from . import voice
                else:
                    voice = _load_sibling("voice")
                self._voice_module = voice
                self._voice = voice.VoiceService(
                    endpoint, self._keys, self._voice_media, self._voice_allowed, self._voice_dispatch, self.send,
                    on_registration_change=self._command_catalog_changed.set,
                    ollama_model=_get_scoped_secret("NOSTR_DM_VOICE_OLLAMA_MODEL"),
                    ollama_voice=_get_scoped_secret("NOSTR_DM_VOICE_OLLAMA_VOICE"),
                    tts=_get_scoped_secret("NOSTR_DM_VOICE_TTS"),
                    phonon_voice=_get_scoped_secret("NOSTR_DM_VOICE_PHONON_VOICE"),
                    speed=_get_scoped_secret("NOSTR_DM_VOICE_SPEED"),
                )
                self._tasks.append(asyncio.create_task(self._voice.run()))
            except Exception as exc:
                log.warning("Voice disabled (%s). Check the endpoint and optional dependencies.", type(exc).__name__)
        # group state needs the bot pubkey — available now
        if _groups_mod is not None and self._groups is None:
            try:
                self._groups = _groups_mod.GroupState(
                    self._my_hex, display_name=str(
                        (_get_scoped_secret("NOSTR_DM_BOT_NAME") or "Hermes")
                    ),
                )
                log.info("[nostr-dm] group support active (mention+reply trigger)")
            except Exception as e:
                log.warning("[nostr-dm] group init failed: %s", e)
                self._groups = None
        # bind the approval-DM bridge (agent thread -> adapter loop -> owner DM);
        # when the blocked action came from a GROUP room, also post the ask there
        approval_proxy = None
        if _role_policy is not None and self._roles is not None:
            try:
                loop = asyncio.get_running_loop()
                def _post_group(room_id: str, text: str):
                    return self.send_group(room_id, text[:MAX_MESSAGE_LENGTH])
                def _is_known_room(cid: str):
                    return self._group_is_approved(cid)
                approval_proxy = _role_policy.ApprovalProxy()
                async def _send_attachment(conversation, path, caption, protected):
                    room_id = (conversation or "").strip().lower()
                    if self._groups is not None and room_id in self._groups.rooms:
                        return await self._send_file_msg(
                            room_id, path, caption or None, None, group=True,
                            retention="protected" if protected else "standard",
                        )
                    return await self.send_document(
                        room_id, path, caption=caption or None,
                        retention="protected" if protected else "standard",
                    )

                approval_proxy.bind(
                    loop,
                    lambda chat_id, text: self.send(chat_id, text[:MAX_MESSAGE_LENGTH]),
                    self._owner_hex,
                    group_fn=_post_group,
                    group_lookup=_is_known_room,
                    prompt_fn=self._family_prompt,
                    resume_fn=self._resume_family_request,
                    request_fn=self._send_family_approval,
                    attachment_fn=_send_attachment,
                )
            except Exception as e:
                log.warning("[nostr-dm] approval proxy not bound: %s", e)
        if _role_policy is not None:
            self._release_profile_owner = _role_policy.bind_profile_owner(self._owner_hex(), approval_proxy)
        log.info("[nostr-dm] connected as %s on %s", self._my_hex[:12], relays)
        return True

    @staticmethod
    async def _wait_for_command_relays(client, relays):
        """Wait briefly for the SDK's asynchronous relay connections."""
        wait = getattr(client, "wait_for_connection", None)
        if wait is not None:
            await asyncio.wait_for(wait(timedelta(seconds=COMMAND_CONNECT_TIMEOUT)),
                                   timeout=COMMAND_CONNECT_TIMEOUT + 1)
            return
        deadline = asyncio.get_running_loop().time() + COMMAND_CONNECT_TIMEOUT
        while asyncio.get_running_loop().time() < deadline:
            try:
                if all(client.relay(ns.RelayUrl.parse(relay)).status() in (
                    ns.RelayStatus.CONNECTED, ns.RelayStatus.SLEEPING,
                ) for relay in relays):
                    return
            except Exception:
                pass
            await asyncio.sleep(0.25)

    @staticmethod
    async def _send_command_event(client, event, relays):
        """Return acknowledged relays and per-relay errors for a catalog event."""
        targets = [ns.RelayUrl.parse(relay) for relay in relays]
        send_one = getattr(client, "send_event_to", None)
        if send_one is not None:
            async def send(relay):
                try:
                    result = await client.send_event_to([relay], event)
                    if result.success:
                        return relay, None
                    return relay, next(iter(result.failed.values()), "not acknowledged")
                except Exception as exc:
                    return relay, str(exc)

            results = await asyncio.gather(*(send(relay) for relay in targets))
            return [relay for relay, _ in results if _ is None], {relay: error for relay, error in results if error}

        # Older SDKs do not provide a per-relay send. Their aggregate result is
        # still checked after the connection wait.
        result = await client.send_event(event)
        if result.success:
            return list(result.success), dict(result.failed)
        return [], dict(result.failed)

    async def _maintain_taskify_commands(self):
        while True:
            self._command_catalog_changed.clear()
            published = await self._publish_taskify_commands()
            try:
                await asyncio.wait_for(self._command_catalog_changed.wait(),
                                       timeout=COMMAND_REPUBLISH_INTERVAL if published else 60)
            except asyncio.TimeoutError:
                pass

    def _encrypt_command_grant(self, peer, grant):
        try:
            return ns.nip44_encrypt(self._keys.secret_key(), peer, grant, ns.Nip44Version.V2)
        except Exception:
            log.warning("[nostr-dm] could not encrypt a Taskify command grant")
            return None

    async def _publish_taskify_commands(self) -> bool:
        """Publish the public catalog and encrypted grants with the bot's Nostr key."""
        client = None
        try:
            from hermes_cli.commands import COMMAND_REGISTRY, _is_gateway_available

            family_commands = _role_policy.FAMILY_DM_COMMANDS if _role_policy is not None else ()
            tags = _taskify.command_tags(COMMAND_REGISTRY, _is_gateway_available, family_commands)
            relays = list(dict.fromkeys([*(await self._target_relays(self._my_hex)),
                                         *_taskify.DISCOVERY_RELAYS]))
            client = _relay_client(self._signer)
            added = []
            for relay in relays:
                try:
                    await client.add_relay(ns.RelayUrl.parse(relay))
                    added.append(relay)
                except Exception as exc:
                    log.debug("[nostr-dm] could not add command-list relay: %s", exc)
            if not added:
                log.warning("[nostr-dm] Taskify command list was not published: no usable relays")
                return False
            await client.connect()
            await self._wait_for_command_relays(client, added)
            difficulty = await asyncio.to_thread(_relay_pow_mod.nip11_min_pow, added)
            peers = []
            for peer in sorted(self.resolved_allowlist_user_ids()):
                role = self._sender_role(peer)
                if role:
                    try:
                        key = ns.PublicKey.parse(peer)
                    except Exception:
                        continue
                    peers.append((key, role))
            tags.append(_taskify.command_grants_tag(
                tags, peers, lambda peer, name: self._gateway_command_allowed(peer.to_hex(), name),
                self._encrypt_command_grant,
                family_commands, COMMAND_REGISTRY, voice=self._voice.endpoint if self._voice and self._voice.registered else None,
            ))
            # Two quick role changes can publish within one Nostr timestamp second.
            created_at = max(int(time.time()), self._command_catalog_created_at + 1)
            self._command_catalog_created_at = created_at
            builder = (ns.EventBuilder(ns.Kind(30078), "").tags([ns.Tag.parse(t) for t in tags])
                       .custom_created_at(ns.Timestamp.from_secs(created_at)))
            if hasattr(ns, "ReqTarget"):
                unsigned = builder.finalize_unsigned(self._keys.public_key())
                if difficulty:
                    unsigned = await asyncio.to_thread(unsigned.mine, ns.SingleThreadPow(), difficulty)
                event = unsigned.sign(self._keys)
            else:
                if difficulty:
                    builder = builder.pow(difficulty)
                event = await asyncio.to_thread(builder.sign_with_keys, self._keys)
            acknowledged, failed = await asyncio.wait_for(
                self._send_command_event(client, event, added), timeout=COMMAND_SEND_TIMEOUT,
            )
            if acknowledged:
                log.info("[nostr-dm] Taskify command list published to %d of %d relays",
                         len(acknowledged), len(added))
                return True
            else:
                details = ", ".join(
                    f"{relay} {error or 'no acknowledgement'}"
                    for relay, error in failed.items()
                )[:500]
                log.warning("[nostr-dm] no relay accepted the Taskify command list%s",
                            f": {details}" if details else "")
        except Exception as exc:
            log.warning("[nostr-dm] could not publish Taskify commands: %s", exc)
        finally:
            if client is not None:
                try:
                    await client.shutdown()
                except Exception as exc:
                    log.debug("[nostr-dm] command-list relay shutdown failed: %s", exc)
        return False

    async def _publish_inbox_relays(self) -> None:
        """Publish this bot's NIP-17 kind-10050 inbox list at gateway startup.

        The event is replaceable, so every boot republishes the complete configured
        route set. Relay proof-of-work is mined over the signed tag set before the
        event is offered to per-relay writers.
        """
        client = None
        try:
            relays = list(dict.fromkeys(self._fallback_relays or DEFAULT_RELAYS))
            if not relays:
                log.warning("[nostr-dm] inbox relay list was not published: no configured relays")
                return
            client = _relay_client(self._signer)
            added = []
            for relay in relays:
                try:
                    await client.add_relay(ns.RelayUrl.parse(relay))
                    added.append(relay)
                except Exception as exc:
                    log.debug("[nostr-dm] could not add inbox-list relay %s: %s", relay, exc)
            if not added:
                log.warning("[nostr-dm] inbox relay list was not published: no usable relays")
                return
            await client.connect()
            await self._wait_for_command_relays(client, added)
            difficulty = await asyncio.to_thread(_relay_pow_mod.nip11_min_pow, added)
            created_at = int(time.time())
            tags = [["relay", relay] for relay in added]
            if difficulty:
                tags = await asyncio.to_thread(
                    _relay_pow_mod.mine_nonce,
                    self._my_hex, created_at, 10050, tags, "", difficulty,
                )
            builder = ns.EventBuilder(ns.Kind(10050), "").tags(
                [ns.Tag.parse(tag) for tag in tags],
            )
            custom_created_at = getattr(builder, "custom_created_at", None)
            if custom_created_at is not None and hasattr(ns, "Timestamp"):
                builder = custom_created_at(ns.Timestamp.from_secs(created_at))
            if hasattr(builder, "finalize"):
                event = builder.finalize(self._keys)
            else:
                event = await asyncio.to_thread(builder.sign_with_keys, self._keys)
            acknowledged, failed = await asyncio.wait_for(
                self._send_command_event(client, event, added), timeout=COMMAND_SEND_TIMEOUT,
            )
            if acknowledged:
                log.info("[nostr-dm] inbox relay list published to %d of %d relays",
                         len(acknowledged), len(added))
            else:
                details = ", ".join(
                    f"{relay} {error or 'no acknowledgement'}"
                    for relay, error in failed.items()
                )[:500]
                log.warning("[nostr-dm] no relay accepted the inbox relay list%s",
                            f": {details}" if details else "")
        except Exception as exc:
            log.warning("[nostr-dm] could not publish the inbox relay list: %s", exc)
        finally:
            if client is not None:
                try:
                    await client.shutdown()
                except Exception as exc:
                    log.debug("[nostr-dm] inbox-list relay shutdown failed: %s", exc)

    async def disconnect(self) -> None:
        if self._release_profile_owner is not None:
            self._release_profile_owner()
            self._release_profile_owner = None
        self._command_approvals.clear()
        for _, timer in (*self._pending_messages.values(), *self._pending_files.values()):
            timer.cancel()
        self._pending_messages.clear()
        self._pending_files.clear()
        self._recent_messages.clear()
        self._recent_inbound_wraps.clear()
        self._reply_history = None
        tasks = [*self._tasks, *self._sender_copies]
        for t in tasks:
            t.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
        try:
            await self._client.shutdown()
        except Exception:
            pass

    def get_chat_info(self, chat_id: str) -> dict:
        return {"name": f"nostr:{chat_id[:12]}", "type": "dm", "chat_id": chat_id}

    async def send_typing(self, chat_id: str, metadata=None) -> None:
        return None  # no typing concept over gift wraps

    # ------------------------------------------------------------------
    # inbound pump
    # ------------------------------------------------------------------
    async def _pump(self) -> None:
        while True:
            event_type, event = await self._queue.get()
            try:
                if event_type == "attachment-timeout":
                    await self._finish_pending_file(event)
                elif event_type == "linked-message-timeout":
                    pending = self._pending_messages.pop(event, None)
                    if pending:
                        message, file_ids, explicit, _ = pending[0]
                        await self._deliver_message(message, file_ids, explicit)
                else:
                    await self._dispatch_wrap(event)
            except Exception:
                log.exception("[nostr-dm] a message failed during dispatch")

    async def _dispatch_wrap(self, ev) -> None:
        wrap_id = ev.id().to_hex()
        if wrap_id in self._recent_inbound_wraps:
            return
        try:
            if hasattr(ns, "ReqTarget"):
                ug = await asyncio.to_thread(ns.UnwrappedGift.from_gift_wrap, self._signer, ev)
            else:
                ug = await ns.UnwrappedGift.from_gift_wrap(self._signer, ev)
        except Exception as e:
            log.warning("[nostr-dm] unwrap failed: %s", e)
            return
        rumor = ug.rumor()
        sender = ug.sender().to_hex()
        k = rumor.kind().as_u16()
        content = rumor.content()
        if k not in (7, 14, 15) or sender == self._my_hex:
            return
        tags = _tag_vectors(rumor)
        e_tag_ids = [tag[1] for tag in tags if tag[:1] == ["e"] and len(tag) > 1
                     and _taskify.RUMOR_ID.fullmatch(tag[1])]
        # NIP-25 reactions target the last e-tag. NIP-17 replies name a direct parent.
        if k == 7:
            parent = e_tag_ids[-1] if e_tag_ids else None
            if not parent:
                return
            reaction = {"": "👍", "+": "👍", "-": "👎"}.get(content, content[:100])
            content = f"[The user reacted with {reaction}]"
        else:
            parent = next((tag[1] for tag in tags if len(tag) >= 4 and tag[0] == "e"
                           and tag[3] == "reply" and tag[1] in e_tag_ids),
                          e_tag_ids[0] if e_tag_ids else None)
        subject = next((tag[1] for tag in tags if tag[:1] == ["subject"] and len(tag) > 1), "")
        # freshness gate: relays replay old wraps on reconnect; we only
        # dispatch DMs newer than our boot minus a small clock skew
        rumor_ts = rumor.created_at().as_secs()
        now = time.time()
        if not max(self._boot_ts - 120, now - _delivery_queue.RETENTION_SECONDS) <= rumor_ts <= now + 120:
            log.info("[nostr-dm] skipping stale wrap (age %ds) from %s…", int(time.time()) - rumor_ts, sender[:12])
            return
        role = self._sender_role(sender)
        if role is None:
            log.debug("[nostr-dm] unauthorized sender ignored")
            return
        recipients = [tag[1] for tag in tags if tag[:1] == ["p"] and len(tag) > 1]
        if self._my_hex not in recipients or rumor.author().to_hex() != sender:
            return
        rumor_id = rumor.id()
        if rumor_id is None:
            return
        compute_id = getattr(ns.EventId, "compute", ns.EventId)
        calculated_id = compute_id(rumor.author(), rumor.created_at(), rumor.kind(), rumor.tags(), rumor.content())
        rid = rumor_id.to_hex()
        if rid != calculated_id.to_hex():
            return
        claimed = await asyncio.to_thread(self._delivery_queue.claim_inbound, rid)
        # Remember only validated wraps. The durable rumor receipt still handles
        # rewrapped copies and process restarts.
        self._recent_inbound_wraps[wrap_id] = None
        if len(self._recent_inbound_wraps) > RECENT_INBOUND_WRAP_LIMIT:
            self._recent_inbound_wraps.popitem(last=False)
        if not claimed:
            return
        room_id = None
        if _groups_mod is not None and _groups_mod.is_group_rumor(sender, recipients):
            if self._groups is None or len(set(recipients) | {sender}) > _groups_mod.MAX_GROUP_MEMBERS:
                return
            room_id = self._groups.classify(sender, recipients)
            if room_id is None:
                return
            if subject:
                self._groups.rooms[room_id]["subject"] = subject
        if k == 14 and not content.strip():
            return
        message = _InboundMessage(ev, rumor, k, sender, rid, content, parent, room_id)
        key = (message.chat_id, rid)
        batch_tags = [tag for tag in tags if tag[:2] == ATTACHMENT_BATCH_TAG]
        if k == 15:
            metadata = {tag[0]: tag[1] for tag in tags if len(tag) > 1}
            name = os.path.basename(metadata.get("filename") or "attachment")
            caption = metadata.get("caption") or metadata.get("alt") or ""
            await self._remember_message(message.chat_id, rid, sender, f"[File: {name}] {caption}".strip(), message)
            self._record_group_message(message)
            # Let a waiting comment claim the file before considering a standalone turn.
            claimed = await self._flush_linked_messages(key)
            if ATTACHMENT_BATCH_TAG not in batch_tags and not claimed:
                if caption or not self._defer_message(
                    self._pending_files, key, message, "attachment-timeout", LEGACY_ATTACHMENT_WAIT,
                ):
                    await self._deliver_message(message)
            return
        if k == 14:
            await self._remember_message(message.chat_id, rid, sender, content)
            self._record_group_message(message)
        await self._flush_linked_messages(key)

        # Taskify's caption lists the exact rumor IDs. Older clients link only
        # their final file via the ordinary reply tag.
        file_ids = ()
        explicit = False
        if k == 14 and parent and len(batch_tags) == 1:
            ids = tuple(batch_tags[0][2:])
            if (0 < len(ids) <= MAX_BATCH_FILES and len(set(ids)) == len(ids)
                    and ids[-1] == parent and all(_taskify.RUMOR_ID.fullmatch(item) for item in ids)):
                file_ids = ids
                explicit = True
        if k == 14 and not explicit:
            if not room_id and await self._handle_dm_controls(message, role, tags, e_tag_ids):
                return
            if parent and not MessageEvent(text=content).is_command():
                target = self._recent_messages.get((message.chat_id, parent))
                if target is None or (target.file and target.author == sender):
                    file_ids = (parent,)
        wait_for = file_ids or ((parent,) if k == 7 and parent else ())
        if any((message.chat_id, target_id) not in self._recent_messages for target_id in wait_for):
            if self._defer_message(
                self._pending_messages, key, (message, file_ids, explicit, wait_for),
                "linked-message-timeout", LINKED_MESSAGE_WAIT if explicit else LEGACY_ATTACHMENT_WAIT,
            ):
                return
        await self._deliver_message(message, file_ids, explicit)

    def _gateway_command_allowed(self, sender, canonical):
        from gateway.slash_access import policy_for_chat_type
        from hermes_cli.commands import _is_gateway_available, resolve_command

        command = resolve_command(canonical)
        policy = policy_for_chat_type(self.extra, "dm")
        return bool(command and _is_gateway_available(command) and policy.can_run(sender, canonical))

    async def _send_role_menu(self, message, role):
        from hermes_cli.commands import COMMAND_REGISTRY

        text = _taskify.command_menu(
            role, lambda command: self._gateway_command_allowed(message.sender, command),
            _role_policy.FAMILY_DM_COMMANDS if _role_policy is not None else (),
            COMMAND_REGISTRY,
        )
        await self.send(message.sender, text, reply_to=message.rumor_id, link_reply=True)

    async def _handle_dm_controls(self, message, role, tags, parents):
        sender, content, rid = message.sender, message.content, message.rumor_id
        parts = content.strip().split(maxsplit=1)
        if not parts:
            return True
        invocation = parts[0].lower()
        if invocation == "/command_permissions":
            from hermes_cli.commands import COMMAND_REGISTRY
            names = _taskify.permission_commands(
                role,
                lambda canonical: self._gateway_command_allowed(sender, canonical),
                _role_policy.FAMILY_DM_COMMANDS if _role_policy is not None else (),
                COMMAND_REGISTRY,
            )
            await self.send(sender, "Your authenticated command permissions are ready.",
                            reply_to=rid, link_reply=True,
                            additional_tags=_taskify.permission_tags(role, names))
            return True
        if invocation == "/commands" or (role != "owner" and invocation == "/help"):
            await self._send_role_menu(message, role)
            return True
        if invocation == "/whoami":
            await self.send(sender, f"Your Nostr access role is {role}. Send /commands to see what you can use.",
                            reply_to=rid, link_reply=True)
            return True
        actions = [tag for tag in tags if tag[:1] == [_taskify.ACTION_TAG]]
        if any(tag[2:3] == [COMMAND_APPROVAL_ACTION] for tag in actions):
            response = self._resolve_command_approval(sender, actions, parents, content)
            await self.send(sender, response, reply_to=parents[0] if len(parents) == 1 else rid, link_reply=True)
            return True
        if not actions and sender == self._owner_hex() and len(parents) == 1:
            command = " ".join(content.lower().split())
            choice = next((name for name, text in APPROVAL_COMMAND_TEXT.items() if text == command), None)
            if choice:
                parent = parents[0]
                response = self._resolve_linked_approval(sender, parent, choice)
                await self.send(sender, response, reply_to=parent, link_reply=True)
                return True
        if actions:
            action_error = self._taskify_menus.validate(sender, actions, parents, content)
            if action_error:
                await self.send(sender, action_error, reply_to=rid, link_reply=True)
                return True
        if _role_policy is not None and self._roles is not None:
            role_reply = _role_policy.parse_role_command(content, sender, self._owner_hex())
            if role_reply is not None:
                if role == "owner" and len(parts) > 1 and parts[1].split()[0].lower() in (
                    "family", "friend", "remove",
                ):
                    self._command_catalog_changed.set()
                await self.send(sender, role_reply[:MAX_MESSAGE_LENGTH])
                return True
            if not self._is_native_approval_command(sender, content):
                approval_reply = _role_policy.parse_approval_command(content, sender, self._owner_hex())
                if approval_reply is not None:
                    await self.send(sender, approval_reply[:MAX_MESSAGE_LENGTH])
                    return True
        if role != "friend":
            if content.strip().lower() in ("/sessions", "/resume"):
                self._taskify_requests[(sender, rid)] = "sessions"
            elif actions and parents:
                self._taskify_requests[(sender, rid)] = "action"
            if len(self._taskify_requests) > 128:
                self._taskify_requests.popitem(last=False)
        return False

    async def _remember_message(self, chat_id, rumor_id, author, text, file=None, *, persist=True):
        key = (chat_id, rumor_id)
        text = text[:REPLY_TEXT_LIMIT]
        self._recent_messages[key] = _RecentMessage(author, text, file)
        self._recent_messages.move_to_end(key)
        if len(self._recent_messages) > RECENT_MESSAGE_LIMIT:
            self._recent_messages.popitem(last=False)
        if persist and self._reply_history is not None:
            try:
                await asyncio.to_thread(self._reply_history.remember, chat_id, rumor_id, author, text)
            except (OSError, sqlite3.Error):
                log.warning("[nostr-dm] could not store encrypted reply context")

    def _record_group_message(self, message):
        entry = self._recent_messages.get((message.chat_id, message.rumor_id))
        if message.room_id and entry:
            self._groups.rooms[message.room_id]["backlog"].add(
                message.sender, f"npub…{message.sender[-8:]}", entry.text, rumor_id=message.rumor_id,
            )

    def _defer_message(self, pending, key, value, timeout_type, delay):
        if len(pending) >= MAX_PENDING_MESSAGES:
            return False
        timer = asyncio.get_running_loop().call_later(delay, self._queue.put_nowait, (timeout_type, key))
        pending[key] = (value, timer)
        return True

    async def _finish_pending_file(self, key):
        pending = self._pending_files.pop(key, None)
        if pending:
            await self._deliver_message(pending[0])

    async def _flush_linked_messages(self, arrived):
        chat_id, rumor_id = arrived
        claimed = False
        for key, (request, timer) in list(self._pending_messages.items()):
            message, file_ids, explicit, wait_for = request
            if key[0] != chat_id or rumor_id not in wait_for:
                continue
            if all((chat_id, target_id) in self._recent_messages for target_id in wait_for):
                self._pending_messages.pop(key)
                timer.cancel()
                used_files = await self._deliver_message(message, file_ids, explicit)
                claimed |= rumor_id in used_files
        return claimed

    async def _reply_context(self, chat_id, parent):
        if not parent:
            return {}
        target = self._recent_messages.get((chat_id, parent))
        if target is None and self._reply_history is not None:
            try:
                saved = await asyncio.to_thread(self._reply_history.get, chat_id, parent)
                if saved is not None:
                    target = _RecentMessage(*saved)
            except (OSError, sqlite3.Error):
                log.warning("[nostr-dm] could not load encrypted reply context")
        author = target.author if target else None
        own = author == self._my_hex
        return {
            "reply_to_message_id": parent,
            "reply_to_text": target.text if target else "[Original message unavailable]",
            "reply_to_author_id": author,
            "reply_to_author_name": "Hermes" if own else (f"npub…{author[-8:]}" if author else None),
            "reply_to_is_own_message": own,
        }

    async def _deliver_message(self, message, file_ids=(), explicit=False):
        sender, rid, room_id = message.sender, message.rumor_id, message.room_id
        role = self._sender_role(sender)
        if role is None:
            return ()
        chat_id = message.chat_id
        files = []
        for file_id in file_ids:
            entry = self._recent_messages.get((chat_id, file_id))
            if entry and entry.file and entry.author == sender:
                files.append(entry.file)
        parent = message.parent
        if explicit and files:
            # A caption sent while replying to another message points at the
            # batch for transport. Its files carry the composer's actual reply.
            parent = files[-1].parent or parent
        target = await self._reply_context(chat_id, parent)
        entry = self._recent_messages.get((chat_id, rid))
        text = (entry.text if entry else "[Attachment]") if message.kind == 15 else message.content
        sender_name = f"npub…{sender[-8:]}"
        chat_name = f"nostr {sender[:8]}…"
        room = self._groups.rooms.get(room_id) if room_id else None
        if room_id and room is None:
            return ()
        if room:
            gate, backlog = self._groups.gate, room["backlog"]
            parents = [parent for parent in [message.parent, *(file.parent for file in files)] if parent]
            if message.kind == 7:
                # Emoji content cannot mention the bot or open a group turn by itself.
                if not target.get("reply_to_is_own_message"):
                    return ()
            elif not (target.get("reply_to_is_own_message") or gate.should_dispatch(text, parents, backlog)):
                return ()
            text = gate.strip_leading_mention(text)
            chat_name = f"group {room.get('subject') or room_id[:8]}"
        source = self.build_source(chat_id=chat_id, chat_name=chat_name,
                                   chat_type="group" if room else "dm", user_id=sender, message_id=rid)
        control_text = text if message.kind == 14 and not explicit else ""
        command_event = MessageEvent(text=control_text)
        command = command_event.is_command()
        if room and command and command_event.get_command() == "room":
            await self._handle_group_access(room_id, sender, command_event.get_command_args(), rid)
            return ()
        if role in ("family", "friend") and command:
            name, args = command_event.get_command(), command_event.get_command_args().strip()
            canonical = _role_policy.FAMILY_DM_CANONICAL.get(name)
            allowed = (role == "family" and not room and canonical
                       and _role_policy.family_slash_allowed(name, args)
                       and self._gateway_command_allowed(sender, canonical))
            if allowed and name == "resume" and args:
                allowed = self._taskify_menus.offered(sender, "sessions", args)
                if not allowed:
                    await self.send(sender, "Open /sessions and choose a session listed for this chat.",
                                    reply_to=rid, link_reply=True)
                    return ()
            if not allowed:
                if room:
                    await self.send_group(room_id, "Open a direct chat with Hermes and send /commands.",
                                          reply_to=rid, public=True)
                else:
                    await self.send(sender, "This command is unavailable for your role. Send /commands.",
                                    reply_to=rid, link_reply=True)
                return ()
        if not self._check_loop_guard(chat_id, sender, is_group=bool(room)):
            return ()
        for file in files:
            pending = self._pending_files.pop((chat_id, file.rumor_id), None)
            if pending:
                pending[1].cancel()

        if explicit and len(files) < len(file_ids):
            text += f"\n[Unavailable attachments: {len(file_ids) - len(files)}]"
        if room:
            history = room["backlog"].render(self_name="Hermes", exclude_rumor_id=rid)
            text = (f"[Group conversation context]\n{history}\n\n" if history else "") + text
            text += ("\n\n[Group chat: reply once in this room. Earlier messages are context. "
                     "The current sender is " + sender_name + ".]")
        if message.kind == 15:
            files = [message]
        public_room = bool(room) and not self._group_is_approved(room_id)
        if role == "friend" or public_room:
            if files:
                text += "\n[File contents are unavailable in this chat.]"
            if target:
                author = target["reply_to_author_name"] or "unknown sender"
                text = f"[Referenced message from {author}]\n{target['reply_to_text']}\n\n{text}"
            if public_room and role != "friend":
                text += "\n[This group can use public web research. For files or personal work, suggest a direct chat with Hermes.]"
            await self._reply_as_friend(sender, text, room_id=room_id, reply_to=rid)
            return tuple(file.rumor_id for file in files)

        media_urls, media_types, media_names = [], [], []
        mtype = MessageType.COMMAND if command and not room else MessageType.TEXT
        details = []
        for file in files:
            caption, paths, file_type, mimes = await asyncio.to_thread(
                self._process_file_rumor, file.rumor, file.content, file.rumor_id, role == "owner",
            )
            details.append(caption)
            if paths:
                media_urls.extend(paths)
                media_types.extend(mimes)
                name = next((tag[1] for tag in _tag_vectors(file.rumor)
                             if tag[:1] == ["filename"] and len(tag) > 1), "attachment")
                media_names.extend([os.path.basename(name)] * len(paths))
                if not command and len(media_urls) == len(paths):
                    mtype = file_type
        if details:
            if message.kind == 15 and not room:
                text = details[0]
            else:
                text += "\n\n" + "\n".join(details)
        if role == "family":
            # Preserve the original request and its quote for the owner approval flow.
            prompt = text
            if target:
                prompt = f"[Referenced message]\n{target['reply_to_text']}\n\n{prompt}"
            self._remember_family_prompt(sender, chat_id, rid, prompt)
        event = MessageEvent(
            text=text,
            message_type=mtype,
            user_id=sender,
            user_name=sender_name,
            source=source,
            raw_message=message.wrap,
            message_id=rid,
            media_urls=media_urls,
            media_types=media_types,
            **target,
        )
        # File captions and reactions are ordinary content, even when they
        # contain gateway-looking syntax. Group turns retain their mention semantics.
        event.allow_gateway_control = (message.kind == 14 and not explicit and not room
                                       and (role == "owner" or command))
        if not command:
            event.channel_prompt = self._attachment_prompt(chat_id)
        if hasattr(event, "media_filenames"):
            event.media_filenames = media_names
        if hasattr(event, "media_text_inlined"):
            event.media_text_inlined = [False] * len(media_urls)
        if role == "family" and not room and control_text and not command:
            # Let trusted family members answer their own clarification prompts
            # without enabling the gateway's general DM control intercepts.
            runner = getattr(self, "gateway_runner", None)
            clarify = getattr(runner, "_hm_clarify_reply", None)
            if clarify is not None and _role_policy.has_all_tools_allowance(sender):
                if await clarify(event, source, self._source_session_key(source)) is not None:
                    return ()
        await self._dispatch_as_sender(event, sender)
        return tuple(file.rumor_id for file in files)

    def _voice_allowed(self, peer):
        return self._sender_role(peer) in ("owner", "family")

    async def _voice_dispatch(self, peer, text):
        if not self._voice_allowed(peer) or not self._check_loop_guard(peer, peer, is_group=False):
            return
        rid = "voice-" + os.urandom(16).hex()
        source = self.build_source(chat_id=peer, chat_name=f"nostr {peer[:8]}…",
                                   chat_type="dm", user_id=peer, message_id=rid)
        if self._sender_role(peer) == "family":
            self._remember_family_prompt(peer, peer, rid, text)
        # Hermes gates clause-by-clause PCM on voice input. This transcript
        # already has text and intentionally carries no attachment.
        event = MessageEvent(text=text, message_type=MessageType.VOICE, user_id=peer,
                             user_name=f"npub…{peer[-8:]}", source=source, raw_message=self._voice_turn(peer),
                             message_id=rid, media_urls=[], media_types=[])
        event.allow_gateway_control = False
        event.channel_prompt = "Live voice call. Give a concise spoken answer."
        await self._dispatch_as_sender(event, peer)

    def _voice_turn(self, chat_id):
        turn = self._voice_module.current.get() if self._voice_module else None
        if turn and turn.call.service is self._voice and turn.call.peer == chat_id:
            return turn
        return None

    @contextmanager
    def claim_admission_turn(self, event, raw):
        # Hermes can drain several queued DM rows on one task. Bind the
        # in-memory call only for its own row, even across an interruption.
        module = self._voice_module
        if module is None:
            yield
            return
        turn = raw if isinstance(raw, module.Turn) and raw.call.service is self._voice else None
        token = module.current.set(turn)
        try:
            yield
        finally:
            module.current.reset(token)

    @staticmethod
    def _voice_busy_notice(content):
        # Hermes sends the busy acknowledgement through the same send() as
        # the answer, before the interrupted turn has even finished draining.
        try:
            from agent.i18n import t
        except ImportError:
            return content.startswith("⚡ Interrupting current task")
        for key in ("interrupting", "queued", "steered", "steered_subagents",
                    "redirected", "subagent_working", "compressing"):
            head = t(f"gateway.busy.{key}_head")
            if head and content.startswith(head):
                return True
        return False

    def _should_auto_tts_for_chat(self, chat_id):
        turn = self._voice_turn(chat_id)
        if turn:
            return not getattr(turn.call.service, "phonon", None)
        return super()._should_auto_tts_for_chat(chat_id)

    def _wants_auto_tts(self, event, *args, **kwargs):
        # The call owns fallback synthesis. Never also generate a Blossom voice message.
        if self._voice_turn(event.source.chat_id):
            return False
        return super()._wants_auto_tts(event, *args, **kwargs)

    def supports_streaming_tts(self, chat_id, audio_format):
        turn = self._voice_turn(chat_id)
        return bool(turn and turn.active() and not getattr(turn.call.service, "phonon", None)
                    and audio_format.channels == 1 and audio_format.sample_width == 2)

    async def begin_streaming_tts(self, chat_id, audio_format, metadata=None):
        if not self.supports_streaming_tts(chat_id, audio_format):
            return None
        turn = self._voice_turn(chat_id)
        turn.audio_format = audio_format
        turn.chat_id = chat_id
        return turn

    async def write_streaming_tts(self, handle, chunk):
        await handle.write(chunk, handle.audio_format.sample_rate)

    async def finish_streaming_tts(self, handle, *, interrupted=False):
        if interrupted:
            await self.abort_streaming_tts(handle)
        elif handle.active():
            await handle.push(None)

    async def abort_streaming_tts(self, handle, error=None):
        if handle.call.turn is handle:
            handle.call.interrupt()

    async def _dispatch_as_sender(self, event, sender):
        token = (_role_policy.set_actor(sender, owner=self._owner_hex(), conversation=event.source.chat_id)
                 if _role_policy is not None else None)
        try:
            await self.handle_message(event)
        finally:
            if token is not None:
                _role_policy.reset_actor(token)

    def _is_native_approval_command(self, sender, content):
        if (sender != self._owner_hex() or _role_policy is None
                or not _role_policy.is_gateway_approval_command(content)):
            return False
        try:
            from tools.approval import has_blocking_approval
        except ImportError:
            return False
        if not hasattr(self, "_source_session_key"):
            return False
        source = self.build_source(chat_id=sender, chat_type="dm", user_id=sender)
        return has_blocking_approval(self._source_session_key(source))

    def _resolve_command_approval(self, sender, actions, parents, content):
        if sender != self._owner_hex():
            return "Command approvals are owner-only."
        if len(actions) != 1 or len(parents) != 1:
            return "This command approval reply is invalid."
        parent = parents[0]
        action = actions[0]
        decision = action[4] if len(action) in (5, 6) else ""
        request_id = action[5] if len(action) == 6 else None
        if (action[:4] != [_taskify.ACTION_TAG, _taskify.VERSION, COMMAND_APPROVAL_ACTION, parent]
                or not _taskify.RUMOR_ID.fullmatch(parent) or decision not in APPROVAL_COMMAND_TEXT):
            return "This command approval reply is invalid."
        if request_id is not None:
            if (not FAMILY_APPROVAL_ID.fullmatch(request_id) or decision == "session"
                    or content != f"{APPROVAL_COMMAND_TEXT[decision]} {request_id}"):
                return "This family approval reply is invalid."
            return _role_policy.decide_family_request(request_id, decision == "approve", card=(sender, parent))
        if content != APPROVAL_COMMAND_TEXT[decision]:
            return "This command approval reply is invalid."
        return self._resolve_native_card(sender, parent, decision)

    def _resolve_linked_approval(self, sender, parent, decision):
        if (sender, parent) in self._command_approvals:
            return self._resolve_native_card(sender, parent, decision)
        try:
            request_id = _role_policy._approval_store().find_card(sender, parent) if _role_policy else None
        except (OSError, ValueError):
            return "Approval storage is unavailable. The operation is still blocked."
        if not request_id:
            return "This approval card is unavailable. Review the current approval prompt or send /pending."
        if decision == "session":
            return "Family requests are approved one operation at a time. Reply /approve to this card."
        return _role_policy.decide_family_request(request_id, decision == "approve", card=(sender, parent))

    def _resolve_native_card(self, sender, parent, decision):
        binding = self._command_approvals.get((sender, parent))
        if binding is None:
            return "This command approval is no longer pending."
        session_key, request_id, choices, requester, room, full_access = binding
        choice = COMMAND_APPROVAL_DECISIONS[decision]
        if choice not in choices:
            return "This approval prompt does not offer that decision."
        if choice != "deny" and (
            requester and self._sender_role(requester) != "family"
            or full_access and not _role_policy.has_all_tools_allowance(requester)
            or room and not self._group_is_approved(room)
        ):
            self._command_approvals.pop((sender, parent), None)
            return "Access changed after this approval was requested. Ask Hermes to start a new request."
        try:
            from tools.approval import resolve_gateway_approval_card
        except ImportError:
            return "This Hermes gateway cannot handle approval buttons."
        if not resolve_gateway_approval_card(
            session_key, choice, request_id, actor_id=sender, extra=self.config.extra,
        ):
            return "Hermes could not apply this decision. The request may have expired or already been answered."
        self._command_approvals.pop((sender, parent), None)
        return {"approve": "Command approved once.", "session": "Command approved for this session.",
                "deny": "Command denied."}[decision]

    async def _send_family_approval(self, owner, request):
        request_id = request["id"]
        head = f"🔔 **Hermes family approval {request_id}**"
        instructions = f"Reply `/approve {request_id}` to run it once, or `/deny {request_id}` to cancel."
        deadline = f"Buttons expire after {_role_policy.APPROVAL_CARD_TTL_SEC // 60} minutes."
        text = f"{head}\n\n{instructions}\n{deadline}\n\n{_role_policy._approval_dm_text(request)}"
        return await self.send(owner, text, family_approval_id=request_id)

    async def _reply_as_friend(self, sender, content, room_id=None, reply_to=None):
        token = _role_policy.set_actor(sender, owner=self._owner_hex(), conversation=room_id or sender)
        try:
            reply = await asyncio.to_thread(_role_policy.run_friend_turn, content, sender)
        finally:
            _role_policy.reset_actor(token)
        reply = reply or "(no reply)"
        if room_id:
            await self.send_group(room_id, reply, reply_to=reply_to, public=True)
        else:
            for offset in range(0, len(reply), MAX_MESSAGE_LENGTH):
                await self.send(sender, reply[offset:offset + MAX_MESSAGE_LENGTH],
                                reply_to=reply_to, link_reply=True)

    def _process_file_rumor(self, rumor, content: str, rumor_id: str, is_owner: bool = False):
        """Stream verified media to a private file before exposing it to Hermes."""
        path = None
        try:
            tags = {tag[0]: tag[1] for tag in _tag_vectors(rumor)
                    if len(tag) > 1}
            is_url = content.startswith(("https://", "http://"))
            url = content if is_url else tags.get("url", "")
            name = os.path.basename(tags.get("filename") or "attachment.bin")
            mime = (tags.get("file-type") or _mimetype_for(name)).strip().lower()
            text_caption = (tags.get("caption") or tags.get("alt") or "") if is_url else content
            enc = (tags.get("encryption-algorithm") or "").lower()
            key, nonce = b"", b""
            if enc:
                if enc != "aes-gcm":
                    raise ValueError("Unsupported attachment encryption")
                key = bytes.fromhex(tags.get("decryption-key", ""))
                nonce = bytes.fromhex(tags.get("decryption-nonce", ""))
                if len(key) not in (16, 24, 32) or not 8 <= len(nonce) <= 128:
                    raise ValueError("Invalid attachment decryption parameters")

            is_audio = _is_audio_mime(mime)
            is_image = _is_image_mime(mime)
            label = "audio" if is_audio else ("image" if is_image else "file")
            suffix = os.path.splitext(name)[1]
            if not re.fullmatch(r"\.[A-Za-z0-9]{1,16}", suffix):
                suffix = ".bin"
            private_origins = self._owner_private_origins if is_owner else frozenset()
            origins = self._attachment_origins | private_origins
            limit = (self._owner_attachment_bytes if is_owner
                     else _network.DEFAULT_RESTRICTED_ATTACHMENT_MIB * 1024 * 1024)
            expected_size = int(tags["size"]) if tags.get("size") else None
            if expected_size is not None and not 0 < expected_size <= limit:
                raise ValueError("Invalid attachment size")

            digest = hashlib.sha256()
            tail = b""
            decryptor = Cipher(algorithms.AES(key), modes.GCM(nonce)).decryptor() if enc else None
            with tempfile.NamedTemporaryFile(prefix="nostr-k15-", suffix=suffix,
                                             dir=self._media_dir, delete=False) as file:
                path = file.name

                def write(chunk):
                    nonlocal tail
                    digest.update(chunk)
                    if decryptor is None:
                        file.write(chunk)
                    else:
                        buffered = tail + chunk
                        if len(buffered) > 16:
                            file.write(decryptor.update(buffered[:-16]))
                        tail = buffered[-16:]

                _network.stream_https(
                    url, write, origins=origins, limit=limit + (16 if enc else 0),
                    timeout=300 if is_owner else 60, private_origins=private_origins,
                )
                if tags.get("x") and digest.hexdigest() != tags["x"].lower():
                    raise ValueError("Attachment checksum mismatch")
                if decryptor is not None:
                    file.write(decryptor.finalize_with_tag(tail))
                if expected_size is not None and expected_size != file.tell():
                    raise ValueError("Attachment size mismatch")
            kind = MessageType.VOICE if is_audio else (MessageType.PHOTO if is_image else MessageType.DOCUMENT)
            return f"[{label}: {name}] {text_caption}".strip(), [path], kind, [mime]
        except Exception:
            if path is not None:
                self._remove_attachment(path)
            log.info("[nostr-dm] attachment %.12s could not be downloaded or verified", rumor_id)
            return "[Attachment unavailable]", [], MessageType.TEXT, []

    def _remove_attachment(self, value):
        path = Path(value)
        if path.parent == self._media_dir and path.name.startswith("nostr-k15-"):
            try:
                path.unlink(missing_ok=True)
            except OSError:
                log.warning("[nostr-dm] could not remove a staged attachment")

    async def on_processing_complete(self, event, outcome):
        if str(getattr(outcome, "value", outcome)).lower() != "cancelled":
            for path in event.media_urls or ():
                self._remove_attachment(path)
        await super().on_processing_complete(event, outcome)

    def _expire_attachments(self):
        cutoff = time.time() - 24 * 3600
        for path in self._media_dir.glob("nostr-k15-*"):
            try:
                if path.lstat().st_mtime < cutoff:
                    self._remove_attachment(path)
            except FileNotFoundError:
                pass

    async def _attachment_janitor(self):
        while True:
            await asyncio.sleep(1800)
            try:
                await asyncio.to_thread(self._expire_attachments)
            except OSError:
                log.warning("[nostr-dm] attachment cleanup could not complete")

    def _owner_hex(self) -> Optional[str]:
        return self._configured_owner or None

    # ------------------------------------------------------------------
    # bot-to-bot loop guard (per-conversation dispatch budget)
    # ------------------------------------------------------------------
    def _check_loop_guard(self, key: str, sender: str, is_group: bool) -> bool:
        """True when this dispatch may proceed. Budgets non-owner traffic per
        conversation; on the transition into cooldown, DMs the owner once via
        the approval-proxy channel. Never raises — a guard bug must not take
        message intake down with it."""
        if self._loop_guard is None:
            return True
        try:
            owner = self._owner_hex() or ""
            allowed, entered, reason = self._loop_guard.check(key, is_owner=sender == owner)
            if allowed:
                return True
            what = "group" if is_group else "DM"
            log.warning(
                "[nostr-dm] loop guard: suppressed %s dispatch from %s… (%s)",
                what, sender[:12], reason,
            )
            if entered and _role_policy is not None:
                _role_policy.approval_proxy().notify_owner(
                    f"🛑 Bot loop guard: {self._loop_guard.max_events} messages in "
                    f"{self._loop_guard.window_sec}s from …{sender[-12:]} in a "
                    f"{'group' if is_group else 'DM'} — dispatch paused "
                    f"{self._loop_guard.cooldown_sec}s. (Replying to another bot? "
                    f"Tell me to pause it or remove its access.)",
                )
            return False
        except Exception as e:
            log.warning("[nostr-dm] loop guard check failed (fail-open): %s", e)
            return True

    # ------------------------------------------------------------------
    # group chat handling (NIP-17 multi-p-tag rooms, Taskify-compatible)
    # ------------------------------------------------------------------
    def _group_is_approved(self, room_id):
        return bool(_role_policy is not None and _role_policy.group_is_approved(self._owner_hex(), room_id))

    async def _handle_group_access(self, room_id, sender, args, reply_to):
        choice = args.strip().lower()
        if choice in {"allow", "deny"} and sender == self._owner_hex() and _role_policy is not None:
            try:
                _role_policy.set_group_access(sender, room_id, approved=choice == "allow")
                if choice == "deny":
                    await asyncio.to_thread(self._delivery_queue.discard_room, room_id)
                    await asyncio.to_thread(_role_policy._approval_store().revoke,
                                            conversation=room_id, cancel_pending=True)
            except (OSError, ValueError, TypeError, sqlite3.Error):
                await self.send_group(room_id, "Hermes couldn't save this room's access setting.",
                                      reply_to=reply_to, public=True)
                return
        if self._group_is_approved(room_id):
            reply = "Private tools are enabled for these members. Their results are visible to everyone in this room."
        else:
            reply = ("This group can chat and use public web research. Use a direct chat for private work. "
                     "The owner can enable private tools for these members with `@Hermes /room allow`.")
        await self.send_group(room_id, reply, reply_to=reply_to, public=True)

    def _remember_family_prompt(self, actor, conversation, message_id, prompt):
        self._family_prompts[(actor, conversation, message_id)] = prompt[:2000]
        if len(self._family_prompts) > 512:
            self._family_prompts.popitem(last=False)

    def _family_prompt(self, actor, conversation):
        message_id = _role_policy._bound_session_env("HERMES_SESSION_MESSAGE_ID")
        return self._family_prompts.get((actor, conversation, message_id), "")

    async def _resume_family_request(self, rec: dict) -> None:
        """Retry an owner-approved operation only in the original conversation."""
        actor = str(rec.get("actor") or "").strip().lower()
        prompt = str(rec.get("prompt") or "").strip()
        if not actor or not prompt or self._sender_role(actor) != "family":
            return
        tool = str(rec.get("tool") or "")
        room_id = str(rec.get("room_id") or "").strip().lower()
        conversation = room_id or actor
        if rec.get("conversation") != conversation:
            return
        in_room = bool(room_id) and self._groups is not None and room_id in self._groups.rooms
        if room_id and (not in_room or not self._group_is_approved(room_id)):
            return
        # the grant is the authority, not the request: read its live budget
        grant = next((g for g in _role_policy._approval_store().grants()
                      if g.get("id") == rec.get("id") and g.get("actor") == actor
                      and g.get("tool") == tool and g.get("conversation") == conversation), {})
        if not grant:
            return
        note = (
            f"[Owner approved one exact '{tool}' operation ({rec.get('id')}). "
            "Retry the original request using the same arguments. Changed arguments require a new approval.]"
        )
        message_id = f"approval-{rec['id']}"
        if in_room:
            room = self._groups.rooms[room_id]
            source = self.build_source(
                chat_id=room_id,
                chat_name=f"group {room.get('subject') or room_id[:8]}",
                chat_type="group", user_id=actor, message_id=message_id,
            )
        else:
            source = self.build_source(
                chat_id=actor, chat_name=f"nostr {actor[:8]}…",
                chat_type="dm", user_id=actor, message_id=message_id,
            )
        self._remember_family_prompt(actor, conversation, message_id, prompt)
        event = MessageEvent(
            text=f"{note}\n\nEarlier request from this user:\n{prompt}",
            message_type=MessageType.TEXT,
            user_id=actor,
            user_name=f"npub…{actor[-8:]}",
            source=source,
            raw_message=None,
            message_id=message_id,
            media_urls=[],
            media_types=[],
        )
        event.allow_gateway_control = False
        event.channel_prompt = self._attachment_prompt(conversation)
        log.info("[nostr-dm] resuming approved request %s (%s) for …%s in %s",
                 rec.get("id"), tool, actor[-8:], "room" if in_room else "DM")
        try:
            await self._dispatch_as_sender(event, actor)
        except Exception as e:
            log.warning("[nostr-dm] resume of %s failed: %s", rec.get("id"), e)

    # ------------------------------------------------------------------
    # relay discovery (NIP-17: kind 10050; NIP-65: kind 10002)
    # ------------------------------------------------------------------
    async def _target_relays(self, recipient_hex: str) -> List[str]:
        now = time.time()
        cached = self._inbox_relay_cache.get(recipient_hex)
        if cached and now - self._inbox_cache_ts.get(recipient_hex, 0) < 3600:
            return cached
        found: List[str] = []
        probe = self._relays_client or self._client
        timeout = timedelta(seconds=10)
        try:
            events = await _fetch_events(
                probe, ns.Filter().kind(ns.Kind(10050)).author(ns.PublicKey.parse(recipient_hex)).limit(1),
                timeout,
            )
            for ev in events:
                if ev.author().to_hex() != recipient_hex or ev.kind().as_u16() != 10050 or not ev.verify():
                    continue
                for vec in _tag_vectors(ev):
                    if vec and vec[0] == "relay" and len(vec) > 1:
                        found.append(vec[1].strip())
                break
        except Exception as e:
            log.debug("[nostr-dm] 10050 lookup failed for %s: %s", recipient_hex[:10], e)
        # NIP-65 fallback
        if not found:
            try:
                events = await _fetch_events(
                    probe, ns.Filter().kind(ns.Kind(10002)).author(ns.PublicKey.parse(recipient_hex)).limit(1),
                    timeout,
                )
                evs = sorted(events, key=lambda e: e.created_at().as_secs(), reverse=True)
                for ev in evs:
                    if ev.author().to_hex() != recipient_hex or ev.kind().as_u16() != 10002 or not ev.verify():
                        continue
                    for vec in _tag_vectors(ev):
                        if vec and vec[0] == "relay" and len(vec) > 1:
                            # NIP-65: relay/perm; perm optional. write/read both acceptable for DM delivery
                            url = vec[1].strip()
                            if url not in found:
                                found.append(url)
                    break
            except Exception as e:
                log.warning("[nostr-dm] 10002 lookup failed: %s", e)
        fallback = self._fallback_relays or DEFAULT_RELAYS
        approved = [*fallback, *self._peer_relays, *_taskify.DISCOVERY_RELAYS]
        discovered = _network.approved_peer_relays(found, approved)
        out = list(dict.fromkeys(discovered + fallback))
        self._inbox_relay_cache[recipient_hex] = out
        self._inbox_cache_ts[recipient_hex] = now
        return out

    # ------------------------------------------------------------------
    # send
    # ------------------------------------------------------------------
    async def send_model_picker(
        self, chat_id, providers, current_model, current_provider, session_key,
        on_model_selected, metadata=None,
    ) -> SendResult:
        """Use Hermes's authenticated provider list; selections re-enter the gateway as /model."""
        if self._groups is not None and chat_id in self._groups.rooms:
            return SendResult(success=False, error="Picker unavailable in group chats.")
        content, options = _taskify.model_listing(
            providers, current_model, current_provider, MAX_MESSAGE_LENGTH,
        )
        if not options:
            return SendResult(success=False, error="No models available.")
        return await self.send(chat_id, content, metadata=metadata, picker=("model", options))

    async def _send_exec_approval_prompt(self, prompt) -> SendResult:
        """Bridge a gateway-owned request to the NIP-17 rumor that displays it."""
        chat_id = _normalize_pubkey_hex(prompt.chat_id)
        owner = self._owner_hex()
        if not owner or not prompt.session_key or not prompt.request_id:
            return SendResult(success=False, error="No bound owner DM approval")

        choices = frozenset(prompt.choices)
        family_notice = ""
        requester = room_id = ""
        full_access = False
        if chat_id != owner:
            from approval.gate import list_gateway_approval_authority

            room = self._groups.rooms.get(chat_id) if self._groups else None
            chat_type = "group" if room else "dm"
            requester = next((
                entry.get("requester_id") for entry in list_gateway_approval_authority(prompt.session_key)
                if entry.get("request_id") == prompt.request_id and entry.get("chat_type") == chat_type
            ), "")
            if not requester or self._sender_role(requester) != "family":
                return SendResult(success=False, error="No verified family requester for this approval")
            full_access = _role_policy.has_all_tools_allowance(requester)
            if room:
                bound = requester in room["members"] and self._group_is_approved(chat_id) and full_access
                room_id = chat_id
            else:
                bound = requester == chat_id
            if not bound:
                return SendResult(success=False, error="No bound family chat for this approval")
            choices &= {"once", "deny"}
            origin = "a family group chat" if room else "the family DM"
            family_notice = f"Requested in {origin} for {_role_policy._actor_label(requester)}.\n\n"

        instructions = "Reply `/approve` to run it once, or `/deny` to cancel."
        fence = "`" * max(3, 1 + max(map(len, re.findall(r"`+", prompt.command)), default=0))
        from gateway.platforms.base_exec_approval import approval_timeout_seconds

        seconds = approval_timeout_seconds()
        scale, unit = next((scale, unit) for scale, unit in ((3600, "hour"), (60, "minute"), (1, "second"))
                           if seconds % scale == 0)
        count = seconds // scale
        window = f"{count} {unit}" + ("" if count == 1 else "s")
        deadline = f"If you don't answer within {window} it will NOT run."
        reason = prompt.description
        if prompt.smart_denied:
            reason = f"{reason}\n\nSmart DENY: owner override applies to this one operation only."
        session_hint = f"\n{NATIVE_SESSION_HINT}" if "session" in choices else ""
        full = (f"⚠️ **Hermes wants to run a command that needs your OK**\n\n"
                f"{instructions}\n{deadline}{session_hint}\n\n{family_notice}Why it was flagged: {reason}\n"
                f"{fence}\n{prompt.command}\n{fence}")
        # Never put an Approve button beside a clipped command or a Deny-only gateway prompt.
        if "once" not in choices or len(full) > MAX_MESSAGE_LENGTH:
            try:
                from tools.approval import restrict_gateway_approval_card_to_deny
            except ImportError:
                return SendResult(success=False, error="Gateway approval display cannot be verified")
            restrict_gateway_approval_card_to_deny(prompt.session_key, prompt.request_id)
            if chat_id != owner:
                return SendResult(success=False, error="The complete family command could not be shown for approval")
            text = "Reply `/deny` to cancel.\n\n" + prompt.text
            return await self.send(owner, text, metadata={"is_approval_prompt": True})

        return await self.send(
            owner, full, metadata={"is_approval_prompt": True},
            command_approval=(prompt.session_key, prompt.request_id, choices, requester, room_id, full_access),
        )

    async def send(self, chat_id: str, content: str, reply_to: Optional[str] = None,
                   metadata: Optional[Dict[str, Any]] = None, *, picker=None,
                   link_reply: bool = False, command_approval=None, family_approval_id=None,
                   additional_tags=()) -> SendResult:
        turn = self._voice_turn(chat_id)
        if turn and not (picker or command_approval or family_approval_id or additional_tags
                         or (metadata or {}).get("is_approval_prompt")):
            if not turn.active() or self._voice_busy_notice(content):
                return SendResult(success=True)
            try:
                turn.call.record("Hermes", content)
                await turn.speak(content)
                return SendResult(success=True)
            except Exception as exc:
                log.warning("Voice playback failed (%s), delivering text in DM", type(exc).__name__)
        if (metadata or {}).get("is_approval_prompt") and _normalize_pubkey_hex(chat_id) != self._owner_hex():
            return SendResult(success=False, error="Native approval prompts require the configured owner's DM")
        # group room chat_id (64-hex sha256, not a pubkey) -> group fanout
        if _groups_mod is not None and self._groups is not None:
            cid = (chat_id or "").strip().lower()
            if (len(cid) == 64 and all(c in "0123456789abcdef" for c in cid)
                    and cid in self._groups.rooms):
                return await self.send_group(cid, content, reply_to=reply_to, metadata=metadata)
        try:
            rp_hex = _normalize_pubkey_hex(chat_id)
            rp = ns.PublicKey.parse(rp_hex)
            sh = self._my_hex
            text = content[:MAX_MESSAGE_LENGTH]
            request = (rp_hex, reply_to)
            request_kind = self._taskify_requests.get(request)
            if picker is None and request_kind == "sessions":
                options = _taskify.session_options(text)
                if options:
                    picker = ("sessions", options)
            tags = [ns.Tag.parse(tag) for tag in additional_tags]
            if picker:
                tags.append(ns.Tag.parse([_taskify.MENU_TAG, _taskify.VERSION, picker[0]]))
            if command_approval:
                # Identical prompts raised in the same second must have different rumor IDs.
                tags.append(ns.Tag.parse(["taskify-approval-request", command_approval[1]]))
            if (link_reply or picker or request_kind == "action") and reply_to and _taskify.RUMOR_ID.fullmatch(reply_to):
                tags.append(ns.Tag.parse(["e", reply_to]))
            created_at = int(time.time())
            builder = _private_msg_rumor(rp, text).tags(tags).custom_created_at(ns.Timestamp.from_secs(created_at))
            unsigned = _unsigned(builder, ns.PublicKey.parse(sh))
            rumor_id = unsigned.id().to_hex()
            if family_approval_id:
                if rp_hex != self._owner_hex() or len(content) > MAX_MESSAGE_LENGTH:
                    return SendResult(success=False, error="Family approval card requires the owner and full review text")
                if not _role_policy._approval_store().bind_card(
                    family_approval_id, rp_hex, rumor_id, created_at + _role_policy.APPROVAL_CARD_TTL_SEC,
                ):
                    return SendResult(success=False, error="Family approval request is no longer pending")
            if command_approval or (metadata or {}).get("is_approval_prompt"):
                if command_approval:
                    self._command_approvals[(rp_hex, rumor_id)] = command_approval
                    while len(self._command_approvals) > 128:
                        self._command_approvals.popitem(last=False)
                try:
                    relays = await asyncio.wait_for(self._target_relays(rp_hex), timeout=2)
                except asyncio.TimeoutError:
                    relays = self._fallback_relays or DEFAULT_RELAYS
                # The gateway's approval timer is live. Do not queue stale prompts for retry.
                await _publish_recipient_wrap(self._signer, rp_hex, unsigned, relays)
                await self._persist_sender_copy(unsigned, rp_hex)
                await self._remember_message(rp_hex, rumor_id, sh, text, persist=False)
                return SendResult(success=True, message_id=rumor_id)
            relays = await self._target_relays(rp_hex)
            if picker:
                # Picker state lives in this gateway process. Report immediate delivery so
                # the gateway can fall back to a readable listing if a menu cannot be sent.
                with self._taskify_menus.publishing(rp_hex, picker[0], rumor_id, picker[1]):
                    await _publish_recipient_wrap(self._signer, rp_hex, unsigned, relays)
                await self._persist_sender_copy(unsigned, rp_hex)
            else:
                failure = await self._publish_multiple_recipients(unsigned, [rp_hex], {rp_hex: relays})
                if failure:
                    self._taskify_requests.pop(request, None)
                    return SendResult(success=False, message_id=rumor_id, error=failure)
            self._taskify_requests.pop(request, None)
            await self._remember_message(rp_hex, rumor_id, sh, text, persist=not family_approval_id)
            return SendResult(success=True, message_id=rumor_id)
        except Exception as e:
            log.error("[nostr-dm] send failed: %s", e)
            return SendResult(success=False, error=str(e))

    def _sender_relays(self):
        return self._fallback_relays or DEFAULT_RELAYS

    async def _build_sender_copy(self, rumor):
        wrap = await _build_recipient_wrap(self._signer, self._my_hex, rumor, self._sender_relays())
        return self._my_hex, wrap.as_json()

    async def _persist_sender_copy(self, rumor, recipient):
        if recipient == self._my_hex:
            return
        rumor_id = rumor.id().to_hex()
        # Picker and approval recipients are acknowledged inline, so only their sender copy is queued.
        copy = await self._build_sender_copy(rumor)
        await asyncio.to_thread(self._delivery_queue.enqueue, rumor_id, [copy])
        self._schedule_sender_copy(rumor_id)

    def _schedule_sender_copy(self, rumor_id):
        task = asyncio.create_task(self._publish_sender_copy(rumor_id))
        self._sender_copies.add(task)
        task.add_done_callback(self._sender_copies.discard)

    async def _publish_sender_copy(self, rumor_id):
        try:
            await _attempt_queued_delivery(
                self._delivery_queue, self._signer, (rumor_id, self._my_hex), self._sender_relays(),
            )
        except (OSError, sqlite3.Error):
            log.warning("[nostr-dm] sender copy remains queued for retry")

    async def _publish_multiple_recipients(self, rumor, recipients, routes=None, *, room=None) -> Optional[str]:
        """Persist all recipient copies before sending, then report immediate acknowledgements."""
        if not recipients:
            return "There are no remote recipients for this message"
        routes = routes or {}
        rumor_id = rumor.id().to_hex()

        async def prepare(recipient):
            relays = routes.get(recipient)
            if relays is None:
                relays = await self._target_relays(recipient)
            if await asyncio.to_thread(self._delivery_queue.acknowledged, (rumor_id, recipient)):
                return recipient, relays, None
            wrap = await _build_recipient_wrap(self._signer, recipient, rumor, relays)
            return recipient, relays, wrap.as_json()

        preparations = asyncio.gather(*(prepare(recipient) for recipient in recipients))
        sender_copy = None
        if self._my_hex in recipients:
            deliveries = await preparations
        else:
            deliveries, sender_copy = await asyncio.gather(preparations, self._build_sender_copy(rumor))
        if room and not self._group_is_approved(room):
            return "Private replies require room approval"
        wraps = [(recipient, event) for recipient, _, event in deliveries if event is not None]
        await asyncio.to_thread(
            self._delivery_queue.enqueue, rumor_id, wraps, room, sender_copy=sender_copy,
        )
        accepted = await asyncio.gather(*(
            _attempt_queued_delivery(
                self._delivery_queue, self._signer, (rumor_id, recipient), relays,
                room_allowed=self._group_is_approved,
            )
            for recipient, relays, _ in deliveries
        ))
        pending = accepted.count(False)
        if sender_copy and pending < len(recipients):
            self._schedule_sender_copy(rumor_id)
        if pending:
            return f"{pending} of {len(recipients)} recipient copies are queued for retry"
        return None

    async def _retry_pending_deliveries(self):
        while True:
            try:
                keys = await asyncio.to_thread(self._delivery_queue.ready)
                for key in keys:
                    relays = self._sender_relays() if key[1] == self._my_hex else await self._target_relays(key[1])
                    await _attempt_queued_delivery(
                        self._delivery_queue, self._signer, key, relays,
                        room_allowed=self._group_is_approved,
                    )
            except Exception:
                log.exception("[nostr-dm] delivery retry sweep failed")
            await asyncio.sleep(5)

    async def send_image(self, chat_id: str, image_url: str, caption: Optional[str] = None,
                         reply_to: Optional[str] = None, metadata=None) -> SendResult:
        if image_url.startswith("file:"):
            uri = urlsplit(image_url)
            if uri.netloc not in ("", "localhost"):
                return SendResult(success=False, error="Local images must use this chat's attachment folder")
            return await self.send_image_file(chat_id, unquote(uri.path), caption, reply_to, metadata)
        text = (caption + "\n" if caption else "") + image_url
        return await self.send(chat_id, text, reply_to=reply_to, metadata=metadata)

    # ------------------------------------------------------------------
    # outbound media (kind-15 file messages, Taskify/0xchat-compatible)
    # ------------------------------------------------------------------
    def _export_directory(self, chat_id):
        chat = _normalize_pubkey_hex(chat_id)
        if not _taskify.RUMOR_ID.fullmatch(chat):
            raise ValueError("An authenticated chat is required to prepare attachments")
        root = _private_state_dir(Path(self._delivery_queue.path).parent.resolve() / "exports")
        return _private_state_dir(root / chat)

    def _attachment_prompt(self, chat_id):
        try:
            directory = self._export_directory(chat_id)
        except (OSError, ValueError):
            return ""
        return (f"To send a file to this chat, save the finished file directly in {directory} and call "
                "send_attachment with that path. When a tool returns a newly generated file elsewhere, "
                "copy its output into this folder before sending. Never stage private configuration or secrets.")

    async def _deliver_media_attachments(self, event, media_files, local_files, **kwargs):
        # Distinguish paths coming from the model's reply from the gateway's auto-TTS output.
        kwargs["metadata"] = {**kwargs["metadata"], "_nostr_model_media": True}
        return await super()._deliver_media_attachments(event, media_files, local_files, **kwargs)

    async def _upload_blossom(self, ct: bytes, ct_sha256: str, timeout: int = 120,
                              retention: str = "standard") -> str:
        """PUT raw AES-GCM ciphertext to Blossom; returns the blob URL.

        The kind-24242 ``retention`` tag selects the BUD-06 standard policy,
        which is the default, or its protected policy. The ``expiration`` tag
        limits only this upload authorization, never the stored blob.
        """
        if retention not in BLOSSOM_RETENTION:
            raise ValueError("Blossom retention must be 'standard' or 'protected'")
        auth_tags = [["t", "upload"], ["x", ct_sha256], ["retention", retention],
                     ["expiration", str(int(time.time()) + 86400)]]
        unsigned = (ns.EventBuilder(ns.Kind(24242), "Upload Blob")
                    .tags([ns.Tag.parse(t) for t in auth_tags])
                    .custom_created_at(ns.Timestamp.from_secs(int(time.time()))))
        signed = (unsigned.finalize(self._signer) if hasattr(unsigned, "finalize")
                  else unsigned.sign_with_keys(self._keys))
        auth_event = {
            "id": signed.id().to_hex(),
            "pubkey": self._my_hex,
            "created_at": signed.created_at().as_secs(),
            "kind": signed.kind().as_u16(),
            "tags": _tag_vectors(signed),
            "content": signed.content(),
            "sig": signed.signature(),
        }
        b64 = base64.urlsafe_b64encode(
            json.dumps(auth_event, separators=(",", ":")).encode()).decode().rstrip("=")
        # Use the configured Blossom endpoint without publishing peer-supplied locations.
        proc = await asyncio.to_thread(
            subprocess.run,
            ["curl", "--disable", "--silent", "--show-error", "--fail", "-X", "PUT",
             f"{BLOSSOM_SERVER}/upload", "-H", f"Authorization: Nostr {b64}",
             "-H", "Content-Type: application/octet-stream", "--data-binary", "@-",
             "--max-time", str(timeout)],
            input=ct, capture_output=True, timeout=timeout + 10, check=True,
        )
        resp = proc.stdout
        j = json.loads(resp)
        url = j.get("url") or ""
        srv_hash = (j.get("sha256") or "").lower()
        if srv_hash and srv_hash != ct_sha256:
            raise ValueError(f"blossom hash mismatch: server={srv_hash[:12]} local={ct_sha256[:12]}")
        url.encode("ascii")  # force non-ASCII garbage to fail here, not at wrap time
        return url

    def _record_expiring_blob(self, ct_sha256: str) -> None:
        """Append an uploaded audio blob to the local expiry ledger.

        The kind-24242 ``expiration`` tag applies only to the upload AUTH token. The
        ``retention`` tag chooses Blossom's standard or protected policy. Generated voice
        replies are intentionally transient, so their hashes are also recorded here and
        replayed through the supported ``DELETE /<sha256>`` endpoint. Best-effort: a ledger
        write failure must never fail the send.
        """
        ledger = os.path.join(
            os.environ.get("HERMES_HOME", os.path.expanduser("~/.hermes")),
            "nostr_audio_blobs.jsonl",
        )
        try:
            os.makedirs(os.path.dirname(ledger), exist_ok=True)
            with open(ledger, "a") as fh:
                fh.write(json.dumps({"sha": ct_sha256, "uploaded": int(time.time())}) + "\n")
        except Exception as e:
            log.warning("[nostr-dm] could not ledger audio blob %s for expiry: %s",
                        ct_sha256[:12], e)

    def _k15_tags(self, path: str, mime: str, key: bytes, iv: bytes,
                  ct_sha256: str, pt_len: int) -> List[List[str]]:
        tags = [
            ["file-type", mime],
            ["encryption-algorithm", "aes-gcm"],
            ["decryption-key", key.hex()],
            ["decryption-nonce", iv.hex()],
            ["x", ct_sha256],
            ["size", str(pt_len)],
            ["filename", os.path.basename(path)],
        ]
        if _is_image_mime(mime):
            try:
                from PIL import Image as _Image
                with _Image.open(path) as im:
                    tags.append(["dim", f"{im.width}x{im.height}"])
            except Exception:
                pass
        return tags

    async def _send_file_msg(self, chat_id: str, path: str, caption: Optional[str],
                             reply_to: Optional[str], group: bool,
                             file_name: Optional[str] = None,
                             expire_after_ttl: bool = False,
                             retention: str = "standard", generated_voice: bool = False) -> SendResult:
        """Shared kind-15 file-message sender (DM or group fanout)."""
        from cryptography.hazmat.primitives.ciphers.aead import AESGCM as _GCM
        try:
            cid = _normalize_pubkey_hex(chat_id)
            group = group or bool(self._groups and cid in self._groups.rooms)
            if group:
                if self._groups is None or cid not in self._groups.rooms:
                    return SendResult(success=False, error=f"unknown group room {cid[:12]}")
                if not self._group_is_approved(cid):
                    return SendResult(success=False, error="Send files in a direct chat or an approved room")
                room = self._groups.rooms[cid]
                members = sorted(set(room["members"]) | {self._my_hex})
            else:
                members = [cid]

            directory = self._export_directory(cid)
            voice_dir = Path(tempfile.gettempdir()).resolve() / "hermes_voice"
            candidate = Path(path)
            if generated_voice and candidate.parent.resolve() == voice_dir and _AUTO_VOICE_NAME.fullmatch(candidate.name):
                directory, path = voice_dir, str(voice_dir / candidate.name)
            limit = getattr(self, "_owner_attachment_bytes", _network.DEFAULT_OWNER_ATTACHMENT_MIB * 1024 * 1024)
            pt = await asyncio.to_thread(_attachment_exports.read_prepared_file, directory, path, limit)
            fname = file_name or os.path.basename(path)
            if expire_after_ttl:
                pt, fname = await asyncio.to_thread(_compact_voice, pt, fname)
            key, iv = os.urandom(32), os.urandom(16)
            ct = _GCM(key).encrypt(iv, pt, None)
            ct_sha = hashlib.sha256(ct).hexdigest()
            url = await self._upload_blossom(ct, ct_sha, retention=retention)
            mime = _mimetype_for(fname)
            # The retention tag chooses the server policy. Voice replies additionally use the
            # local expiry ledger because their generated audio is transient by design.
            if expire_after_ttl and _is_audio_mime(mime):
                self._record_expiring_blob(ct_sha)
            extra_tags = self._k15_tags(path, mime, key, iv, ct_sha, len(pt))
            extra_tags[6][1] = fname  # honour caller-provided file_name
            if caption:
                extra_tags.extend([["caption", caption], ["alt", caption]])

            tag_list = [["p", m] for m in members] + list(extra_tags)
            subject = (room.get("subject") if group else None)
            if subject:
                tag_list.append(["subject", subject])
            if reply_to and _taskify.RUMOR_ID.fullmatch(reply_to):
                tag_list.append(["e", reply_to, "", "reply"])
            # NIP-17 file rumors use kind 15 and carry the attachment metadata as tags.
            builder = (ns.EventBuilder(ns.Kind(15), url)
                        .tags([ns.Tag.parse(t) for t in tag_list])
                        .custom_created_at(ns.Timestamp.from_secs(int(time.time()))))
            unsigned = _unsigned(builder, ns.PublicKey.parse(self._my_hex))
            rumor_id = unsigned.id().to_hex()

            recipients = [member for member in members if member != self._my_hex]
            failure = await self._publish_multiple_recipients(unsigned, recipients, room=cid if group else None)
            if failure:
                return SendResult(success=False, message_id=rumor_id, error=failure)
            await self._remember_message(cid, rumor_id, self._my_hex,
                                   f"[File: {fname}] {caption or ''}".strip())
            if group:
                room["backlog"].add(self._my_hex, "Hermes", f"[file] {fname}",
                                    rumor_id=rumor_id, is_bot=True)
            log.info("[nostr-dm] kind-15 sent: %s -> %s (%d ct bytes, rumor %s)",
                     fname, chat_id[:12], len(ct), rumor_id[:12])
            return SendResult(success=True, message_id=rumor_id)
        except Exception as e:
            log.error("[nostr-dm] kind-15 send failed for %s: %s",
                      os.path.basename(path), e)
            return SendResult(success=False, error=str(e))

    async def send_image_file(self, chat_id: str, image_path: str, caption: Optional[str] = None,
                              reply_to: Optional[str] = None,
                              metadata: Optional[Dict[str, Any]] = None, **kwargs) -> SendResult:
        mt = _mimetype_for(image_path)
        if _is_image_mime(mt):
            return await self._send_file_msg(chat_id, image_path, caption, reply_to, group=False,
                                             retention=kwargs.get("retention", "standard"))
        return await self.send_document(
            chat_id, image_path, caption=caption, reply_to=reply_to, metadata=metadata,
            retention=kwargs.get("retention", "standard"))

    async def send_video(self, chat_id: str, video_path: str, caption: Optional[str] = None,
                         reply_to: Optional[str] = None,
                         metadata: Optional[Dict[str, Any]] = None, **kwargs) -> SendResult:
        return await self._send_file_msg(chat_id, video_path, caption, reply_to, group=False,
                                         retention=kwargs.get("retention", "standard"))

    async def send_voice(self, chat_id: str, audio_path: str, caption: Optional[str] = None,
                         reply_to: Optional[str] = None,
                         metadata: Optional[Dict[str, Any]] = None, **kwargs) -> SendResult:
        """Voice reply: ship the audio as a Taskify kind-15 encrypted attachment.

        Nostr has no native voice-bubble concept, so a spoken reply is just an audio/*
        file message that Taskify renders with its player. Both gateway auto-TTS paths
        converge here: ``play_tts()`` defaults to ``send_voice()`` (voice input), and the
        runner's ``_deliver_voice_reply()`` calls it directly (``/voice all``).
        """
        if self._voice_turn(chat_id) and not (metadata or {}).get("_nostr_model_media"):
            return SendResult(success=True)
        # expire_after_ttl: TTS voice replies are the ONLY uploads that get swept. Everything
        # else (photos, documents, audio sent as a file) keeps the server's own retention.
        return await self._send_file_msg(chat_id, audio_path, caption, reply_to,
                                         group=False, expire_after_ttl=True,
                                         generated_voice=not (metadata or {}).get("_nostr_model_media"))

    async def send_document(self, chat_id: str, file_path: str, caption: Optional[str] = None,
                            file_name: Optional[str] = None, reply_to: Optional[str] = None,
                            metadata: Optional[Dict[str, Any]] = None, **kwargs) -> SendResult:
        return await self._send_file_msg(chat_id, file_path, caption, reply_to, group=False,
                                         file_name=file_name,
                                         retention=kwargs.get("retention", "standard"))

    async def send_group(self, room_id: str, content: str, reply_to: Optional[str] = None,
                         metadata: Optional[Dict[str, Any]] = None, *, public: bool = False) -> SendResult:
        """Send a group message: 0xchat-style rumor with ALL members as p-tags
        (Taskify useDmSend convention), gift-wrapped to every member minus self,
        plus a self-wrap. reply_to adds an e-tag to the parent rumor id."""
        try:
            if self._groups is None or room_id not in self._groups.rooms:
                return SendResult(success=False, error=f"unknown group room {room_id[:12]}")
            if not public and not self._group_is_approved(room_id):
                return SendResult(success=False, error="Private replies require room approval")
            room = self._groups.rooms[room_id]
            members = sorted(set(room["members"]) | {self._my_hex})
            sh = self._my_hex
            # build rumor tags: p-tags for ALL members (incl. self), e-tag, subject
            # (kind 14 carries the private message; kind 1 is a public note,
            # which Taskify group UI ignores — root cause of the silent reply bug)
            tag_list: List[List[str]] = [[ "p", m] for m in members]
            if reply_to:
                tag_list.append(["e", reply_to])
            if room.get("subject"):
                tag_list.append(["subject", room["subject"]])
            builder = (ns.EventBuilder(ns.Kind(14), content[:MAX_MESSAGE_LENGTH])
                        .tags([ns.Tag.parse(t) for t in tag_list])
                        .custom_created_at(ns.Timestamp.from_secs(int(time.time()))))
            unsigned = _unsigned(builder, ns.PublicKey.parse(sh))
            rumor_id = unsigned.id().to_hex()
            recipients = [member for member in members if member != sh]
            failure = await self._publish_multiple_recipients(unsigned, recipients, room=None if public else room_id)
            if failure:
                return SendResult(success=False, message_id=rumor_id, error=failure)
            # record our own reply in the room backlog for context + reply-gating
            room["backlog"].add(sh, "Hermes", content[:MAX_MESSAGE_LENGTH], rumor_id=rumor_id, is_bot=True)
            await self._remember_message(room_id, rumor_id, sh, content)
            return SendResult(success=True, message_id=rumor_id)
        except Exception as e:
            log.error("[nostr-dm] group send failed: %s", e)
            return SendResult(success=False, error=str(e))


# ---------------------------------------------------------------------------
# registration
# ---------------------------------------------------------------------------

def check_requirements() -> bool:
    if not NOSTR_SDK_AVAILABLE:
        log.warning("[nostr-dm] nostr-sdk import failed: %s", NOSTR_SDK_VERSION)
        return False
    return True


def _env_enablement() -> Optional[dict]:
    if not os.getenv("NOSTR_DM_NSEC"):
        return None
    return {"enabled": True}


def _standalone_send(pconfig=None, chat_id: str = "", message: str = "", **kwargs) -> dict:
    """Out-of-process cron delivery: open a one-shot client and send."""
    try:
        secret = _get_scoped_secret("NOSTR_DM_NSEC")
        if not secret:
            return {"error": "NOSTR_DM_NSEC not set"}
        keys = _keys_from_secret(secret)
        signer = _sdk_signer(keys)
        rp = ns.PublicKey.parse(_normalize_pubkey_hex(chat_id))
        builder = _private_msg_rumor(rp, message[:MAX_MESSAGE_LENGTH]) \
            .custom_created_at(ns.Timestamp.from_secs(int(time.time())))
        unsigned = _unsigned(builder, keys.public_key())
        relays_env = _get_scoped_secret("NOSTR_DM_RELAYS") or ",".join(DEFAULT_RELAYS)
        relays = [r.strip() for r in relays_env.split(",") if r.strip()]

        async def deliver():
            queue = await asyncio.to_thread(_outbox_for, keys.public_key().to_hex())
            rumor_id = unsigned.id().to_hex()
            recipient = rp.to_hex()
            wrap = await _build_recipient_wrap(signer, recipient, unsigned, relays)
            await asyncio.to_thread(queue.enqueue, rumor_id, [(recipient, wrap.as_json())])
            if await _attempt_queued_delivery(queue, signer, (rumor_id, recipient), relays):
                return {"success": True, "message_id": rumor_id}
            return {"error": "The message is queued for relay retry", "message_id": rumor_id}

        return asyncio.run(deliver())
    except Exception as e:
        return {"error": f"nostr standalone send failed: {e}"}


def register(ctx) -> None:
    # register the role-policy pre_tool_call hook once (module-level callback
    # receives the authenticated sender and adapter owner from the dispatch context.
    if _role_policy is not None:
        _role_policy.set_hook_registered(False)
        try:
            registered = ctx.register_hook("pre_tool_call", _role_policy._module_level_pre_tool_call)
            if registered is False:
                raise RuntimeError("Hermes rejected the role hook")
        except Exception:
            log.exception("[nostr-dm] role hook registration failed. Restricted senders will be refused.")
        else:
            _role_policy.set_hook_registered(registered if registered is not None else True)
    # Audiobook requests: friends get this ONE narrow tool instead of terminal.
    # It validates the attachment and queues it; a cron worker renders and sends
    # the m4b back as a kind-15 file message (see ~/.hermes/scripts/
    # friend_audiobook_worker.py and the friend-audiobook-requests skill).
    try:
        from .audiobook_requests import register_audiobook_tool
        register_audiobook_tool(ctx)
    except Exception as e:
        log.warning("[nostr-dm] audiobook_request tool not registered: %s", e)
    try:
        from .attachment_tools import register_attachment_tool
        register_attachment_tool(ctx)
    except Exception as e:
        log.warning("[nostr-dm] send_attachment tool not registered: %s", e)
    ctx.register_platform(
        name=PLATFORM_NAME,
        label="Nostr (NIP-17 DM)",
        adapter_factory=lambda cfg: NostrDmAdapter(cfg, getattr(ctx, "media", None)),
        check_fn=check_requirements,
        required_env=["NOSTR_DM_NSEC", "NOSTR_DM_OWNER_NPUB"],
        install_hint="Install 'nostr-sdk>=0.45.2,<0.46' through the Hermes package manager",
        env_enablement_fn=_env_enablement,
        cron_deliver_env_var="NOSTR_DM_HOME_CHANNEL",
        allowed_users_env="NOSTR_DM_OWNER_NPUB",
        standalone_sender_fn=_standalone_send,
        max_message_length=MAX_MESSAGE_LENGTH,
        emoji="🦩",
        platform_hint=(
            "You are communicating via encrypted Nostr NIP-17 direct messages "
            "(Taskify app). Markdown renders as plain text — keep formatting "
            "simple: plain prose, short lists, no tables. Links are fine. "
            "Keep replies reasonably concise."
        ),
    )
