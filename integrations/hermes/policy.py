"""Per-user role policy for the nostr-dm adapter.

Roles (stored in ~/.hermes/nostr_roles.json, managed via owner DM commands):
  owner  — full access (the configured owner key). Manages roles.
  family — trusted household member: same main agent, with routine tools
           available immediately and other tools approved per operation.
  friend — isolated assistant: chat + web-search/extract ONLY. No terminal,
           no file access, no Nextcloud, no memory/cron/skills/delegation.

Tool enforcement runs in a plugin pre_tool_call hook. The acting user's
pubkey is resolved at message-dispatch time (adapter) into a ContextVar,
which asyncio.to_thread propagates into the tool-call thread where hooks run.
"""

from __future__ import annotations

import asyncio
import fcntl
import hashlib
import json
import math
import logging
import os
import re
import sys
import tempfile
import threading
import time
from contextlib import contextmanager
from contextvars import ContextVar
from types import ModuleType
from typing import Dict, Optional

log = logging.getLogger(__name__)

try:
    from hermes_constants import get_hermes_home, hermes_home_key
except ImportError:
    ROLES_DIR = os.environ.get("HERMES_HOME", os.path.expanduser("~/.hermes"))
    hermes_home_key = None
else:
    ROLES_DIR = os.fspath(get_hermes_home())
ROLES_FILE = os.path.join(ROLES_DIR, "nostr_roles.json")

ROLES = ("owner", "family", "friend")
_REVOKED_ROLE = "revoked"

# Per-user tool allowances: granted with `/role allow <npub> <tool>` by the
# owner. A family user with an allowance for a gated tool gets to use it
# WITHOUT the owner-approval handshake (owner pre-approval by explicit grant).
# A named MCP server can also receive a standing allowance for direct chats.
ALLOWANCE_FILE = os.path.join(ROLES_DIR, "nostr_allowances.json")
ALL_TOOLS_ALLOWANCE = "all-tools"

# Hermes can reload the hook's module while existing adapter instances and turns live on.
# Keep only the live bindings outside Hermes' reloadable plugin namespace.
_runtime = vars(sys.modules.setdefault("_taskify_nostr_gateway_state", ModuleType("_taskify_nostr_gateway_state")))
_actor_context = _runtime.setdefault(
    "actor_context", ContextVar("nostr_actor_context", default=(None, None, "", None))
)
_profile_owners = _runtime.setdefault("owners", {})
_profile_hooks = _runtime.setdefault("hooks", {})
_owner_lock = _runtime.setdefault("owner_lock", threading.Lock())


def set_actor(hex_pk: Optional[str], *, owner: Optional[str] = None, conversation: str = "") -> object:
    return _actor_context.set((hex_pk, owner, conversation, _profile_key()))


def reset_actor(token) -> None:
    _actor_context.reset(token)


def get_actor() -> Optional[str]:
    actor = _current_actor_context()[0]
    if actor:
        return actor
    if _bound_session_env("HERMES_SESSION_PLATFORM") in ("nostr", "nostr-friend"):
        return _gateway_actor() or None
    return None


def get_conversation() -> str:
    """The authenticated Nostr chat or group room for the current agent turn."""
    platform = _bound_session_env("HERMES_SESSION_PLATFORM")
    if platform == "nostr" and _bound_session_env("HERMES_SESSION_CHAT_TYPE") == "group":
        return _bound_session_env("HERMES_SESSION_CHAT_ID")
    conversation = _current_actor_context()[2]
    if conversation:
        return conversation
    if platform in ("nostr", "nostr-friend"):
        return _bound_session_env("HERMES_SESSION_CHAT_ID")
    return ""


def _current_actor_context():
    actor, owner, conversation, profile = _actor_context.get()
    if profile is not None and profile == _profile_key():
        return actor, owner, conversation
    return None, None, ""


def _profile_key() -> str:
    return hermes_home_key() if hermes_home_key is not None else os.path.realpath(ROLES_DIR)


def bind_profile_owner(owner: str, approvals=None):
    """Keep the live adapter's owner and approval delivery callbacks for this profile."""
    profile = _profile_key()
    binding = (owner, approvals)
    with _owner_lock:
        _profile_owners[profile] = binding

    def release():
        with _owner_lock:
            if _profile_owners.get(profile) is binding:
                del _profile_owners[profile]

    return release


def restricted_role(hex_pk: Optional[str]) -> Optional[str]:
    """The stored restricted role of a pubkey, or None (owner/unknown)."""
    if not hex_pk:
        return None
    return _store().get(hex_pk)


class RoleStoreUnavailable(RuntimeError):
    """Role assignments could not be read reliably."""


class RoleStore:
    """JSON-backed pubkey-to-role map with atomic writes."""

    def __init__(self, path: str = ROLES_FILE):
        self.path = path
        self._cache: Dict[str, str] = {}
        self._version = None
        self._lock = threading.Lock()

    def _load(self) -> None:
        try:
            stat = os.stat(self.path)
        except FileNotFoundError as exc:
            if self._version is not None:
                raise RoleStoreUnavailable("The role file disappeared") from exc
            return
        except OSError as exc:
            raise RoleStoreUnavailable("The role file is unavailable") from exc
        version = (stat.st_ino, stat.st_mtime_ns, stat.st_size)
        if version == self._version:
            return
        try:
            with open(self.path) as file:
                data = json.load(file)
            if not isinstance(data, dict) or any(
                not re.fullmatch(r"[0-9a-fA-F]{64}", key) or role not in ("family", "friend", _REVOKED_ROLE)
                for key, role in data.items()
            ):
                raise ValueError("Invalid role assignments")
        except (ValueError, OSError) as exc:
            raise RoleStoreUnavailable("The role file could not be read") from exc
        self._cache = {key.lower(): role for key, role in data.items()}
        self._version = version

    def get(self, hex_pk: str) -> Optional[str]:
        with self._lock:
            self._load()
            role = self._cache.get(hex_pk.strip().lower())
            return role if role != _REVOKED_ROLE else None

    def is_revoked(self, hex_pk: str) -> bool:
        with self._lock:
            self._load()
            return self._cache.get(hex_pk.strip().lower()) == _REVOKED_ROLE

    def all_non_owner(self) -> Dict[str, str]:
        with self._lock:
            self._load()
            return {pk: role for pk, role in self._cache.items() if role != _REVOKED_ROLE}

    def set(self, hex_pk: str, role: str, *, seed: bool = False) -> bool:
        hex_pk = hex_pk.strip().lower()
        if role not in ("family", "friend", _REVOKED_ROLE) or not re.fullmatch(r"[0-9a-f]{64}", hex_pk):
            return False
        lock_path = os.fspath(self.path) + ".lock"
        with self._lock, os.fdopen(os.open(lock_path, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600), "r+") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            self._load()
            data = dict(self._cache)
            if seed and hex_pk in data:
                return False
            data[hex_pk] = role
            parent = os.path.dirname(self.path) or "."
            with tempfile.NamedTemporaryFile(mode="w", dir=parent, prefix=".nostr-roles-", delete=False) as tmp:
                try:
                    json.dump(data, tmp, indent=1)
                    tmp.close()
                    os.replace(tmp.name, self.path)
                finally:
                    if os.path.exists(tmp.name):
                        os.unlink(tmp.name)
            self._load()
        return True

    def remove(self, hex_pk: str) -> bool:
        return self.set(hex_pk, _REVOKED_ROLE)


