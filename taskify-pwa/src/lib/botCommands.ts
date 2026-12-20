import { hexToBytes } from "@noble/hashes/utils.js";
import { finalizeEvent, nip44, verifyEvent, type Event as NostrEvent } from "nostr-tools";

import type { SessionPool } from "../nostr/SessionPool";
import { LS_BOT_COMMANDS_CACHE } from "../localStorageKeys";

// NIP-51 bot commands list (docs/reference/bot-command-lists.md). Parsing is shared through
// taskify-core; this file fetches and caches.
export {
  BOT_COMMANDS_D_TAG,
  BOT_COMMANDS_KIND,
  BOT_COMMANDS_MAX_COUNT,
  BOT_COMMAND_PERMISSION_REQUEST_TAG,
  parseBotCommands,
  type BotCommand,
} from "taskify-core";
import {
  BOT_COMMAND_NAME_PATTERN,
  BOT_COMMANDS_D_TAG,
  BOT_COMMANDS_KIND,
  parseBotCommands,
  type BotCommand,
} from "taskify-core";

const BOT_COMMANDS_CACHE_REFRESH_TTL_MS = 24 * 60 * 60 * 1000;
const COMMAND_GRANTS_TAG = "taskify-bot-command-grants";
const COMMAND_GRANTS_TTL_SECONDS = 60 * 60;

type CachedBotCommandsEntry = {
  commands: BotCommand[];
  fetchedAt: number;
  published?: { id: string; createdAt: number; grantTags: string[][] };
};

export type CommandPermissionReceipt = {
  role: "owner" | "family" | "friend";
  commands: string[];
  fetchedAt: number;
};

const BOT_COMMAND_PERMISSION_PREFIX = "taskify_command_permissions:";

export type BotCommandsResult = {
  event: NostrEvent | null;
  commands: BotCommand[];
};

/**
 * Fetches the peer's latest bot commands event. The relay filter already
 * constrains kind/#d/authors, but parseBotCommands re-verifies everything
 * because relays may return supersets.
 */
export async function fetchBotCommands(
  pool: SessionPool,
  relays: string[],
  pubkey: string,
): Promise<BotCommandsResult> {
  const events = await pool.list(relays, [{
    kinds: [BOT_COMMANDS_KIND],
    authors: [pubkey],
    "#d": [BOT_COMMANDS_D_TAG],
  }]);
  events.sort((a, b) => b.created_at - a.created_at || a.id.localeCompare(b.id));
  for (const event of events) {
    if (event.pubkey !== pubkey.toLowerCase() || !verifyEvent(event)) continue;
    const commands = parseBotCommands(event);
    if (commands) return { event, commands };
  }
  return { event: null, commands: [] };
}

type BotCommandsCacheMap = Record<string, CachedBotCommandsEntry>;

function loadCacheMap(): BotCommandsCacheMap {
  try {
    const raw = window.localStorage.getItem(LS_BOT_COMMANDS_CACHE);
    if (!raw) return {};
    const parsed = JSON.parse(raw);
    return parsed && typeof parsed === "object" ? (parsed as BotCommandsCacheMap) : {};
  } catch {
    return {};
  }
}

function persistCacheMap(map: BotCommandsCacheMap) {
  try {
    window.localStorage.setItem(LS_BOT_COMMANDS_CACHE, JSON.stringify(map));
  } catch {
    // Storage full or unavailable — the menu just falls back to a network fetch.
  }
}

/** Immediately-available cached commands for a peer (null when not cached/not a bot). */
export function loadCachedBotCommands(peerHex: string): BotCommand[] | null {
  const entry = loadCacheMap()[peerHex.toLowerCase()];
  if (!entry || !Array.isArray(entry.commands) || !entry.commands.length) return null;
  if (!entry.commands.every((command) => command &&
    typeof command.name === "string" && BOT_COMMAND_NAME_PATTERN.test(command.name) &&
    typeof command.description === "string")) return null;
  return entry.commands;
}

/** Revalidate role-gated catalogs on thread open so revocations take effect promptly. */
export function shouldRefreshCachedBotCommands(peerHex: string): boolean {
  const entry = loadCacheMap()[peerHex.toLowerCase()];
  if (!entry || !loadCachedBotCommands(peerHex)) return true;
  if (entry.published?.grantTags.length || entry.commands.some((command) => command.roles?.length)) return true;
  return Date.now() - (entry.fetchedAt || 0) > BOT_COMMANDS_CACHE_REFRESH_TTL_MS;
}

