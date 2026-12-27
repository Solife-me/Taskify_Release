// @vitest-environment jsdom
import { expect, test, vi } from "vitest";
import { bytesToHex } from "@noble/hashes/utils.js";
import { finalizeEvent, generateSecretKey, getPublicKey, nip19 } from "nostr-tools";
import { kvStorage } from "../storage/kvStorage";
import { allowsShare, sharePolicyKeys } from "../domains/inbox/sharePolicy";
import { normalizeTaskCreatedAt } from "../domains/tasks/taskUtils";
import { loadMyLatestProfileEvent, publishMyProfile } from "./ProfilePublisher";

const session = vi.hoisted(() => ({ fetchEvents: vi.fn(), publish: vi.fn() }));
vi.mock("./NostrSession", () => ({ NostrSession: { init: async () => session } }));

test("task dates accept CLI seconds and native milliseconds", () => {
  for (const value of [1792500000, 1792500000000]) expect(normalizeTaskCreatedAt(value)).toBe(1792500000000);
  expect(normalizeTaskCreatedAt(123)).toBe(123);
  expect(normalizeTaskCreatedAt(0)).toBeUndefined();
});

test("a restricted empty list denies shares and keys are per account", () => {
  const account = getPublicKey(generateSecretKey());
  const sender = getPublicKey(generateSecretKey());
  const keys = sharePolicyKeys(account);
  kvStorage.setBoolean(keys.restricted, true);
  expect(allowsShare(account, sender)).toBe(false);
  kvStorage.setItem(keys.keys, nip19.npubEncode(sender));
  expect(allowsShare("02" + account, sender)).toBe(true);
  expect(allowsShare(account, "a".repeat(64))).toBe(false);
  expect(allowsShare("second", sender)).toBe(true);
});

test("profile edits preserve signed metadata across stale and invalid relay responses", async () => {
  const sk = generateSecretKey();
  const pubkey = getPublicKey(sk);
  const relays = ["wss://relay.example"];
  const event = finalizeEvent({ kind: 0, created_at: 100, tags: [], content: JSON.stringify({ banner: "keep", extra: [1] }) }, sk);
  session.fetchEvents.mockResolvedValueOnce([event]).mockResolvedValue([
    finalizeEvent({ kind: 0, created_at: 50, tags: [], content: "{}" }, sk),
    { ...JSON.parse(JSON.stringify(event)), created_at: 200, content: "{}" },
  ]);
  await loadMyLatestProfileEvent(pubkey, relays);
  session.publish.mockImplementation(async template => ({ event: finalizeEvent(template, sk) }));
  const result = await publishMyProfile({ username: "new" }, { pubkey, relays, signer: bytesToHex(sk) });
  expect(JSON.parse(result.event.content)).toEqual({ banner: "keep", extra: [1], name: "new" });
});