class Allowances:
    """JSON-backed per-user allowances for built-in tools and named MCP servers."""

    def __init__(self, path: str = ALLOWANCE_FILE):
        self.path = path
        self._cache: Dict[str, set] = {}
        self._version = None
        self._lock = threading.Lock()

    def _load(self) -> None:
        try:
            stat = os.stat(self.path)
        except OSError:
            self._cache, self._version = {}, None
            return
        version = (stat.st_ino, stat.st_mtime_ns, stat.st_size)
        if version == self._version:
            return
        try:
            with open(self.path) as f:
                raw = json.load(f)
            allow = {}
            for pk, tools in (raw or {}).items():
                pk = str(pk).strip().lower()
                if pk and isinstance(tools, list):
                    names = {_allowance_key(t) for t in tools if isinstance(t, str) and t.strip()}
                    if names:
                        allow[pk] = names
            self._cache, self._version = allow, version
        except (OSError, ValueError, AttributeError):
            self._cache, self._version = {}, None

    def has(self, hex_pk: str, tool_name: str) -> bool:
        with self._lock:
            self._load()
            return _allowance_key(tool_name) in self._cache.get(hex_pk.strip().lower(), ())

    def all(self) -> Dict[str, set]:
        with self._lock:
            self._load()
            return {pk: set(t) for pk, t in self._cache.items()}

    def clear(self, hex_pk: str) -> None:
        with self._lock:
            try:
                with open(self.path) as f:
                    data = json.load(f)
            except FileNotFoundError:
                self._cache, self._version = {}, None
                return
            if hex_pk not in data:
                return
            data.pop(hex_pk)
            self._write(data)

    def _write(self, data: dict) -> None:
        parent = os.path.dirname(self.path) or "."
        with tempfile.NamedTemporaryFile(mode="w", dir=parent, prefix=".nostr-allowances-", delete=False) as tmp:
            try:
                json.dump(data, tmp, indent=1)
                tmp.close()
                os.replace(tmp.name, self.path)
            finally:
                if os.path.exists(tmp.name):
                    os.unlink(tmp.name)
        self._version = None
        self._load()

    def set(self, hex_pk: str, tool_name: str, granted: bool) -> bool:
        hex_pk = hex_pk.strip().lower()
        tool_name = _allowance_key(tool_name)
        if not hex_pk or not tool_name:
            return False
        with self._lock:
            self._load()
            try:
                with open(self.path) as f:
                    data = json.load(f) or {}
            except FileNotFoundError:
                data = {}
            if not isinstance(data, dict):
                raise ValueError("Invalid standing allowances")
            existing = data.get(hex_pk, [])
            if not isinstance(existing, list) or not all(isinstance(name, str) for name in existing):
                raise ValueError("Invalid standing allowances for this account")
            tools = {_allowance_key(name) for name in existing}
            if granted:
                tools.add(tool_name)
            else:
                tools.discard(tool_name)
            if tools:
                data[hex_pk] = sorted(tools)
            else:
                data.pop(hex_pk, None)
            self._write(data)
        return True


_ALLOWANCES: Optional[Allowances] = None


def _allowance_key(name: str) -> str:
    name = name.strip()
    kind, _, server = name.partition(":")
    if kind.casefold() == "mcp" and server:
        return f"mcp:{server}"
    return name.lower()


def _allowances() -> Allowances:
    global _ALLOWANCES
    if _ALLOWANCES is None:
        _ALLOWANCES = Allowances()
    return _ALLOWANCES


def has_all_tools_allowance(actor: str) -> bool:
    """Whether this account has a standing grant for all tools. Callers verify the family role."""
    return _allowances().has(actor, ALL_TOOLS_ALLOWANCE)


def group_is_approved(owner: str, room: str) -> bool:
    return bool(owner and _allowances().has(owner, f"room:{room}"))


def set_group_access(owner: str, room: str, approved: bool) -> None:
    _allowances().set(owner, f"room:{room}", granted=approved)


# ---------------------------------------------------------------------------
# owner approvals for blocked family-role tool calls
#
# A family sender's gated call is blocked, and the owner is paged. Before this
# store existed the page was inert: nothing could be approved, so every gated
# request died whether the owner answered or not. A page now carries a request
# id plus WHAT was attempted, the owner answers /approve <id> or /deny <id> from
# the same DM, and an approval mints a short-lived grant that lets that one
# tool through for that one sender on the retry.
# ---------------------------------------------------------------------------

PENDING_FILE = os.path.join(ROLES_DIR, "nostr_pending_approvals.json")

# A bare DM word (no slash) answers an open request — but only while one IS open,
# so an ordinary "yes"/"no" in conversation is never swallowed.
_APPROVE_WORDS = {"approve", "approved", "yes", "ok", "allow"}
_DENY_WORDS = {"deny", "denied", "no", "ignore", "decline", "reject", "refuse"}

APPROVAL_TTL_SEC = 900     # an approval stays usable this long after the decision
APPROVAL_CARD_TTL_SEC = 900
APPROVAL_MAX_USES = 1
APPROVAL_SCOPE_VERSION = 2
_PENDING_KEEP = 40         # decided requests retained for context (newest win)