export function loadCommandPermissionReceipt(peerHex: string, identityHex: string): CommandPermissionReceipt | null {
  try {
    const raw = window.localStorage.getItem(BOT_COMMAND_PERMISSION_PREFIX + peerHex.toLowerCase() + ":" + identityHex.toLowerCase());
    if (!raw) return null;
    const value = JSON.parse(raw) as CommandPermissionReceipt;
    return value && ["owner", "family", "friend"].includes(value.role) && Array.isArray(value.commands)
      ? value : null;
  } catch { return null; }
}

export function saveCommandPermissionReceipt(peerHex: string, identityHex: string, receipt: Omit<CommandPermissionReceipt, "fetchedAt">) {
  window.localStorage.setItem(BOT_COMMAND_PERMISSION_PREFIX + peerHex.toLowerCase() + ":" + identityHex.toLowerCase(),
    JSON.stringify({ ...receipt, fetchedAt: Date.now() }));
}

/** Filter the existing picker data; legacy unrestricted catalogs retain old behavior. */
export function commandsForReceipt(commands: BotCommand[], receipt: CommandPermissionReceipt | null) {
  if (!commands.some((command) => command.roles?.length)) return commands;
  if (!receipt) return [];
  return commands.filter((command) => receipt.commands.includes(command.name));
}

/** A published grant wins over the older DM receipt and expires with its signed catalog. */
export function loadVisibleBotCommands(
  peerHex: string,
  identity: { pubkey: string; secret: string } | null,
): BotCommand[] | null {
  const commands = loadCachedBotCommands(peerHex);
  if (!commands) return null;
  const published = loadCacheMap()[peerHex.toLowerCase()]?.published;
  return visibleBotCommands(peerHex, identity, { commands, published });
}

export function visibleBotCommands(
  peerHex: string,
  identity: { pubkey: string; secret: string } | null,
  { commands, published }: Pick<CachedBotCommandsEntry, "commands" | "published">,
  onVoice?: (grant: import("../chat/BotCall").VoiceGrant) => void,
): BotCommand[] {
  const grantTags = published?.grantTags;
  if (!grantTags?.length) {
    return commandsForReceipt(commands, identity ? loadCommandPermissionReceipt(peerHex, identity.pubkey) : null);
  }
  if (!identity || !published || Date.now() / 1000 - published.createdAt >= COMMAND_GRANTS_TTL_SECONDS ||
      grantTags.length !== 1 || grantTags[0][1] !== "v1") return [];
  try {
    const key = nip44.v2.utils.getConversationKey(hexToBytes(identity.secret), peerHex);
    for (const payload of grantTags[0].slice(2)) {
      if (payload.length > 512) continue;
      try {
        const { role, mask, voice } = JSON.parse(nip44.v2.decrypt(payload, key));
        if ((role !== "owner" && role !== "family" && role !== "friend") ||
            typeof mask !== "string" || mask.length !== commands.length || /[^01]/.test(mask)) continue;
        if (role !== "friend" && identity.pubkey !== peerHex && typeof voice === "string" &&
            voice.length <= 96 && /^wss:\/\/[a-z0-9.-]+(?::[0-9]{1,5})?\/v1$/.test(voice) &&
            published.createdAt <= Date.now()/1000 + 60 && new URL(voice).host) {
          onVoice?.({ endpoint: voice, account: identity.pubkey, bot: peerHex,
            expires: (published.createdAt + COMMAND_GRANTS_TTL_SECONDS) * 1000,
            sign: content => finalizeEvent({ kind: 20078, content, tags: [],
              created_at: Math.floor(Date.now()/1000) }, hexToBytes(identity.secret)) });
        }
        return commands.filter((command, index) => mask[index] === "1" && command.roles?.includes(role));
      } catch {
        // The catalog can contain ciphertext for other accounts.
      }
    }
  } catch {
    // Key unavailable or invalid.
  }
  return [];
}

export function saveCachedBotCommands(peerHex: string, commands: BotCommand[], event?: NostrEvent) {
  const key = peerHex.toLowerCase();
  const map = loadCacheMap();
  const previous = map[key]?.published;
  if (event && previous && (event.created_at < previous.createdAt ||
      (event.created_at === previous.createdAt && event.id > previous.id))) return map[key];
  const entry = {
    commands,
    fetchedAt: Date.now(),
    ...(event ? { published: {
      id: event.id,
      createdAt: event.created_at,
      grantTags: event.tags.filter((tag) => tag[0] === COMMAND_GRANTS_TAG),
    } } : {}),
  };
  map[key] = entry;
  persistCacheMap(map);
  return entry;
}
