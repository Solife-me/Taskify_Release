"""The Taskify bot command list and private Hermes picker actions."""

import json
import re
import time
from collections import OrderedDict
from contextlib import contextmanager

COMMAND_D_TAG = "taskify-bot-commands"
COMMAND_GRANTS_TAG = "taskify-bot-command-grants"
DISCOVERY_RELAYS = ("wss://relay.damus.io", "wss://nos.lol", "wss://relay.solife.me")
MENU_TAG = "taskify-bot-menu"
ACTION_TAG = "taskify-bot-ui"
VERSION = "v1"
RUMOR_ID = re.compile(r"[0-9a-f]{64}")
PROVIDER_ID = re.compile(r"[A-Za-z0-9][A-Za-z0-9._:-]{0,127}")
MODEL_ID = re.compile(r"[A-Za-z0-9][A-Za-z0-9._:/@+~-]{0,199}")
SESSION_ID = re.compile(r"[0-9]{8}_[0-9]{6}_[0-9A-Fa-f]{8}")
SESSION_HEADING = re.compile(r"\s*(?:📋\s*)?\*\*Named Sessions\*\*\s*", re.IGNORECASE)
SESSION_ROW = re.compile(
    r"\s*\d+[.)]\s+\*\*(.+?)\*\*\s*(?:\(current\))?\s*[—–-]\s*"
    r"`([0-9]{8}_[0-9]{6}_[0-9A-Fa-f]{8})`(?:\s*[—–-].*)?", re.IGNORECASE,
)
PERMISSION_RESPONSE = ["taskify-bot-command-permissions", VERSION, "response"]
PERMISSION_COMMAND = ("command_permissions", ("Show your authenticated command permissions", ""))
LOCAL_COMMANDS = (
    ("whoami", ("Show your Nostr access role", "")),
    ("commands", ("Show commands available to your role", "")),
    PERMISSION_COMMAND,
)
OWNER_COMMANDS = (
    ("role", ("Manage family and friend access", "")),
    ("pending", ("Review family tool requests", "[request ID]")),
    ("approve", ("Approve a reviewed operation", "<request ID>")),
    ("deny", ("Deny a pending operation", "<request ID>")),
)


def _command_roles(name, family_names):
    if any(name == local_name for local_name, _ in LOCAL_COMMANDS):
        return ("owner", "family", "friend")
    if name in family_names:
        return ("owner", "family")
    return ("owner",)


def command_tags(registry, available, family_commands):
    """Publish the bot's static command catalog.

    A NIP-51 list is public, so it cannot vary per sender. It advertises what the
    bot understands; `_send_role_menu` and the gateway still decide what each
    Nostr role may actually run.
    """
    commands = {}
    gateway_names = set()
    family_names = {name for name, _, _, _ in family_commands}
    for command in registry:
        name = command.name
        if not re.fullmatch(r"[a-z0-9_]{1,32}", name) or not available(command):
            continue
        description = " ".join(command.description.split())[:100]
        hint = " ".join((getattr(command, "args_hint", "") or "").split())[:80]
        tag = ["command", name, description]
        if hint.startswith("<"):
            tag.append("requires-arguments")
        tag.extend(f"role:{role}" for role in _command_roles(name, family_names))
        commands.setdefault(name, tag)
        gateway_names.add(name)

    for name, canonical, description, args in family_commands:
        if canonical in gateway_names and name not in commands:
            tag = ["command", name, description]
            if args.startswith("<"):
                tag.append("requires-arguments")
            commands[name] = tag + ["role:owner", "role:family"]

    for name, (description, args) in LOCAL_COMMANDS + OWNER_COMMANDS:
        tag = ["command", name, description]
        if args.startswith("<"):
            tag.append("requires-arguments")
        tag.extend(f"role:{role}" for role in _command_roles(name, family_names))
        commands.setdefault(name, tag)

    # Keep the pickers and help visible at the top even when there are many commands.
    ordered = [commands.pop(name) for name in ("model", "resume", "help") if name in commands]
    ordered.extend(commands.values())
    ordered = ordered[:100]
    return [
        ["d", COMMAND_D_TAG],
        ["alt", f"Taskify bot commands ({len(ordered)})"],
        ["client", "hermes-agent"],
        *ordered,
    ]


def permission_commands(role, allowed, family_commands=(), registry=()):
    """Names allowed in an authenticated role receipt."""
    return list(_permitted_commands(role, allowed, family_commands, registry))[:100]


def permission_tags(role, commands):
    return [PERMISSION_RESPONSE, ["role", role], *(
        ["command", name] for name in commands
    )]


def command_grants_tag(tags, peers, allowed, encrypt, family_commands, registry, voice=None):
    """Put the private per-peer grants in the same signed event as their catalog."""
    catalog = [tag[1] for tag in tags if tag[0] == "command"]
    grants = [COMMAND_GRANTS_TAG, VERSION]
    for peer, role in peers:
        permitted = _permitted_commands(
            role, lambda name: allowed(peer, name), family_commands, registry,
        )
        mask = "".join("1" if name in permitted else "0" for name in catalog)
        grant = {"role": role, "mask": mask}
        if voice and role in ("owner", "family"):
            grant["voice"] = voice
        ciphertext = encrypt(peer, json.dumps(grant, separators=(",", ":")))
        if ciphertext:
            grants.append(ciphertext)
    return grants