# Args are summarised for the owner's page, never dumped raw: anything keyed like
# a credential is masked before it leaves the process.
_SECRET_KEY_HINTS = (
    "password", "passwd", "secret", "token", "nsec", "private", "api_key",
    "apikey", "credential", "card", "cvc", "otp", "recovery",
)


def _operation(actor, tool, args, conversation):
    """Return a digest of the exact JSON call and a review copy with credential fields masked."""
    def mask(value):
        if isinstance(value, dict):
            return {
                key: "[redacted]" if any(hint in str(key).lower() for hint in _SECRET_KEY_HINTS) else mask(item)
                for key, item in value.items()
            }
        if isinstance(value, list):
            return [mask(item) for item in value]
        return value

    args = {} if args is None else args
    if not isinstance(args, dict):
        raise ValueError("Expected a tool argument object")
    canonical = json.dumps([actor, tool, conversation, args], sort_keys=True,
                           ensure_ascii=True, allow_nan=False, separators=(",", ":"))
    review = json.dumps(mask(args), sort_keys=True, ensure_ascii=True)
    if len(review) > 40_000:
        raise ValueError("This operation is too large to review in one message")
    return hashlib.sha256(canonical.encode()).hexdigest(), review


class ApprovalStore:
    """Pending approvals + the short-lived grants they mint (one small JSON file)."""

    def __init__(self, path: str = PENDING_FILE):
        self.path = path
        self._lock = threading.Lock()

    def _read(self) -> dict:
        try:
            with open(self.path) as file:
                raw = json.load(file)
        except FileNotFoundError:
            return {"seq": 0, "requests": [], "grants": []}
        if not isinstance(raw, dict):
            raise ValueError("Invalid approval state")
        return {
            "seq": int(raw.get("seq") or 0),
            "requests": [r for r in (raw.get("requests") or []) if isinstance(r, dict)],
            "grants": [g for g in (raw.get("grants") or []) if isinstance(g, dict)],
        }

    @contextmanager
    def _transaction(self):
        parent = os.path.dirname(self.path) or "."
        os.makedirs(parent, exist_ok=True)
        with self._lock:
            fd = os.open(self.path + ".lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
            with os.fdopen(fd, "r+") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX)
                yield

    def _write(self, data: dict) -> None:
        parent = os.path.dirname(self.path) or "."
        with tempfile.NamedTemporaryFile(mode="w", dir=parent, prefix=".nostr-approval-", delete=False) as tmp:
            try:
                json.dump(data, tmp, indent=1)
                tmp.flush()
                os.fsync(tmp.fileno())
                tmp.close()
                os.replace(tmp.name, self.path)
            finally:
                if os.path.exists(tmp.name):
                    os.unlink(tmp.name)

    @staticmethod
    def _prune(data: dict, now: float) -> None:
        data["requests"] = [
            r for r in data["requests"]
            if r.get("status") == "pending"
            or now - float(r.get("decided_at") or r.get("created_at") or 0) < 86400
        ][-_PENDING_KEEP:]
        data["grants"] = [
            g for g in data["grants"]
            if float(g.get("expires_at") or 0) > now and int(g.get("remaining") or 0) > 0
        ]

    def create(self, actor: str, tool: str, action: str = "", args=None,
               room_id: str = "", prompt: str = "", conversation: str = "") -> dict:
        now = time.time()
        actor = actor.strip().lower()
        if not actor or not conversation:
            raise ValueError("The sender and conversation must be known")
        fingerprint, review = _operation(actor, tool, args, conversation)
        with self._transaction():
            data = self._read()
            self._prune(data, now)
            data["seq"] = int(data.get("seq") or 0) + 1
            rec = {
                "id": f"{data['seq']:04x}",
                "actor": (actor or "").strip().lower(),
                "tool": tool,
                "action": action,
                "args": review,
                "operation": fingerprint,
                "conversation": conversation,
                "scope_version": APPROVAL_SCOPE_VERSION,
                "prompt": (prompt or "").strip()[:2000],
                "room_id": room_id or "",
                "created_at": now,
                "decided_at": 0,
                "status": "pending",
            }
            data["requests"].append(rec)
            self._write(data)
            return rec

    def pending(self) -> list:
        with self._transaction():
            data = self._read()
            return [r for r in data["requests"] if r.get("status") == "pending"]

    def find(self, request_id: str) -> Optional[dict]:
        rid = (request_id or "").strip().lower().lstrip("#")
        with self._transaction():
            for r in self._read()["requests"]:
                if r.get("id") == rid and r.get("status") == "pending":
                    return dict(r)
        return None

    def bind_card(self, request_id: str, owner: str, message_id: str, expires_at: int) -> bool:
        with self._transaction():
            data = self._read()
            rec = next((r for r in data["requests"] if r.get("id") == request_id
                        and r.get("status") == "pending"), None)
            if rec is None:
                return False
            rec["card"] = {"owner": owner, "message_id": message_id, "expires_at": expires_at}
            self._write(data)
            return True

    def find_card(self, owner: str, message_id: str):
        with self._transaction():
            return next((r["id"] for r in self._read()["requests"]
                         if (r.get("card") or {}).get("owner") == owner
                         and r["card"].get("message_id") == message_id), None)

    def decide(self, request_id: str, approve: bool, minutes: Optional[float] = None, *, card=None):
        """(request, grant|None): mark the request and mint a grant when approved."""
        now = time.time()
        if minutes is not None and (not math.isfinite(minutes) or not 0 < minutes <= 1440):
            raise ValueError("Approval duration must be between 0 and 1440 minutes")
        ttl = APPROVAL_TTL_SEC if minutes is None else max(1.0, minutes * 60)
        rid = (request_id or "").strip().lower().lstrip("#")
        with self._transaction():
            data = self._read()
            rec = next((r for r in data["requests"]
                        if r.get("id") == rid and r.get("status") == "pending"), None)
            if rec is None:
                return None, None
            if card:
                binding = rec.get("card") or {}
                if ((binding.get("owner"), binding.get("message_id")) != card
                        or float(binding.get("expires_at") or 0) <= now):
                    raise ValueError("This approval card expired. Use /pending to review the outstanding request.")
            if approve and (rec.get("scope_version") != APPROVAL_SCOPE_VERSION
                            or not (rec.get("operation") and rec.get("conversation"))):
                raise ValueError("This older request needs to be submitted again for exact review")
            rec["status"] = "approved" if approve else "denied"
            rec["decided_at"] = now
            grant = None
            if approve:
                grant = {
                    "id": rec["id"],
                    "actor": rec.get("actor", ""),
                    "tool": rec.get("tool", ""),
                    "expires_at": now + ttl,
                    "operation": rec["operation"],
                    "conversation": rec["conversation"],
                    "scope_version": APPROVAL_SCOPE_VERSION,
                    "remaining": APPROVAL_MAX_USES,
                }
                data["grants"].append(grant)
            self._prune(data, now)
            self._write(data)
            return dict(rec), (dict(grant) if grant else None)

    def consume(self, actor: str, tool: str, args, conversation: str) -> Optional[str]:
        """Consume one exact grant only when its persisted removal succeeds."""
        who = (actor or "").strip().lower()
        if not who or not conversation:
            return None
        fingerprint, _ = _operation(who, tool, args, conversation)
        now = time.time()
        with self._transaction():
            data = self._read()
            grant = next((g for g in data["grants"]
                          if g.get("actor") == who and g.get("tool") == tool
                          and g.get("scope_version") == APPROVAL_SCOPE_VERSION
                          and g.get("conversation") == conversation
                          and g.get("operation") == fingerprint
                          and float(g.get("expires_at") or 0) > now
                          and int(g.get("remaining") or 0) > 0), None)
            if grant is None:
                return None
            grant["remaining"] = int(grant["remaining"]) - 1
            self._write(data)
            return str(grant.get("id") or "")

    def grants(self) -> list:
        now = time.time()
        with self._transaction():
            return [
                g for g in self._read()["grants"]
                if g.get("scope_version") == APPROVAL_SCOPE_VERSION
                and g.get("operation") and int(g.get("remaining") or 0) > 0
                and float(g.get("expires_at") or 0) > now
            ]

    def revoke(self, actor: str = "", tool: str = "", *, conversation: str = "", cancel_pending: bool = False) -> int:
        now = time.time()

        def matches(record):
            return ((not actor or record.get("actor") == actor.strip().lower())
                    and (not tool or record.get("tool") == tool.strip().lower())
                    and (not conversation or record.get("conversation") == conversation))

        with self._transaction():
            data = self._read()
            if cancel_pending:
                data["requests"] = [r for r in data["requests"] if not (
                    matches(r) and r.get("status") == "pending"
                )]
            keep, dropped = [], 0
            for g in data["grants"]:
                if matches(g) and float(g.get("expires_at") or 0) > now:
                    dropped += 1
                else:
                    keep.append(g)
            data["grants"] = keep
            self._write(data)
            return dropped


