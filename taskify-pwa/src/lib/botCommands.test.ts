// @vitest-environment jsdom
import { beforeEach, describe, expect, it, vi } from "vitest";
import { bytesToHex } from "@noble/hashes/utils.js";
import { finalizeEvent, generateSecretKey, getPublicKey, nip44 } from "nostr-tools";
import type { SessionPool } from "../nostr/SessionPool";
import { LS_BOT_COMMANDS_CACHE } from "../localStorageKeys";
import {
  fetchBotCommands, visibleBotCommands, parseBotCommands, loadCachedBotCommands,
  saveCachedBotCommands, shouldRefreshCachedBotCommands, loadVisibleBotCommands,
  commandsForReceipt, loadCommandPermissionReceipt, saveCommandPermissionReceipt,
  type BotCommand,
} from "./botCommands";

function signedCommands(tags = [["command", "HELP", "Help\nme"], ["command", "help", "duplicate"]]) {
  return finalizeEvent({ kind: 30078, created_at: 1000, content: "",
    tags: [["d", "taskify-bot-commands"], ...tags] }, generateSecretKey());
}

describe("bot commands", () => {
  beforeEach(() => window.localStorage.clear());

  it("normalizes commands and ignores unrelated lists", () => {
    const event = signedCommands();
    expect(parseBotCommands(event)).toEqual([{ name: "help", description: "Help me" }]);
    expect(parseBotCommands({ ...event, tags: [["d", "Chat-Friends"]] })).toBeNull();
    expect(parseBotCommands(signedCommands([["command", "/invalid", "bad"]]))).toBeNull();
  });

  it("accepts only a verified list belonging to the requested peer", async () => {
    const event = signedCommands();
    const list = vi.fn().mockResolvedValue([event]);
    const pool = { list } as unknown as SessionPool;
    expect((await fetchBotCommands(pool, ["wss://example.com"], event.pubkey)).commands).toHaveLength(1);
    expect((await fetchBotCommands(pool, [], "0".repeat(64))).event).toBeNull();
    // Serialize to remove nostr-tools' cached verification symbol.
    list.mockResolvedValue([{ ...JSON.parse(JSON.stringify(event)), content: "tampered" }]);
    expect((await fetchBotCommands(pool, [], event.pubkey)).event).toBeNull();
  });

  it("filters the unchanged picker with an authenticated role receipt", () => {
    const commands: BotCommand[] = [
      { name: "role", description: "Manage", roles: ["owner"] },
      { name: "status", description: "Status", roles: ["owner", "family"] },
    ];
    expect(commandsForReceipt(commands, null)).toEqual([]);
    expect(commandsForReceipt(commands, { role: "family", commands: ["status"], fetchedAt: Date.now() }))
      .toEqual([commands[1]]);
    expect(commandsForReceipt([{ name: "legacy", description: "Legacy" }], null))
      .toEqual([{ name: "legacy", description: "Legacy" }]);
  });

  it("stores permission receipts per bot and identity", () => {
    const bot = "a".repeat(64), identity = "b".repeat(64);
    saveCommandPermissionReceipt(bot, identity, { role: "family", commands: ["status"] });
    expect(loadCommandPermissionReceipt(bot, identity)?.commands).toEqual(["status"]);
    expect(loadCommandPermissionReceipt(bot, "c".repeat(64))).toBeNull();
  });

  it("only offers voice from a fresh, private owner or family grant", () => {
    const botKey = generateSecretKey();
    const caller = generateSecretKey();
    const identity = { secret: bytesToHex(caller), pubkey: getPublicKey(caller) };
    const key = nip44.v2.utils.getConversationKey(botKey, identity.pubkey);
    const offer = vi.fn();
    function check(role: string, voice: string, age = 0) {
      const payload = nip44.v2.encrypt(JSON.stringify({ role, mask: "1", voice }), key);
      visibleBotCommands(getPublicKey(botKey), identity, {
        commands: [{ name: "help", description: "Help", roles: ["family", "owner", "friend"] }],
        published: { id: "catalog", createdAt: Math.floor(Date.now()/1000) - age,
          grantTags: [["taskify-bot-command-grants", "v1", payload]] },
      }, offer);
    }
    const url = "wss://voice.example/v1";
    check("friend", url);
    check("family", url, 3601);
    check("owner", "ws://insecure.example/v1");
    expect(offer).not.toHaveBeenCalled();
    check("family", url);
    expect(offer).toHaveBeenCalledWith(expect.objectContaining({ account: identity.pubkey, endpoint: url }));
  });

  it("reads published grants without a receipt and keeps a newer revocation", async () => {
    const botKey = generateSecretKey();
    const familyKey = generateSecretKey();
    const family = { secret: bytesToHex(familyKey), pubkey: getPublicKey(familyKey) };
    const strangerKey = generateSecretKey();
    const stranger = { secret: bytesToHex(strangerKey), pubkey: getPublicKey(strangerKey) };
    const key = nip44.v2.utils.getConversationKey(botKey, family.pubkey);
    const payload = nip44.v2.encrypt(JSON.stringify({ role: "family", mask: "01" }), key);
    const now = Math.floor(Date.now() / 1000);
    const catalog = (at: number, grants: string[]) => finalizeEvent({
      kind: 30078, created_at: at, content: "",
      tags: [
        ["d", "taskify-bot-commands"], ["command", "role", "Manage", "role:owner"],
        ["command", "status", "Status", "role:owner", "role:family"],
        ["taskify-bot-command-grants", "v1", ...grants],
      ],
    }, botKey);
    const granted = catalog(now, [payload]);
    const expired = catalog(now - 3601, [payload]);
    const revoked = catalog(now + 1, []);
    const bot = granted.pubkey;
    saveCachedBotCommands(bot, parseBotCommands(expired)!, expired);
    expect(loadVisibleBotCommands(bot, family)).toEqual([]);
    const list = vi.fn().mockResolvedValue([granted, expired]);
    const pool = { list } as unknown as SessionPool;
    const result = await fetchBotCommands(pool, ["wss://example.com"], bot);
    expect(result.event?.id).toBe(granted.id);
    saveCachedBotCommands(bot, result.commands, granted);
    expect(loadVisibleBotCommands(bot, family)?.map(({ name }) => name)).toEqual(["status"]);
    expect(loadVisibleBotCommands(bot, stranger)).toEqual([]);
    saveCachedBotCommands(bot, parseBotCommands(revoked)!, revoked);
    saveCachedBotCommands(bot, result.commands, granted);
    expect(loadVisibleBotCommands(bot, family)).toEqual([]);
  });

  it("reuses cached commands and rejects corrupt command entries", () => {
    const peer = "a".repeat(64);
    const commands = [{ name: "help", description: "Help" }];
    expect(shouldRefreshCachedBotCommands(peer)).toBe(true);
    saveCachedBotCommands(peer, commands);
    expect(loadCachedBotCommands(peer.toUpperCase())).toEqual(commands);
    expect(shouldRefreshCachedBotCommands(peer)).toBe(false);
    window.localStorage.setItem(LS_BOT_COMMANDS_CACHE, JSON.stringify({
      [peer]: { commands: [null], fetchedAt: Date.now() },
    }));
    expect(loadCachedBotCommands(peer)).toBeNull();
  });
});