def _permitted_commands(role, allowed, family_commands, registry):
    commands = dict(LOCAL_COMMANDS)
    if role == "owner":
        commands.update(OWNER_COMMANDS)
        for command in registry:
            if re.fullmatch(r"[a-z0-9_]{1,32}", command.name) and allowed(command.name):
                description = " ".join(command.description.split())[:100]
                args = " ".join((getattr(command, "args_hint", "") or "").split())[:80]
                commands.setdefault(command.name, (description, args))
    elif role == "family":
        commands.update((name, (description, args)) for name, canonical, description, args in family_commands
                        if allowed(canonical))
    return commands


def command_menu(role, allowed, family_commands, registry=()):
    """Readable per-role reply for clients without a command picker."""
    commands = _permitted_commands(role, allowed, family_commands, registry)
    lines = [f"Available commands · {role}"]
    lines.extend(f"/{name}{' ' + args if args else ''} — {description}"
                 for name, (description, args) in list(commands.items())[:100])
    if role == "family":
        lines.extend(("", "You can ask for research, work with files, and use connected services. "
                          "Hermes asks the owner before running operations that need approval."))
    elif role == "friend":
        lines.extend(("", "Ask a question to start a web-assisted chat."))
    return "\n".join(lines)


def model_listing(providers, current_model, current_provider, max_length):
    """Build the readable reply and exact choices from Hermes's provider catalog."""
    lines = []
    options = set()
    seen = set()
    if MODEL_ID.fullmatch(current_model or "") and PROVIDER_ID.fullmatch(current_provider or ""):
        lines.extend([f"Current: `{current_model}` on {current_provider}", ""])
    for provider in providers:
        slug = provider.get("slug") or ""
        if not PROVIDER_ID.fullmatch(slug) or slug.lower() in seen:
            continue
        seen.add(slug.lower())
        name = " ".join((provider.get("name") or slug).split()).replace("*", "").replace("`", "")[:120]
        models = {}
        for model in provider.get("models") or []:
            if isinstance(model, str) and MODEL_ID.fullmatch(model):
                models.setdefault(model.lower(), model)
        if not models:
            continue
        current = " (current)" if slug == current_provider else ""
        model_line = ", ".join(f"`{model}`" for model in models.values())
        more = max(0, (provider.get("total_models") or 0) - len(models))
        if more:
            model_line += f" (+{more} more)"
        block = [f"**{name or slug}** `--provider {slug}`{current}:", f"  {model_line}", ""]
        if len("\n".join(lines + block)) > max_length:
            break
        lines.extend(block)
        options.update((slug, model) for model in models.values())
    return "\n".join(lines).rstrip(), options


def session_options(content):
    """Recognize the gateway's named-session listing and extract stable IDs."""
    lines = iter(content.splitlines())
    if not any(SESSION_HEADING.fullmatch(line) for line in lines):
        return set()
    options = set()
    for line in lines:
        if match := SESSION_ROW.fullmatch(line):
            options.add(match[2])
            if len(options) == 100:
                break
    return options


class PickerMenus:
    """Bound action validation to the latest issued menu of each type for a given sender."""

    def __init__(self):
        self._menus = OrderedDict()

    def remember(self, peer, kind, rumor_id, options):
        key = (peer, kind)
        self._menus[key] = (rumor_id, frozenset(options), time.monotonic() + 3600)
        self._menus.move_to_end(key)
        if len(self._menus) > 128:
            self._menus.popitem(last=False)

    @contextmanager
    def publishing(self, peer, kind, rumor_id, options):
        # A relay can forward the menu before send_event returns or the client shuts down.
        # Bind it before publication. A failed send must not undo a newer menu.
        key = (peer, kind)
        previous = self._menus.get(key)
        self.remember(peer, kind, rumor_id, options)
        pending = self._menus[key]
        try:
            yield
        except BaseException:
            if self._menus.get(key) is pending:
                if previous is None:
                    del self._menus[key]
                else:
                    self._menus[key] = previous
            raise

    def offered(self, peer, kind, option):
        menu = self._menus.get((peer, kind))
        return bool(menu and menu[2] > time.monotonic() and option in menu[1])

    def validate(self, peer, actions, parents, content):
        """Return an error for an invalid bound action. Older model clients omit the parent."""
        if not parents and len(actions) == 1 and len(actions[0]) == 6 and actions[0][2] == "model-select":
            return None
        if len(actions) != 1 or len(parents) != 1:
            return "This picker action is invalid."
        action = actions[0]
        if (len(action) < 5 or action[1] != VERSION or action[3] != parents[0]
                or not RUMOR_ID.fullmatch(action[3])):
            return "This picker action is invalid."
        if action[2] == "model-select" and len(action) == 6:
            provider, model = action[4:]
            kind, option = "model", (provider, model)
            expected = f"/model {model} --provider {provider}"
        elif action[2] == "session-resume" and len(action) == 5 and SESSION_ID.fullmatch(action[4]):
            kind, option = "sessions", action[4]
            expected = f"/resume {option}"
        else:
            return "This picker action is invalid."
        menu = self._menus.get((peer, kind))
        if not menu or menu[0] != action[3] or menu[2] <= time.monotonic():
            # The internal picker kind stays "sessions"; the retired user-facing
            # name must never be told to the sender.
            send_name = "resume" if kind == "sessions" else kind
            return f"This picker expired. Send /{send_name} to open it again."
        if option not in menu[1] or content != expected:
            return "This option was not offered by Hermes."
        return None