_APPROVALS_STORE: Optional[ApprovalStore] = None


def _approval_store() -> ApprovalStore:
    global _APPROVALS_STORE
    if _APPROVALS_STORE is None:
        _APPROVALS_STORE = ApprovalStore()
    return _APPROVALS_STORE


def _actor_label(actor: str) -> str:
    """Same shape /role uses (leading 12 + trailing 8) so the owner can match a page."""
    actor = (actor or "").strip()
    if not actor or actor == "unknown":
        return "unknown sender"
    return f"{actor[:12]}…{actor[-8:]}"


def _approval_dm_text(rec: dict) -> str:
    """The page the owner gets: what was attempted, by whom, and how to answer."""
    who = _actor_label(rec.get("actor", ""))
    lines = [
        f"🔔 Approval request {rec['id']} — family user {who}",
        f"Tool: {rec['tool']} ({rec.get('action') or rec['tool']})",
    ]
    if rec.get("args"):
        lines.append(f"What: {rec['args']}")
    if rec.get("prompt"):
        asked = rec["prompt"].replace("\n", " ")
        lines.append(f"Asked: {asked[:300]}{'…' if len(asked) > 300 else ''}")
    if rec.get("room_id"):
        lines.append(f"Where: group room {rec['room_id'][:12]}…")
    lines.append(
        f"Reply /approve {rec['id']} to allow these exact arguments once in this chat "
        f"for {int(APPROVAL_TTL_SEC / 60)} min, or /deny {rec['id']}. Redacted values stay bound."
    )
    return "\n".join(lines)


def _family_verdict(actor: str, tool_name: str, args=None) -> Optional[dict]:
    """None when a family-role call may proceed, else the pre_tool_call block dict.

    Proceeds on a standing `/role allow` allowance or a live owner approval;
    otherwise creates a pending request, pages the owner and blocks.
    """
    conversation = get_conversation()
    proxy = approval_proxy()
    try:
        if not conversation:
            raise ValueError("Approval conversation is unknown")
        room_id = conversation if conversation != actor else ""
        if _has_family_allowance(actor, tool_name, conversation):
            return None
        if _approval_store().consume(actor, tool_name, args, conversation):
            return None
        rec = _approval_store().create(
            actor, tool_name, action=_DISPLAY.get(tool_name, "use " + tool_name),
            args=args, room_id=room_id, prompt=proxy.last_prompt(actor, conversation), conversation=conversation,
        )
    except (OSError, ValueError, TypeError) as exc:
        log.warning("[nostr-dm] approval state unavailable: %s", type(exc).__name__)
        return {"action": "block", "message": "This operation could not be submitted for approval."}
    if hasattr(proxy, "notify_request"):
        proxy.notify_request(rec)
    else:  # The live adapter may predate cards during a plugin reload.
        proxy.notify_owner(_approval_dm_text(rec), room_id=room_id)
    return {"action": "block", "message": f"This exact operation needs owner approval (request {rec['id']})."}


# Tools a `friend` may use. Everything else is blocked outright.
FRIEND_ALLOWED = {
    "web_search",
    "web_extract",
}

# Built-in tools that can receive an explicit standing allowance.
FAMILY_STANDING_ALLOWANCE_TOOLS = {
    "terminal",        # installs, deletes, anything on the VM
    "execute_code",
    "write_file",
    "patch",
    "cronjob",         # scheduled jobs = persistent side effects
    "memory",          # memory pollution guard
    "skill_manage",
    "delegate_task",   # spawns subagents (resources)
}


