"""Agent-facing tools for returning generated media through Taskify.

The model runs outside the gateway's Nostr event loop.  These tools validate a
local path, then ask the live platform adapter bound to this Hermes profile to
encrypt, upload, and gift-wrap the file in the authenticated conversation from
the current turn.  The agent therefore never has to guess a recipient key or
construct a kind-15 event itself.
"""

from __future__ import annotations

import json
import os
import stat
from pathlib import Path
from typing import Any

try:
    from . import policy
except ImportError:
    import importlib.util

    _spec = importlib.util.spec_from_file_location(
        "nostr_dm_policy_attachment",
        os.path.join(os.path.dirname(os.path.abspath(__file__)), "policy.py"),
    )
    policy = importlib.util.module_from_spec(_spec)
    _spec.loader.exec_module(policy)


ATTACHMENT_SCHEMA = {
    "name": "send_attachment",
    "description": (
        "Send a local image, document, audio file, or video to the current Taskify "
        "chat as an encrypted attachment. Use this after generating or creating a "
        "file when the user should receive the file itself. Pass its absolute local "
        "path. The plugin uploads the encrypted bytes to blossom.solife.me, then sends "
        "a Taskify kind-15 message in the current conversation automatically. Do not "
        "try to build a Nostr event or supply a recipient. Set protected=true only "
        "when the user asks for protected Blossom retention; the default is standard."
    ),
    "parameters": {
        "type": "object",
        "properties": {
            "file_path": {
                "type": "string",
                "description": "Absolute local path of the completed file to send.",
            },
            "caption": {
                "type": "string",
                "description": "Optional short caption to display beside the attachment.",
            },
            "protected": {
                "type": "boolean",
                "description": (
                    "Use Blossom's protected retention policy instead of the standard "
                    "default. Set only when the user explicitly requests it."
                ),
                "default": False,
            },
        },
        "required": ["file_path"],
    },
}


def _validated_path(raw: Any) -> Path:
    if not isinstance(raw, str) or not raw.strip():
        raise ValueError("file_path must name a completed local file")
    path = Path(raw).expanduser()
    if not path.is_absolute():
        raise ValueError("file_path must be an absolute local path")
    try:
        info = path.stat()
    except FileNotFoundError as exc:
        raise ValueError("file_path does not exist") from exc
    if not stat.S_ISREG(info.st_mode):
        raise ValueError("file_path must name a regular file")
    if info.st_size <= 0:
        raise ValueError("file_path is empty")
    return path.resolve(strict=True)


def send_attachment(file_path: str, caption: str = "", protected: bool = False,
                    **kwargs) -> str:
    """Send one local file and return Hermes' required JSON-string tool result."""
    if not isinstance(protected, bool):
        raise ValueError("protected must be true or false")
    path = _validated_path(file_path)
    conversation = policy.get_conversation()
    if not conversation:
        raise RuntimeError(
            "No authenticated Taskify conversation is active. "
            "Call send_attachment during a Nostr DM turn."
        )
    binding = policy.approval_proxy()
    result = binding.send_attachment(
        conversation, str(path), str(caption or "").strip()[:2000], protected,
    )
    if not getattr(result, "success", False):
        raise RuntimeError(getattr(result, "error", None) or "The attachment was not delivered")
    return json.dumps({
        "ok": True,
        "message_id": getattr(result, "message_id", None),
        "file_name": path.name,
        "retention": "protected" if protected else "standard",
    }, ensure_ascii=False, separators=(",", ":"))


def register_attachment_tool(ctx) -> None:
    ctx.register_tool(
        name="send_attachment",
        toolset="file",
        schema=ATTACHMENT_SCHEMA,
        handler=lambda args, **kw: send_attachment(
            file_path=args.get("file_path", ""),
            caption=args.get("caption", ""),
            protected=args.get("protected", False),
        ),
        description="Send a generated local file back to the current Taskify chat",
        emoji="📎",
    )