def _has_family_allowance(actor: str, tool_name: str, conversation: str) -> bool:
    if tool_name in FAMILY_STANDING_ALLOWANCE_TOOLS:
        return _allowances().has(actor, tool_name)
    if conversation != actor:
        return False
    try:
        from tools.registry import registry
    except ImportError:
        return False
    # Hermes registers a connector's tools under its exact MCP server name in the
    # active profile. A tool's display name alone cannot identify its server.
    toolset = registry.get_toolset_for_tool(tool_name)
    return bool(toolset and toolset.startswith("mcp-")
                and _allowances().has(actor, f"mcp:{toolset.removeprefix('mcp-')}"))


_DISPLAY = {
    "terminal": "run terminal commands",
    "execute_code": "execute code on the machine",
    "write_file": "write files",
    "patch": "edit files",
    "cronjob": "schedule jobs",
    "memory": "change saved memories",
    "skill_manage": "install/remove skills",
    "delegate_task": "spawn subagents",
    "image_generate": "generate an image",
    "vision_analyze": "analyze an image",
    "video_analyze": "analyze a video",
    "text_to_speech": "generate spoken audio",
    "send_attachment": "upload a file to Blossom",
}


def resolve_role(actor: Optional[str], owner: Optional[str]) -> Optional[str]:
    if not actor:
        return None
    if actor == owner:
        return "owner"
    try:
        return restricted_role(actor)
    except RoleStoreUnavailable:
        return None


FAMILY_DM_COMMANDS = (
    ("new", "new", "Start a fresh session in this chat", "[name]"),
    ("stop", "stop", "Stop the current work in this chat", ""),
    ("sessions", "resume", "List your named sessions", ""),
    ("resume", "resume", "Switch to a session listed by /sessions", "<session ID>"),
    ("title", "title", "Show or rename this chat's current session", "[name]"),
    ("status", "status", "Show the current session status", ""),
    ("usage", "usage", "Show usage", ""),
)
FAMILY_DM_CANONICAL = {name: canonical for name, canonical, _, _ in FAMILY_DM_COMMANDS}
FAMILY_DM_CANONICAL["reset"] = "new"


def family_slash_allowed(command: str, args: str) -> bool:
    """Accept only explicit DM forms. The gateway still checks session ownership."""
    if command not in FAMILY_DM_CANONICAL:
        return False
    if command in {"new", "reset", "title"}:
        return True
    if command == "resume":
        return not args or bool(re.fullmatch(r"[0-9]{8}_[0-9]{6}_[0-9A-Fa-f]{8}", args))
    return not args


_STORE: Optional[RoleStore] = None


def _store() -> RoleStore:
    global _STORE
    if _STORE is None:
        _STORE = RoleStore()
    return _STORE


class ApprovalProxy:
    """Bridge: pre_tool_call (agent thread) -> adapter loop -> owner DM.
    When the operation came from a known group, also post there so members can
    see why the bot is pausing."""

    def __init__(self):
        self._loop = None
        self._sender_fn = None       # async fn(chat_id, text); set by the adapter
        self._owner_fn = None        # zero-arg callable returning owner hex (or None)
        self._group_fn = None        # async fn(room_id, text); group posting
        self._group_lookup = None    # set by bind(); None = "no room known"
        self._prompt_fn = None       # fn(actor, conversation) -> the message that initiated this turn
        self._resume_fn = None       # async fn(request_rec) -> continue the blocked turn
        self._request_fn = None      # async fn(owner, request_rec) -> send a request card
        self._attachment_fn = None   # async fn(conversation, path, caption, protected) -> result

    def bind(self, loop, sender_fn, owner_fn, group_fn=None, group_lookup=None,
             prompt_fn=None, resume_fn=None, request_fn=None, attachment_fn=None) -> None:
        self._loop = loop
        self._sender_fn = sender_fn
        self._owner_fn = owner_fn
        self._group_fn = group_fn
        self._group_lookup = group_lookup or (lambda rid: True if group_fn else None)
        self._prompt_fn = prompt_fn
        self._resume_fn = resume_fn
        self._request_fn = request_fn
        self._attachment_fn = attachment_fn

    def notify_request(self, rec: dict) -> None:
        self.notify_owner(_approval_dm_text(rec), room_id=rec.get("room_id", ""), request=rec)

    def notify_owner(self, text: str, *, room_id: str = "", request=None) -> None:
        try:
            owner_hex = self._owner_fn() if self._owner_fn else None
        except Exception:
            owner_hex = None
        if not (self._loop and self._sender_fn and owner_hex):
            if request is not None:
                log.warning("[nostr-dm] owner DM unavailable for approval %s", request["id"])
            return
        import asyncio

        async def _deliver():
            if request is not None and self._request_fn is not None:
                result = await self._request_fn(owner_hex, request)
                if result is not None and not result.success:
                    log.warning("[nostr-dm] approval %s has no confirmed owner DM delivery", request["id"])
            else:
                await self._sender_fn(owner_hex, text)
            # Group notice excludes the requested operation and decision controls.
            if room_id and self._group_fn and self._group_lookup(room_id):
                short = text.splitlines()[0] if text else str(text)
                member_ask = (
                    f"\u23f3 Waiting on approval: {short}\n"
                    "The owner can review it in their direct chat with Hermes."
                )
                await self._group_fn(room_id, member_ask[:4000])

        try:
            fut = asyncio.run_coroutine_threadsafe(_deliver(), self._loop)
            # don't block the agent thread on delivery; best-effort
            fut.add_done_callback(lambda f: f.exception() if not f.cancelled() else None)
        except Exception:
            pass

    def send_attachment(self, conversation: str, path: str, caption: str = "",
                        protected: bool = False):
        """Send a local file from this adapter's loop and return its SendResult.

        The tool runs on the agent thread, while the Nostr client is owned by the
        gateway loop. Returning the concrete result lets the model tell the user
        whether the encrypted upload and relay delivery actually completed.
        """
        if not (self._loop and self._attachment_fn and conversation):
            raise RuntimeError("The Nostr attachment sender is unavailable")
        future = asyncio.run_coroutine_threadsafe(
            self._attachment_fn(conversation, path, caption, protected), self._loop,
        )
        return future.result(timeout=180)

    def last_prompt(self, actor_hex: str, conversation: str) -> str:
        """The request text for review and retry in the original conversation."""
        if not self._prompt_fn:
            return ""
        try:
            return str(self._prompt_fn(actor_hex, conversation) or "")
        except Exception:
            return ""

    def resume_approval(self, rec: dict) -> bool:
        """True when the approved request was handed back to run as the sender's turn.

        The gate ended the original turn, so nothing is queued anywhere: an approval
        has to re-enter the conversation for the work to actually happen. False when
        there is no live adapter/loop or no captured request text (then the caller
        falls back to telling the sender to ask again).
        """
        if not (self._loop and self._resume_fn) or not (rec or {}).get("prompt"):
            return False
        import asyncio

        try:
            fut = asyncio.run_coroutine_threadsafe(self._resume_fn(dict(rec)), self._loop)
            fut.add_done_callback(lambda f: f.exception() if not f.cancelled() else None)
            return True
        except Exception as e:
            log.warning("[nostr-dm] could not resume approved request: %s", e)
            return False

    def notify_actor(self, actor_hex: str, text: str) -> None:
        """DM the requester — e.g. 'the owner approved request ab12, ask again'."""
        if not (self._loop and self._sender_fn and actor_hex):
            return
        import asyncio

        async def _deliver():
            await self._sender_fn(actor_hex, text)

        try:
            fut = asyncio.run_coroutine_threadsafe(_deliver(), self._loop)
            fut.add_done_callback(lambda f: f.exception() if not f.cancelled() else None)
        except Exception:
            pass


APPROVALS = ApprovalProxy()


def approval_proxy() -> ApprovalProxy:
    binding = _profile_owners.get(_profile_key())
    return binding[1] if binding and binding[1] is not None else APPROVALS


def set_hook_registered(registration):
    _profile_hooks[_profile_key()] = registration


def hook_registered() -> bool:
    registration = _profile_hooks.get(_profile_key(), False)
    return bool(getattr(registration, "active", registration))


def _bound_session_env(name: str) -> str:
    try:
        from gateway.session_context import bound_session_env
    except ImportError:
        # Older gateways also expose a ContextVar-backed reader, but it can fall back to os.environ.
        try:
            from gateway.session_context import get_session_env
        except ImportError:
            return ""
        value = get_session_env(name)
        return value if value != os.environ.get(name) else ""
    return bound_session_env(name)


def _gateway_actor() -> str:
    return _norm_hex(_bound_session_env("HERMES_SESSION_ACTOR_ID") or _bound_session_env("HERMES_SESSION_USER_ID"))


def _nostr_tool_actor(task_id, session_id, platform):
    actor, owner, _ = _current_actor_context()
    current_platform = _bound_session_env("HERMES_SESSION_PLATFORM")
    if current_platform == "nostr" and _bound_session_env("HERMES_SESSION_CHAT_TYPE") == "group":
        # Queued group turns can inherit another sender's adapter ContextVar. The
        # gateway binds the actual turn actor and clears it when senders are mixed.
        binding = _profile_owners.get(_profile_key())
        return _norm_hex(_bound_session_env("HERMES_SESSION_ACTOR_ID")), binding[0] if binding else None, True
    if actor:
        return actor, owner, True
    ids = [str(value or "") for value in (session_id, task_id)]
    is_nostr = platform in ("nostr", "nostr-friend") or any(
        "nostr" in value.split(":") or value.startswith("friend-lane-") for value in ids
    )
    if current_platform in ("nostr", "nostr-friend"):
        # The isolated friend lane never inherits owner authority from a profile.
        binding = _profile_owners.get(_profile_key()) if current_platform == "nostr" else None
        return _gateway_actor(), binding[0] if binding else None, True
    # Without a gateway actor or propagated ContextVar, a session key is not
    # enough to prove who initiated this tool call, especially in shared rooms.
    return None, None, is_nostr


FAMILY_UNATTENDED_TOOLS = {
    "read_file", "search_files", "web_search", "web_extract", "skills_list", "skill_view", "todo_list",
}


def _module_level_pre_tool_call(tool_name: str, args=None, task_id="", session_id="", **kw):
    platform = kw.get("platform") or kw.get("session_platform")
    if (getattr(platform, "value", platform) == "nostr-friend"
            or _bound_session_env("HERMES_SESSION_PLATFORM") == "nostr-friend"
            or any(str(value).startswith("friend-lane-") for value in (session_id, task_id))):
        if tool_name in FRIEND_ALLOWED:
            return None
        return {"action": "block", "message": "This chat has access to public web tools."}
    actor, owner, is_nostr = _nostr_tool_actor(task_id, session_id, getattr(platform, "value", platform))
    if not is_nostr:
        return None
    role = resolve_role(actor, owner)
    if _bound_session_env("HERMES_SESSION_CHAT_TYPE") == "group" and not group_is_approved(owner, get_conversation()):
        return {"action": "block", "message": "Use a direct chat for private tools."}
    if role == "owner":
        return None
    if role == "friend" and tool_name in FRIEND_ALLOWED:
        return None
    if role == "family":
        if get_conversation() and has_all_tools_allowance(actor):
            return None
        if tool_name in FAMILY_UNATTENDED_TOOLS:
            return None
        if tool_name == "clarify":
            # Family chat replies cannot answer a native gateway prompt.
            return {"action": "block", "message": "Ask the user your question in a normal chat reply."}
        if isinstance(tool_name, str) and re.fullmatch(r"[A-Za-z0-9_-]{1,64}", tool_name):
            return _family_verdict(actor, tool_name, args)
    return {"action": "block", "message": "This tool is not available to the current Nostr sender."}


# ---------------------------------------------------------------------------
# friend lane: isolated, memoryless, web-only side agent
# ---------------------------------------------------------------------------

FRIEND_PLATFORM_HINT = (
    "You are a friendly assistant talking with a friend of the owner over an "
    "encrypted Nostr DM. You are a SHARED assistant, not the owner's personal agent. "
    "You have NO access to the owner's files, notes, accounts, or machines. Never "
    "pretend otherwise, never reference the owner's private information (you have "
    "none), and keep answers concise and friendly. You can search the web and "
    "read public web pages."
)


def run_friend_turn(text: str, sender_hex: str) -> str:
    """Run a fully isolated one-shot agent for a friend-role sender.

    Isolation properties: skip_memory=True (no MEMORY.md/USER.md blocks in the
    system prompt), no Honcho provider, only web toolsets enabled, fresh
    non-persistent session id, own conversation history (empty).
    The gateway process imports run_agent fine (it constructs AIAgent itself).
    """
    from uuid import uuid4

    agent = None
    try:
        import run_agent as _ra

        agent = _ra.AIAgent(
            skip_memory=True,
            skip_context_files=True,
            skip_background_review=True,
            side_agent=True,
            ephemeral_system_prompt=FRIEND_PLATFORM_HINT,
            platform="nostr-friend",
            session_id=f"friend-lane-{uuid4().hex}",
            user_id=sender_hex,
            quiet_mode=True,
            # Whitelist ONLY the web toolset (verified: resolves to exactly
            # web_search + web_extract). Do NOT pass disabled_toolsets here —
            # the 'browser' toolset includes web_search, so disabling it
            # strips the very tools we want.
            enabled_toolsets=["web"],
        )
        # Hermes opens conversation persistence lazily when the first turn runs.
        agent._persist_disabled = True
        result = agent.chat(text)
        return (result or "").strip() or "(no reply)"
    except Exception as e:
        log.warning("[nostr-dm] friend lane error: %s", e)
        return "I couldn’t process that right now."
    finally:
        if agent is not None:
            try:
                agent.close()
            except Exception:
                log.warning("[nostr-dm] could not close the friend agent")


# ---------------------------------------------------------------------------
# /role commands (owner-only, parsed by the adapter before agent dispatch)
# ---------------------------------------------------------------------------

def parse_role_command(text: str, sender_hex: str, owner_hex: Optional[str]) -> Optional[str]:
    """Return a reply string if this text is a /role command for the owner;
    None if it's not a role command. Non-owners get told permission denied."""
    t = text.strip()
    if not t or t.split(maxsplit=1)[0].lower() != "/role":
        return None
    if not owner_hex or sender_hex != owner_hex:
        return "Role commands are owner-only."
    parts = t.split()
    store = _store()
    if len(parts) == 1:
        entries = store.all_non_owner()
        if not entries:
            return ("No restricted users configured. Usage:\n"
                    "/role family <npub> [--approval-only]\n/role friend <npub>\n"
                    "/role allow <npub> <tool, all-tools, or mcp:server-name>\n"
                    "/role deny <npub> <allowance>\n"
                    "/role remove <npub>")
        lines = [f"{r}: {pk[:12]}…{pk[-8:]}" for pk, r in sorted(entries.items(), key=lambda kv: kv[1])]
        reply = "Current roles:\n" + "\n".join(lines)
        allow = _allowances().all()
        if allow:
            alines = [f"{pk[:12]}…: {', '.join(sorted(t))}" for pk, t in sorted(allow.items())]
            reply += "\nTool allowances:\n" + "\n".join(alines)
        return reply
    sub = parts[1].lower()
    if sub in ("family", "friend") and len(parts) >= 3:
        target = _norm_hex(parts[2])
        if not re.fullmatch(r"[0-9a-f]{64}", target):
            return "Enter a valid npub or hex public key."
        if target == owner_hex:
            return "The configured owner keeps owner access. Use the other person's public key."
        approval_only = sub == "family" and parts[3:] == ["--approval-only"]
        if len(parts) > 3 and not approval_only:
            return "Use /role family <npub> [--approval-only] or /role friend <npub>."
        try:
            if approval_only or (sub == "family" and store.is_revoked(target)):
                _allowances().clear(target)
                _approval_store().revoke(actor=target, cancel_pending=True)
            if sub == "friend" and store.get(target) == "family":
                store.remove(target)
                _allowances().clear(target)
                _approval_store().revoke(actor=target, cancel_pending=True)
            store.set(target, sub)
        except (OSError, ValueError, AttributeError, TypeError, RoleStoreUnavailable):
            return "Role change could not be completed. Check role and approval storage."
        label = ("family with no standing tool allowances" if approval_only else
                 "family" if sub == "family" else "friend")
        return f"{target[:12]}… now has {label} access."
    if sub == "allow" and len(parts) >= 4:
        target = _norm_hex(parts[2])
        tool = _allowance_key(parts[3])
        if not re.fullmatch(r"[0-9a-f]{64}", target):
            return "Enter a valid npub or hex public key."
        connector = bool(re.fullmatch(r"mcp:[A-Za-z0-9_.-]+", tool))
        all_tools = tool == ALL_TOOLS_ALLOWANCE
        if not (connector or all_tools or tool in FAMILY_STANDING_ALLOWANCE_TOOLS):
            return (f"Standing allowances are available for {', '.join(sorted(FAMILY_STANDING_ALLOWANCE_TOOLS))}, "
                    "mcp:<server-name>, and all-tools.")
        try:
            if (connector or all_tools) and store.get(target) != "family":
                return "Assign the family role to that account first."
            _allowances().set(target, tool, granted=True)
        except (OSError, ValueError, TypeError, RoleStoreUnavailable):
            return "The standing allowance could not be saved. Check role and allowance storage."
        if connector:
            return (f"Saved access to the '{tool[4:]}' MCP server for {target[:12]}… in their direct chat. "
                    f"Revoke with /role deny <npub> {tool}")
        if all_tools:
            return (f"Saved access to all enabled tools for {target[:12]}…. "
                    f"Revoke with /role deny <npub> {ALL_TOOLS_ALLOWANCE}")
        return (f"Done — {target[:12]}… may now use '{tool}' freely. "
                f"Revoke with /role deny <npub> {tool}")
    if sub == "deny" and len(parts) >= 4:
        target = _norm_hex(parts[2])
        tool = _allowance_key(parts[3])
        if not re.fullmatch(r"[0-9a-f]{64}", target):
            return "Enter a valid npub or hex public key."
        try:
            _allowances().set(target, tool, granted=False)
        except (OSError, ValueError, TypeError):
            return "The standing allowance could not be revoked. Check allowance storage."
        return f"Done — '{tool}' allowance removed for {target[:12]}…"
    if sub == "remove" and len(parts) >= 3:
        target = _norm_hex(parts[2])
        if not re.fullmatch(r"[0-9a-f]{64}", target) or target == owner_hex:
            return "Enter the public key of a family or friend account."
        try:
            store.remove(target)
        except (OSError, RoleStoreUnavailable):
            return "The role could not be removed. Check role storage."
        try:
            _allowances().clear(target)
            _approval_store().revoke(actor=target, cancel_pending=True)
        except (OSError, ValueError, TypeError):
            return "Role removed. Its old allowances could not be cleared and will stay inactive."
        return f"Removed role for {parts[2][:16]}…."
    return (
        "Usage:\n"
        "/role — list restricted users\n"
        "/role family <npub> [--approval-only] — family access. The flag clears this user's standing "
        "allowances and unused approvals.\n"
        "/role friend <npub> — isolated chat: web + conversation only\n"
        "/role allow <npub> <tool> — let a family user use a gated tool without approval requests\n"
        f"  (allowable tools: {', '.join(sorted(FAMILY_STANDING_ALLOWANCE_TOOLS))})\n"
        "/role allow <npub> mcp:<server-name> — allow an MCP server's tools in the user's direct chat\n"
        f"/role allow <npub> {ALL_TOOLS_ALLOWANCE} — allow every enabled tool without Nostr role approval\n"
        "/role deny <npub> <allowance> — revoke a standing allowance\n"
        "/role remove <npub>"
    )


def is_gateway_approval_command(content: str) -> bool:
    command, *args = content.strip().lower().split() or [""]
    if command == "/approve":
        # Explicit family IDs and /approve revoke remain in the plugin.
        return all(arg in {"all", "once", "session", "ses", "always", "permanent", "permanently"} for arg in args)
    # /deny accepts a reason and an optional leading "all". Family requests have hex IDs.
    return command == "/deny" and (len(args) != 1 or not re.fullmatch(r"#?[0-9a-f]{4,}", args[0]))


def parse_approval_command(text: str, sender_hex: str, owner_hex: Optional[str]) -> Optional[str]:
    """Owner-facing answer surface for blocked family-role calls.

    ``/pending``            open requests
    ``/approve <id> [min]`` allow the reviewed operation once (default 15 min)
    ``/deny <id>``          refuse it — and ignoring a request is the same as denying
    ``/approve revoke``     cancel live approvals now (optional tool filter)
    A positive decision requires an explicit request ID.

    Returns the reply to send back, or None when this is not an approval command
    (or a bare word with nothing pending — ordinary chat must not be swallowed).
    """
    t = (text or "").strip()
    if not t:
        return None
    low = t.lower()
    parts = low.split()
    slash = parts[0] in ("/approve", "/deny", "/pending", "/ignore", "/approvals")
    bare = None
    if not slash:
        if len(parts) <= 3 and parts[0] in _APPROVE_WORDS | _DENY_WORDS:
            bare = parts[0]
        else:
            return None
    is_owner = bool(owner_hex) and _norm_hex(sender_hex) == _norm_hex(owner_hex)
    if not is_owner:
        # A non-owner's "yes"/"no" is ordinary chat and must reach the agent; only an
        # explicit /approve or /deny from them earns the refusal.
        return None if bare else "Approvals are owner-only."

    store = _approval_store()
    if bare or is_gateway_approval_command(t):
        if not bare and len(parts) > 1:
            return None  # Let the gateway handle its separate native command approval.
        try:
            if not store.pending():
                return None
        except (OSError, ValueError):
            return None if bare else "Approval storage is unavailable."

    if parts[0] in ("/pending", "/approvals"):
        try:
            if len(parts) > 1:
                request = store.find(parts[1])
                return _approval_dm_text(request) if request else "No matching pending approval."
            open_reqs = store.pending()
        except (OSError, ValueError):
            return "Approval storage is unavailable."
        if not open_reqs:
            return "No approval requests pending."
        lines = []
        for r in open_reqs:
            lines.append(f"{r['id']} — {_actor_label(r.get('actor', ''))}: {r['tool']}"
                         + (f" ({r['args'][:120]}…)" if r.get("args") else ""))
        return "Pending approvals:\n" + "\n".join(lines) + "\nUse /pending <id> to review the complete operation."

    # /approve revoke [tool]
    if parts[0] in ("/approve", "/ignore") and len(parts) >= 2 and parts[1] in ("revoke", "clear", "cancel"):
        tool = parts[2] if len(parts) >= 3 else ""
        dropped = store.revoke(tool=tool)
        return (f"Revoked {dropped} live approval(s)"
                + (f" for '{tool}'" if tool else "") + ".")

    want_approve = parts[0] == "/approve" if slash else bare in _APPROVE_WORDS

    # resolve the target request: explicit id, or the single open one
    target = ""
    minutes: Optional[float] = None
    if len(parts) >= 2 and parts[1] not in ("revoke", "clear", "cancel"):
        target = parts[1].lstrip("#")
        if len(parts) >= 3:
            try:
                minutes = float(parts[2].rstrip("m"))
            except ValueError:
                minutes = None
    if want_approve and not target:
        return "Use /pending to find the request and reply /approve <id> after reviewing it."
    if not target:
        open_reqs = store.pending()
        if len(open_reqs) == 1:
            target = open_reqs[0]["id"]
        elif not open_reqs:
            return "No approval requests pending."
        else:
            return ("More than one request is open — say /approve <id>:\n"
                    + "\n".join(f"{r['id']} — {r['tool']}" for r in open_reqs))

    return decide_family_request(target, want_approve, minutes=minutes)


def decide_family_request(target, want_approve, *, minutes=None, card=None) -> str:
    try:
        rec, _ = _approval_store().decide(target, want_approve, minutes=minutes, card=card)
    except ValueError as exc:
        return str(exc)
    except OSError:
        return "Approval storage is unavailable. The operation is still blocked."
    if rec is None:
        return f"No open request {target}. /pending lists them."

    if not want_approve:
        return (f"Denied {rec['id']} — '{rec['tool']}' stays blocked for "
                f"{_actor_label(rec.get('actor', ''))}.")

    proxy = approval_proxy()
    resumed = proxy.resume_approval(rec)
    if not resumed and rec.get("actor"):
        proxy.notify_actor(rec["actor"], "The owner approved the exact operation once. Try again.")
    status = "retrying the request" if resumed else "the requester can retry"
    return f"Approved {rec['id']} once for the exact operation. {status.capitalize()}."



def _norm_hex(v: str) -> str:
    v = (v or "").strip()
    if not v:
        return ""
    try:
        import nostr_sdk as _ns  # local import: policy must import without sdk too
        return _normalize_pubkey_hex_ns(v, _ns)
    except Exception:
        return v.strip().lower()


def _normalize_pubkey_hex_ns(v: str, ns) -> str:
    try:
        return ns.PublicKey.parse(v.strip()).to_hex()
    except Exception:
        return v.strip().lower()
